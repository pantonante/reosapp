import { isS3Configured, type ReosConfig } from '$lib/types';
import { localStorage, resetLocalRoot } from './local';
import { resetS3Root, s3Storage } from './s3';
import type { LibraryStorage } from './types';

export type { DirEntry, LibraryStorage } from './types';
export { INBOX_SLUG, joinPath, layout } from './layout';
export * from './s3';

// The active backend: Backblaze B2 / S3 when enabled in config, else the local folder.
let active: LibraryStorage = localStorage;
let s3Active = false;

export function setStorage(backend: LibraryStorage): void {
	active = backend;
	s3Active = backend === s3Storage;
}

export function isS3Active(): boolean {
	return s3Active;
}

export function applyStorageConfig(cfg: ReosConfig): void {
	resetLocalRoot();
	resetS3Root();
	if (isS3Configured(cfg.s3)) {
		setStorage(s3Storage);
	} else {
		setStorage(localStorage);
	}
}

/** Call after the papers folder or S3 config changes so cached locations are dropped. */
export function storageConfigChanged(): void {
	resetLocalRoot();
	resetS3Root();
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
