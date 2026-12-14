import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import '../utils/note.dart';
import 'daos.dart';

part 'database.g.dart';

class Users extends Table {
  TextColumn get id => text()(); // Server UUID
  TextColumn get username => text().withLength(min: 3, max: 32)();
  TextColumn get email => text().unique()();
  
  @override
  Set<Column> get primaryKey => {id};
}

class Folders extends Table {
  TextColumn get id => text()(); // Client or Server UUID
  TextColumn get name => text().withLength(min: 1, max: 64)();
  TextColumn get userId => text().references(Users, #id)();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

class Notes extends Table {
  TextColumn get id => text()(); // Client or Server UUID
  TextColumn get title => text().withLength(min: 0, max: 255)();
  TextColumn get content => text()(); // JSON blob from appflowy_editor
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  BoolColumn get isPinned => boolean().withDefault(const Constant(false))();
  TextColumn get folderId => text().nullable().references(Folders, #id)();
  TextColumn get userId => text().references(Users, #id)();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Queue of local mutations waiting to be pushed to the server.
///
/// Shape matches the server's SyncOperation contract
/// (see server/types/sync.ts):
///   id         — client-generated UUID (idempotency key)
///   opType     — 'upsert' | 'delete'
///   entityType — 'note' | 'folder'
///   entityId   — the entity's UUID
///   payload    — JSON snapshot of the entity at op time
///   updatedAt  — ISO timestamp, used by the server for conflict resolution
class SyncOps extends Table {
  TextColumn get id => text()();             // client UUID
  // Owner of the queued change. Ops are pushed only with the token of the
  // same user, so a second account on this device never sends another's edits.
  TextColumn get userId => text().withDefault(const Constant(''))();
  TextColumn get opType => text()();         // upsert | delete
  TextColumn get entityType => text()();     // note | folder
  TextColumn get entityId => text()();
  TextColumn get payload => text()();        // JSON snapshot
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Local note reminders. Never synced to the server: they only exist on this
/// device. The notification shows a snapshot (title/body) of the note taken
/// when the reminder was scheduled, so later note edits don't change it.
///
/// Deliberately no foreign keys on noteId/userId: notes can be hard-deleted
/// locally (Trash, Empty Trash) while a reminder row still points at them.
/// ReminderService.rescheduleAll() drops such orphans on every app start.
class Reminders extends Table {
  TextColumn get id => text()(); // client UUID
  TextColumn get noteId => text()();
  TextColumn get userId => text()();
  DateTimeColumn get scheduledAt => dateTime()(); // first occurrence
  TextColumn get repeatInterval => text()(); // none | daily | weekly | monthly
  IntColumn get repeatCount => integer().nullable()(); // occurrences when repeating (null = does not repeat)
  TextColumn get title => text()(); // snapshot used by the notification
  TextColumn get body => text()();  // snapshot used by the notification
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

@DriftDatabase(tables: [Users, Folders, Notes, SyncOps, Reminders], daos: [NoteDao, FolderDao, SyncOpDao, ReminderDao])
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(_openConnection());

  /// In-memory executor for tests.
  AppDatabase.forTesting(super.e);

  @override
  int get schemaVersion => 6;

  @override
  MigrationStrategy get migration {
    return MigrationStrategy(
      onUpgrade: (m, from, to) async {
        if (from < 2) {
          await m.createTable(syncOps);
        }
        if (from < 3) {
          await customStatement('DROP TABLE IF EXISTS ${syncOps.actualTableName}');
          await m.createTable(syncOps);
        }
        if (from < 4) {
          await customStatement('''
            CREATE VIRTUAL TABLE notes_fts USING fts5(
              note_id,
              title,
              plain_content,
              user_id
            )
          ''');
        }
        if (from < 5) {
          await m.createTable(reminders);
        }
        if (from < 6) {
          await m.addColumn(syncOps, syncOps.userId);
          // Ops queued before this version have no owner. The previous code
          // pushed them with whichever token was stored, which is the account
          // that is signed in after upgrading, so give them that owner.
          await customStatement(
            "UPDATE sync_ops SET user_id = (SELECT id FROM users LIMIT 1) WHERE user_id = ''",
          );
        }
      },
      onCreate: (m) async {
        await m.createAll();
        await customStatement('''
          CREATE VIRTUAL TABLE notes_fts USING fts5(
            note_id,
            title,
            plain_content,
            user_id
          )
        ''');
      },
      beforeOpen: (details) async {
        await customStatement('PRAGMA foreign_keys = ON');
        // Guard against running before Drift has created the tables
        // (can happen on fresh install during the first migration cycle).
        try {
          await rebuildNoteFts();
        } catch (_) {}
      },
    );
  }

  /// Rebuilds the FTS index from all non-deleted notes.
  /// Called on startup to guarantee the index is in sync.
  Future<void> rebuildNoteFts() async {
    await customStatement('DELETE FROM notes_fts');
    final notesList = await select(notes).get();
    for (final note in notesList) {
      if (note.deletedAt != null) continue;
      final plainContent = NoteUtils.extractLines(note.content).join(' ');
      await upsertNoteFts(note.id, note.title, plainContent, note.userId);
    }
  }

  Future<void> upsertNoteFts(
      String noteId, String title, String plainContent, String userId) async {
    await deleteNoteFts(noteId);
    await customStatement(
      'INSERT INTO notes_fts (note_id, title, plain_content, user_id) VALUES (?, ?, ?, ?)',
      [noteId, title, plainContent, userId],
    );
  }

  Future<void> deleteNoteFts(String noteId) async {
    await customStatement(
      'DELETE FROM notes_fts WHERE note_id = ?',
      [noteId],
    );
  }
}

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    try {
      final dbFolder = await getApplicationDocumentsDirectory();
      if (!await dbFolder.exists()) {
        await dbFolder.create(recursive: true);
      }
      final file = File(p.join(dbFolder.path, 'note_app_db.sqlite'));
      return NativeDatabase(file);
    } catch (e) {
      // Log error to console for easier debugging of native lib issues
      print('Error opening database: $e');
      rethrow;
    }
  });
}
