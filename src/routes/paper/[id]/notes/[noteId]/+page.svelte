<script lang="ts">
	import { page } from '$app/state';
	import { papers } from '$lib/stores.svelte';
	import NotePage from '$lib/components/NotePage.svelte';
	import { paperNoteOwner } from '$lib/tauri/notes';

	const id = $derived(page.params.id!);
	const noteId = $derived(page.params.noteId!);
	const paper = $derived(papers.get(id));
	// `?edit` opens straight into the editor (new notes, the card's pencil).
	const startInEdit = $derived(page.url.searchParams.has('edit'));
</script>

{#if !paper}
	<div class="flex h-full items-center justify-center text-sm text-muted-foreground">
		Paper not found.
	</div>
{:else}
	<!-- Remount per note, and when the paper moves to another thread (its
	     notes folder moves with it), so each instance flushes its own save. -->
	{#key `${id}/${noteId}/${paper.threadId ?? ''}`}
		<NotePage owner={paperNoteOwner(paper)} {noteId} {startInEdit} />
	{/key}
{/if}
