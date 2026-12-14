import XCTest
@testable import NoteCore

/// Covers the wire format of sync payloads, per-account queues, and the session
/// account lookup.
final class SyncFixesTests: XCTestCase {
    private var database: Database!
    private var storage: StorageService!
    private var noteService: NoteService!
    private var folderService: FolderService!
    
    private let userA = "user-a"
    private let userB = "user-b"
    
    override func setUp() {
        super.setUp()
        database = Database(dbName: ":memory:")
        storage = StorageService(database: database)
        let recorder = SyncOpRecorder(storage: storage)
        noteService = NoteService(storage: storage, recorder: recorder, searchService: SearchService(database: database))
        folderService = FolderService(storage: storage, noteService: noteService, recorder: recorder)
        for id in [userA, userB] {
            _ = database.execute(
                sql: "INSERT INTO users (id, username, email) VALUES (?, ?, ?);",
                params: [id, id, "\(id)@example.com"]
            )
        }
    }
    
    override func tearDown() {
        database = nil
        storage = nil
        noteService = nil
        folderService = nil
        super.tearDown()
    }
    
    private func payload(of op: DBSyncOp) -> [String: Any] {
        let data = Data(op.payload.utf8)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
    
    private func lastOp(userId: String, entityId: String) -> DBSyncOp? {
        storage.listPendingSyncOps(userId: userId).last { $0.entityId == entityId }
    }
    
    // MARK: - Payload wire format
    
    func testNotePayloadDatesAreISOStrings() throws {
        let note = try XCTUnwrap(noteService.createNote(title: "t", content: "c", userId: userA))
        let op = try XCTUnwrap(lastOp(userId: userA, entityId: note.id))
        let p = payload(of: op)
        let created = try XCTUnwrap(p["createdAt"] as? String, "createdAt must be a string, not a number")
        XCTAssertNotNil(TimeUtils.dateFromString(created))
        XCTAssertTrue(created.hasSuffix("Z"))
    }
    
    func testRestoreSendsDeletedAtAsNull() throws {
        let note = try XCTUnwrap(noteService.createNote(title: "t", content: "", userId: userA))
        _ = noteService.softDeleteNote(note)
        let trashed = try XCTUnwrap(storage.getNote(id: note.id))
        XCTAssertNotNil(trashed.deletedAt)
        
        _ = noteService.restoreNote(trashed)
        let op = try XCTUnwrap(lastOp(userId: userA, entityId: note.id))
        let p = payload(of: op)
        // The key must be present with null. A missing key leaves the note
        // trashed on the server.
        XCTAssertTrue(p.keys.contains("deletedAt"))
        XCTAssertTrue(p["deletedAt"] is NSNull)
    }
    
    func testMoveToRootSendsFolderIdAsNull() throws {
        let folderId = try XCTUnwrap(folderService.createFolder(name: "F", userId: userA)?.id)
        let note = try XCTUnwrap(noteService.createNote(title: "t", content: "", userId: userA, folderId: folderId))
        XCTAssertTrue(noteService.moveNoteToFolder(note, folderId: nil))
        
        let op = try XCTUnwrap(lastOp(userId: userA, entityId: note.id))
        let p = payload(of: op)
        XCTAssertTrue(p.keys.contains("folderId"))
        XCTAssertTrue(p["folderId"] is NSNull)
    }
    
    func testFolderPayloadCarriesAllKeys() throws {
        let folder = try XCTUnwrap(folderService.createFolder(name: "F", userId: userA))
        let op = try XCTUnwrap(storage.listPendingSyncOps(userId: userA).first { $0.entityId == folder.id })
        let p = payload(of: op)
        XCTAssertEqual(p["name"] as? String, "F")
        XCTAssertEqual(p["userId"] as? String, userA)
        XCTAssertTrue(p.keys.contains("deletedAt"))
    }
    
    // MARK: - Per-account queue
    
    func testPendingOpsAreScopedToTheSignedInAccount() throws {
        _ = noteService.createNote(title: "a", content: "", userId: userA)
        _ = noteService.createNote(title: "b", content: "", userId: userB)
        
        let forA = storage.listPendingSyncOps(userId: userA)
        XCTAssertEqual(forA.count, 1)
        XCTAssertTrue(forA.allSatisfy { $0.userId == userA })
        XCTAssertEqual(storage.countPendingSyncOps(userId: userB), 1)
    }
    
    func testOrphanedOpsAreAdoptedByNextAccount() throws {
        let op = DBSyncOp(id: "legacy", opType: "upsert", entityType: "note", entityId: "n1", payload: "{}", updatedAt: Date(), userId: "")
        XCTAssertTrue(storage.insertSyncOp(op))
        XCTAssertTrue(storage.listPendingSyncOps(userId: userA).isEmpty)
        
        XCTAssertTrue(storage.adoptOrphanedSyncOps(userId: userA))
        XCTAssertEqual(storage.listPendingSyncOps(userId: userA).map(\.id), ["legacy"])
    }
    
    func testDatabaseWithoutUserIdColumnIsMigrated() throws {
        // Recreate the sync_ops table as it was before ownership existed.
        XCTAssertTrue(database.execute(sql: "DROP TABLE sync_ops;"))
        XCTAssertTrue(database.execute(sql: """
            CREATE TABLE sync_ops (id TEXT PRIMARY KEY, opType TEXT, entityType TEXT, entityId TEXT, payload TEXT, updatedAt TEXT);
            """))
        XCTAssertTrue(database.execute(sql: """
            INSERT INTO sync_ops (id, opType, entityType, entityId, payload, updatedAt)
            VALUES ('old', 'upsert', 'note', 'n1', '{}', '2026-01-01T00:00:00.000Z');
            """))
        
        database.addMissingColumns()
        // Running it again must be a no-op.
        database.addMissingColumns()
        
        XCTAssertEqual(storage.listPendingSyncOps(userId: "").map(\.id), ["old"])
    }
    
    // MARK: - Session account
    
    func testUserIdIsReadFromSessionToken() {
        func token(_ claims: String) -> String {
            let seg = Data(claims.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "eyJhbGciOiJIUzI1NiJ9.\(seg).signature"
        }
        XCTAssertEqual(AuthService.userId(fromToken: token(#"{"userId":"abc-123"}"#)), "abc-123")
        XCTAssertNil(AuthService.userId(fromToken: token(#"{"sub":"x"}"#)))
        XCTAssertNil(AuthService.userId(fromToken: "not-a-token"))
        XCTAssertNil(AuthService.userId(fromToken: "a.!!!.c"))
    }
}

final class SearchIndexTests: XCTestCase {
    private var database: Database!
    private var storage: StorageService!
    private var noteService: NoteService!
    private var search: SearchService!
    private let user = "user-s"
    
    override func setUp() {
        super.setUp()
        database = Database(dbName: ":memory:")
        storage = StorageService(database: database)
        search = SearchService(database: database)
        noteService = NoteService(storage: storage, recorder: SyncOpRecorder(storage: storage), searchService: search)
        _ = database.execute(sql: "INSERT INTO users (id, username, email) VALUES (?, ?, ?);", params: [user, user, "s@example.com"])
    }
    
    override func tearDown() {
        database = nil
        storage = nil
        noteService = nil
        search = nil
        super.tearDown()
    }
    
    private let editorJSON = #"{"document":{"type":"document","children":[{"type":"paragraph","data":{"delta":[{"insert":"buy oat milk"}]}}]}}"#
    
    func testBodyTextIsSearchable() {
        _ = noteService.createNote(title: "Groceries", content: editorJSON, userId: user)
        XCTAssertEqual(search.searchNotes(query: "oat", userId: user).count, 1)
        XCTAssertEqual(search.searchNotes(query: "groceries", userId: user).count, 1)
    }
    
    func testJsonMarkupIsNotSearchable() {
        _ = noteService.createNote(title: "Groceries", content: editorJSON, userId: user)
        XCTAssertEqual(search.searchNotes(query: "paragraph", userId: user).count, 0)
        XCTAssertEqual(search.searchNotes(query: "delta", userId: user).count, 0)
    }
    
    func testPlainTextNotesStillSearch() {
        _ = noteService.createNote(title: "", content: "old style plain note", userId: user)
        XCTAssertEqual(search.searchNotes(query: "plain", userId: user).count, 1)
    }
    
    func testRepeatedPullsDoNotDuplicateIndexRows() throws {
        let note = try XCTUnwrap(noteService.createNote(title: "t", content: editorJSON, userId: user))
        for _ in 0..<3 {
            // A pull re-inserts the note with the same content.
            XCTAssertTrue(storage.insertNote(note))
        }
        let rows = database.query(sql: "SELECT COUNT(*) AS n FROM notes_fts WHERE id = ?;", params: [note.id])
        XCTAssertEqual(rows.first?["n"] as? Int, 1)
    }
    
    func testMigrationRebuildsIndexFromRawJsonRows() throws {
        // Simulate a database from before this change: the index holds raw JSON and
        // the version marker is missing.
        _ = noteService.createNote(title: "t", content: editorJSON, userId: user)
        XCTAssertTrue(database.execute(sql: "UPDATE notes_fts SET content = ?;", params: [editorJSON]))
        XCTAssertTrue(database.execute(sql: "PRAGMA user_version = 0;"))
        XCTAssertEqual(search.searchNotes(query: "paragraph", userId: user).count, 1)
        
        database.migrateSearchIndexForTest()
        
        XCTAssertEqual(search.searchNotes(query: "paragraph", userId: user).count, 0)
        XCTAssertEqual(search.searchNotes(query: "oat", userId: user).count, 1)
    }
}
