import { invoke } from '@tauri-apps/api/core';
import { mkdir, readFile, writeFile, exists as fsExists } from '@tauri-apps/plugin-fs';
import type { S3Config } from '$lib/types';
import { joinPath } from './layout';
import type { DirEntry, LibraryStorage } from './types';

export interface S3CacheStats {
	totalBytes: number;
	pdfBytes: number;
	otherBytes: number;
	fileCount: number;
	pdfCount: number;
	maxBytes: number;
}

export interface S3CleanCacheResult {
	freedBytes: number;
	removedFiles: number;
	remainingBytes: number;
}

export interface S3TestConnectionResult {
	ok: boolean;
	sampleObjects: number;
	endpoint: string;
	bucket: string;
}

let rootPromise: Promise<string> | null = null;

export function resetS3Root(): void {
	rootPromise = null;
}

function cacheRoot(): Promise<string> {
	if (!rootPromise) {
		rootPromise = invoke<string>('s3_storage_root').then((r) => r.replace(/\/+$/, ''));
		rootPromise.catch(() => (rootPromise = null));
	}
	return rootPromise;
}

function parentOf(path: string): string {
	const i = path.lastIndexOf('/');
	return i > 0 ? path.slice(0, i) : path;
}

async function toAbsCachePath(path: string): Promise<string> {
	if (path.startsWith('/')) return path;
	return joinPath(await cacheRoot(), path);
}

export const s3Storage: LibraryStorage = {
	async resolve(path) {
		return toAbsCachePath(path);
	},

	async relative(path) {
		if (!path.startsWith('/')) return path;
		const r = await cacheRoot();
		if (path.startsWith(r + '/')) return path.slice(r.length + 1);
		const idx = path.indexOf('/threads/');
		if (idx >= 0) return path.slice(idx + 1);
		const metaIdx = path.indexOf('/_reos/');
		if (metaIdx >= 0) return path.slice(metaIdx + 1);
		return path;
	},

	async exists(path) {
		return invoke<boolean>('s3_exists', { path });
	},

	async readText(path) {
		return invoke<string | null>('s3_read_text', { path });
	},

	async readBytes(path) {
		// Materializes into `~/.reos/cache/files/` on miss (with LRU eviction),
		// then reads raw ArrayBuffer bytes directly via plugin-fs (fast binary IPC).
		const localPath = await invoke<string | null>('s3_ensure_cached', { path });
		if (!localPath) return null;
		return readFile(localPath);
	},

	async writeText(path, content) {
		await invoke('s3_write_text', { path, content });
	},

	async writeBytes(path, bytes) {
		const localPath = await toAbsCachePath(path);
		const dir = parentOf(localPath);
		if (!(await fsExists(dir))) await mkdir(dir, { recursive: true });
		await writeFile(localPath, bytes);
		await invoke('s3_upload_cached_file', { path: localPath });
	},

	async ensureDir(path) {
		await invoke('s3_ensure_dir', { path });
	},

	async list(path): Promise<DirEntry[]> {
		return invoke<DirEntry[]>('s3_list', { path });
	},

	async modifiedAt(path) {
		const iso = await invoke<string | null>('s3_modified_at', { path });
		if (!iso) return null;
		const d = new Date(iso);
		return isNaN(d.getTime()) ? null : d;
	},

	async remove(path) {
		await invoke('s3_remove', { path });
	},

	async move(from, to) {
		await invoke('s3_move', { from, to });
	}
};

export async function testS3Connection(s3: S3Config): Promise<S3TestConnectionResult> {
	return invoke<S3TestConnectionResult>('s3_test_connection', { s3 });
}

export async function resetS3State(): Promise<void> {
	resetS3Root();
	await invoke('s3_reset_state');
}

export async function refreshS3Index(force = false): Promise<boolean> {
	return invoke<boolean>('s3_refresh_index', { force });
}

export async function getS3CacheStats(): Promise<S3CacheStats> {
	return invoke<S3CacheStats>('s3_cache_stats');
}

export async function cleanS3Cache(targetMb = 0): Promise<S3CleanCacheResult> {
	return invoke<S3CleanCacheResult>('s3_clean_cache', { targetMb });
}
