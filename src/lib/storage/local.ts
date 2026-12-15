import {
	exists as fsExists,
	mkdir,
	readDir,
	readFile,
	readTextFile,
	remove as fsRemove,
	rename,
	stat,
	writeFile,
	writeTextFile
} from '@tauri-apps/plugin-fs';
import { loadConfig } from '$lib/tauri/config';
import { joinPath } from './layout';
import type { DirEntry, LibraryStorage } from './types';

// Library in a folder on this machine (the papers folder from Settings).
// Library paths resolve against that folder; absolute paths are used as-is.

let rootPromise: Promise<string> | null = null;

/** Forget the cached root; call after the papers folder changes. */
export function resetLocalRoot(): void {
	rootPromise = null;
}

function root(): Promise<string> {
	if (!rootPromise) {
		rootPromise = loadConfig().then((cfg) => {
			if (!cfg.papersDir) throw new Error('Papers folder not configured');
			return cfg.papersDir.replace(/\/+$/, '');
		});
		// Don't cache a failure (e.g. before the first-run wizard picks a folder).
		rootPromise.catch(() => (rootPromise = null));
	}
	return rootPromise;
}

async function abs(path: string): Promise<string> {
	return path.startsWith('/') ? path : joinPath(await root(), path);
}

function parentOf(path: string): string {
	const i = path.lastIndexOf('/');
	return i > 0 ? path.slice(0, i) : path;
}

async function ensureParent(absPath: string): Promise<void> {
	const dir = parentOf(absPath);
	if (!(await fsExists(dir))) await mkdir(dir, { recursive: true });
}

export const localStorage: LibraryStorage = {
	resolve: abs,

	async relative(path) {
		if (!path.startsWith('/')) return path;
		const r = await root();
		return path.startsWith(r + '/') ? path.slice(r.length + 1) : path;
	},

	async exists(path) {
		return fsExists(await abs(path));
	},

	async readText(path) {
		const p = await abs(path);
		if (!(await fsExists(p))) return null;
		return readTextFile(p);
	},

	async readBytes(path) {
		const p = await abs(path);
		if (!(await fsExists(p))) return null;
		return readFile(p);
	},

	async writeText(path, content) {
		const p = await abs(path);
		await ensureParent(p);
		await writeTextFile(p, content);
	},

	async writeBytes(path, bytes) {
		const p = await abs(path);
		await ensureParent(p);
		await writeFile(p, bytes);
	},

	async ensureDir(path) {
		const p = await abs(path);
		if (!(await fsExists(p))) await mkdir(p, { recursive: true });
	},

	async list(path): Promise<DirEntry[]> {
		const p = await abs(path);
		if (!(await fsExists(p))) return [];
		return (await readDir(p)).map((e) => ({
			name: e.name,
			isDirectory: e.isDirectory,
			isFile: e.isFile
		}));
	},

	async modifiedAt(path) {
		try {
			return (await stat(await abs(path))).mtime ?? null;
		} catch {
			return null;
		}
	},

	async remove(path) {
		const p = await abs(path);
		if (await fsExists(p)) await fsRemove(p, { recursive: true });
	},

	async move(from, to) {
		const src = await abs(from);
		const dst = await abs(to);
		await ensureParent(dst);
		// rename() fails on most platforms when the destination exists.
		if (await fsExists(dst)) await fsRemove(dst, { recursive: true });
		await rename(src, dst);
	}
};
