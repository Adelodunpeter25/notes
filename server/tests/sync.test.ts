import { describe, test, expect, beforeEach } from 'bun:test';
import { createClient } from '@libsql/client';
import { drizzle } from 'drizzle-orm/libsql';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import * as schema from '@db/schema/index';
import type { Db } from '@db/types';
import { notes, folders, users } from '@db/schema';
import { runSync, runSyncForce, CURSOR_OVERLAP_MS } from '@services/sync-engine';
import type { SyncOperation, SyncRequest } from '@custom-types/index';

const USER = 'user-1';
const OTHER = 'user-2';

/** An in-memory database built by running the real migration files in order. */
async function makeDb(): Promise<Db> {
  const client = createClient({ url: ':memory:' });
  const dir = join(import.meta.dir, '..', 'drizzle');
  const files = readdirSync(dir).filter(f => f.endsWith('.sql')).sort();
  for (const file of files) {
    for (const statement of readFileSync(join(dir, file), 'utf8').split('--> statement-breakpoint')) {
      const sql = statement.trim();
      if (sql) await client.execute(sql);
    }
  }
  const db = drizzle(client, { schema }) as unknown as Db;
  const now = new Date();
  await db.insert(users).values([
    { id: USER, email: 'a@example.com', password: 'x', createdAt: now, updatedAt: now },
    { id: OTHER, email: 'b@example.com', password: 'x', createdAt: now, updatedAt: now },
  ]);
  return db;
}

let db: Db;
beforeEach(async () => {
  db = await makeDb();
});

const request = (ops: SyncOperation[] = [], cursor: string | null = null): SyncRequest => ({ cursor, ops });

function op(partial: Partial<SyncOperation> & Pick<SyncOperation, 'entityType' | 'entityId'>): SyncOperation {
  return {
    id: crypto.randomUUID(),
    type: 'upsert',
    updatedAt: '2026-01-01T00:00:00.000Z',
    payload: {},
    ...partial,
  };
}

const noteOp = (entityId: string, updatedAt: string, payload: Record<string, unknown>) =>
  op({ entityType: 'note', entityId, updatedAt, payload: { id: entityId, ...payload } });

describe('migration 0001_sync_change_clock', () => {
  test('existing rows are backfilled to the migration time, so every device re-pulls them once', async () => {
    const client = createClient({ url: ':memory:' });
    const dir = join(import.meta.dir, '..', 'drizzle');
    const statements = (file: string) =>
      readFileSync(join(dir, file), 'utf8').split('--> statement-breakpoint').map(s => s.trim()).filter(Boolean);
    // Schema as it was before this change: run 0000 only, then insert a row.
    for (const sql of statements('0000_init_turso.sql')) await client.execute(sql);
    await client.execute("INSERT INTO users (id, email, password, created_at, updated_at) VALUES ('u', 'a@example.com', 'x', 0, 0)");
    await client.execute("INSERT INTO notes (id, user_id, title, content, is_pinned, created_at, updated_at) VALUES ('n', 'u', 't', '', 0, 0, 0)");

    const before = Date.now();
    for (const sql of statements('0001_sync_change_clock.sql')) await client.execute(sql);

    const row = await client.execute("SELECT changed_at FROM notes WHERE id = 'n'");
    const changedAt = Number(row.rows[0]?.changed_at);
    expect(changedAt).toBeGreaterThanOrEqual(Math.floor(before / 1000) * 1000);
    expect(changedAt).toBeLessThanOrEqual(Date.now());
  });
});

describe('pull cursor', () => {
  test('an edit made offline reaches a device that already synced past its timestamp', async () => {
    // Device B syncs first and stores its cursor.
    const bFirst = await runSync(db, USER, request());

    // Device A was offline: its edit carries a timestamp from long before B's sync.
    const noteId = crypto.randomUUID();
    const aPush = await runSync(db, USER, request([
      noteOp(noteId, '2020-06-01T00:00:00.000Z', { title: 'Written offline', content: 'x' }),
    ]));
    expect(aPush.processedOpIds).toHaveLength(1);

    // B's next pull must still return it.
    const bNext = await runSync(db, USER, request([], bFirst.nextCursor));
    expect(bNext.notes.map((n: any) => n.id)).toContain(noteId);
  });

  test('a pull returns only rows changed after the cursor', async () => {
    const noteId = crypto.randomUUID();
    const first = await runSync(db, USER, request([noteOp(noteId, '2026-01-01T00:00:00.000Z', { title: 't' })]));
    const next = await runSync(db, USER, request([], first.nextCursor));
    expect(next.notes).toHaveLength(1);
    // A cursor after every write returns nothing (rows inside the overlap window
    // are re-sent on a real pull, which is harmless because clients upsert).
    const later = await runSync(db, USER, request([], new Date(Date.now() + 60_000).toISOString()));
    expect(later.notes).toHaveLength(0);
    expect(later.deleted).toHaveLength(0);
  });

  test('the next cursor overlaps the request time so concurrent writes are not skipped', async () => {
    const before = Date.now();
    const res = await runSync(db, USER, request());
    const cursorMs = Date.parse(res.nextCursor);
    expect(cursorMs).toBeLessThanOrEqual(before);
    expect(cursorMs).toBeGreaterThanOrEqual(before - CURSOR_OVERLAP_MS - 1000);
  });

  test('an unreadable cursor falls back to a full pull', async () => {
    await runSync(db, USER, request([noteOp(crypto.randomUUID(), '2026-01-01T00:00:00.000Z', { title: 'a' })]));
    const res = await runSync(db, USER, request([], 'not-a-date'));
    expect(res.notes).toHaveLength(1);
  });

  test('a full pull includes tombstones for deleted notes and folders', async () => {
    const noteId = crypto.randomUUID();
    const folderId = crypto.randomUUID();
    await runSync(db, USER, request([
      op({ entityType: 'folder', entityId: folderId, payload: { id: folderId, name: 'F' } }),
      noteOp(noteId, '2026-01-01T00:00:00.000Z', { title: 'gone', deletedAt: '2026-01-02T00:00:00.000Z' }),
    ]));
    const res = await runSync(db, USER, request());
    expect(res.notes).toHaveLength(0);
    expect(res.deleted.map(d => d.entityId).sort()).toEqual([noteId].sort());
  });

  test('runSyncForce returns every live row and tombstone', async () => {
    const live = crypto.randomUUID();
    const dead = crypto.randomUUID();
    await runSync(db, USER, request([
      noteOp(live, '2026-01-01T00:00:00.000Z', { title: 'live' }),
      noteOp(dead, '2026-01-01T00:00:00.000Z', { title: 'dead', deletedAt: '2026-01-02T00:00:00.000Z' }),
    ]));
    const res = await runSyncForce(db, USER);
    expect(res.notes.map((n: any) => n.id)).toEqual([live]);
    expect(res.deleted.map(d => d.entityId)).toEqual([dead]);
  });
});

describe('conflict resolution', () => {
  test('a stale edit does not overwrite a newer server copy', async () => {
    const id = crypto.randomUUID();
    await runSync(db, USER, request([noteOp(id, '2026-03-01T00:00:00.000Z', { title: 'new', content: 'new body' })]));
    const stale = await runSync(db, USER, request([noteOp(id, '2026-01-01T00:00:00.000Z', { title: 'old', content: 'old body' })]));
    expect(stale.processedOpIds).toHaveLength(1);
    const [row] = await db.select().from(notes);
    expect(row?.content).toBe('new body');
    expect(row?.updatedAt.toISOString()).toBe('2026-03-01T00:00:00.000Z');
  });

  test('an unpinned note that was pinned on another device stays pinned after an older pin is replayed', async () => {
    const id = crypto.randomUUID();
    await runSync(db, USER, request([noteOp(id, '2026-01-01T00:00:00.000Z', { title: 't', isPinned: false })]));
    await runSync(db, USER, request([noteOp(id, '2026-02-01T00:00:00.000Z', { title: 't', isPinned: true })]));
    // Replaying an earlier unpin must not undo the newer pin.
    await runSync(db, USER, request([noteOp(id, '2026-01-15T00:00:00.000Z', { title: 't', isPinned: false })]));
    const [row] = await db.select().from(notes);
    expect(row?.isPinned).toBe(true);
  });

  test('an explicit null folderId moves a note out of its folder', async () => {
    const folderId = crypto.randomUUID();
    const noteId = crypto.randomUUID();
    await runSync(db, USER, request([
      op({ entityType: 'folder', entityId: folderId, payload: { id: folderId, name: 'F' } }),
      noteOp(noteId, '2026-01-01T00:00:00.000Z', { title: 't', folderId }),
    ]));
    const moved = await runSync(db, USER, request([
      noteOp(noteId, '2026-01-02T00:00:00.000Z', { title: 't', folderId: null }),
    ]));
    expect(moved.processedOpIds).toHaveLength(1);
    const [row] = await db.select().from(notes);
    expect(row?.folderId).toBeNull();
  });

  test('a payload without folderId leaves the folder unchanged', async () => {
    const folderId = crypto.randomUUID();
    const noteId = crypto.randomUUID();
    await runSync(db, USER, request([
      op({ entityType: 'folder', entityId: folderId, payload: { id: folderId, name: 'F' } }),
      noteOp(noteId, '2026-01-01T00:00:00.000Z', { title: 't', folderId }),
    ]));
    await runSync(db, USER, request([noteOp(noteId, '2026-01-02T00:00:00.000Z', { title: 'renamed' })]));
    const [row] = await db.select().from(notes);
    expect(row?.folderId).toBe(folderId);
    expect(row?.title).toBe('renamed');
  });

  test('a hard delete loses to a newer edit on the server', async () => {
    const id = crypto.randomUUID();
    await runSync(db, USER, request([noteOp(id, '2026-03-01T00:00:00.000Z', { title: 'edited later' })]));
    await runSync(db, USER, request([
      op({ entityType: 'note', entityId: id, type: 'delete', updatedAt: '2026-02-01T00:00:00.000Z', payload: { id, hard: true } }),
    ]));
    expect(await db.select().from(notes)).toHaveLength(1);
  });

  test('a hard delete newer than the server copy removes the note', async () => {
    const id = crypto.randomUUID();
    await runSync(db, USER, request([noteOp(id, '2026-01-01T00:00:00.000Z', { title: 't' })]));
    await runSync(db, USER, request([
      op({ entityType: 'note', entityId: id, type: 'delete', updatedAt: '2026-02-01T00:00:00.000Z', payload: { id, hard: true } }),
    ]));
    expect(await db.select().from(notes)).toHaveLength(0);
  });

  test('deleting a folder detaches its notes, and other devices pull the new folderId', async () => {
    const folderId = crypto.randomUUID();
    const noteId = crypto.randomUUID();
    const deviceB = await runSync(db, USER, request([
      op({ entityType: 'folder', entityId: folderId, payload: { id: folderId, name: 'F' } }),
      noteOp(noteId, '2026-01-01T00:00:00.000Z', { title: 't', folderId }),
    ]));

    await runSync(db, USER, request([
      op({ entityType: 'folder', entityId: folderId, type: 'delete', payload: { id: folderId, hard: true } }),
    ]));

    const pulled = await runSync(db, USER, request([], deviceB.nextCursor));
    expect(pulled.notes.map((n: any) => n.id)).toEqual([noteId]);
    expect((pulled.notes[0] as any).folderId).toBeNull();
    expect(pulled.deleted.map(d => d.entityId)).toEqual([folderId]);
    // The user did not edit the note, so its updatedAt is unchanged.
    expect(new Date((pulled.notes[0] as any).updatedAt).toISOString()).toBe('2026-01-01T00:00:00.000Z');
  });
});

describe('payload handling', () => {
  test('a note created and trashed before its first sync is stored in the trash', async () => {
    const id = crypto.randomUUID();
    await runSync(db, USER, request([
      noteOp(id, '2026-01-01T00:00:00.000Z', { title: 't', deletedAt: '2026-01-02T00:00:00.000Z' }),
    ]));
    const res = await runSync(db, USER, request());
    expect(res.notes).toHaveLength(0);
    expect(res.deleted.map(d => d.entityId)).toEqual([id]);
  });

  test('an op with an unreadable updatedAt is reported and not acknowledged', async () => {
    const id = crypto.randomUUID();
    const res = await runSync(db, USER, request([
      { ...noteOp(id, 'yesterday', { title: 't' }), id: 'bad-op' },
    ]));
    expect(res.processedOpIds).toEqual([]);
    expect(res.errors?.map(e => e.opId)).toEqual(['bad-op']);
    expect(await db.select().from(notes)).toHaveLength(0);
  });

  test('a date sent as a number (the old desktop encoding) is rejected, not stored as 1970', async () => {
    const id = crypto.randomUUID();
    const res = await runSync(db, USER, request([
      { ...noteOp(id, '2026-01-01T00:00:00.000Z', { title: 't', deletedAt: 800000000 }), id: 'numeric-date' },
    ]));
    expect(res.processedOpIds).toEqual([]);
    expect(res.errors?.[0]?.error).toContain('deletedAt');
    expect(await db.select().from(notes)).toHaveLength(0);
  });

  test('users cannot see or change each other’s notes', async () => {
    const id = crypto.randomUUID();
    await runSync(db, USER, request([noteOp(id, '2026-01-01T00:00:00.000Z', { title: 'mine' })]));
    const other = await runSync(db, OTHER, request());
    expect(other.notes).toHaveLength(0);
    await runSync(db, OTHER, request([noteOp(id, '2026-05-01T00:00:00.000Z', { title: 'hijack', content: 'x' })]));
    const [row] = await db.select().from(notes);
    expect(row?.userId).toBe(USER);
    expect(row?.title).toBe('mine');
  });

  test('folder rows keep their own timestamps', async () => {
    const id = crypto.randomUUID();
    await runSync(db, USER, request([
      op({ entityType: 'folder', entityId: id, updatedAt: '2026-01-01T00:00:00.000Z', payload: { id, name: 'Work' } }),
    ]));
    const [row] = await db.select().from(folders);
    expect(row?.name).toBe('Work');
    expect(row?.updatedAt.toISOString()).toBe('2026-01-01T00:00:00.000Z');
  });
});
