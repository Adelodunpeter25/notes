import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:note/database/database.dart';
import 'package:note/database/daos.dart';
import 'package:note/services/note_service.dart';
import 'package:note/services/sync_op_recorder.dart';
import 'package:note/utils/session_token.dart';
import 'package:note/utils/sync_time.dart';

String _jwt(Map<String, dynamic> claims) {
  String seg(Object v) =>
      base64Url.encode(utf8.encode(jsonEncode(v))).replaceAll('=', '');
  return '${seg({'alg': 'HS256', 'typ': 'JWT'})}.${seg(claims)}.sig';
}

void main() {
  late AppDatabase db;
  late SyncOpDao opDao;
  late NoteService noteService;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    opDao = SyncOpDao(db);
    noteService = NoteService(NoteDao(db), SyncOpRecorder(opDao));
    for (final id in ['userA', 'userB']) {
      await db.into(db.users).insert(UsersCompanion.insert(
            id: id,
            username: id,
            email: '$id@example.com',
          ));
    }
  });

  tearDown(() async => db.close());

  group('session token', () {
    test('reads the userId claim', () {
      expect(userIdFromToken(_jwt({'userId': 'abc-123'})), 'abc-123');
    });

    test('returns null for malformed tokens', () {
      expect(userIdFromToken('not-a-jwt'), isNull);
      expect(userIdFromToken(_jwt({'sub': 'no userId claim'})), isNull);
      expect(userIdFromToken('a.!!!.c'), isNull);
    });
  });

  group('sync timestamps', () {
    test('are sent in UTC with a Z suffix', () {
      expect(syncTimestamp(DateTime.utc(2026, 1, 2, 3, 4, 5, 6)),
          '2026-01-02T03:04:05.006Z');
    });

    test('a local time is converted to the same instant', () {
      final local = DateTime.parse('2026-01-02T03:04:05Z').toLocal();
      expect(syncTimestamp(local), '2026-01-02T03:04:05.000Z');
    });
  });

  group('sync queue ownership', () {
    test('pullPending returns only the signed-in user\'s ops', () async {
      await noteService.createNote(title: 'a', content: '', userId: 'userA');
      await noteService.createNote(title: 'b', content: '', userId: 'userB');

      final forA = await opDao.pullPending('userA');
      final forB = await opDao.pullPending('userB');
      expect(forA, hasLength(1));
      expect(forB, hasLength(1));
      expect(forA.single.userId, 'userA');
      expect(forB.single.userId, 'userB');
    });

    test('ops from a previous account stay queued and are not pushed', () async {
      await noteService.createNote(title: 'a', content: '', userId: 'userA');
      expect(await opDao.countPending('userB'), 0);
      expect(await opDao.countPending('userA'), 1);
    });

    test('ops with the same timestamp come back in the order they were queued', () async {
      final sameSecond = DateTime.utc(2026, 5, 1, 12);
      for (final payload in ['{"title":"first"}', '{"title":"second"}']) {
        await opDao.insertOp(
          id: payload,
          userId: 'userA',
          opType: 'upsert',
          entityType: 'note',
          entityId: 'n1',
          payload: payload,
          updatedAt: sameSecond,
        );
      }
      final ops = await opDao.pullPending('userA');
      expect(ops.map((o) => o.payload), ['{"title":"first"}', '{"title":"second"}']);
    });

    test('ownerless ops are adopted by the account that syncs next', () async {
      await db.customStatement(
        "INSERT INTO sync_ops (id, user_id, op_type, entity_type, entity_id, payload, updated_at) "
        "VALUES ('legacy', '', 'upsert', 'note', 'n1', '{}', 0)",
      );
      expect(await opDao.pullPending('userA'), isEmpty);

      await opDao.adoptOrphanedOps('userA');
      expect(await opDao.pullPending('userA'), hasLength(1));
    });
  });

  group('upgrade from schema v5', () {
    test('queued ops gain an owner, and the signed-in account keeps them', () async {
      // The v5 table had no owner column. Recreate it as v5 left it, with one
      // queued op from the single account that used this device.
      await db.customStatement('DROP TABLE sync_ops');
      await db.customStatement('''
        CREATE TABLE sync_ops (
          id TEXT NOT NULL PRIMARY KEY,
          op_type TEXT NOT NULL,
          entity_type TEXT NOT NULL,
          entity_id TEXT NOT NULL,
          payload TEXT NOT NULL,
          updated_at INTEGER NOT NULL DEFAULT 0
        )''');
      await db.customStatement(
          "INSERT INTO sync_ops (id, op_type, entity_type, entity_id, payload, updated_at) "
          "VALUES ('legacy', 'upsert', 'note', 'n1', '{}', 1000)");

      await db.migration.onUpgrade(Migrator(db), 5, 6);

      final ops = await opDao.pullPending('userA');
      expect(ops.map((o) => o.id), ['legacy']);
    });
  });

  group('edits that change only metadata', () {
    late Note stale;

    setUp(() async {
      // A note last edited long ago. Pinning, moving, trashing and restoring it
      // must stamp a new updatedAt, otherwise the server treats the change as
      // older than its copy or never pulls it on other devices.
      stale = Note(
        id: 'n1',
        title: 'old',
        content: '',
        createdAt: DateTime(2020),
        updatedAt: DateTime(2020),
        isPinned: false,
        folderId: null,
        userId: 'userA',
      );
      await db.into(db.notes).insert(NotesCompanion.insert(
            id: stale.id,
            title: stale.title,
            content: stale.content,
            createdAt: Value(stale.createdAt),
            updatedAt: Value(stale.updatedAt),
            userId: stale.userId,
          ));
    });

    Future<DateTime?> queuedUpdatedAt() async {
      final ops = await opDao.pullPending('userA');
      return ops.isEmpty ? null : ops.last.updatedAt;
    }

    test('pinning stamps a fresh updatedAt', () async {
      final before = DateTime.now();
      await noteService.pinNote(stale, true);
      final row = await (db.select(db.notes)..where((t) => t.id.equals('n1'))).getSingle();
      expect(row.updatedAt.isAfter(before.subtract(const Duration(seconds: 1))), isTrue);
      expect(row.isPinned, isTrue);
      expect((await queuedUpdatedAt())!.year, DateTime.now().year);
    });

    test('moving to no folder stamps a fresh updatedAt', () async {
      await noteService.moveNoteToFolder(stale, null);
      final row = await (db.select(db.notes)..where((t) => t.id.equals('n1'))).getSingle();
      expect(row.updatedAt.year, DateTime.now().year);
    });

    test('trashing and restoring each stamp a fresh updatedAt', () async {
      await noteService.softDeleteNote(stale);
      var row = await (db.select(db.notes)..where((t) => t.id.equals('n1'))).getSingle();
      expect(row.deletedAt, isNotNull);
      expect(row.updatedAt.year, DateTime.now().year);

      final trashed = stale.copyWith(deletedAt: Value(row.deletedAt), updatedAt: row.updatedAt);
      await noteService.restoreNote(trashed);
      row = await (db.select(db.notes)..where((t) => t.id.equals('n1'))).getSingle();
      expect(row.deletedAt, isNull);
    });
  });
}
