import { db } from '@db/index';
import { runSync, runSyncForce } from '@services/sync-engine';
import type { SyncRequest, SyncResponse } from '@custom-types/index';

export function sync(userId: string, req: SyncRequest): Promise<SyncResponse> {
  return runSync(db, userId, req);
}

export function syncForce(userId: string): Promise<SyncResponse> {
  return runSyncForce(db, userId);
}
