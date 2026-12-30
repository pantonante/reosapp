// Bootstrap: ~/.reos/config.json + macOS Keychain -> Backblaze B2 / S3 or local papersDir.
// Mirrors the app's Rust-side config (src-tauri/src/commands/config.rs).
// Mtime-cached and re-read lazily on every tool call so changing storage
// in Re:OS Settings needs no MCP client restart.

import { execFile } from 'node:child_process';
import { readFile, stat } from 'node:fs/promises';
import { homedir, platform } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

export const REOS_DIR = join(homedir(), '.reos');
export const CONFIG_PATH = join(REOS_DIR, 'config.json');
export const CACHE_FILES_DIR = join(REOS_DIR, 'cache', 'files');
export const S3_INDEX_CACHE_PATH = join(REOS_DIR, 'cache', 's3-index.json');
const KEYCHAIN_SERVICE = 'ai.relari.reos.s3';

export interface S3Config {
	enabled: boolean;
	endpoint: string;
	region?: string;
	bucket: string;
	accessKeyId: string;
	secretAccessKey: string;
	maxCacheMb?: number;
}

export type StorageBackendConfig =
	| { kind: 's3'; s3: S3Config; rootDir: string }
	| { kind: 'local'; rootDir: string };

export class ConfigError extends Error {}

const NOT_CONFIGURED_MSG =
	`Re:OS storage is not configured. Open the Re:OS app once to configure S3 / Backblaze B2 ` +
	`or pick a papers folder in ${CONFIG_PATH}.`;

let cache: { mtimeMs: number; backend: StorageBackendConfig | null } | null = null;
const keychainCache = new Map<string, string>();

async function readKeychainSecret(accessKeyId: string): Promise<string | null> {
	if (process.env.REOS_S3_SECRET_ACCESS_KEY) {
		return process.env.REOS_S3_SECRET_ACCESS_KEY.trim();
	}
	if (platform() !== 'darwin') return null;
	const cached = keychainCache.get(accessKeyId);
	if (cached) return cached;
	try {
		const { stdout } = await execFileAsync('/usr/bin/security', [
			'find-generic-password',
			'-s',
			KEYCHAIN_SERVICE,
			'-a',
			accessKeyId,
			'-w'
		]);
		const sec = stdout.replace(/[\r\n]+$/, '');
		if (sec) {
			keychainCache.set(accessKeyId, sec);
			return sec;
		}
		return null;
	} catch {
		return null;
	}
}

async function parseS3(raw: unknown): Promise<S3Config | null> {
	if (!raw || typeof raw !== 'object') return null;
	const o = raw as Record<string, unknown>;
	if (o.enabled !== true) return null;
	const endpoint = typeof o.endpoint === 'string' ? o.endpoint.trim() : '';
	const bucket = typeof o.bucket === 'string' ? o.bucket.trim() : '';
	const accessKeyId = typeof o.accessKeyId === 'string' ? o.accessKeyId.trim() : '';
	if (!endpoint || !bucket || !accessKeyId) return null;
	const inlineSecret =
		typeof o.secretAccessKey === 'string' ? o.secretAccessKey.trim() : '';
	const secretAccessKey = inlineSecret || (await readKeychainSecret(accessKeyId)) || '';
	if (!secretAccessKey) {
		throw new ConfigError(
			`S3 bucket '${bucket}' is enabled in ${CONFIG_PATH}, but no secret key was found in macOS Keychain for '${accessKeyId}'. Re-save your Application Key in Re:OS Settings.`
		);
	}
	return {
		enabled: true,
		endpoint,
		region: typeof o.region === 'string' ? o.region.trim() : '',
		bucket,
		accessKeyId,
		secretAccessKey,
		maxCacheMb: typeof o.maxCacheMb === 'number' ? o.maxCacheMb : 250
	};
}

export async function storageBackend(): Promise<StorageBackendConfig> {
	let mtimeMs: number;
	try {
		mtimeMs = (await stat(CONFIG_PATH)).mtimeMs;
	} catch {
		cache = null;
		throw new ConfigError(NOT_CONFIGURED_MSG);
	}
	if (!cache || cache.mtimeMs !== mtimeMs) {
		keychainCache.clear();
		let backend: StorageBackendConfig | null = null;
		let parsed: unknown;
		try {
			parsed = JSON.parse(await readFile(CONFIG_PATH, 'utf-8'));
		} catch {
			throw new ConfigError(`Could not parse ${CONFIG_PATH} — is it valid JSON?`);
		}
		if (parsed && typeof parsed === 'object') {
			const obj = parsed as { papersDir?: unknown; s3?: unknown };
			const s3 = await parseS3(obj.s3);
			if (s3) {
				backend = { kind: 's3', s3, rootDir: CACHE_FILES_DIR };
			} else if (typeof obj.papersDir === 'string' && obj.papersDir.trim()) {
				backend = { kind: 'local', rootDir: obj.papersDir.trim() };
			}
		}
		cache = { mtimeMs, backend };
	}
	if (!cache.backend) throw new ConfigError(NOT_CONFIGURED_MSG);
	return cache.backend;
}

/** Absolute path of the library root (or local bounded cache root in S3/B2 mode). */
export async function papersRoot(): Promise<string> {
	return (await storageBackend()).rootDir;
}
