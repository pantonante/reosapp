import { invoke } from '@tauri-apps/api/core';
import type { Paper, SummaryMeta, Thread } from '$lib/types';

export interface ThreadCatalogEntry {
	id: string;
	pathLabel: string;
	question: string;
	paperCount: number;
	sampleTitles: string[];
	topTags: string[];
}

export interface InboxPaperEntry {
	id: string;
	arxivId: string;
	title: string;
	authors: string[];
	abstractText: string;
	categories: string[];
	tags: string[];
}

export interface ProposedNewThread {
	key: string;
	title: string;
	question: string;
	parentId: string | null;
}

export interface ThreadProposal {
	paperId: string;
	kind: 'existing' | 'new';
	threadId: string | null;
	alternativeThreadId: string | null;
	newThread: ProposedNewThread | null;
	reason: string;
	contextNote: string;
}

/** Build `Parent › Sub-thread` breadcrumb label for a thread. */
export function threadPathLabel(thread: Thread, allThreads: Thread[]): string {
	const byId = new Map(allThreads.map((t) => [t.id, t]));
	const parts = [thread.title || thread.id];
	const visited = new Set<string>([thread.id]);
	let cur = thread.parentId ?? null;
	while (cur && !visited.has(cur)) {
		visited.add(cur);
		const parent = byId.get(cur);
		if (!parent) break;
		parts.unshift(parent.title || parent.id);
		cur = parent.parentId ?? null;
	}
	return parts.join(' › ');
}

export async function proposeThreadAssignments(opts: {
	targetPapers: Paper[];
	allThreads: Thread[];
	allPapers: Paper[];
	summaryMetas: SummaryMeta[];
	model?: string;
}): Promise<ThreadProposal[]> {
	const metaByPaper = new Map(opts.summaryMetas.map((m) => [m.paperId, m]));
	const paperById = new Map(opts.allPapers.map((p) => [p.id, p]));

	const activeThreads = opts.allThreads.filter((t) => t.status !== 'archived' && t.id !== 'inbox');
	const threads: ThreadCatalogEntry[] = activeThreads.map((t) => {
		const tPapers = t.papers
			.map((tp) => paperById.get(tp.paperId))
			.filter((p): p is Paper => !!p);
		const sampleTitles = [...tPapers]
			.sort((a, b) => (a.addedAt > b.addedAt ? -1 : 1))
			.slice(0, 5)
			.map((p) => p.title);

		const tagCounts = new Map<string, number>();
		for (const p of tPapers) {
			const sm = metaByPaper.get(p.id);
			const pool = [...(sm?.topics ?? []), ...(sm?.domains ?? []), ...(p.tags ?? [])];
			for (const tag of pool) {
				if (tag) tagCounts.set(tag, (tagCounts.get(tag) ?? 0) + 1);
			}
		}
		const topTags = [...tagCounts.entries()]
			.sort((a, b) => b[1] - a[1])
			.slice(0, 8)
			.map(([tag]) => tag);

		return {
			id: t.id,
			pathLabel: threadPathLabel(t, activeThreads),
			question: t.question ?? '',
			paperCount: t.papers.length,
			sampleTitles,
			topTags
		};
	});

	const papers: InboxPaperEntry[] = opts.targetPapers.map((p) => {
		const sm = metaByPaper.get(p.id);
		const mergedTags = [
			...new Set([
				...(p.tags ?? []),
				...(sm?.topics ?? []),
				...(sm?.domains ?? []),
				...(sm?.keywords ?? []).slice(0, 6)
			])
		];
		const abs = (p.abstract ?? '').trim();
		return {
			id: p.id,
			arxivId: p.arxivId,
			title: p.title,
			authors: (p.authors ?? []).slice(0, 5),
			abstractText: abs.length > 1200 ? `${abs.slice(0, 1200)}…` : abs,
			categories: p.categories ?? [],
			tags: mergedTags
		};
	});

	return invoke<ThreadProposal[]>('propose_thread_assignments', {
		args: {
			threads,
			papers,
			model: opts.model ?? 'sonnet'
		}
	});
}
