<script lang="ts">
	import { goto } from '$app/navigation';
	import { onDestroy } from 'svelte';
	import { papers, threads, ui } from '$lib/stores.svelte';
	import { Badge } from '$lib/components/ui';
	import { Check, Inbox, Layers, X } from 'lucide-svelte';
	import { renderTitleHtml } from '$lib/utils/render-title';
	import { cn } from '$lib/utils/cn';
	import { compareQueue, daysUntil, dueState, dueTone, formatDue } from '$lib/queue';
	import type { Paper } from '$lib/types';

	// The Queue is a flag on papers, not a folder: papers stay in their thread
	// (or the Inbox) and are listed here until read or removed.
	const queued = $derived(papers.items.filter((p) => p.queuedAt).sort(compareQueue));

	// Sections of the Queue. Tomorrow is split out of the 7-day window so the
	// header counts and the sections line up.
	type GroupKey = 'overdue' | 'today' | 'tomorrow' | 'soon' | 'later' | 'none';
	function groupOf(p: Paper): GroupKey {
		const n = daysUntil(p.dueDate);
		if (n === null) return 'none';
		if (n < 0) return 'overdue';
		if (n === 0) return 'today';
		if (n === 1) return 'tomorrow';
		if (n <= 7) return 'soon';
		return 'later';
	}

	type Group = { key: GroupKey; label: string; items: Paper[] };
	const groups = $derived.by<Group[]>(() => {
		const defs: { key: GroupKey; label: string }[] = [
			{ key: 'overdue', label: 'Overdue' },
			{ key: 'today', label: 'Today' },
			{ key: 'tomorrow', label: 'Tomorrow' },
			{ key: 'soon', label: 'Next 7 days' },
			{ key: 'later', label: 'Later' },
			{ key: 'none', label: 'No due date' }
		];
		return defs
			.map((d) => ({ ...d, items: queued.filter((p) => groupOf(p) === d.key) }))
			.filter((g) => g.items.length > 0);
	});
	const countOf = (key: GroupKey) => groups.find((g) => g.key === key)?.items.length ?? 0;
	const overdueCount = $derived(countOf('overdue'));
	const todayCount = $derived(countOf('today'));
	const tomorrowCount = $derived(countOf('tomorrow'));
	const soonCount = $derived(countOf('soon'));

	function locationLabel(p: Paper): string {
		if (!p.threadId || p.threadId === 'inbox') return 'Inbox';
		return threads.get(p.threadId)?.title ?? p.threadId;
	}

	function open(id: string, e?: MouseEvent) {
		const newTab = !!(e && (e.metaKey || e.ctrlKey));
		ui.openPaper(id, { newTab });
		goto(`/paper/${id}`);
	}

	function openInBackground(id: string) {
		ui.openPaper(id, { newTab: true, background: true });
	}

	// "Mark as read" takes a paper off the Queue; keep what it was for a few
	// seconds so it can be undone. Marks made while the toast is up join it,
	// and Undo restores them all.
	const UNDO_MS = 5000;
	type ReadSnapshot = Pick<Paper, 'id' | 'readingStatus' | 'queuedAt' | 'dueDate'>;
	let undoable = $state<ReadSnapshot[]>([]);
	let undoTimer: ReturnType<typeof setTimeout> | undefined;

	function clearUndo() {
		clearTimeout(undoTimer);
		undoTimer = undefined;
		undoable = [];
	}

	function markRead(p: Paper) {
		undoable = [
			...undoable,
			{ id: p.id, readingStatus: p.readingStatus, queuedAt: p.queuedAt, dueDate: p.dueDate }
		];
		clearTimeout(undoTimer);
		undoTimer = setTimeout(clearUndo, UNDO_MS);
		papers.update(p.id, { readingStatus: 'read' });
	}

	function undoMarkRead() {
		const snaps = undoable;
		clearUndo();
		for (const s of snaps) {
			papers.update(s.id, {
				readingStatus: s.readingStatus,
				queuedAt: s.queuedAt,
				dueDate: s.dueDate
			});
		}
	}

	onDestroy(() => clearTimeout(undoTimer));
</script>

<div class="space-y-8 p-6 sm:p-8">
	<header>
		<h1 class="font-mono text-2xl font-light tracking-tight">Queue</h1>
		<p class="mt-1 text-sm text-muted-foreground">
			Papers to read soon · {queued.length} queued{#if overdueCount > 0}
				· <span class="text-destructive">{overdueCount} overdue</span>{/if}{#if todayCount > 0}
				· <span class="text-amber-500">{todayCount} today</span>{/if}{#if tomorrowCount > 0}
				· {tomorrowCount} tomorrow{/if}{#if soonCount > 0}
				· {soonCount} in the next 7 days{/if}
		</p>
	</header>

	{#if queued.length === 0}
		<div
			class="flex flex-col items-center justify-center gap-1 rounded-[12px] border border-dashed border-border/60 py-20 text-center text-sm text-muted-foreground"
		>
			<p>Nothing queued.</p>
			<p class="text-xs text-muted-foreground/80">
				Use “Add to Queue” in a paper's info panel, or the list icon on any paper card.
			</p>
		</div>
	{:else}
		{#each groups as g (g.key)}
			<section>
				<h2
					class={cn(
						'mb-2 text-xs font-semibold uppercase tracking-wider',
						g.key === 'overdue' ? 'text-destructive' : 'text-muted-foreground'
					)}
				>
					{g.label}
					<span class="ml-2 font-mono text-[10px] opacity-80">{g.items.length}</span>
				</h2>
				<ul class="divide-y divide-border/40 rounded-md border border-border/60">
					{#each g.items as p (p.id)}
						{@const state = dueState(p.dueDate)}
						<li>
						<div
							class="group flex cursor-pointer items-center gap-3 px-3 py-2 hover:bg-accent/5"
							onclick={(e) => open(p.id, e)}
							onmouseup={(e) => e.button === 1 && openInBackground(p.id)}
							onkeydown={(e) => e.key === 'Enter' && open(p.id)}
							role="button"
							tabindex="0"
						>
							<button
								type="button"
								class="flex h-4 w-4 shrink-0 items-center justify-center rounded-full border border-border text-transparent transition-colors hover:border-green-500 hover:text-green-500"
								onclick={(e) => {
									e.stopPropagation();
									markRead(p);
								}}
								aria-label="Mark as read"
								title="Mark as read (removes it from the Queue)"
							>
								<Check class="h-3 w-3" />
							</button>

							<div class="min-w-0 flex-1">
								<div class="paper-title line-clamp-1 text-sm font-medium">
									{@html renderTitleHtml(p.title)}
								</div>
								<div class="flex min-w-0 items-center gap-1.5 text-[11px] text-muted-foreground">
									{#if !p.threadId || p.threadId === 'inbox'}
										<Inbox class="h-3 w-3 shrink-0" />
									{:else}
										<Layers class="h-3 w-3 shrink-0" />
									{/if}
									<span class="truncate">{locationLabel(p)}</span>
									<span class="shrink-0">·</span>
									<span class="shrink-0 truncate">
										{p.authors.slice(0, 2).join(', ')}{p.authors.length > 2 ? ' et al.' : ''}
									</span>
								</div>
							</div>

							{#if p.readingStatus !== 'unread'}
								<Badge variant="outline" class="shrink-0">{p.readingStatus}</Badge>
							{/if}

							<label
								class={cn(
									'relative shrink-0 cursor-pointer whitespace-nowrap rounded px-2 py-1 text-xs hover:bg-secondary',
									p.dueDate ? dueTone(state) : 'text-muted-foreground/70'
								)}
								title="Set due date"
							>
								{p.dueDate ? formatDue(p.dueDate) : 'Set due'}
								<input
									type="date"
									class="absolute inset-0 cursor-pointer opacity-0"
									value={p.dueDate ?? ''}
									onchange={(e) => papers.setDueDate(p.id, e.currentTarget.value || null)}
									onclick={(e) => {
										e.stopPropagation();
										e.currentTarget.showPicker?.();
									}}
									onkeydown={(e) => e.stopPropagation()}
								/>
							</label>

							<button
								type="button"
								class="shrink-0 rounded p-1 text-muted-foreground opacity-0 transition-opacity hover:bg-secondary hover:text-foreground focus-visible:opacity-100 group-hover:opacity-100"
								onclick={(e) => {
									e.stopPropagation();
									papers.dequeue(p.id);
								}}
								aria-label="Remove from Queue"
								title="Remove from Queue"
							>
								<X class="h-3.5 w-3.5" />
							</button>
						</div>
						</li>
					{/each}
				</ul>
			</section>
		{/each}
	{/if}
</div>

{#if undoable.length > 0}
	<div
		class="panel fixed bottom-6 left-1/2 z-40 flex -translate-x-1/2 items-center gap-4 px-4 py-2.5 text-sm"
		role="status"
	>
		<span>
			{undoable.length === 1 ? 'Marked as read' : `${undoable.length} papers marked as read`}
		</span>
		<button
			type="button"
			class="rounded px-2 py-1 text-xs font-semibold text-primary hover:bg-secondary"
			onclick={undoMarkRead}
		>
			Undo
		</button>
	</div>
{/if}

<style>
	.paper-title :global(.katex) {
		font-size: 1em;
		line-height: inherit;
	}
</style>
