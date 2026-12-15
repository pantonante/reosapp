// Library file I/O: threads, papers, notes, highlights, chats. All access
// goes through the active LibraryStorage (see $lib/storage), so this module
// works the same on a local folder and on a remote backend. Functions that
// return paths return *resolved* paths (absolute on the Mac), which is what
// Paper.pdfPath and the Claude/Finder integrations expect.

import type { ChatMessage, ChatSummary, Paper, PaperHighlight, Thread } from '$lib/types';
import { INBOX_SLUG, joinPath, layout, storage } from '$lib/storage';

export function slugify(input: string): string {
	return input
		.toLowerCase()
		.replace(/[^a-z0-9-_]+/g, '-')
		.replace(/^-+|-+$/g, '')
		.slice(0, 60) || 'thread';
}

export async function ensureRootLayout(): Promise<void> {
	await storage.ensureDir(layout.threads);
	await ensureReosMetaDir();
	if (!(await storage.exists(layout.threadMeta(INBOX_SLUG)))) {
		await storage.ensureDir(layout.threadPapers(INBOX_SLUG));
		await storage.writeText(
			layout.threadMeta(INBOX_SLUG),
			JSON.stringify(
				{
					id: 'inbox',
					title: 'Inbox',
					question: '',
					status: 'active',
					createdAt: new Date().toISOString(),
					updatedAt: new Date().toISOString(),
					parentId: null
				},
				null,
				2
			)
		);
	}
}

export async function threadDir(slug: string): Promise<string> {
	return storage.resolve(layout.thread(slug));
}

export async function paperDir(threadSlug: string, arxivId: string): Promise<string> {
	return storage.resolve(layout.paper(threadSlug, arxivId));
}

// Shared `_reos/` meta folder at the papers root. Hosts files we want the
// Claude CLI to read across runs (vocabulary.md today, possibly more later).
// Exposed to the agent via a second `--add-dir` from chat.rs.
export async function reosMetaDir(): Promise<string> {
	return storage.resolve(layout.reosMeta);
}

export async function ensureReosMetaDir(): Promise<string> {
	await storage.ensureDir(layout.reosMeta);
	return reosMetaDir();
}

export async function writeVocabularyFile(content: string): Promise<void> {
	await storage.writeText(joinPath(layout.reosMeta, 'vocabulary.md'), content);
}

// --- Thread meta ---

type StoredThread = Omit<Thread, 'papers'>;

export async function readThreadMeta(slug: string): Promise<StoredThread | null> {
	const raw = await storage.readText(layout.threadMeta(slug));
	return raw === null ? null : (JSON.parse(raw) as StoredThread);
}

export async function writeThreadMeta(slug: string, t: Thread): Promise<void> {
	await storage.ensureDir(layout.threadPapers(slug));
	const meta: StoredThread = {
		id: t.id,
		title: t.title,
		question: t.question,
		status: t.status,
		createdAt: t.createdAt,
		updatedAt: t.updatedAt,
		parentId: t.parentId ?? null
	};
	await storage.writeText(layout.threadMeta(slug), JSON.stringify(meta, null, 2));
}

/**
 * Write only the changed thread fields into meta.json, keeping whatever else
 * the file holds (it may have been edited elsewhere since we read it).
 * Returns the thread with the file's current values merged in.
 */
export async function patchThreadMeta(
	slug: string,
	base: Thread,
	patch: Partial<Thread>
): Promise<Thread> {
	const disk = await readThreadMeta(slug).catch(() => null);
	if (!disk) {
		await writeThreadMeta(slug, base);
		return base;
	}
	const merged: Thread = {
		...base,
		title: disk.title ?? base.title,
		question: disk.question ?? '',
		status: disk.status ?? base.status,
		parentId: disk.parentId ?? null
	};
	// The fields this write changes win over the file.
	if ('title' in patch) merged.title = base.title;
	if ('question' in patch) merged.question = base.question;
	if ('status' in patch) merged.status = base.status;
	if ('parentId' in patch) merged.parentId = base.parentId ?? null;
	merged.updatedAt = base.updatedAt;
	await writeThreadMeta(slug, merged);
	return merged;
}

// --- Paper meta + PDF + notes ---

export type StoredPaper = Omit<Paper, 'threadId' | 'pdfPath'>;

export async function readPaperMeta(threadSlug: string, arxivId: string): Promise<StoredPaper | null> {
	const raw = await storage.readText(layout.paperFile(threadSlug, arxivId, 'meta.json'));
	return raw === null ? null : (JSON.parse(raw) as StoredPaper);
}

/** The fields of a paper that live in its meta.json, in a fixed order. */
export function toStoredPaper(p: Paper | StoredPaper): StoredPaper {
	return {
		id: p.id,
		arxivId: p.arxivId,
		title: p.title,
		authors: p.authors,
		abstract: p.abstract,
		publishedDate: p.publishedDate,
		categories: p.categories,
		tags: p.tags,
		readingStatus: p.readingStatus,
		rating: p.rating,
		arxivUrl: p.arxivUrl,
		addedAt: p.addedAt,
		links: p.links,
		sourceUrl: p.sourceUrl,
		orderInThread: p.orderInThread,
		contextNote: p.contextNote,
		queuedAt: p.queuedAt || undefined,
		dueDate: p.queuedAt ? p.dueDate || undefined : undefined
	};
}

/**
 * A cached paper updated with the values in its meta.json. The file wins,
 * except that required fields it leaves out keep their cached value; the
 * cache-only fields (id, addedAt, threadId, pdfPath) are never taken from it.
 */
export function mergeDiskMeta(paper: Paper, disk: StoredPaper): Paper {
	return {
		...paper,
		...toStoredPaper(disk),
		title: disk.title ?? paper.title,
		authors: disk.authors ?? paper.authors,
		abstract: disk.abstract ?? paper.abstract,
		publishedDate: disk.publishedDate ?? paper.publishedDate,
		categories: disk.categories ?? paper.categories,
		tags: disk.tags ?? paper.tags,
		readingStatus: disk.readingStatus ?? paper.readingStatus,
		arxivUrl: disk.arxivUrl ?? paper.arxivUrl,
		links: disk.links ?? paper.links,
		orderInThread: disk.orderInThread ?? paper.orderInThread,
		id: paper.id,
		addedAt: paper.addedAt,
		threadId: paper.threadId,
		pdfPath: paper.pdfPath
	};
}

const CACHE_ONLY_KEYS = new Set<string>(['id', 'threadId', 'pdfPath']);

/**
 * Write only the fields in `patch` into the paper's meta.json, keeping
 * whatever else the file holds (it may have been edited elsewhere since we
 * last read it), and return `paper` with the file's values merged in. With no
 * file fields in the patch nothing is written. `paper` already has the patch
 * applied.
 */
export async function patchPaperMeta(
	threadSlug: string,
	paper: Paper,
	patch: Partial<Paper>
): Promise<Paper> {
	const disk = await readPaperMeta(threadSlug, paper.arxivId).catch(() => null);
	if (!disk) {
		await writePaperMeta(threadSlug, paper);
		return paper;
	}
	const keys = Object.keys(patch).filter((k) => !CACHE_ONLY_KEYS.has(k)) as (keyof StoredPaper)[];
	if (keys.length === 0) return mergeDiskMeta(paper, disk);
	const next: StoredPaper = { ...disk };
	for (const key of keys) (next as Record<string, unknown>)[key] = paper[key];
	await storage.writeText(
		layout.paperFile(threadSlug, paper.arxivId, 'meta.json'),
		JSON.stringify(toStoredPaper(next), null, 2)
	);
	return mergeDiskMeta(paper, next);
}

export async function writePaperMeta(threadSlug: string, p: Paper): Promise<void> {
	await storage.writeText(
		layout.paperFile(threadSlug, p.arxivId, 'meta.json'),
		JSON.stringify(toStoredPaper(p), null, 2)
	);
}

export async function writePaperPdf(
	threadSlug: string,
	arxivId: string,
	bytes: Uint8Array
): Promise<string> {
	const path = layout.paperFile(threadSlug, arxivId, 'paper.pdf');
	await storage.writeBytes(path, bytes);
	return storage.resolve(path);
}

export async function paperPdfPath(threadSlug: string, arxivId: string): Promise<string> {
	return storage.resolve(layout.paperFile(threadSlug, arxivId, 'paper.pdf'));
}

/** Resolved path of the paper's PDF, or '' when it has none (webpage papers). */
export async function existingPaperPdfPath(threadSlug: string, arxivId: string): Promise<string> {
	const path = layout.paperFile(threadSlug, arxivId, 'paper.pdf');
	return (await storage.exists(path)) ? storage.resolve(path) : '';
}

/** A paper's quick notes: one free-form `notes.md` the user types in the side panel. */
export async function readNotes(threadSlug: string, arxivId: string): Promise<string> {
	return (await storage.readText(layout.paperFile(threadSlug, arxivId, 'notes.md'))) ?? '';
}

export async function writeNotes(
	threadSlug: string,
	arxivId: string,
	content: string
): Promise<void> {
	await storage.writeText(layout.paperFile(threadSlug, arxivId, 'notes.md'), content);
}

export async function readPaperHighlights(
	threadSlug: string,
	arxivId: string
): Promise<PaperHighlight[]> {
	const raw = await storage.readText(layout.paperFile(threadSlug, arxivId, 'highlights.json'));
	if (raw === null) return [];
	const parsed: unknown = JSON.parse(raw);
	if (!Array.isArray(parsed)) return [];
	return parsed.filter((item): item is PaperHighlight => {
		if (!item || typeof item !== 'object') return false;
		const h = item as Partial<PaperHighlight>;
		return (
			typeof h.id === 'string' &&
			typeof h.text === 'string' &&
			typeof h.createdAt === 'string' &&
			Array.isArray(h.areas) &&
			h.areas.every(
				(area) => {
					if (!area || typeof area !== 'object') return false;
					const values = [area.x, area.y, area.width, area.height];
					return (
						Number.isInteger(area.page) &&
						area.page > 0 &&
						values.every(Number.isFinite) &&
						area.x >= 0 &&
						area.y >= 0 &&
						area.width > 0 &&
						area.height > 0 &&
						area.x + area.width <= 1.01 &&
						area.y + area.height <= 1.01
					);
				}
			)
		);
	});
}

export async function writePaperHighlights(
	threadSlug: string,
	arxivId: string,
	highlights: PaperHighlight[]
): Promise<void> {
	await storage.writeText(
		layout.paperFile(threadSlug, arxivId, 'highlights.json'),
		JSON.stringify(highlights, null, 2)
	);
}

export async function paperSummaryPath(threadSlug: string, arxivId: string): Promise<string> {
	return storage.resolve(layout.paperFile(threadSlug, arxivId, 'summary.md'));
}

export async function readPaperSummary(
	threadSlug: string,
	arxivId: string
): Promise<string | null> {
	return storage.readText(layout.paperFile(threadSlug, arxivId, 'summary.md'));
}

export async function removePaperFolder(threadSlug: string, arxivId: string): Promise<void> {
	await storage.remove(layout.paper(threadSlug, arxivId));
}

// Relocates a paper's folder between threads. Returns the new paper.pdf path.
// If from === to, no-op. Caller is responsible for updating DB rows / store state.
export async function movePaperFolder(
	fromSlug: string,
	toSlug: string,
	arxivId: string
): Promise<string> {
	if (fromSlug === toSlug) {
		return paperPdfPath(toSlug, arxivId);
	}
	const from = layout.paper(fromSlug, arxivId);
	const to = layout.paper(toSlug, arxivId);
	if (await storage.exists(from)) {
		// Replaces any folder already at the destination.
		await storage.move(from, to);
	} else {
		// Source missing (e.g., paper was added but pdf write failed) — still
		// create the destination so subsequent writes have somewhere to go.
		await storage.remove(to);
		await storage.ensureDir(to);
	}
	return paperPdfPath(toSlug, arxivId);
}

export async function removeThreadFolder(slug: string): Promise<void> {
	if (slug === INBOX_SLUG) return; // never remove inbox
	await storage.remove(layout.thread(slug));
}

// --- Chat history ---

export async function paperChatsDir(threadSlug: string, arxivId: string): Promise<string> {
	return storage.resolve(layout.paperFile(threadSlug, arxivId, 'chats'));
}

/** Sortable timestamp-based id, e.g. 2026-05-03T15-10-50-123Z. */
export function newPaperChatId(): string {
	return new Date().toISOString().replace(/[:.]/g, '-');
}

const CHAT_TITLE_MAX = 60;

function deriveTitle(firstMsg: ChatMessage | null): string {
	if (!firstMsg) return 'New chat';
	const text = firstMsg.content.trim().replace(/\s+/g, ' ');
	if (!text) return 'New chat';
	return text.length > CHAT_TITLE_MAX ? text.slice(0, CHAT_TITLE_MAX) + '…' : text;
}

export async function listPaperChats(
	threadSlug: string,
	arxivId: string
): Promise<ChatSummary[]> {
	return listChats(layout.paperFile(threadSlug, arxivId, 'chats'));
}

export async function readPaperChat(
	threadSlug: string,
	arxivId: string,
	chatId: string
): Promise<ChatMessage[]> {
	return readChat(joinPath(layout.paperFile(threadSlug, arxivId, 'chats'), `${chatId}.jsonl`));
}

export async function appendPaperChat(
	threadSlug: string,
	arxivId: string,
	chatId: string,
	msg: ChatMessage
): Promise<void> {
	await appendChat(joinPath(layout.paperFile(threadSlug, arxivId, 'chats'), `${chatId}.jsonl`), msg);
}

// --- Thread-level chats (multi-chat, mirrors paper chats) ---

export async function threadChatsDir(threadSlug: string): Promise<string> {
	return storage.resolve(layout.threadChats(threadSlug));
}

export function newThreadChatId(): string {
	return new Date().toISOString().replace(/[:.]/g, '-');
}

export async function listThreadChats(threadSlug: string): Promise<ChatSummary[]> {
	return listChats(layout.threadChats(threadSlug));
}

export async function readThreadChat(
	threadSlug: string,
	chatId: string
): Promise<ChatMessage[]> {
	return readChat(joinPath(layout.threadChats(threadSlug), `${chatId}.jsonl`));
}

export async function appendThreadChat(
	threadSlug: string,
	chatId: string,
	msg: ChatMessage
): Promise<void> {
	await appendChat(joinPath(layout.threadChats(threadSlug), `${chatId}.jsonl`), msg);
}

async function listChats(dir: string): Promise<ChatSummary[]> {
	const summaries: ChatSummary[] = [];
	for (const e of await storage.list(dir)) {
		if (!e.isFile || !e.name.endsWith('.jsonl')) continue;
		const id = e.name.slice(0, -'.jsonl'.length);
		const msgs = parseJsonl((await storage.readText(joinPath(dir, e.name))) ?? '');
		const first = msgs[0] ?? null;
		const last = msgs[msgs.length - 1] ?? null;
		summaries.push({
			id,
			title: deriveTitle(first),
			updatedAt: last?.createdAt ?? first?.createdAt ?? id,
			messageCount: msgs.length
		});
	}
	summaries.sort((a, b) => (a.updatedAt < b.updatedAt ? 1 : -1));
	return summaries;
}

async function readChat(path: string): Promise<ChatMessage[]> {
	return parseJsonl((await storage.readText(path)) ?? '');
}

async function appendChat(path: string, msg: ChatMessage): Promise<void> {
	const prev = (await storage.readText(path)) ?? '';
	await storage.writeText(path, prev + JSON.stringify(msg) + '\n');
}

function parseJsonl(text: string): ChatMessage[] {
	const out: ChatMessage[] = [];
	for (const line of text.split('\n')) {
		const trim = line.trim();
		if (!trim) continue;
		try {
			out.push(JSON.parse(trim) as ChatMessage);
		} catch {
			// skip malformed lines
		}
	}
	return out;
}

// --- Scan helpers (for cache rebuild) ---

export async function listThreadSlugs(): Promise<string[]> {
	return (await storage.list(layout.threads)).filter((e) => e.isDirectory).map((e) => e.name);
}

export async function listPaperArxivIds(threadSlug: string): Promise<string[]> {
	return (await storage.list(layout.threadPapers(threadSlug)))
		.filter((e) => e.isDirectory)
		.map((e) => e.name);
}

export { INBOX_SLUG };
