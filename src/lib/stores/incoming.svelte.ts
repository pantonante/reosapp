// Links saved with the iPhone Shortcut. The Shortcut only drops a URL in the
// bucket (see src-tauri/src/b2.rs); the Inbox lists them and the user picks
// what to import. A link leaves the bucket once its paper is in the library
// or the user deletes it.

import { papers } from '$lib/stores.svelte';
import { resolvePaperSource, type PaperSource } from '$lib/paper-source';
import { INBOX_SLUG, isS3Active } from '$lib/storage';
import { extractWebpageMetadata } from '$lib/tauri/extract';
import { writePaperPdf } from '$lib/tauri/fs';
import { listIncomingLinks, removeIncomingLink, type IncomingLink } from '$lib/tauri/ios-shortcut';

// Each check is a billed request, so window focus alone doesn't always check.
const CHECK_MIN_INTERVAL_MS = 30_000;

export interface SavedLink extends IncomingLink {
	source: PaperSource | null;
}

let links = $state.raw<SavedLink[]>([]);
/** What is happening to a link, by fileId. */
let busy = $state<Record<string, 'importing' | 'deleting'>>({});
let errors = $state<Record<string, string>>({});
// Links already dealt with, in case a check that started earlier still lists them.
const gone = new Set<string>();
let checking = false;
let recheck = false;
let lastCheckAt = 0;
// Imports run one at a time: a failed one reloads the paper list, which must
// not happen while another is being stored.
let queue: Promise<void> = Promise.resolve();

function isKnown(source: PaperSource): boolean {
	return source.kind === 'preprint'
		? papers.items.some((p) => p.arxivId === source.arxivId)
		: papers.items.some((p) => p.sourceUrl === source.url || p.arxivId === source.webId);
}

async function importSource(source: PaperSource | null): Promise<void> {
	if (!source) throw new Error('This is not a web link.');
	if (isKnown(source)) return;

	if (source.kind === 'preprint') {
		const paper = await source.fetchPaper();
		const pdf = await source.downloadPdf(paper);
		const pdfPath = await writePaperPdf(INBOX_SLUG, paper.arxivId, pdf);
		await papers.add({ ...paper, pdfPath, threadId: INBOX_SLUG });
		return;
	}

	// Keep the link even when Claude can't read the page; the title is editable.
	const meta = await extractWebpageMetadata(source.url).catch((e) => {
		console.warn('[reos] no metadata for saved link', source.url, e);
		return null;
	});
	if (isKnown(source)) return;
	const year = meta?.year?.trim() ?? '';
	await papers.add({
		id: `p${Date.now()}`,
		arxivId: source.webId,
		title: meta?.title?.trim() || new URL(source.url).hostname,
		authors: meta?.authors ?? [],
		abstract: meta?.abstract?.trim() ?? '',
		publishedDate: /^\d{4}$/.test(year) ? `${year}-01-01` : '',
		categories: [],
		tags: [],
		readingStatus: 'unread',
		rating: null,
		pdfPath: '',
		arxivUrl: '',
		sourceUrl: source.url,
		addedAt: new Date().toISOString(),
		links: [],
		threadId: INBOX_SLUG
	});
}

async function refresh(): Promise<void> {
	lastCheckAt = Date.now();
	const found = await Promise.all(
		(await listIncomingLinks()).map(async (l) => ({
			...l,
			source: await resolvePaperSource(l.url)
		}))
	);
	links = found.filter((l) => !gone.has(l.fileId));
}

/** Runs `action` on a link, then drops the link; on failure keeps it with the error. */
async function finish(
	link: SavedLink,
	state: 'importing' | 'deleting',
	action: () => Promise<void>
): Promise<void> {
	if (busy[link.fileId]) return;
	busy[link.fileId] = state;
	delete errors[link.fileId];
	try {
		await action();
		gone.add(link.fileId);
		links = links.filter((l) => l.fileId !== link.fileId);
	} catch (e) {
		console.error(`[reos] ${state} saved link failed`, link.url, e);
		errors[link.fileId] = e instanceof Error ? e.message : String(e);
	} finally {
		delete busy[link.fileId];
	}
}

export const incoming = {
	get links() {
		return links;
	},
	busy: (link: SavedLink) => busy[link.fileId] ?? null,
	error: (link: SavedLink) => errors[link.fileId] ?? null,
	inLibrary: (link: SavedLink) => !!link.source && isKnown(link.source),

	/** Look for newly saved links. `now` skips the throttle. */
	async check(now = false): Promise<void> {
		if (!isS3Active()) {
			links = [];
			return;
		}
		if (checking) {
			if (now) recheck = true;
			return;
		}
		if (!now && Date.now() - lastCheckAt < CHECK_MIN_INTERVAL_MS) return;
		checking = true;
		try {
			do {
				recheck = false;
				await refresh();
			} while (recheck);
		} catch (e) {
			console.error('[reos] checking for saved links failed', e);
		} finally {
			checking = false;
		}
	},

	/** Fetch the paper into the Inbox. */
	async import(link: SavedLink): Promise<void> {
		await finish(link, 'importing', () => {
			const run = queue.then(async () => {
				try {
					await importSource(link.source);
				} catch (e) {
					// papers.add shows a paper before it is stored; drop it if storing
					// failed, or a retry would take it for a duplicate.
					await papers.reload();
					throw e;
				}
				await removeIncomingLink(link);
			});
			queue = run.catch(() => {});
			return run;
		});
	},

	async remove(link: SavedLink): Promise<void> {
		await finish(link, 'deleting', () => removeIncomingLink(link));
	}
};
