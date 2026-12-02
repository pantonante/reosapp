<script lang="ts">
	import { papers } from '$lib/stores.svelte';
	import { cn } from '$lib/utils/cn';
	import { CalendarDays, ListPlus, ListX } from 'lucide-svelte';
	import {
		dayFromToday,
		duePresets,
		dueSentence,
		dueState,
		dueTone,
		formatDayLong,
		formatDue
	} from '$lib/queue';
	import type { Paper } from '$lib/types';

	// Queue controls for the paper info panel: a split button (add/remove on
	// the left, a date picker on the right) plus quick-pick chips. Picking a
	// date or a chip adds the paper to the Queue with that date, or changes the
	// date if it is already there.
	let { paper }: { paper: Paper } = $props();

	const queued = $derived(!!paper.queuedAt);
	const presets = $derived(duePresets());
	const customDay = $derived(
		queued && !!paper.dueDate && !presets.some((p) => p.day === paper.dueDate)
	);

	function setDue(day: string | null) {
		void papers.enqueue(paper.id, day);
	}

	function toggleQueued() {
		if (queued) void papers.dequeue(paper.id);
		else void papers.enqueue(paper.id);
	}

	function chip(active: boolean) {
		return cn(
			'inline-flex h-7 items-center rounded-full border px-2.5 text-xs transition-colors',
			'focus-visible:outline-hidden focus-visible:ring-2 focus-visible:ring-ring',
			active
				? 'border-foreground/25 bg-secondary text-foreground'
				: 'border-border/60 text-muted-foreground hover:bg-secondary hover:text-foreground'
		);
	}
</script>

<div
	class="mt-2 inline-flex h-8 items-stretch overflow-hidden rounded-[8px] border border-border/70 text-xs font-medium"
>
	<button
		type="button"
		class="inline-flex items-center gap-2 px-3 transition-colors hover:bg-secondary hover:text-foreground focus-visible:bg-secondary focus-visible:outline-hidden"
		onclick={toggleQueued}
	>
		{#if queued}
			<ListX class="h-3.5 w-3.5" />
			Remove from Queue
		{:else}
			<ListPlus class="h-3.5 w-3.5" />
			Add to Queue
		{/if}
	</button>
	<span
		class={cn(
			'relative inline-flex cursor-pointer items-center gap-1.5 border-l border-border/70 px-2.5 transition-colors hover:bg-secondary hover:text-foreground focus-within:bg-secondary',
			customDay ? 'text-foreground' : 'text-muted-foreground'
		)}
		title={queued ? 'Change due date' : 'Add to Queue with a due date'}
	>
		<CalendarDays class="h-3.5 w-3.5" />
		{#if customDay}{formatDue(paper.dueDate)}{/if}
		<input
			type="date"
			class="absolute inset-0 cursor-pointer opacity-0"
			min={dayFromToday(0)}
			value={paper.dueDate ?? ''}
			aria-label={queued ? 'Change due date' : 'Add to Queue with a due date'}
			onchange={(e) => {
				const v = e.currentTarget.value;
				if (v) setDue(v);
			}}
			onclick={(e) => e.currentTarget.showPicker?.()}
		/>
	</span>
</div>

<div class="mt-2 flex flex-wrap items-center gap-1" role="group" aria-label="Due date">
	{#each presets as p (p.label)}
		<button
			type="button"
			class={chip(queued && paper.dueDate === p.day)}
			title={formatDayLong(p.day)}
			aria-pressed={queued && paper.dueDate === p.day}
			onclick={() => setDue(p.day)}
		>
			{p.label}
		</button>
	{/each}
	{#if queued && paper.dueDate}
		<button type="button" class={chip(false)} onclick={() => setDue(null)}>No date</button>
	{/if}
</div>

{#if queued}
	<p class="mt-1.5 text-[10px] text-muted-foreground">
		<span class={paper.dueDate ? dueTone(dueState(paper.dueDate)) : ''}>
			{paper.dueDate ? dueSentence(paper.dueDate) : 'In Queue · no due date'}
		</span>
		{#if paper.dueDate}· {formatDayLong(paper.dueDate)}{/if}
		· leaves the Queue when marked read.
	</p>
{/if}
