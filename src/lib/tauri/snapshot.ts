// Keeps `_reos/index.db` in the library folder: a read-only copy of the SQLite
// cache that other devices (the iPhone/iPad apps) download to start from,
// instead of scanning every paper folder over the network. They keep it up to
// date themselves afterwards, so a stale snapshot is only slower, never wrong.
//
// The live cache runs in WAL mode, so its main file alone can be missing
// recent writes. `VACUUM INTO` writes a consistent, compacted single file;
// we write it under a temp name in the same folder and rename it into place
// so Google Drive never uploads a half-written copy. pdfPath is already a
// library path in the cache, so the copy works on any device. Readers check
// `_meta.schemaVersion` before using it.

import { layout, storage } from '$lib/storage';
import { getDb, onDbChange } from './db';

const DEBOUNCE_MS = 10_000;

let timer: ReturnType<typeof setTimeout> | null = null;
let running = false;
let rerun = false;

/** Refresh the snapshot once the cache has been quiet for a few seconds. */
export function scheduleSnapshot(delayMs = DEBOUNCE_MS): void {
	if (timer) clearTimeout(timer);
	timer = setTimeout(() => {
		timer = null;
		void writeSnapshot();
	}, delayMs);
}

/** Start keeping the snapshot current; writes one shortly after boot. */
export function startSnapshots(): void {
	onDbChange(() => scheduleSnapshot());
	scheduleSnapshot(3_000);
}

export async function writeSnapshot(): Promise<void> {
	if (running) {
		rerun = true;
		return;
	}
	running = true;
	try {
		const tmp = await storage.resolve(layout.snapshotTmp);
		// Only a backend with a local folder can host it (VACUUM INTO needs a
		// file path); the iOS apps read snapshots, they never write them.
		if (!tmp.startsWith('/')) return;
		await storage.ensureDir(layout.reosMeta);
		// VACUUM INTO refuses to overwrite an existing file.
		await storage.remove(layout.snapshotTmp);
		const conn = await getDb();
		await conn.execute('VACUUM INTO ?', [tmp]);
		await storage.move(layout.snapshotTmp, layout.snapshot);
	} catch (e) {
		console.warn('[reos] snapshot failed', e);
	} finally {
		running = false;
		if (rerun) {
			rerun = false;
			scheduleSnapshot();
		}
	}
}
