// Pulls changes written to the library by something other than this app into
// the SQLite cache. Cooperating writers (the MCP server, the iPhone/iPad
// apps) bump `_reos/external-changes.json`, so a routine check only rescans when
// that stamp is newer than the last one we synced — a single small file read.
// Writers that can't bump it (Claude editing files during a chat or summary,
// Finder, another Mac running Re:OS on the same Drive folder) are caught by a
// forced full pass: on boot, on window focus, on Cmd+R, and after each Claude
// run. Nothing runs on a timer.
//
// On a fresh stamp we pick up: new threads and papers, papers whose folder
// moved to another thread, PDFs attached to papers that had none, and edits
// to the meta.json of existing papers and threads (status, rating, Queue,
// title, …). When both sides edited the same paper, the file on disk wins.
// Paper folders removed on disk are dropped by `pruneMissingPapers`. Removed
// thread folders are left to a full "Rebuild cache". Thread notes aren't
// cached at all — a fresh stamp just tells open note views to re-read the disk.

import type { Paper, Thread } from '$lib/types';
import { isS3Active, layout, refreshS3Index, storage } from '$lib/storage';
import { db } from './db';
import {
	INBOX_SLUG,
	existingPaperPdfPath,
	listPaperArxivIds,
	listThreadSlugs,
	mergeDiskMeta,
	readPaperMeta,
	readThreadMeta,
	toStoredPaper,
	type StoredPaper
} from './fs';

const SYNCED_KEY = 'externalSyncedAt';

async function readChangeStamp(): Promise<string | null> {
	try {
		const raw = await storage.readText(layout.changeStamp);
		if (raw === null) return null;
		const parsed = JSON.parse(raw) as { updatedAt?: unknown };
		return typeof parsed.updatedAt === 'string' ? parsed.updatedAt : null;
	} catch {
		return null;
	}
}

/**
 * Treat missing, null, '' and [] alike so absent optional fields don't count
 * as edits (the cache fills in defaults the file may leave out).
 */
function norm(value: unknown): string {
	if (value === undefined || value === null || value === '') return 'null';
	if (Array.isArray(value) && value.length === 0) return 'null';
	return JSON.stringify(value);
}

/**
 * True when meta.json holds different values than the cache for any field a
 * person can edit. `orderInThread` only counts when the file sets it, since
 * the cache fills it in from folder order otherwise.
 */
function paperMetaDiffers(disk: StoredPaper, cached: Paper): boolean {
	const a = toStoredPaper({ ...disk, readingStatus: disk.readingStatus ?? 'unread' });
	const b = toStoredPaper(cached);
	for (const key of Object.keys(a) as (keyof StoredPaper)[]) {
		if (key === 'id' || key === 'arxivId' || key === 'addedAt') continue;
		if (key === 'orderInThread' && disk.orderInThread === undefined) continue;
		if (norm(a[key]) !== norm(b[key])) return true;
	}
	return false;
}

function threadMetaDiffers(disk: Omit<Thread, 'papers'>, cached: Thread): boolean {
	return (
		disk.title !== cached.title ||
		(disk.question ?? '') !== (cached.question ?? '') ||
		disk.status !== cached.status ||
		(disk.parentId ?? null) !== (cached.parentId ?? null)
	);
}

export interface ExternalSyncResult {
	/** An external writer touched the library since the last sync. */
	stale: boolean;
	/** The cache changed and the paper/thread stores should reload. */
	changed: boolean;
}

/**
 * Bring the cache in line with the library on disk. Without `force` this
 * only runs when the change stamp moved; with it, it always compares every
 * thread and paper meta.json against the cache.
 */
export async function syncExternalChanges(
	opts: { force?: boolean } = {}
): Promise<ExternalSyncResult> {
	let s3RemoteChanged = false;
	if (isS3Active()) {
		// Checks HEAD on `_reos/external-changes.json` in B2 (1 fast request on a
		// pooled HTTP/2 connection), and reloads the remote object list only when an
		// outside writer (MCP, iOS) touched the bucket.
		s3RemoteChanged = await refreshS3Index(false).catch((e) => {
			console.warn('[reos] S3 index check failed', e);
			return false;
		});
	}
	const stamp = await readChangeStamp();
	const synced = await db.getMeta(SYNCED_KEY);
	const stale = !!stamp && (!synced || synced < stamp);
	// In S3 mode there is no Finder editing files behind the bucket's back:
	// if neither the B2 change-stamp ETag nor its timestamp moved, skip the full walk.
	if (isS3Active() && !s3RemoteChanged && !stale) return { stale: false, changed: false };
	if (!stale && !opts.force) return { stale: false, changed: false };

	const threads = new Map((await db.getAllThreads()).map((t) => [t.id, t]));
	const papersByArxiv = new Map((await db.getAllPapers()).map((p) => [p.arxivId, p]));
	// Membership edits are batched per thread and written once at the end.
	const dirty = new Set<string>();
	let changed = false;
	let corrected = 0;

	const slugs = await listThreadSlugs();
	const newThreads: Thread[] = [];
	for (const slug of slugs) {
		const meta = await readThreadMeta(slug);
		if (!meta) continue;
		const existing = threads.get(slug);
		if (!existing) {
			newThreads.push({ ...meta, papers: [] });
		} else if (threadMetaDiffers(meta, existing)) {
			existing.title = meta.title;
			existing.question = meta.question ?? '';
			existing.status = meta.status;
			existing.updatedAt = meta.updatedAt ?? existing.updatedAt;
			// A parent the cache doesn't know yet is linked once it's added below.
			existing.parentId = meta.parentId ?? null;
			dirty.add(slug);
			changed = true;
		}
	}
	// Parents before children so a parentId never points at a missing row.
	while (newThreads.length) {
		const idx = newThreads.findIndex((t) => !t.parentId || threads.has(t.parentId));
		const [t] = newThreads.splice(idx === -1 ? 0 : idx, 1);
		if (t.parentId && !threads.has(t.parentId)) t.parentId = null;
		await db.addThread(t);
		threads.set(t.id, t);
		changed = true;
	}
	for (const id of dirty) {
		const t = threads.get(id);
		if (t && t.parentId && !threads.has(t.parentId)) t.parentId = null;
	}

	for (const slug of slugs) {
		const thread = threads.get(slug);
		if (!thread) continue;
		for (const arxivId of await listPaperArxivIds(slug)) {
			const existing = papersByArxiv.get(arxivId);
			const meta = await readPaperMeta(slug, arxivId);
			if (!meta) continue;

			if (existing && (existing.threadId ?? INBOX_SLUG) === slug) {
				// Same folder as before: pick up meta.json edits and a newly
				// attached PDF.
				const metaChanged = paperMetaDiffers(meta, existing);
				const pdfPath = existing.pdfPath || (await existingPaperPdfPath(slug, arxivId));
				if (!metaChanged && pdfPath === existing.pdfPath) continue;
				const paper: Paper = { ...mergeDiskMeta(existing, meta), pdfPath };
				if (metaChanged) corrected++;
				await db.addPaper(paper);
				papersByArxiv.set(arxivId, paper);
				if (slug !== INBOX_SLUG) {
					const tp = thread.papers.find((x) => x.paperId === paper.id);
					const note = paper.contextNote ?? '';
					const order = paper.orderInThread ?? tp?.order ?? thread.papers.length;
					if (tp && (tp.contextNote !== note || tp.order !== order)) {
						thread.papers = thread.papers.map((x) =>
							x.paperId === paper.id ? { ...x, contextNote: note, order } : x
						);
						dirty.add(slug);
					}
				}
				changed = true;
				continue;
			}

			const pdfPath = await existingPaperPdfPath(slug, arxivId);
			if (existing) {
				// Folder moved between threads: drop the old membership.
				const from = threads.get(existing.threadId ?? INBOX_SLUG);
				if (from) {
					from.papers = from.papers.filter((tp) => tp.paperId !== existing.id);
					dirty.add(from.id);
				}
			}
			const paper: Paper = {
				...meta,
				id: existing?.id ?? meta.id,
				pdfPath,
				threadId: slug
			};
			await db.addPaper(paper);
			papersByArxiv.set(arxivId, paper);
			// Inbox has no membership rows, matching AddPaperModal.attachToThread.
			if (slug !== INBOX_SLUG && !thread.papers.some((tp) => tp.paperId === paper.id)) {
				thread.papers = [
					...thread.papers,
					{
						paperId: paper.id,
						contextNote: meta.contextNote ?? '',
						order: meta.orderInThread ?? thread.papers.length
					}
				];
				dirty.add(slug);
			}
			changed = true;
		}
	}

	for (const id of dirty) {
		const t = threads.get(id);
		if (t) await db.addThread(t);
	}
	if (stamp && stale) await db.setMeta(SYNCED_KEY, stamp);
	if (corrected > 0) console.info(`[reos] sync: took ${corrected} edited meta.json file(s) from disk`);
	return { stale, changed };
}

/** Event fired when something may have edited library files behind the cache. */
export const LIBRARY_TOUCHED_EVENT = 'reos:library-touched';

/** Ask for a full sync soon, e.g. after a Claude run that could edit files. */
export function libraryTouched(): void {
	window.dispatchEvent(new Event(LIBRARY_TOUCHED_EVENT));
}

/**
 * Drop cached papers whose folder no longer exists on disk (e.g. deleted in
 * Finder or on another device). Returns how many were removed.
 *
 * Conservative on purpose — the papers folder lives on a cloud mount that can
 * be offline: a paper is only pruned when its thread folder is confirmed to
 * exist (or confirmed gone while the threads root itself is present) and its
 * own folder is absent from a successful listing. Any read error skips the
 * thread rather than guessing.
 */
export async function pruneMissingPapers(): Promise<number> {
	const slugs = new Set(await listThreadSlugs());
	// Empty listing almost always means the mount is unavailable, not that
	// the user deleted every thread including the inbox.
	if (slugs.size === 0) return 0;

	const byThread = new Map<string, Paper[]>();
	for (const p of await db.getAllPapers()) {
		const slug = p.threadId ?? INBOX_SLUG;
		const list = byThread.get(slug) ?? [];
		list.push(p);
		byThread.set(slug, list);
	}

	let removed = 0;
	for (const [slug, cached] of byThread) {
		let present: Set<string>;
		if (!slugs.has(slug)) {
			present = new Set();
		} else {
			try {
				const entries = await storage.list(layout.threadPapers(slug));
				present = new Set(entries.filter((e) => e.isDirectory).map((e) => e.name));
			} catch (e) {
				console.warn(`[reos] prune: could not list ${slug}, skipping`, e);
				continue;
			}
		}
		for (const p of cached) {
			if (present.has(p.arxivId)) continue;
			// Cascades to thread_papers and summary_meta.
			await db.removePaper(p.id);
			removed++;
		}
	}
	return removed;
}
