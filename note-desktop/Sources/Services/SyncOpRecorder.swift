import Foundation

public final class SyncOpRecorder {
    private let storage: StorageService
    
    public init(storage: StorageService) {
        self.storage = storage
    }
    
    // MARK: - Notes
    
    public func noteCreated(_ note: DBNote) -> Bool {
        return record(opType: "upsert", entityType: "note", entityId: note.id, payload: notePayload(note), updatedAt: note.updatedAt, userId: note.userId)
    }
    
    public func noteUpdated(_ note: DBNote) -> Bool {
        return record(opType: "upsert", entityType: "note", entityId: note.id, payload: notePayload(note), updatedAt: note.updatedAt, userId: note.userId)
    }
    
    public func noteSoftDeleted(_ note: DBNote) -> Bool {
        return record(opType: "upsert", entityType: "note", entityId: note.id, payload: notePayload(note), updatedAt: note.updatedAt, userId: note.userId)
    }
    
    public func noteRestored(_ note: DBNote) -> Bool {
        return record(opType: "upsert", entityType: "note", entityId: note.id, payload: notePayload(note), updatedAt: note.updatedAt, userId: note.userId)
    }
    
    public func notePinned(_ note: DBNote) -> Bool {
        return record(opType: "upsert", entityType: "note", entityId: note.id, payload: notePayload(note), updatedAt: note.updatedAt, userId: note.userId)
    }
    
    public func noteMoved(_ note: DBNote) -> Bool {
        return record(opType: "upsert", entityType: "note", entityId: note.id, payload: notePayload(note), updatedAt: note.updatedAt, userId: note.userId)
    }
    
    public func noteHardDeleted(_ note: DBNote) -> Bool {
        return record(opType: "delete", entityType: "note", entityId: note.id, payload: notePayload(note), updatedAt: note.updatedAt, userId: note.userId)
    }
    
    /// Records one hard-delete op per trashed note id. Used after emptyTrash
    /// wipes the local rows so the server also hard-deletes.
    public func noteHardDeletedIds(ids: [String], userId: String) -> Bool {
        let now = Date()
        var success = true
        for id in ids {
            let payloadDict: [String: Any] = ["id": id, "userId": userId, "hard": true]
            guard let payloadData = try? JSONSerialization.data(withJSONObject: payloadDict, options: []),
                  let payloadStr = String(data: payloadData, encoding: .utf8) else {
                success = false
                continue
            }
            let op = DBSyncOp(id: UUID().uuidString, opType: "delete", entityType: "note", entityId: id, payload: payloadStr, updatedAt: now, userId: userId)
            success = storage.insertSyncOp(op) && success
        }
        return success
    }
    
    // MARK: - Folders
    
    public func folderCreated(_ folder: DBFolder) -> Bool {
        return record(opType: "upsert", entityType: "folder", entityId: folder.id, payload: folderPayload(folder), updatedAt: Date(), userId: folder.userId)
    }
    
    public func folderRenamed(_ folder: DBFolder) -> Bool {
        return record(opType: "upsert", entityType: "folder", entityId: folder.id, payload: folderPayload(folder), updatedAt: Date(), userId: folder.userId)
    }
    
    public func folderSoftDeleted(_ folder: DBFolder) -> Bool {
        return record(opType: "upsert", entityType: "folder", entityId: folder.id, payload: folderPayload(folder), updatedAt: Date(), userId: folder.userId)
    }
    
    public func folderRestored(_ folder: DBFolder) -> Bool {
        return record(opType: "upsert", entityType: "folder", entityId: folder.id, payload: folderPayload(folder), updatedAt: Date(), userId: folder.userId)
    }
    
    public func folderHardDeleted(_ folder: DBFolder) -> Bool {
        struct DeletePayload: Codable {
            let id: String
            let userId: String
            let hard: Bool
        }
        let payload = DeletePayload(id: folder.id, userId: folder.userId, hard: true)
        return record(opType: "delete", entityType: "folder", entityId: folder.id, payload: try? JSONEncoder().encode(payload), updatedAt: Date(), userId: folder.userId)
    }
    
    // MARK: - Payloads
    //
    // These match the wire format of the mobile app and the server: every key
    // is always present (null when empty, so a cleared field is sent as a
    // clear), and dates are ISO 8601 strings. Swift's default Codable output
    // would write Date as a number of seconds, which the server cannot read.
    
    private func notePayload(_ note: DBNote) -> Data? {
        let dict: [String: Any] = [
            "id": note.id,
            "title": note.title,
            "content": note.content,
            "createdAt": TimeUtils.stringFromDate(note.createdAt),
            "updatedAt": TimeUtils.stringFromDate(note.updatedAt),
            "isPinned": note.isPinned,
            "folderId": orNull(note.folderId),
            "userId": note.userId,
            "deletedAt": orNull(note.deletedAt.map(TimeUtils.stringFromDate)),
        ]
        return try? JSONSerialization.data(withJSONObject: dict, options: [])
    }
    
    private func folderPayload(_ folder: DBFolder) -> Data? {
        let dict: [String: Any] = [
            "id": folder.id,
            "name": folder.name,
            "userId": folder.userId,
            "deletedAt": orNull(folder.deletedAt.map(TimeUtils.stringFromDate)),
        ]
        return try? JSONSerialization.data(withJSONObject: dict, options: [])
    }
    
    private func orNull(_ value: String?) -> Any {
        if let value { return value }
        return NSNull()
    }
    
    // MARK: - Helpers
    
    private func record(opType: String, entityType: String, entityId: String, payload: Data?, updatedAt: Date, userId: String) -> Bool {
        let payloadStr = payload.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let op = DBSyncOp(id: UUID().uuidString, opType: opType, entityType: entityType, entityId: entityId, payload: payloadStr, updatedAt: updatedAt, userId: userId)
        return storage.insertSyncOp(op)
    }
}
