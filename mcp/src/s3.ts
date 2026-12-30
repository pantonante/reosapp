// Minimal zero-dependency S3 / Backblaze B2 client for the Re:OS MCP server.
// Uses Node 18+ built-in `node:crypto` + `fetch`, sharing `~/.reos/cache/files/`
// (with bounded LRU cleanup) and `~/.reos/config.json` with the Mac desktop app.

import { createHash, createHmac } from 'node:crypto';
import { mkdir, readdir, readFile, rm, stat, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import type { S3Config } from './config.js';
import { CACHE_FILES_DIR, S3_INDEX_CACHE_PATH } from './config.js';

const EMPTY_SHA256 = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
const CHANGE_STAMP_KEY = '_reos/external-changes.json';

export interface S3ObjMeta {
	size: number;
	etag: string;
	lastModified: string;
}

function sha256Hex(data: Uint8Array | string): string {
	return createHash('sha256').update(data).digest('hex');
}

function hmacSha256(key: Buffer | string, data: string): Buffer {
	return createHmac('sha256', key).update(data).digest();
}

function deriveSigningKey(secret: string, dateStamp: string, region: string): Buffer {
	const kDate = hmacSha256(`AWS4${secret}`, dateStamp);
	const kRegion = hmacSha256(kDate, region);
	const kService = hmacSha256(kRegion, 's3');
	return hmacSha256(kService, 'aws4_request');
}

function uriEncodeSegment(seg: string): string {
	let out = '';
	for (const b of Buffer.from(seg, 'utf-8')) {
		const ch = String.fromCharCode(b);
		if (/[A-Za-z0-9\-_.~]/.test(ch)) out += ch;
		else out += `%${b.toString(16).toUpperCase().padStart(2, '0')}`;
	}
	return out;
}

function inferRegion(host: string): string {
	const parts = host.split('.');
	if (parts.length >= 4 && parts[0] === 's3' && host.endsWith('.backblazeb2.com')) {
		return parts[1];
	}
	if (host.endsWith('.r2.cloudflarestorage.com')) return 'auto';
	if (parts.length >= 4 && parts[0] === 's3' && host.endsWith('.amazonaws.com')) {
		return parts[1];
	}
	return 'us-east-1';
}

function normalizeEndpoint(cfg: S3Config): { endpoint: string; host: string; region: string } {
	let ep = cfg.endpoint.trim().replace(/\/+$/, '');
	if (!/^https?:\/\//i.test(ep)) ep = `https://${ep}`;
	const u = new URL(ep);
	const host = u.port ? `${u.hostname}:${u.port}` : u.hostname;
	const region = cfg.region?.trim() || inferRegion(u.hostname);
	return { endpoint: `${u.protocol}//${host}`, host, region };
}

function canonicalPath(bucket: string, key?: string): string {
	let p = `/${uriEncodeSegment(bucket)}`;
	if (key) {
		const trimmed = key.replace(/^\/+/, '');
		if (trimmed) {
			for (const seg of trimmed.split('/')) p += `/${uriEncodeSegment(seg)}`;
		}
	}
	return p;
}

function signedFetch(
	cfg: S3Config,
	method: 'GET' | 'HEAD' | 'PUT' | 'DELETE',
	key: string | undefined,
	opts: {
		query?: Record<string, string>;
		body?: Uint8Array;
		extraHeaders?: Record<string, string>;
	} = {}
): Promise<Response> {
	const { endpoint, host, region } = normalizeEndpoint(cfg);
	const uri = canonicalPath(cfg.bucket.trim(), key);
	const now = new Date();
	const amzDate = now.toISOString().replace(/[:-]|\.\d{3}/g, '');
	const dateStamp = amzDate.slice(0, 8);
	const payloadHash = opts.body ? sha256Hex(opts.body) : EMPTY_SHA256;

	const qEntries = Object.entries(opts.query ?? {}).map(([k, v]) => [
		uriEncodeSegment(k),
		uriEncodeSegment(v)
	]);
	qEntries.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : a[1] < b[1] ? -1 : 1));
	const canonicalQuery = qEntries.map(([k, v]) => `${k}=${v}`).join('&');

	const hdrMap = new Map<string, string>([
		['host', host],
		['x-amz-content-sha256', payloadHash],
		['x-amz-date', amzDate]
	]);
	for (const [k, v] of Object.entries(opts.extraHeaders ?? {})) {
		hdrMap.set(k.toLowerCase(), v.trim());
	}
	const sortedHdrs = [...hdrMap.entries()].sort((a, b) => (a[0] < b[0] ? -1 : 1));
	const canonicalHeaders = sortedHdrs.map(([k, v]) => `${k}:${v}\n`).join('');
	const signedHeaders = sortedHdrs.map(([k]) => k).join(';');

	const canonicalReq = [
		method,
		uri,
		canonicalQuery,
		canonicalHeaders,
		signedHeaders,
		payloadHash
	].join('\n');
	const scope = `${dateStamp}/${region}/s3/aws4_request`;
	const stringToSign = ['AWS4-HMAC-SHA256', amzDate, scope, sha256Hex(canonicalReq)].join('\n');
	const sig = hmacSha256(deriveSigningKey(cfg.secretAccessKey.trim(), dateStamp, region), stringToSign).toString('hex');

	const auth = `AWS4-HMAC-SHA256 Credential=${cfg.accessKeyId.trim()}/${scope}, SignedHeaders=${signedHeaders}, Signature=${sig}`;
	const url = canonicalQuery ? `${endpoint}${uri}?${canonicalQuery}` : `${endpoint}${uri}`;

	const headers: Record<string, string> = {
		Authorization: auth,
		'x-amz-date': amzDate,
		'x-amz-content-sha256': payloadHash,
		...(opts.extraHeaders ?? {})
	};
	return fetch(url, {
		method,
		headers,
		body: opts.body ? Buffer.from(opts.body) : undefined
	});
}

function unescapeXml(s: string): string {
	return s
		.replace(/&quot;/g, '"')
		.replace(/&apos;/g, "'")
		.replace(/&lt;/g, '<')
		.replace(/&gt;/g, '>')
		.replace(/&amp;/g, '&');
}

function parseListXml(xml: string): { items: [string, S3ObjMeta][]; nextToken: string | null } {
	const items: [string, S3ObjMeta][] = [];
	for (const m of xml.matchAll(/<Contents>([\s\S]*?)<\/Contents>/g)) {
		const block = m[1];
		const key = unescapeXml(block.match(/<Key>([\s\S]*?)<\/Key>/)?.[1] ?? '');
		if (!key) continue;
		const size = Number(block.match(/<Size>(\d+)<\/Size>/)?.[1] ?? '0');
		const etag = unescapeXml(block.match(/<ETag>([\s\S]*?)<\/ETag>/)?.[1] ?? '').replace(/^"|"$/g, '');
		const lastModified = block.match(/<LastModified>([\s\S]*?)<\/LastModified>/)?.[1] ?? '';
		items.push([key, { size, etag, lastModified }]);
	}
	const truncated = /<IsTruncated>\s*true\s*<\/IsTruncated>/i.test(xml);
	const tokMatch = xml.match(/<NextContinuationToken>([\s\S]*?)<\/NextContinuationToken>/);
	return { items, nextToken: truncated && tokMatch ? unescapeXml(tokMatch[1]) : null };
}

export function guessContentType(key: string): string {
	const l = key.toLowerCase();
	if (l.endsWith('.pdf')) return 'application/pdf';
	if (l.endsWith('.json')) return 'application/json';
	if (l.endsWith('.jsonl')) return 'application/x-ndjson';
	if (l.endsWith('.md')) return 'text/markdown; charset=utf-8';
	if (l.endsWith('.png')) return 'image/png';
	if (l.endsWith('.jpg') || l.endsWith('.jpeg')) return 'image/jpeg';
	if (l.endsWith('.webp')) return 'image/webp';
	return 'application/octet-stream';
}

// --- Cached object index + ETag-validated text cache ---

let indexCache: {
	bucketKey: string;
	checkedAt: number;
	stampEtag: string | null;
	objects: Map<string, S3ObjMeta>;
} | null = null;

const textMemCache = new Map<string, { etag: string; text: string }>();

async function listAllObjects(cfg: S3Config): Promise<Map<string, S3ObjMeta>> {
	const out = new Map<string, S3ObjMeta>();
	let token: string | null = null;
	do {
		const query: Record<string, string> = { 'list-type': '2', 'max-keys': '1000' };
		if (token) query['continuation-token'] = token;
		const res = await signedFetch(cfg, 'GET', undefined, { query });
		const body = await res.text();
		if (!res.ok) throw new Error(`S3 list failed (${res.status}): ${body.slice(0, 200)}`);
		const parsed = parseListXml(body);
		for (const [k, meta] of parsed.items) out.set(k, meta);
		token = parsed.nextToken;
	} while (token);
	return out;
}

async function headStampEtag(cfg: S3Config): Promise<string | null> {
	const res = await signedFetch(cfg, 'HEAD', CHANGE_STAMP_KEY);
	if (res.status === 404) return null;
	if (!res.ok) return null;
	return (res.headers.get('etag') ?? '').replace(/^"|"$/g, '') || null;
}

export async function getS3Index(cfg: S3Config): Promise<Map<string, S3ObjMeta>> {
	const { endpoint } = normalizeEndpoint(cfg);
	const bucketKey = `${endpoint}/${cfg.bucket.trim()}`;
	const now = Date.now();

	if (indexCache && indexCache.bucketKey === bucketKey) {
		if (now - indexCache.checkedAt < 3_000) return indexCache.objects;
		const remoteStamp = await headStampEtag(cfg).catch(() => indexCache!.stampEtag);
		indexCache.checkedAt = now;
		if (remoteStamp === indexCache.stampEtag) return indexCache.objects;
	} else if (!indexCache) {
		// Seed from the desktop app's persisted index if present, then verify stamp.
		try {
			const raw = JSON.parse(await readFile(S3_INDEX_CACHE_PATH, 'utf-8')) as {
				bucket?: string;
				endpoint?: string;
				lastStamp?: string | null;
				objects?: Record<string, S3ObjMeta>;
			};
			if (
				raw.bucket === cfg.bucket.trim() &&
				raw.endpoint === endpoint &&
				raw.objects &&
				Object.keys(raw.objects).length > 0
			) {
				const remoteStamp = await headStampEtag(cfg).catch(() => raw.lastStamp ?? null);
				if (remoteStamp === (raw.lastStamp ?? null)) {
					indexCache = {
						bucketKey,
						checkedAt: now,
						stampEtag: remoteStamp,
						objects: new Map(Object.entries(raw.objects))
					};
					return indexCache.objects;
				}
			}
		} catch {
			// fall through to live list
		}
	}

	const objects = await listAllObjects(cfg);
	indexCache = {
		bucketKey,
		checkedAt: now,
		stampEtag: objects.get(CHANGE_STAMP_KEY)?.etag ?? null,
		objects
	};
	return objects;
}

export function toS3Key(absOrRelPath: string): string {
	const root = CACHE_FILES_DIR.replace(/\/+$/, '');
	if (absOrRelPath === root) return '';
	if (absOrRelPath.startsWith(root + '/')) return absOrRelPath.slice(root.length + 1);
	const tIdx = absOrRelPath.indexOf('/threads/');
	if (tIdx >= 0) return absOrRelPath.slice(tIdx + 1);
	const rIdx = absOrRelPath.indexOf('/_reos/');
	if (rIdx >= 0) return absOrRelPath.slice(rIdx + 1);
	return absOrRelPath.replace(/^\/+|\/+$/g, '');
}

export async function s3FileExists(cfg: S3Config, path: string): Promise<boolean> {
	const key = toS3Key(path);
	const idx = await getS3Index(cfg);
	return idx.has(key);
}

export async function s3DirExists(cfg: S3Config, path: string): Promise<boolean> {
	const key = toS3Key(path);
	const idx = await getS3Index(cfg);
	if (idx.has(key)) return true;
	const prefix = key ? `${key}/` : '';
	for (const k of idx.keys()) {
		if (k.startsWith(prefix)) return true;
	}
	return false;
}

export async function s3ListDir(
	cfg: S3Config,
	dirPath: string
): Promise<{ subdirs: string[]; files: string[] }> {
	const key = toS3Key(dirPath);
	const prefix = key ? `${key}/` : '';
	const idx = await getS3Index(cfg);
	const subdirs = new Set<string>();
	const files = new Set<string>();
	for (const k of idx.keys()) {
		if (!k.startsWith(prefix)) continue;
		const rest = k.slice(prefix.length);
		if (!rest) continue;
		const slash = rest.indexOf('/');
		if (slash >= 0) {
			const d = rest.slice(0, slash);
			if (d) subdirs.add(d);
		} else {
			files.add(rest);
		}
	}
	return { subdirs: [...subdirs].sort(), files: [...files].sort() };
}

export async function s3ModifiedAt(cfg: S3Config, path: string): Promise<Date | null> {
	const key = toS3Key(path);
	const meta = (await getS3Index(cfg)).get(key);
	if (!meta) return null;
	const d = new Date(meta.lastModified || Date.now());
	return isNaN(d.getTime()) ? new Date() : d;
}

export async function s3ReadText(cfg: S3Config, path: string): Promise<string | null> {
	const key = toS3Key(path);
	const idx = await getS3Index(cfg);
	const meta = idx.get(key);
	if (!meta) return null;

	const mem = textMemCache.get(key);
	if (mem && mem.etag === meta.etag && meta.etag) return mem.text;

	const res = await signedFetch(cfg, 'GET', key);
	if (res.status === 404) return null;
	if (!res.ok) return null;
	const text = await res.text();
	const etag = (res.headers.get('etag') ?? meta.etag).replace(/^"|"$/g, '');
	textMemCache.set(key, { etag, text });
	return text;
}

/** Download a PDF on demand into `~/.reos/cache/files/<key>` and enforce the cache cap. */
export async function s3MaterializeFile(cfg: S3Config, path: string): Promise<string | null> {
	const key = toS3Key(path);
	const idx = await getS3Index(cfg);
	const meta = idx.get(key);
	if (!meta) return null;
	const localPath = join(CACHE_FILES_DIR, key);
	try {
		const st = await stat(localPath);
		if (st.isFile() && st.size === meta.size) return localPath;
	} catch {
		// download below
	}
	const res = await signedFetch(cfg, 'GET', key);
	if (!res.ok) return null;
	const buf = new Uint8Array(await res.arrayBuffer());
	await mkdir(dirname(localPath), { recursive: true });
	await writeFile(localPath, buf);
	await trimLocalCache(cfg.maxCacheMb ?? 250, localPath).catch(() => {});
	return localPath;
}

export async function s3PutBytes(cfg: S3Config, path: string, bytes: Uint8Array): Promise<void> {
	const key = toS3Key(path);
	const res = await signedFetch(cfg, 'PUT', key, {
		body: bytes,
		extraHeaders: { 'content-type': guessContentType(key) }
	});
	if (!res.ok) {
		const errBody = await res.text().catch(() => '');
		throw new Error(`S3 PUT '${key}' failed (${res.status}): ${errBody.slice(0, 200)}`);
	}
	const etag = (res.headers.get('etag') ?? '').replace(/^"|"$/g, '');
	const idx = await getS3Index(cfg);
	idx.set(key, { size: bytes.byteLength, etag, lastModified: new Date().toISOString() });
	if (key === CHANGE_STAMP_KEY && indexCache) {
		indexCache.stampEtag = etag;
		indexCache.checkedAt = Date.now();
	}
	if (!key.toLowerCase().endsWith('.pdf')) {
		textMemCache.set(key, { etag, text: Buffer.from(bytes).toString('utf-8') });
	}
}

export async function s3PutText(cfg: S3Config, path: string, content: string): Promise<void> {
	await s3PutBytes(cfg, path, Buffer.from(content, 'utf-8'));
}

export async function s3DeletePrefix(cfg: S3Config, path: string): Promise<void> {
	const key = toS3Key(path);
	const idx = await getS3Index(cfg);
	const targets: string[] = [];
	if (idx.has(key)) targets.push(key);
	const prefix = `${key}/`;
	for (const k of idx.keys()) {
		if (k.startsWith(prefix)) targets.push(k);
	}
	for (const t of targets) {
		const res = await signedFetch(cfg, 'DELETE', t);
		if (!res.ok && res.status !== 404) {
			throw new Error(`S3 DELETE '${t}' failed (${res.status})`);
		}
		idx.delete(t);
		textMemCache.delete(t);
	}
	await rm(join(CACHE_FILES_DIR, key), { recursive: true, force: true }).catch(() => {});
}

export async function s3MovePrefix(cfg: S3Config, fromPath: string, toPath: string): Promise<void> {
	const src = toS3Key(fromPath);
	const dst = toS3Key(toPath);
	const idx = await getS3Index(cfg);
	const pairs: [string, string, S3ObjMeta][] = [];
	const direct = idx.get(src);
	if (direct) pairs.push([src, dst, direct]);
	const prefix = `${src}/`;
	for (const [k, m] of idx.entries()) {
		if (k.startsWith(prefix)) pairs.push([k, `${dst}/${k.slice(prefix.length)}`, m]);
	}
	for (const [oldK, newK, meta] of pairs) {
		const copySrc = canonicalPath(cfg.bucket.trim(), oldK);
		const res = await signedFetch(cfg, 'PUT', newK, {
			extraHeaders: { 'x-amz-copy-source': copySrc }
		});
		if (!res.ok) {
			const body = await res.text().catch(() => '');
			throw new Error(`S3 COPY '${oldK}' -> '${newK}' failed (${res.status}): ${body.slice(0, 200)}`);
		}
		idx.set(newK, { ...meta, lastModified: new Date().toISOString() });
	}
	for (const [oldK] of pairs) {
		await signedFetch(cfg, 'DELETE', oldK);
		idx.delete(oldK);
		textMemCache.delete(oldK);
	}
	await rm(join(CACHE_FILES_DIR, src), { recursive: true, force: true }).catch(() => {});
}

async function trimLocalCache(maxMb: number, protectPath: string): Promise<void> {
	const maxBytes = Math.max(0, maxMb) * 1024 * 1024;
	const files: { path: string; size: number; mtimeMs: number; isPdf: boolean }[] = [];
	async function walk(dir: string) {
		let entries;
		try {
			entries = await readdir(dir, { withFileTypes: true });
		} catch {
			return;
		}
		for (const e of entries) {
			const full = join(dir, e.name);
			if (e.isDirectory()) await walk(full);
			else if (e.isFile()) {
				try {
					const st = await stat(full);
					files.push({
						path: full,
						size: st.size,
						mtimeMs: st.mtimeMs,
						isPdf: e.name.toLowerCase().endsWith('.pdf')
					});
				} catch {
					// ignore
				}
			}
		}
	}
	await walk(CACHE_FILES_DIR);
	let total = files.reduce((s, f) => s + f.size, 0);
	if (total <= maxBytes) return;
	// Evict oldest PDFs first, then oldest other files.
	files.sort((a, b) => (a.isPdf !== b.isPdf ? (a.isPdf ? -1 : 1) : a.mtimeMs - b.mtimeMs));
	for (const f of files) {
		if (total <= maxBytes) break;
		if (f.path === protectPath) continue;
		await rm(f.path, { force: true }).catch(() => {});
		total -= f.size;
	}
}
