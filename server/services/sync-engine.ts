import { eq, gt, and, isNull, isNotNull } from 'drizzle-orm';
import type { Db } from '@db/types';
import { notes, folders } from '@db/schema';
import type { SyncRequest, SyncResponse, SyncOperation, SyncTombstone } from '@custom-types/index';

/**
 * Pulls start this far before the server time the previous response was built
 * at. A write committed just after another request read the tables is then
 * still returned to the next pull. Re-sent rows are harmless: clients upsert.
 */
export const CURSOR_OVERLAP_MS = 10_000;

const MAX_RETRIES = 3;

/** Parses a timestamp string. Only strings are accepted: a number would be read
 * as milliseconds since 1970 and produce a bogus date. */
export function parseDate(value: unknown): Date | null {
  if (typeof value !== 'string') return null;
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? null : date;
}

/**
 * Reads an optional timestamp field from a payload. Returns undefined when the
 * key is absent, null for an explicit null, and throws when the value is present
 * but unreadable. Throwing keeps the op unacknowledged, so a bad value is never
 * stored as a wrong date.
 */
function optionalDate(p: Record<string, unknown>, key: string): Date | null | undefined {
  if (!(key in p)) return undefined;
  if (p[key] === null) return null;
  const date = parseDate(p[key]);
  if (!date) throw new Error(`${key} must be an ISO timestamp or null`);
  return date;
}

function tombstone(entityType: 'note' | 'folder', entityId: string, deletedAt: Date): SyncTombstone {
  return { entityType, entityId, deletedAt: deletedAt.toISOString() };
}

async function withRetry<T>(fn: () => Promise<T>, retries = MAX_RETRIES): Promise<T> {
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      return await fn();
    } catch (err: any) {
      const isRetryable =
        err?.code === 'SQLITE_BUSY' ||
        err?.code === 'SQLITE_LOCKED' ||
        err?.message?.includes('database is locked') ||
        err?.message?.includes('SQLITE_BUSY');

      if (!isRetryable || attempt === retries) throw err;
      await new Promise(r => setTimeout(r, 50 * attempt));
    }
  }
  throw new Error('unreachable');
}

/**
 * Conflict rule for every op: the client's `updatedAt` is the edit time. An op
 * is applied only if the server copy is not newer. Ops are still acknowledged
 * when skipped, because the server has already made the newer decision.
 */
async function processOp(db: Db, userId: string, op: SyncOperation): Promise<void> {
  const opAt = parseDate(op.updatedAt);
  if (!opAt) throw new Error('updatedAt must be an ISO timestamp');

  if (op.type === 'delete') {
    await processDelete(db, userId, op, opAt);
  } else {
    await processUpsert(db, userId, op, opAt);
  }
}

async function processDelete(db: Db, userId: string, op: SyncOperation, opAt: Date): Promise<void> {
  const p = op.payload ?? {};
  const isHard = p.hard === true;
  const now = new Date();

  switch (op.entityType) {
    case 'note': {
      const existing = await db.query.notes.findFirst({
        where: and(eq(notes.id, op.entityId), eq(notes.userId, userId)),
      });
      if (!existing || existing.updatedAt > opAt) return;

      if (isHard) {
        await db.delete(notes)
          .where(and(eq(notes.id, op.entityId), eq(notes.userId, userId)));
      } else {
        await db.update(notes)
          .set({ deletedAt: opAt, updatedAt: opAt, changedAt: now })
          .where(and(eq(notes.id, op.entityId), eq(notes.userId, userId)));
      }
      break;
    }
    case 'folder':
      // Folder deletes always win and are always soft: a hard delete leaves no
      // tombstone, so other devices would keep the folder forever. The notes
      // inside are detached, and their changedAt is bumped so every device
      // pulls the new folderId. Their updatedAt stays put: the user did not
      // edit them.
      await db.update(notes)
        .set({ folderId: null, changedAt: now })
        .where(and(eq(notes.folderId, op.entityId), eq(notes.userId, userId)));
      await db.update(folders)
        .set({ deletedAt: now, updatedAt: now, changedAt: now })
        .where(and(eq(folders.id, op.entityId), eq(folders.userId, userId)));
      break;
  }
}

async function processUpsert(db: Db, userId: string, op: SyncOperation, opAt: Date): Promise<void> {
  const p = op.payload ?? {};
  const now = new Date();

  switch (op.entityType) {
    case 'note': {
      const existing = await db.query.notes.findFirst({
        where: and(eq(notes.id, op.entityId), eq(notes.userId, userId)),
      });

      if (existing) {
        if (existing.updatedAt > opAt) return;
        const deletedAt = optionalDate(p, 'deletedAt');
        await db.update(notes)
          .set({
            // 'folderId' in p: an explicit null means "move to no folder".
            // A missing key means the client did not send the field.
            folderId: 'folderId' in p ? (typeof p.folderId === 'string' ? p.folderId : null) : existing.folderId,
            title: typeof p.title === 'string' ? p.title : existing.title,
            content: typeof p.content === 'string' ? p.content : existing.content,
            isPinned: typeof p.isPinned === 'boolean' ? p.isPinned : existing.isPinned,
            deletedAt: deletedAt === undefined ? existing.deletedAt : deletedAt,
            updatedAt: opAt,
            changedAt: now,
          })
          .where(and(eq(notes.id, op.entityId), eq(notes.userId, userId)));
      } else {
        await db.insert(notes).values({
          id: op.entityId,
          userId,
          folderId: typeof p.folderId === 'string' ? p.folderId : null,
          title: typeof p.title === 'string' ? p.title : 'Untitled',
          content: typeof p.content === 'string' ? p.content : '',
          isPinned: typeof p.isPinned === 'boolean' ? p.isPinned : false,
          // A note can be created and trashed before its first sync; the
          // insert must keep the trashed state.
          deletedAt: optionalDate(p, 'deletedAt') ?? null,
          createdAt: optionalDate(p, 'createdAt') ?? opAt,
          updatedAt: opAt,
          changedAt: now,
        }).onConflictDoNothing();
      }
      break;
    }

    case 'folder': {
      const existing = await db.query.folders.findFirst({
        where: and(eq(folders.id, op.entityId), eq(folders.userId, userId)),
      });

      if (existing) {
        if (existing.updatedAt > opAt) return;
        const deletedAt = optionalDate(p, 'deletedAt');
        await db.update(folders)
          .set({
            name: typeof p.name === 'string' ? p.name : existing.name,
            deletedAt: deletedAt === undefined ? existing.deletedAt : deletedAt,
            updatedAt: opAt,
            changedAt: now,
          })
          .where(and(eq(folders.id, op.entityId), eq(folders.userId, userId)));
      } else {
        await db.insert(folders).values({
          id: op.entityId,
          userId,
          name: typeof p.name === 'string' ? p.name : 'Untitled Folder',
          deletedAt: optionalDate(p, 'deletedAt') ?? null,
          createdAt: optionalDate(p, 'createdAt') ?? opAt,
          updatedAt: opAt,
          changedAt: now,
        }).onConflictDoNothing();
      }
      break;
    }
  }
}

/**
 * Applies the client's queued ops, then returns everything that changed since
 * the cursor. Without a cursor (or with an unreadable one) it returns the full
 * dataset, which is always safe for a client to apply.
 */
export async function runSync(db: Db, userId: string, req: SyncRequest): Promise<SyncResponse> {
  const startedAt = new Date();
  const processedOpIds: string[] = [];
  const errors: { opId: string; error: string }[] = [];

  for (const op of req.ops) {
    try {
      await withRetry(() => processOp(db, userId, op));
      processedOpIds.push(op.id);
    } catch (err: any) {
      // One bad op must not fail the whole sync. It is not acked, so the
      // client keeps it queued.
      errors.push({ opId: op.id, error: err.message ?? 'unknown error' });
    }
  }

  const cursor = parseDate(req.cursor);
  const [changedNotes, changedFolders] = await Promise.all([
    db.query.notes.findMany({
      where: cursor
        ? and(eq(notes.userId, userId), gt(notes.changedAt, cursor))
        : eq(notes.userId, userId),
    }),
    db.query.folders.findMany({
      where: cursor
        ? and(eq(folders.userId, userId), gt(folders.changedAt, cursor))
        : eq(folders.userId, userId),
    }),
  ]);

  const deleted: SyncTombstone[] = [
    ...changedNotes.filter(n => n.deletedAt).map(n => tombstone('note', n.id, n.deletedAt!)),
    ...changedFolders.filter(f => f.deletedAt).map(f => tombstone('folder', f.id, f.deletedAt!)),
  ];

  return {
    nextCursor: new Date(startedAt.getTime() - CURSOR_OVERLAP_MS).toISOString(),
    notes: changedNotes.filter(n => !n.deletedAt),
    folders: changedFolders.filter(f => !f.deletedAt),
    deleted,
    processedOpIds,
    ...(errors.length > 0 ? { errors } : {}),
  };
}

/** Every live and deleted row for the user, for a client that must start over. */
export async function runSyncForce(db: Db, userId: string): Promise<SyncResponse> {
  const nextCursor = new Date().toISOString();
  const [allNotes, allFolders] = await Promise.all([
    db.query.notes.findMany({ where: eq(notes.userId, userId) }),
    db.query.folders.findMany({ where: eq(folders.userId, userId) }),
  ]);

  return {
    nextCursor,
    notes: allNotes.filter(n => !n.deletedAt),
    folders: allFolders.filter(f => !f.deletedAt),
    deleted: [
      ...allNotes.filter(n => n.deletedAt).map(n => tombstone('note', n.id, n.deletedAt!)),
      ...allFolders.filter(f => f.deletedAt).map(f => tombstone('folder', f.id, f.deletedAt!)),
    ],
    processedOpIds: [],
  };
}
