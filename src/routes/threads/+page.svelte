<script lang="ts">
	import { SvelteSet } from 'svelte/reactivity';
	import { papers, threads, ui } from '$lib/stores.svelte';
	import { Button, Input } from '$lib/components/ui';
	import { goto } from '$app/navigation';
	import {
		Plus,
		LayoutGrid,
		List,
		Columns3,
		ChevronRight,
		ChevronDown,
		CornerLeftUp,
		ChevronsUpDown
	} from 'lucide-svelte';
	import type { Thread, ThreadStatus } from '$lib/types';
	import { cn } from '$lib/utils/cn';

	type ThreadsViewMode = 'grid' | 'list' | 'kanban';
	const VIEW_STORAGE_KEY = 'reos:threadsViewMode';
	const COLLAPSED_STORAGE_KEY = 'reos:threadsCollapsed';

	const cols: { status: ThreadStatus; label: string }[] = [
		{ status: 'active', label: 'Active' },
		{ status: 'paused', label: 'Paused' },
		{ status: 'concluded', label: 'Concluded' }
	];

	function loadInitialView(): ThreadsViewMode {
		if (typeof localStorage === 'undefined') return 'grid';
		const saved = localStorage.getItem(VIEW_STORAGE_KEY);
		if (saved === 'grid' || saved === 'list' || saved === 'kanban') return saved;
		return ui.threadsCompact ? 'grid' : 'kanban';
	}

	let viewMode = $state<ThreadsViewMode>(loadInitialView());
	let search = $state('');
	let sortBy = $state<'created' | 'lastPaper' | 'name' | 'papers'>('created');

	function setViewMode(mode: ThreadsViewMode) {
		viewMode = mode;
		ui.threadsCompact = mode === 'grid';
		if (typeof localStorage !== 'undefined') {
			try {
				localStorage.setItem(VIEW_STORAGE_KEY, mode);
			} catch {
				// ignore storage errors
			}
		}
	}

	function loadCollapsed(): string[] {
		if (typeof localStorage === 'undefined') return [];
		try {
			const raw = localStorage.getItem(COLLAPSED_STORAGE_KEY);
			const parsed = raw ? JSON.parse(raw) : [];
			return Array.isArray(parsed) ? parsed.filter((x) => typeof x === 'string') : [];
		} catch {
			return [];
		}
	}

	const collapsed = new SvelteSet<string>(loadCollapsed());

	function persistCollapsed() {
		if (typeof localStorage === 'undefined') return;
		try {
			localStorage.setItem(COLLAPSED_STORAGE_KEY, JSON.stringify([...collapsed]));
		} catch {
			// ignore storage errors
		}
	}

	function toggleCollapsed(id: string, e: MouseEvent) {
		e.stopPropagation();
		if (collapsed.has(id)) collapsed.delete(id);
		else collapsed.add(id);
		persistCollapsed();
	}

	const nonArchivedAll = $derived(threads.items.filter((t) => t.status !== 'archived'));
	const nonArchivedIds = $derived(new Set(nonArchivedAll.map((t) => t.id)));

	// A thread is a root on this board if it has no parent, or its parent is archived/missing.
	const rootThreads = $derived(
		nonArchivedAll.filter((t) => !t.parentId || !nonArchivedIds.has(t.parentId))
	);
	const subThreadTotal = $derived(nonArchivedAll.length - rootThreads.length);

	function visibleChildren(parentId: string): Thread[] {
		return nonArchivedAll.filter((t) => t.parentId === parentId);
	}

	function subtreeThreads(root: Thread): Thread[] {
		const out: Thread[] = [root];
		const stack = [root.id];
		while (stack.length) {
			const cur = stack.pop()!;
			for (const child of visibleChildren(cur)) {
				out.push(child);
				stack.push(child.id);
			}
		}
		return out;
	}

	function totalSubtreePapers(root: Thread): number {
		let sum = 0;
		for (const t of subtreeThreads(root)) sum += t.papers.length;
		return sum;
	}

	function lastPaperAddedAt(root: Thread): number {
		let max = 0;
		for (const t of subtreeThreads(root)) {
			for (const tp of t.papers) {
				const p = papers.items.find((x) => x.id === tp.paperId);
				if (p?.addedAt) {
					const ts = Date.parse(p.addedAt);
					if (ts > max) max = ts;
				}
			}
		}
		return max;
	}

	const query = $derived(search.trim().toLowerCase());

	function matchesQuery(t: Thread, q: string): boolean {
		if (!q) return true;
		return (
			t.title.toLowerCase().includes(q) || (t.question ?? '').toLowerCase().includes(q)
		);
	}

	function subtreeMatchesQuery(t: Thread, q: string): boolean {
		if (!q) return true;
		return subtreeThreads(t).some((node) => matchesQuery(node, q));
	}

	const filteredSorted = $derived.by(() => {
		const q = query;
		const list = rootThreads.filter((t) => subtreeMatchesQuery(t, q));
		const sorted = [...list];
		switch (sortBy) {
			case 'name':
				sorted.sort((a, b) => a.title.localeCompare(b.title));
				break;
			case 'papers':
				sorted.sort((a, b) => totalSubtreePapers(b) - totalSubtreePapers(a));
				break;
			case 'lastPaper':
				sorted.sort((a, b) => lastPaperAddedAt(b) - lastPaperAddedAt(a));
				break;
			default:
				sorted.sort((a, b) => (a.createdAt > b.createdAt ? -1 : 1));
		}
		return sorted;
	});

	const parentsWithChildren = $derived(
		nonArchivedAll.filter((t) => visibleChildren(t.id).length > 0)
	);
	const allCollapsed = $derived(
		parentsWithChildren.length > 0 && parentsWithChildren.every((t) => collapsed.has(t.id))
	);

	function toggleCollapseAll() {
		if (allCollapsed) {
			collapsed.clear();
		} else {
			for (const t of parentsWithChildren) collapsed.add(t.id);
		}
		persistCollapsed();
	}

	function byStatus(status: ThreadStatus): Thread[] {
		return filteredSorted.filter((t) => t.status === status);
	}

	function open(t: Thread, e?: MouseEvent) {
		const newTab = !!(e && (e.metaKey || e.ctrlKey));
		ui.openThread(t.id, { newTab });
		goto(`/threads/${t.id}`);
	}

	function openInBackground(t: Thread, e: MouseEvent) {
		if (e.button !== 1) return;
		e.preventDefault();
		e.stopPropagation();
		ui.openThread(t.id, { newTab: true });
	}

	function createNewRootThread() {
		ui.newThreadParentId = null;
		ui.newThreadOpen = true;
	}

	function createNewSubThread(parentId: string, e: MouseEvent) {
		e.stopPropagation();
		collapsed.delete(parentId);
		persistCollapsed();
		ui.newThreadParentId = parentId;
		ui.newThreadOpen = true;
	}

	function statusDotClass(status: ThreadStatus): string {
		if (status === 'active') return 'bg-accent';
		if (status === 'paused') return 'bg-yellow-500';
		return 'bg-muted-foreground/60';
	}

	// --- Drag & drop reparenting (supports nesting and promoting back to root) ---
	const THREAD_DRAG_MIME = 'application/x-reos-thread-id';
	const ROOT_DROP_ID = '__root__';
	let draggingThreadId = $state<string | null>(null);
	let dropTargetThreadId = $state<string | null>(null);

	const draggingIsSubThread = $derived(
		!!draggingThreadId && !!(threads.get(draggingThreadId)?.parentId)
	);

	function canDropOnto(draggedId: string | null, targetId: string): boolean {
		if (!draggedId || draggedId === targetId) return false;
		if (threads.get(draggedId)?.parentId === targetId) return false;
		if (threads.descendantIds(draggedId).includes(targetId)) return false;
		return true;
	}

	function onThreadDragStart(e: DragEvent, threadId: string) {
		e.stopPropagation();
		if (!e.dataTransfer) return;
		e.dataTransfer.setData(THREAD_DRAG_MIME, threadId);
		e.dataTransfer.setData('text/plain', threadId);
		e.dataTransfer.effectAllowed = 'move';
		draggingThreadId = threadId;
	}

	function onThreadDragEnd() {
		draggingThreadId = null;
		dropTargetThreadId = null;
	}

	function onThreadDragOver(e: DragEvent, targetId: string) {
		if (!e.dataTransfer?.types.includes(THREAD_DRAG_MIME)) return;
		if (!canDropOnto(draggingThreadId, targetId)) return;
		e.preventDefault();
		e.stopPropagation();
		e.dataTransfer.dropEffect = 'move';
		if (dropTargetThreadId !== targetId) dropTargetThreadId = targetId;
	}

	function onThreadDragLeave(e: DragEvent, targetId: string) {
		const related = e.relatedTarget as Node | null;
		if (related && (e.currentTarget as HTMLElement).contains(related)) return;
		if (dropTargetThreadId === targetId) dropTargetThreadId = null;
	}

	async function onThreadDrop(e: DragEvent, targetId: string | null) {
		e.stopPropagation();
		const draggedId = e.dataTransfer?.getData(THREAD_DRAG_MIME);
		dropTargetThreadId = null;
		draggingThreadId = null;
		if (!draggedId || draggedId === targetId) return;
		e.preventDefault();
		try {
			await threads.update(draggedId, { parentId: targetId });
			if (targetId) {
				collapsed.delete(targetId);
				persistCollapsed();
			}
		} catch (err) {
			alert(err instanceof Error ? err.message : String(err));
		}
	}

	function onRootZoneDragOver(e: DragEvent) {
		if (!e.dataTransfer?.types.includes(THREAD_DRAG_MIME)) return;
		if (!draggingIsSubThread) return;
		e.preventDefault();
		e.dataTransfer.dropEffect = 'move';
		dropTargetThreadId = ROOT_DROP_ID;
	}

	function onRootZoneDragLeave(e: DragEvent) {
		const related = e.relatedTarget as Node | null;
		if (related && (e.currentTarget as HTMLElement).contains(related)) return;
		if (dropTargetThreadId === ROOT_DROP_ID) dropTargetThreadId = null;
	}
</script>

{#snippet cardSubThreadTree(children: Thread[], parentMatched: boolean, dense: boolean)}
	<div
		class={cn(
			'border-l border-border/70',
			dense ? 'ml-2 mt-2 space-y-0.5 pl-2' : 'ml-3.5 mr-2.5 mt-1 mb-1 space-y-1 pl-2.5'
		)}
	>
		{#each children as st (st.id)}
			{@const grandChildren = visibleChildren(st.id)}
			{@const visibleGrandChildren =
				query && !matchesQuery(st, query)
					? grandChildren.filter((g) => subtreeMatchesQuery(g, query))
					: grandChildren}
			{@const stDropTarget = dropTargetThreadId === st.id}
			{@const stDragging = draggingThreadId === st.id}
			{@const stHighlighted = !!query && matchesQuery(st, query)}
			{@const stExpanded = !!query || !collapsed.has(st.id)}
			{#if !query || parentMatched || subtreeMatchesQuery(st, query)}
				<div
					class={cn(
						'group/sub rounded-[7px] transition-colors',
						stDropTarget && 'bg-accent/10 ring-1 ring-accent/60',
						stDragging && 'opacity-50'
					)}
					draggable="true"
					role="group"
					ondragstart={(e) => onThreadDragStart(e, st.id)}
					ondragend={onThreadDragEnd}
					ondragover={(e) => onThreadDragOver(e, st.id)}
					ondragleave={(e) => onThreadDragLeave(e, st.id)}
					ondrop={(e) => onThreadDrop(e, st.id)}
				>
					<div class="flex items-center gap-1">
						{#if grandChildren.length > 0}
							<button
								type="button"
								class="flex h-5 w-5 shrink-0 items-center justify-center rounded text-muted-foreground hover:bg-secondary hover:text-foreground"
								onclick={(e) => toggleCollapsed(st.id, e)}
								aria-label={stExpanded ? 'Collapse sub-threads' : 'Expand sub-threads'}
							>
								{#if stExpanded}
									<ChevronDown class="h-3 w-3" />
								{:else}
									<ChevronRight class="h-3 w-3" />
								{/if}
							</button>
						{/if}
						<button
							type="button"
							class={cn(
								'flex min-w-0 flex-1 items-center gap-2 rounded-[6px] px-2 text-left transition-colors hover:bg-secondary/70',
								dense ? 'py-1 text-[11px]' : 'py-1.5 text-xs',
								stHighlighted && 'bg-accent/10 text-foreground ring-1 ring-accent/40'
							)}
							title={st.question ? `${st.title} — ${st.question}` : st.title}
							onclick={(e) => open(st, e)}
							onmouseup={(e) => openInBackground(st, e)}
						>
							<span class={cn('h-1.5 w-1.5 shrink-0 rounded-full', statusDotClass(st.status))}></span>
							<span class="min-w-0 flex-1 truncate font-medium text-foreground/90">
								{st.title}
							</span>
							<span class="shrink-0 font-mono text-[10px] text-muted-foreground">
								{st.papers.length}
							</span>
						</button>
					</div>

					{#if grandChildren.length > 0 && stExpanded}
						{@render cardSubThreadTree(
							visibleGrandChildren,
							parentMatched || matchesQuery(st, query),
							dense
						)}
					{/if}
				</div>
			{/if}
		{/each}
	</div>
{/snippet}

{#snippet listSubThreadRows(children: Thread[], parentMatched: boolean, depth: number)}
	{#each children as st (st.id)}
		{@const grandChildren = visibleChildren(st.id)}
		{@const visibleGrandChildren =
			query && !matchesQuery(st, query)
				? grandChildren.filter((g) => subtreeMatchesQuery(g, query))
				: grandChildren}
		{@const totalPapers = totalSubtreePapers(st)}
		{@const stDropTarget = dropTargetThreadId === st.id}
		{@const stDragging = draggingThreadId === st.id}
		{@const stHighlighted = !!query && matchesQuery(st, query)}
		{@const stExpanded = !!query || !collapsed.has(st.id)}
		{#if !query || parentMatched || subtreeMatchesQuery(st, query)}
			<div
				class={cn(
					'group flex items-center gap-2 border-t border-border/40 bg-secondary/15 pr-3 transition-colors hover:bg-secondary/45',
					stDropTarget && 'bg-accent/15 ring-1 ring-inset ring-accent/60',
					stDragging && 'opacity-50',
					stHighlighted && 'bg-accent/10'
				)}
				style={`padding-left: ${depth * 24 + 16}px`}
				role="group"
				draggable="true"
				ondragstart={(e) => onThreadDragStart(e, st.id)}
				ondragend={onThreadDragEnd}
				ondragover={(e) => onThreadDragOver(e, st.id)}
				ondragleave={(e) => onThreadDragLeave(e, st.id)}
				ondrop={(e) => onThreadDrop(e, st.id)}
			>
				{#if grandChildren.length > 0}
					<button
						type="button"
						class="flex h-5 w-5 shrink-0 items-center justify-center rounded text-muted-foreground hover:bg-secondary hover:text-foreground"
						onclick={(e) => toggleCollapsed(st.id, e)}
						aria-label={stExpanded ? 'Collapse sub-threads' : 'Expand sub-threads'}
					>
						{#if stExpanded}
							<ChevronDown class="h-3.5 w-3.5" />
						{:else}
							<ChevronRight class="h-3.5 w-3.5" />
						{/if}
					</button>
				{:else}
					<span class="flex h-5 w-5 shrink-0 items-center justify-center font-mono text-xs text-muted-foreground/50">
						↳
					</span>
				{/if}

				<button
					type="button"
					class="flex min-w-0 flex-1 items-center gap-2.5 py-2 text-left"
					onclick={(e) => open(st, e)}
					onmouseup={(e) => openInBackground(st, e)}
				>
					<span class={cn('h-1.5 w-1.5 shrink-0 rounded-full', statusDotClass(st.status))}></span>
					<span class="shrink-0 text-xs font-medium text-foreground/95">
						{st.title}
					</span>
					{#if st.question}
						<span class="hidden min-w-0 flex-1 truncate text-xs text-muted-foreground/80 md:inline">
							— {st.question}
						</span>
					{/if}
				</button>

				<div class="ml-auto flex shrink-0 items-center gap-2">
					{#if st.status !== 'active'}
						<span class="rounded bg-secondary px-1.5 py-0.5 text-[10px] capitalize text-muted-foreground">
							{st.status}
						</span>
					{/if}
					<button
						type="button"
						class="flex h-6 w-6 items-center justify-center rounded text-muted-foreground opacity-0 transition-opacity hover:bg-secondary hover:text-foreground group-hover:opacity-100"
						onclick={(e) => createNewSubThread(st.id, e)}
						title="Add sub-thread under {st.title}"
						aria-label="Add sub-thread"
					>
						<Plus class="h-3 w-3" />
					</button>
					<span class="w-16 text-right font-mono text-[11px] text-muted-foreground">
						{st.papers.length}{#if totalPapers > st.papers.length}
							<span class="text-muted-foreground/60">/{totalPapers}</span>
						{/if}
					</span>
				</div>
			</div>

			{#if grandChildren.length > 0 && stExpanded}
				{@render listSubThreadRows(
					visibleGrandChildren,
					parentMatched || matchesQuery(st, query),
					depth + 1
				)}
			{/if}
		{/if}
	{/each}
{/snippet}

<div class="space-y-6 p-4 sm:p-8">
	<header class="flex flex-wrap items-end justify-between gap-3">
		<div class="min-w-0">
			<h1 class="font-mono text-2xl font-light tracking-tight">Threads</h1>
			<p class="mt-1 text-sm text-muted-foreground">
				{filteredSorted.length} of {rootThreads.length} root threads{#if subThreadTotal > 0}
					· {subThreadTotal} sub-thread{subThreadTotal === 1 ? '' : 's'}
				{/if}
			</p>
		</div>
		<div class="flex flex-wrap items-center gap-2">
			{#if parentsWithChildren.length > 0}
				<Button
					variant="outline"
					size="sm"
					onclick={toggleCollapseAll}
					title={allCollapsed ? 'Expand all sub-threads' : 'Collapse all sub-threads'}
				>
					<ChevronsUpDown class="h-3.5 w-3.5" />
					{allCollapsed ? 'Expand sub-threads' : 'Collapse sub-threads'}
				</Button>
			{/if}
			<div class="flex items-center rounded-md border border-border/60 bg-background p-0.5">
				<button
					type="button"
					class={cn(
						'flex h-7 items-center gap-1.5 rounded px-2.5 text-xs font-medium transition-colors',
						viewMode === 'grid'
							? 'bg-secondary text-foreground'
							: 'text-muted-foreground hover:text-foreground'
					)}
					onclick={() => setViewMode('grid')}
					title="Grid view"
				>
					<LayoutGrid class="h-3.5 w-3.5" />
					Grid
				</button>
				<button
					type="button"
					class={cn(
						'flex h-7 items-center gap-1.5 rounded px-2.5 text-xs font-medium transition-colors',
						viewMode === 'list'
							? 'bg-secondary text-foreground'
							: 'text-muted-foreground hover:text-foreground'
					)}
					onclick={() => setViewMode('list')}
					title="List view"
				>
					<List class="h-3.5 w-3.5" />
					List
				</button>
				<button
					type="button"
					class={cn(
						'flex h-7 items-center gap-1.5 rounded px-2.5 text-xs font-medium transition-colors',
						viewMode === 'kanban'
							? 'bg-secondary text-foreground'
							: 'text-muted-foreground hover:text-foreground'
					)}
					onclick={() => setViewMode('kanban')}
					title="Status columns view"
				>
					<Columns3 class="h-3.5 w-3.5" />
					Status
				</button>
			</div>
			<Button onclick={createNewRootThread}>
				<Plus class="h-4 w-4" />
				New thread
			</Button>
		</div>
	</header>

	<div class="flex flex-wrap items-center gap-2">
		<Input
			autocorrect="off"
			autocapitalize="off"
			autocomplete="off"
			spellcheck="false"
			bind:value={search}
			placeholder="Filter threads & sub-threads…"
			class="max-w-xs"
		/>
		<select
			class="h-9 rounded-md border border-input bg-background px-3 text-sm sm:ml-auto"
			bind:value={sortBy}
		>
			<option value="created">Creation date</option>
			<option value="lastPaper">Last paper added</option>
			<option value="name">Name</option>
			<option value="papers">Number of papers</option>
		</select>
	</div>

	{#if draggingIsSubThread}
		<div
			class={cn(
				'flex items-center justify-center gap-2 rounded-md border border-dashed px-4 py-2.5 text-xs transition-colors',
				dropTargetThreadId === ROOT_DROP_ID
					? 'border-accent bg-accent/15 text-foreground'
					: 'border-border/80 bg-secondary/20 text-muted-foreground'
			)}
			role="region"
			aria-label="Promote sub-thread to root thread"
			ondragover={onRootZoneDragOver}
			ondragleave={onRootZoneDragLeave}
			ondrop={(e) => onThreadDrop(e, null)}
		>
			<CornerLeftUp class="h-3.5 w-3.5" />
			Drop here to promote sub-thread to top level
		</div>
	{/if}

	{#if viewMode === 'grid'}
		<!-- Equal-height cards per row (CSS grid default stretch + flex h-full flex-col) -->
		<div class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4">
			{#each filteredSorted as t (t.id)}
				{@const children = visibleChildren(t.id)}
				{@const totalPapers = totalSubtreePapers(t)}
				{@const isDropTarget = dropTargetThreadId === t.id}
				{@const isDragging = draggingThreadId === t.id}
				{@const isExpanded = !!query || !collapsed.has(t.id)}
				<div
					class={cn(
						'group flex h-full cursor-grab flex-col rounded-md border bg-card p-3 text-left transition-colors active:cursor-grabbing',
						isDropTarget
							? 'border-accent bg-accent/10 ring-2 ring-accent/50'
							: 'border-border/60 hover:border-border',
						isDragging && 'opacity-50'
					)}
					role="group"
					draggable="true"
					ondragstart={(e) => onThreadDragStart(e, t.id)}
					ondragend={onThreadDragEnd}
					ondragover={(e) => onThreadDragOver(e, t.id)}
					ondragleave={(e) => onThreadDragLeave(e, t.id)}
					ondrop={(e) => onThreadDrop(e, t.id)}
				>
					<div class="flex items-start gap-1">
						<button
							type="button"
							class="min-w-0 flex-1 text-left"
							onclick={(e) => open(t, e)}
							onmouseup={(e) => openInBackground(t, e)}
						>
							<div class="flex items-center gap-2">
								<span class={cn('h-1.5 w-1.5 shrink-0 rounded-full', statusDotClass(t.status))}></span>
								<span class="line-clamp-1 text-sm font-medium transition-colors hover:text-accent">
									{t.title}
								</span>
							</div>
							{#if t.question}
								<div class="mt-1 line-clamp-2 pl-3.5 text-xs text-muted-foreground">
									{t.question}
								</div>
							{/if}
						</button>
						<button
							type="button"
							class="flex h-6 w-6 shrink-0 items-center justify-center rounded text-muted-foreground opacity-0 transition-opacity hover:bg-secondary hover:text-foreground group-hover:opacity-100"
							onclick={(e) => createNewSubThread(t.id, e)}
							title="Add sub-thread under {t.title}"
							aria-label="Add sub-thread"
						>
							<Plus class="h-3.5 w-3.5" />
						</button>
					</div>

					{#if children.length > 0 && isExpanded}
						<div class="mt-1.5">
							{@render cardSubThreadTree(children, matchesQuery(t, query), true)}
						</div>
					{/if}

					<div class="mt-auto flex items-center justify-between pt-3 text-[10px] text-muted-foreground">
						<span>
							{t.papers.length} paper{t.papers.length === 1 ? '' : 's'}{#if totalPapers > t.papers.length}
								· {totalPapers} total
							{/if}
						</span>
						{#if children.length > 0}
							<button
								type="button"
								class="flex items-center gap-1 rounded px-1.5 py-0.5 font-mono text-[10px] text-muted-foreground transition-colors hover:bg-secondary hover:text-foreground"
								onclick={(e) => toggleCollapsed(t.id, e)}
							>
								{#if isExpanded}
									<ChevronDown class="h-3 w-3" />
								{:else}
									<ChevronRight class="h-3 w-3" />
								{/if}
								{children.length} sub-thread{children.length === 1 ? '' : 's'}
							</button>
						{/if}
					</div>
				</div>
			{/each}
		</div>
	{:else if viewMode === 'list'}
		{#if filteredSorted.length > 0}
			<div class="overflow-hidden rounded-lg border border-border/70 bg-card">
				<div class="flex items-center border-b border-border/60 bg-secondary/25 px-4 py-2 font-mono text-[10px] uppercase tracking-wider text-muted-foreground">
					<span class="flex-1 pl-7">Thread</span>
					<span class="w-20 text-right">Papers</span>
				</div>
				<div class="divide-y divide-border/60">
					{#each filteredSorted as t (t.id)}
						{@const children = visibleChildren(t.id)}
						{@const totalPapers = totalSubtreePapers(t)}
						{@const isDropTarget = dropTargetThreadId === t.id}
						{@const isDragging = draggingThreadId === t.id}
						{@const isExpanded = !!query || !collapsed.has(t.id)}
						<div>
							<div
								class={cn(
									'group flex items-center gap-2 px-4 transition-colors hover:bg-secondary/40',
									isDropTarget && 'bg-accent/15 ring-1 ring-inset ring-accent/60',
									isDragging && 'opacity-50'
								)}
								role="group"
								draggable="true"
								ondragstart={(e) => onThreadDragStart(e, t.id)}
								ondragend={onThreadDragEnd}
								ondragover={(e) => onThreadDragOver(e, t.id)}
								ondragleave={(e) => onThreadDragLeave(e, t.id)}
								ondrop={(e) => onThreadDrop(e, t.id)}
							>
								{#if children.length > 0}
									<button
										type="button"
										class="flex h-5 w-5 shrink-0 items-center justify-center rounded text-muted-foreground transition-colors hover:bg-secondary hover:text-foreground"
										onclick={(e) => toggleCollapsed(t.id, e)}
										aria-label={isExpanded ? 'Collapse sub-threads' : 'Expand sub-threads'}
									>
										{#if isExpanded}
											<ChevronDown class="h-3.5 w-3.5" />
										{:else}
											<ChevronRight class="h-3.5 w-3.5" />
										{/if}
									</button>
								{:else}
									<span class="h-5 w-5 shrink-0"></span>
								{/if}

								<button
									type="button"
									class="flex min-w-0 flex-1 items-center gap-2.5 py-2.5 text-left"
									onclick={(e) => open(t, e)}
									onmouseup={(e) => openInBackground(t, e)}
								>
									<span class={cn('h-2 w-2 shrink-0 rounded-full', statusDotClass(t.status))}></span>
									<span class="shrink-0 text-sm font-medium transition-colors hover:text-accent">
										{t.title}
									</span>
									{#if t.question}
										<span class="hidden min-w-0 flex-1 truncate text-xs text-muted-foreground md:inline">
											— {t.question}
										</span>
									{/if}
								</button>

								<div class="ml-auto flex shrink-0 items-center gap-2">
									{#if children.length > 0 && !isExpanded}
										<button
											type="button"
											class="rounded bg-secondary/70 px-1.5 py-0.5 font-mono text-[10px] text-muted-foreground hover:bg-secondary hover:text-foreground"
											onclick={(e) => toggleCollapsed(t.id, e)}
										>
											+{children.length} sub
										</button>
									{/if}
									{#if t.status !== 'active'}
										<span class="rounded bg-secondary px-1.5 py-0.5 text-[10px] capitalize text-muted-foreground">
											{t.status}
										</span>
									{/if}
									<button
										type="button"
										class="flex h-6 w-6 items-center justify-center rounded text-muted-foreground opacity-0 transition-opacity hover:bg-secondary hover:text-foreground group-hover:opacity-100"
										onclick={(e) => createNewSubThread(t.id, e)}
										title="Add sub-thread under {t.title}"
										aria-label="Add sub-thread"
									>
										<Plus class="h-3.5 w-3.5" />
									</button>
									<span class="w-16 text-right font-mono text-xs text-muted-foreground">
										{t.papers.length}{#if totalPapers > t.papers.length}
											<span class="text-muted-foreground/60">/{totalPapers}</span>
										{/if}
									</span>
								</div>
							</div>

							{#if children.length > 0 && isExpanded}
								{@render listSubThreadRows(children, matchesQuery(t, query), 1)}
							{/if}
						</div>
					{/each}
				</div>
			</div>
		{/if}
	{:else}
		<div class="grid gap-6 md:grid-cols-2 xl:grid-cols-3">
			{#each cols as col (col.status)}
				<div>
					<h3 class="mb-3 flex items-center gap-2 text-xs font-semibold uppercase tracking-wider text-muted-foreground">
						<span class={cn('h-1.5 w-1.5 rounded-full', statusDotClass(col.status))}></span>
						{col.label}
						<span class="ml-auto font-mono text-[10px] text-muted-foreground/80">
							{byStatus(col.status).length}
						</span>
					</h3>
					<div class="space-y-2.5">
						{#each byStatus(col.status) as t (t.id)}
							{@const children = visibleChildren(t.id)}
							{@const totalPapers = totalSubtreePapers(t)}
							{@const isDropTarget = dropTargetThreadId === t.id}
							{@const isDragging = draggingThreadId === t.id}
							{@const isExpanded = !!query || !collapsed.has(t.id)}
							<div
								class={cn(
									'group flex cursor-grab flex-col rounded-md border bg-card transition-colors active:cursor-grabbing',
									isDropTarget
										? 'border-accent bg-accent/10 ring-2 ring-accent/50'
										: 'border-border/60 hover:border-border',
									isDragging && 'opacity-50'
								)}
								role="group"
								draggable="true"
								ondragstart={(e) => onThreadDragStart(e, t.id)}
								ondragend={onThreadDragEnd}
								ondragover={(e) => onThreadDragOver(e, t.id)}
								ondragleave={(e) => onThreadDragLeave(e, t.id)}
								ondrop={(e) => onThreadDrop(e, t.id)}
							>
								<div class="flex items-start gap-1 p-3 pb-2">
									<button
										type="button"
										class="min-w-0 flex-1 text-left"
										onclick={(e) => open(t, e)}
										onmouseup={(e) => openInBackground(t, e)}
									>
										<div class="line-clamp-2 text-sm font-medium transition-colors hover:text-accent">
											{t.title}
										</div>
										{#if t.question}
											<div class="mt-1 line-clamp-2 text-xs text-muted-foreground">
												{t.question}
											</div>
										{/if}
									</button>
									<button
										type="button"
										class="flex h-6 w-6 shrink-0 items-center justify-center rounded text-muted-foreground opacity-0 transition-opacity hover:bg-secondary hover:text-foreground group-hover:opacity-100"
										onclick={(e) => createNewSubThread(t.id, e)}
										title="New sub-thread under {t.title}"
										aria-label="New sub-thread"
									>
										<Plus class="h-3.5 w-3.5" />
									</button>
								</div>

								{#if children.length > 0 && isExpanded}
									{@render cardSubThreadTree(children, matchesQuery(t, query), false)}
								{/if}

								<div class="mt-auto flex items-center justify-between px-3 pb-2.5 pt-1 text-[10px] text-muted-foreground">
									<span>
										{t.papers.length} paper{t.papers.length === 1 ? '' : 's'}{#if totalPapers > t.papers.length}
											· {totalPapers} total
										{/if}
									</span>
									{#if children.length > 0}
										<button
											type="button"
											class="flex items-center gap-1 rounded px-1.5 py-0.5 font-mono text-[10px] text-muted-foreground transition-colors hover:bg-secondary hover:text-foreground"
											onclick={(e) => toggleCollapsed(t.id, e)}
										>
											{#if isExpanded}
												<ChevronDown class="h-3 w-3" />
											{:else}
												<ChevronRight class="h-3 w-3" />
											{/if}
											{children.length} sub-thread{children.length === 1 ? '' : 's'}
										</button>
									{/if}
								</div>
							</div>
						{/each}
					</div>
				</div>
			{/each}
		</div>
	{/if}

	{#if filteredSorted.length === 0}
		<div class="flex flex-col items-center justify-center rounded-lg border border-dashed border-border/60 py-20 text-center text-sm text-muted-foreground">
			{#if search.trim()}
				<p>No threads or sub-threads match your filter.</p>
			{:else}
				<p>No threads yet.</p>
				<Button class="mt-4" onclick={createNewRootThread}>
					<Plus class="h-4 w-4" />
					Create your first thread
				</Button>
			{/if}
		</div>
	{/if}
</div>
