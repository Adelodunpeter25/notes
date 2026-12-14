import type { LibSQLDatabase } from 'drizzle-orm/libsql';
import type * as schema from '@db/schema/index';

/** The Drizzle handle used by the sync engine. Tests pass a local libSQL client. */
export type Db = LibSQLDatabase<typeof schema>;
