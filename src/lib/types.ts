export type ReadingStatus = 'unread' | 'reading' | 'skimmed' | 'read' | 'archived';
export type ThreadStatus = 'active' | 'paused' | 'concluded' | 'archived';

export interface Paper {
	id: string;
	arxivId: string;
	title: string;
	authors: string[];
	abstract: string;
	publishedDate: string;
	categories: string[];
	tags: string[];
	readingStatus: ReadingStatus;
	rating: number | null;
	pdfPath: string;
	arxivUrl: string;
	addedAt: string;
	links: string[];
	/** For webpage-papers: the original source URL (normalized). Absent for Arxiv/PDF papers. */
	sourceUrl?: string;
	/** Slug of the thread that owns this paper on disk. */
	threadId?: string;
	/** Order within the owning thread. */
	orderInThread?: number;
	/** Per-thread note about why this paper is in the thread. */
	contextNote?: string;
	/** When the paper was put on the reading Queue; absent when not queued. */
	queuedAt?: string;
	/** Optional Queue due date, `YYYY-MM-DD` (local calendar day). */
	dueDate?: string;
}

export interface ThreadPaper {
	paperId: string;
	contextNote: string;
	order: number;
}

export interface Thread {
	id: string;
	title: string;
	question: string;
	status: ThreadStatus;
	papers: ThreadPaper[];
	createdAt: string;
	updatedAt: string;
	/** Parent thread id; null/undefined for root threads. Inbox is always root. */
	parentId?: string | null;
}

export interface Note {
	id: string;
	paperId: string;
	content: string;
	createdAt: string;
}

/** A page-relative rectangle used to redraw a PDF highlight at any zoom level. */
export interface PaperHighlightArea {
	page: number;
	x: number;
	y: number;
	width: number;
	height: number;
}

/** A single text selection, which may span multiple lines or PDF pages. */
export interface PaperHighlight {
	id: string;
	text: string;
	createdAt: string;
	areas: PaperHighlightArea[];
}

/**
 * Chat messages live as JSONL on disk, not in the SQLite cache.
 *
 * - Per-paper chats: multiple sessions, one .jsonl file each, under
 *   papers/{arxivId}/chats/{chatId}.jsonl.
 * - Per-thread chat: still a single chat.jsonl per thread.
 */
export interface ChatMessage {
	role: 'user' | 'assistant';
	content: string;
	createdAt: string;
	/** Claude CLI session that produced this reply; the next turn resumes it. */
	sessionId?: string;
}

/** Lightweight summary of a per-paper chat session, derived from its .jsonl file. */
export interface ChatSummary {
	id: string;
	title: string;
	updatedAt: string;
	messageCount: number;
}

export interface S3Config {
	enabled: boolean;
	endpoint: string;
	region?: string;
	bucket: string;
	accessKeyId: string;
	/** Only sent when setting/updating; stored in macOS Keychain, never in config.json. */
	secretAccessKey: string;
	/** True when a secret is already stored in macOS Keychain for `accessKeyId`. */
	hasSecret?: boolean;
	/** Max size in MB for the local on-demand file cache (~/.reos/cache/files). */
	maxCacheMb: number;
}

export function isS3Configured(s3?: S3Config | null): boolean {
	return !!(
		s3?.enabled &&
		s3.endpoint?.trim() &&
		s3.bucket?.trim() &&
		s3.accessKeyId?.trim() &&
		(s3.secretAccessKey?.trim() || s3.hasSecret)
	);
}

export interface ReosConfig {
	papersDir: string | null;
	/** Default model for chats; unset means Sonnet. */
	chatModel?: ChatModel | null;
	/** S3-compatible object storage (Backblaze B2, Cloudflare R2, etc.). */
	s3?: S3Config | null;
}

export type ChatModel = 'sonnet' | 'opus';

/**
 * Structured metadata extracted from the YAML frontmatter at the top of each
 * `summary.md`. Cached in SQLite for summary status indicators and shared
 * library vocabulary. Arrays are normalized to lowercase, hyphenated, deduped tags.
 */
export interface SummaryMeta {
	paperId: string;
	topics: string[];
	domains: string[];
	keywords: string[];
	updatedAt: string;
}

/**
 * A free-form markdown note that belongs to a thread or to a paper. Stored as
 * `<owner folder>/notes/<id>.md` with a small YAML frontmatter block; media it
 * embeds lives next to it in `notes/media/` and is referenced relatively
 * (`![](media/plot.png)`). See NoteOwner.
 */
export interface ThreadNote {
	id: string;
	title: string;
	/** Markdown body, without the frontmatter. */
	content: string;
	createdAt: string;
	updatedAt: string;
}

/**
 * Where a set of notes lives. Thread notes: `threads/<slug>/notes/`. Paper
 * notes: `threads/<slug>/papers/<arxivId>/notes/`, so they move and are
 * deleted with the paper's folder. `paperId` is the app id (routes, tabs).
 */
export type NoteOwner =
	| { kind: 'thread'; threadSlug: string }
	| { kind: 'paper'; threadSlug: string; arxivId: string; paperId: string };
