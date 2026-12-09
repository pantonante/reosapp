<script lang="ts">
	import { Command, Dialog as DialogPrimitive } from 'bits-ui';
	import { goto } from '$app/navigation';
	import { papers, threads, ui } from '$lib/stores.svelte';
	import { extractArxivId } from '$lib/arxiv';
	import { FileText, Layers, Plus } from 'lucide-svelte';

	let value = $state('');

	// An arXiv ID (full, partial like "2609.28", "arXiv:…", or an arxiv.org URL)
	// switches to ID lookup across the whole library instead of fuzzy matching
	// the first 20 papers, which scatters digit queries over unrelated titles.
	const idQuery = $derived.by(() => {
		const v = value.trim();
		const partial = v.match(/^(?:arxiv:\s*)?(\d{4}\.\d{0,5})(?:v\d*)?$/i);
		if (partial) return partial[1];
		return /arxiv/i.test(v) ? extractArxivId(v) : null;
	});
	const fullId = $derived(idQuery && /^\d{4}\.\d{4,5}$/.test(idQuery) ? idQuery : null);
	const idMatches = $derived(
		idQuery ? papers.items.filter((p) => p.arxivId?.startsWith(idQuery)).slice(0, 20) : []
	);
	const canAdd = $derived(!!fullId && !papers.items.some((p) => p.arxivId === fullId));

	// Text search runs over the whole library, then caps the list. (Capping
	// first and letting the palette filter meant only the 20 most recent
	// papers and threads could ever match.) Every query word must appear
	// somewhere; matches in the title rank above author/ID-only matches.
	const LIMIT = 20;
	const words = $derived(value.trim().toLowerCase().split(/\s+/).filter(Boolean));

	function rank<T>(items: T[], title: (t: T) => string, rest: (t: T) => string): T[] {
		if (words.length === 0) return items.slice(0, LIMIT);
		const scored: { item: T; score: number; i: number }[] = [];
		items.forEach((item, i) => {
			const t = title(item).toLowerCase();
			const hay = `${t} ${rest(item).toLowerCase()}`;
			if (!words.every((w) => hay.includes(w))) return;
			const titleWords = t.split(/[^\p{L}\p{N}]+/u);
			let score = 0;
			for (const w of words) {
				if (t.startsWith(w)) score += 3;
				else if (titleWords.some((tw) => tw.startsWith(w))) score += 2;
				else if (t.includes(w)) score += 1;
			}
			scored.push({ item, score, i });
		});
		return scored
			.sort((a, b) => b.score - a.score || a.i - b.i)
			.slice(0, LIMIT)
			.map((s) => s.item);
	}

	const paperMatches = $derived(
		rank(papers.items, (p) => p.title, (p) => `${p.authors.join(' ')} ${p.arxivId ?? ''}`)
	);
	const threadMatches = $derived(
		rank(threads.items, (t) => t.title, (t) => t.question ?? '')
	);

	function openPaper(id: string) {
		run(() => {
			ui.openPaper(id);
			goto(`/paper/${id}`);
		});
	}

	function addArxiv(id: string) {
		run(() => {
			ui.addPaperPrefill = id;
			ui.addPaperOpen = true;
		});
	}

	function close() {
		ui.quickOpenOpen = false;
		value = '';
	}

	function run(fn: () => unknown) {
		close();
		void fn();
	}

	function handleKey(e: KeyboardEvent) {
		if ((e.metaKey || e.ctrlKey) && e.key === 't') {
			e.preventDefault();
			const next = !ui.quickOpenOpen;
			ui.quickOpenOpen = next;
			if (next) ui.commandPaletteOpen = false;
		}
	}
</script>

<svelte:window onkeydown={handleKey} />

<DialogPrimitive.Root bind:open={ui.quickOpenOpen}>
	<DialogPrimitive.Portal>
		<DialogPrimitive.Overlay class="fixed inset-0 z-40 bg-black/60 backdrop-blur-xs" />
		<DialogPrimitive.Content
			class="fixed left-1/2 top-[20vh] z-50 w-full max-w-xl -translate-x-1/2 overflow-hidden rounded-lg border border-border/60 bg-card shadow-2xl"
		>
			<Command.Root label="Quick open" class="w-full" shouldFilter={false}>
				<Command.Input autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false"
					bind:value
					placeholder="Open paper or thread, or type an arXiv ID…"
					class="w-full border-0 border-b border-border/60 bg-transparent px-4 py-3 text-sm focus:outline-hidden"
				/>
				<Command.List class="max-h-80 overflow-y-auto p-1">
					{#if idQuery}
						{#if idMatches.length > 0}
							<Command.Group>
								<Command.GroupHeading class="px-2 py-1 text-[10px] uppercase tracking-wider text-muted-foreground">
									Papers
								</Command.GroupHeading>
								<Command.GroupItems>
									{#each idMatches as paper (paper.id)}
										<Command.Item
											value={`id:${paper.id}`}
											onSelect={() => openPaper(paper.id)}
											class="flex cursor-pointer items-center gap-2 rounded px-2 py-1.5 text-sm text-foreground data-selected:bg-accent/15 data-selected:text-accent"
										>
											<FileText class="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
											<span class="truncate">{paper.title}</span>
											<span class="ml-auto shrink-0 font-mono text-[10px] text-muted-foreground">
												{paper.arxivId}
											</span>
										</Command.Item>
									{/each}
								</Command.GroupItems>
							</Command.Group>
						{/if}
						{#if canAdd && fullId}
							<Command.Item
								value={`add:${fullId}`}
								onSelect={() => addArxiv(fullId)}
								class="flex cursor-pointer items-center gap-2 rounded px-2 py-1.5 text-sm text-foreground data-selected:bg-accent/15 data-selected:text-accent"
							>
								<Plus class="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
								<span class="truncate">Add arXiv {fullId} to Inbox</span>
							</Command.Item>
						{:else if idMatches.length === 0}
							<div class="px-4 py-8 text-center text-sm text-muted-foreground">
								No paper with an arXiv ID starting {idQuery}.
							</div>
						{/if}
					{:else}
					{#if paperMatches.length === 0 && threadMatches.length === 0}
						<div class="px-4 py-8 text-center text-sm text-muted-foreground">
							No papers or threads match.
						</div>
					{/if}

					{#if paperMatches.length > 0}
						<Command.Group>
							<Command.GroupHeading class="px-2 py-1 text-[10px] uppercase tracking-wider text-muted-foreground">
								Papers
							</Command.GroupHeading>
							<Command.GroupItems>
								{#each paperMatches as paper (paper.id)}
									<Command.Item
										value={`paper:${paper.id}`}
										onSelect={() => openPaper(paper.id)}
										class="flex cursor-pointer items-center gap-2 rounded px-2 py-1.5 text-sm text-foreground data-selected:bg-accent/15 data-selected:text-accent"
									>
										<FileText class="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
										<span class="truncate">{paper.title}</span>
										<span class="ml-auto shrink-0 font-mono text-[10px] text-muted-foreground">
											{paper.arxivId}
										</span>
									</Command.Item>
								{/each}
							</Command.GroupItems>
						</Command.Group>
					{/if}

					{#if threadMatches.length > 0}
						<Command.Group>
							<Command.GroupHeading class="mt-1 px-2 py-1 text-[10px] uppercase tracking-wider text-muted-foreground">
								Threads
							</Command.GroupHeading>
							<Command.GroupItems>
								{#each threadMatches as thread (thread.id)}
									<Command.Item
										value={`thread:${thread.id}`}
										onSelect={() =>
											run(() => {
												ui.openThread(thread.id);
												goto(`/threads/${thread.id}`);
											})}
										class="flex cursor-pointer items-center gap-2 rounded px-2 py-1.5 text-sm text-foreground data-selected:bg-accent/15 data-selected:text-accent"
									>
										<Layers class="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
										<span class="truncate">{thread.title}</span>
									</Command.Item>
								{/each}
							</Command.GroupItems>
						</Command.Group>
					{/if}
					{/if}
				</Command.List>
			</Command.Root>
		</DialogPrimitive.Content>
	</DialogPrimitive.Portal>
</DialogPrimitive.Root>
