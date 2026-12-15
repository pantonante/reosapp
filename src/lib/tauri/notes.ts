// Notes on disk: `<owner folder>/notes/<id>.md` plus embedded media in
// `notes/media/`, where the owner is a thread (`threads/<slug>`) or a paper
// (`threads/<slug>/papers/<arxivId>`). Notes are read straight from the
// filesystem (no SQLite cache) — they're only ever needed one owner at a time.

import type { NoteOwner, Paper, ThreadNote } from '$lib/types';
import {
	NOTE_MEDIA_DIR,
	NOTES_DIR,
	mediaFileName,
	mediaMimeType,
	mediaRefs,
	parseNote,
	serializeNote
} from '$lib/note-format';
import { INBOX_SLUG, joinPath, layout, storage } from '$lib/storage';

export function threadNoteOwner(threadSlug: string): NoteOwner {
	return { kind: 'thread', threadSlug };
}

export function paperNoteOwner(paper: Paper): NoteOwner {
	return {
		kind: 'paper',
		threadSlug: paper.threadId ?? INBOX_SLUG,
		arxivId: paper.arxivId,
		paperId: paper.id
	};
}

/** Library path of the owner's folder (the one holding `notes/`). */
function ownerFolder(owner: NoteOwner): string {
	return owner.kind === 'paper'
		? layout.paper(owner.threadSlug, owner.arxivId)
		: layout.thread(owner.threadSlug);
}

/** Library path of an owner's notes folder. */
function notesFolder(owner: NoteOwner): string {
	return joinPath(ownerFolder(owner), NOTES_DIR);
}

/** Resolved notes folder (absolute on the Mac), for Finder. */
export async function notesDir(owner: NoteOwner): Promise<string> {
	return storage.resolve(notesFolder(owner));
}

function notePath(owner: NoteOwner, noteId: string): string {
	return joinPath(notesFolder(owner), `${noteId}.md`);
}

/** Notes in creation order, so editing one never reshuffles the list. */
export async function listNotes(owner: NoteOwner): Promise<ThreadNote[]> {
	const dir = notesFolder(owner);
	const notes: ThreadNote[] = [];
	for (const e of await storage.list(dir)) {
		if (!e.isFile || !e.name.endsWith('.md')) continue;
		const path = joinPath(dir, e.name);
		// Hand-written notes may lack frontmatter dates; the file mtime stands in.
		const mtime = await storage.modifiedAt(path);
		const fallback = (mtime ?? new Date()).toISOString();
		try {
			const text = await storage.readText(path);
			if (text === null) continue;
			notes.push(parseNote(e.name.slice(0, -'.md'.length), text, fallback));
		} catch (err) {
			// Google Drive placeholders can fail mid-read; skip rather than
			// hiding every other note.
			console.warn('[reos] unreadable note', path, err);
		}
	}
	notes.sort((a, b) => (a.createdAt < b.createdAt ? -1 : a.createdAt > b.createdAt ? 1 : 0));
	return notes;
}

export async function readNote(owner: NoteOwner, noteId: string): Promise<ThreadNote | null> {
	const path = notePath(owner, noteId);
	const text = await storage.readText(path);
	if (text === null) return null;
	const mtime = await storage.modifiedAt(path);
	return parseNote(noteId, text, (mtime ?? new Date()).toISOString());
}

export async function writeNote(owner: NoteOwner, note: ThreadNote): Promise<void> {
	await storage.writeText(notePath(owner, note.id), serializeNote(note));
}

/**
 * Delete a note and any media files that only it referenced. Media shared
 * with another note of the same owner is kept.
 */
export async function removeNote(
	owner: NoteOwner,
	note: ThreadNote,
	remaining: ThreadNote[]
): Promise<void> {
	await storage.remove(notePath(owner, note.id));
	const stillUsed = new Set(remaining.flatMap((n) => [...mediaRefs(n.content)]));
	const mediaDir = joinPath(notesFolder(owner), NOTE_MEDIA_DIR);
	for (const ref of mediaRefs(note.content)) {
		if (stillUsed.has(ref) || ref.includes('..')) continue;
		await storage.remove(joinPath(mediaDir, ref));
	}
}

/**
 * Copy an image/video into the owner's `notes/media/` folder. Returns the
 * path to embed in markdown, relative to the note file (`media/<file>`).
 */
export async function saveNoteMedia(
	owner: NoteOwner,
	originalName: string,
	bytes: Uint8Array
): Promise<string> {
	const name = mediaFileName(originalName);
	await storage.writeBytes(joinPath(notesFolder(owner), NOTE_MEDIA_DIR, name), bytes);
	return `${NOTE_MEDIA_DIR}/${name}`;
}

/**
 * Resolve a media `src` from a rendered note to an absolute path on disk.
 * Relative paths are relative to the notes folder; absolute paths are used
 * as-is. Returns null for anything the webview can load by itself (http(s),
 * data:, blob:).
 */
export async function resolveNoteMediaPath(
	owner: NoteOwner,
	src: string
): Promise<string | null> {
	if (/^(https?:|data:|blob:)/i.test(src)) return null;
	const decoded = decodeURIComponent(src.replace(/^file:\/\//i, ''));
	if (decoded.startsWith('/')) return decoded;
	return storage.resolve(joinPath(notesFolder(owner), decoded.replace(/^\.\//, '')));
}

/** Read a media file into a blob URL the webview can display. */
export async function loadMediaBlobUrl(path: string): Promise<string> {
	const bytes = await storage.readBytes(path);
	if (!bytes) throw new Error(`Media file not found: ${path}`);
	return URL.createObjectURL(new Blob([bytes], { type: mediaMimeType(path) }));
}
