import { localStorage, resetLocalRoot } from './local';
import type { LibraryStorage } from './types';

export type { DirEntry, LibraryStorage } from './types';
export { INBOX_SLUG, joinPath, layout } from './layout';

// The active backend. The Mac app always uses the local folder; the iOS apps
// will install a Google Drive backend at startup with setStorage().
let active: LibraryStorage = localStorage;

export function setStorage(backend: LibraryStorage): void {
	active = backend;
}

/** Call after the papers folder changes so cached locations are dropped. */
export function storageConfigChanged(): void {
	resetLocalRoot();
}

/** Forwards to the active backend, so importers never hold a stale one. */
export const storage: LibraryStorage = {
	resolve: (p) => active.resolve(p),
	relative: (p) => active.relative(p),
	exists: (p) => active.exists(p),
	readText: (p) => active.readText(p),
	readBytes: (p) => active.readBytes(p),
	writeText: (p, c) => active.writeText(p, c),
	writeBytes: (p, b) => active.writeBytes(p, b),
	ensureDir: (p) => active.ensureDir(p),
	list: (p) => active.list(p),
	modifiedAt: (p) => active.modifiedAt(p),
	remove: (p) => active.remove(p),
	move: (a, b) => active.move(a, b)
};
