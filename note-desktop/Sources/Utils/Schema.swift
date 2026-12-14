import Foundation

public struct Schema {
    public static let createUsersTable = """
    CREATE TABLE IF NOT EXISTS users (
        id TEXT PRIMARY KEY,
        username TEXT,
        email TEXT UNIQUE
    );
    """
    
    public static let createFoldersTable = """
    CREATE TABLE IF NOT EXISTS folders (
        id TEXT PRIMARY KEY,
        name TEXT,
        userId TEXT,
        deletedAt TEXT
    );
    """
    
    public static let createNotesTable = """
    CREATE TABLE IF NOT EXISTS notes (
        id TEXT PRIMARY KEY,
        title TEXT,
        content TEXT,
        createdAt TEXT,
        updatedAt TEXT,
        isPinned INTEGER DEFAULT 0,
        folderId TEXT,
        userId TEXT,
        deletedAt TEXT
    );
    """
    
    public static let createSyncOpsTable = """
    CREATE TABLE IF NOT EXISTS sync_ops (
        id TEXT PRIMARY KEY,
        opType TEXT,
        entityType TEXT,
        entityId TEXT,
        payload TEXT,
        updatedAt TEXT,
        userId TEXT NOT NULL DEFAULT ''
    );
    """
    
    public static let createNotesFtsTable = """
    CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5(id UNINDEXED, title, content);
    """
    
    /// SQL that turns a note's body into searchable text: the text of every
    /// `insert` operation in the AppFlowy JSON. Indexing the raw JSON would make
    /// structural words such as "paragraph" or "delta" match every note. A body
    /// that is not JSON (older notes) is indexed as it is.
    public static func plainText(_ column: String) -> String {
        return "CASE WHEN json_valid(\(column)) THEN (SELECT group_concat(value, ' ') FROM json_tree(\(column)) WHERE key = 'insert' AND type = 'text') ELSE \(column) END"
    }
    
    public static let createNotesFtsInsertTrigger = """
    CREATE TRIGGER IF NOT EXISTS notes_ai AFTER INSERT ON notes BEGIN
        INSERT INTO notes_fts (id, title, content) VALUES (new.id, new.title, \(plainText("new.content")));
    END;
    """
    
    public static let createNotesFtsUpdateTrigger = """
    CREATE TRIGGER IF NOT EXISTS notes_au AFTER UPDATE ON notes BEGIN
        UPDATE notes_fts SET title = new.title, content = \(plainText("new.content")) WHERE id = old.id;
    END;
    """
    
    /// Rebuilds the search index from every note. Run once when the triggers change.
    /// Each statement is separate: the database layer prepares one statement per call.
    public static let rebuildNotesFts: [String] = [
        "DELETE FROM notes_fts;",
        "INSERT INTO notes_fts (id, title, content) SELECT id, title, \(plainText("content")) FROM notes;",
    ]
    
    public static let createNotesFtsDeleteTrigger = """
    CREATE TRIGGER IF NOT EXISTS notes_ad AFTER DELETE ON notes BEGIN
        DELETE FROM notes_fts WHERE id = old.id;
    END;
    """
    
    public static let allCreations = [
        createUsersTable,
        createFoldersTable,
        createNotesTable,
        createSyncOpsTable,
        createNotesFtsTable,
        createNotesFtsInsertTrigger,
        createNotesFtsUpdateTrigger,
        createNotesFtsDeleteTrigger
    ]
}
