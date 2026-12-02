<script lang="ts">
	import { papers } from '$lib/stores.svelte';
	import { cn } from '$lib/utils/cn';
	import { ListPlus, ListX } from 'lucide-svelte';
	import type { Paper } from '$lib/types';

	// Small hover action that toggles a paper on/off the reading Queue.
	let { paper, class: className = '' }: { paper: Paper; class?: string } = $props();

	const queued = $derived(!!paper.queuedAt);

	function toggle(e: MouseEvent) {
		e.stopPropagation();
		e.preventDefault();
		if (queued) papers.dequeue(paper.id);
		else papers.enqueue(paper.id);
	}
</script>

<button
	type="button"
	class={cn(
		'rounded p-1 transition-[opacity,background-color,color] hover:bg-secondary hover:text-foreground focus-visible:opacity-100',
		className
	)}
	onclick={toggle}
	onmouseup={(e) => e.stopPropagation()}
	aria-label={queued ? 'Remove from Queue' : 'Add to Queue'}
	title={queued ? 'Remove from Queue' : 'Add to Queue'}
>
	{#if queued}
		<ListX class="h-3.5 w-3.5" />
	{:else}
		<ListPlus class="h-3.5 w-3.5" />
	{/if}
</button>
