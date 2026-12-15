<script lang="ts">
	import { untrack } from 'svelte';
	import { goto } from '$app/navigation';
	import { NotebookPen, PanelLeft, Plus } from 'lucide-svelte';
	import NotePage from '$lib/components/NotePage.svelte';
	import { newNoteId } from '$lib/note-format';
	import { noteOwnerKey, noteTabId, noteTabPath, ui } from '$lib/stores.svelte';
	import { notesSync } from '$lib/stores/notes.svelte';
	import { listNotes, writeNote } from '$lib/tauri/notes';
	import type { NoteOwner, ThreadNote } from '$lib/types';
	import { cn } from '$lib/utils/cn';

	// A paper's Notes view: the paper's notes (long documents, often written by
	// Claude through the MCP server) listed on the left, the selected one on the
	// right. Quick notes stay in the details panel (notes.md).
	let { owner }: { owner: NoteOwner & { kind: 'paper' } } = $props();

	const LIST_KEY = 'reos:paperNotesListOpen';
	let listOpen = $state(true);
	try {
		listOpen = localStorage.getItem(LIST_KEY) !== 'false';
	} catch {
		// storage unavailable — keep the default
	}

	function toggleList() {
		listOpen = !listOpen;
		try {
			localStorage.setItem(LIST_KEY, String(listOpen));
		} catch {
			// best effort
		}
	}

	let notes = $state<ThreadNote[]>([]);
	let loaded = $state(false);
	let error = $state<string | null>(null);
	let search = $state('');
	// The editor opens on a just-created note; cleared once another is picked.
	let editId = $state<string | null>(null);

	// Newest first by creation, so editing a note never reshuffles the list.
	const sorted = $derived(
		[...notes].sort((a, b) => (a.createdAt < b.createdAt ? 1 : a.createdAt > b.createdAt ? -1 : 0))
	);
	const lastEdited = $derived(
		notes.reduce<ThreadNote | null>((best, n) => (!best || n.updatedAt > best.updatedAt ? n : best), null)
	);
	const visible = $derived.by(() => {
		const q = search.trim().toLowerCase();
		return q ? sorted.filter((n) => `${n.title}\n${n.content}`.toLowerCase().includes(q)) : sorted;
	});

	const remembered = $derived(ui.getPaperNote(owner.paperId));
	const selectedId = $derived(
		remembered && notes.some((n) => n.id === remembered) ? remembered : (lastEdited?.id ?? null)
	);

	// Pin whatever is shown, so a background edit (Claude updating another
	// note) never switches the note being read.
	$effect(() => {
		const id = selectedId;
		if (id && id !== remembered) untrack(() => ui.setPaperNote(owner.paperId, id));
	});

	async function load() {
		try {
			notes = await listNotes(owner);
			error = null;
		} catch (err) {
			error = err instanceof Error ? err.message : String(err);
		} finally {
			loaded = true;
		}
	}

	// Initial load, plus a re-read whenever the MCP server writes to the library.
	$effect(() => {
		void notesSync.revision;
		untrack(() => void load());
	});

	function select(note: ThreadNote, e: MouseEvent) {
		// ⌘-click opens the note in its own tab, like the Chat view.
		if (e.metaKey || e.ctrlKey) {
			const key = noteOwnerKey(owner);
			ui.openNote(key, note.id, note.title, { newTab: true });
			goto(noteTabPath(noteTabId(key, note.id)));
			return;
		}
		editId = null;
		ui.setPaperNote(owner.paperId, note.id);
	}

	async function createNote() {
		const now = new Date().toISOString();
		const note: ThreadNote = {
			id: newNoteId(),
			title: 'Untitled note',
			content: '',
			createdAt: now,
			updatedAt: now
		};
		await writeNote(owner, note);
		notes = [...notes, note];
		editId = note.id;
		ui.setPaperNote(owner.paperId, note.id);
	}

	function onSaved(next: ThreadNote) {
		notes = notes.map((n) => (n.id === next.id ? next : n));
	}

	function onDeleted(id: string) {
		notes = notes.filter((n) => n.id !== id);
		ui.setPaperNote(owner.paperId, null);
	}
</script>

{#snippet listToggle()}
	<button
		type="button"
		class={cn(
			'inline-flex items-center rounded px-2 py-1 transition-colors hover:bg-muted hover:text-foreground',
			listOpen ? 'text-accent' : 'text-muted-foreground'
		)}
		onclick={toggleList}
		aria-pressed={listOpen}
		title={listOpen ? 'Hide note list' : 'Show note list'}
		aria-label={listOpen ? 'Hide note list' : 'Show note list'}
	>
		<PanelLeft class="h-3.5 w-3.5" />
	</button>
{/snippet}

<div class="flex h-full">
	{#if listOpen || !selectedId}
		<aside class="flex w-56 shrink-0 flex-col border-r border-border/60 bg-card" aria-label="Paper notes">
			<div class="flex h-9 shrink-0 items-center justify-between gap-2 border-b border-border/60 px-3">
				<span class="text-[10px] font-medium uppercase tracking-wider text-muted-foreground">
					Notes{notes.length ? ` · ${notes.length}` : ''}
				</span>
				<button
					type="button"
					class="inline-flex items-center gap-1 rounded px-1.5 py-1 text-[11px] text-muted-foreground transition-colors hover:bg-muted hover:text-foreground"
					onclick={() => void createNote()}
					title="New note"
				>
					<Plus class="h-3.5 w-3.5" />
					New
				</button>
			</div>
			{#if notes.length > 5}
				<div class="shrink-0 border-b border-border/60 p-2">
					<input
						class="h-7 w-full rounded-md border border-input bg-background px-2 text-xs placeholder:text-muted-foreground focus:outline-hidden focus:ring-1 focus:ring-ring"
						placeholder="Filter notes…"
						autocomplete="off"
						spellcheck="false"
						bind:value={search}
					/>
				</div>
			{/if}
			<div class="min-h-0 flex-1 space-y-0.5 overflow-y-auto p-1.5">
				{#each visible as note (note.id)}
					<button
						type="button"
						class={cn(
							'flex w-full flex-col gap-0.5 rounded-md px-2 py-1.5 text-left transition-colors',
							note.id === selectedId
								? 'bg-accent/15 text-foreground'
								: 'text-muted-foreground hover:bg-secondary hover:text-foreground'
						)}
						onclick={(e) => select(note, e)}
						title="{note.title} (⌘-click to open in a new tab)"
					>
						<span class="line-clamp-2 text-xs font-medium leading-snug">{note.title}</span>
						<span class="font-mono text-[10px] text-muted-foreground">{note.updatedAt.slice(0, 10)}</span>
					</button>
				{:else}
					{#if loaded && notes.length}
						<p class="px-2 py-3 text-xs text-muted-foreground">No notes match "{search}".</p>
					{/if}
				{/each}
				{#if error}
					<p class="px-2 py-3 text-xs text-destructive">Couldn't read notes: {error}</p>
				{/if}
			</div>
		</aside>
	{/if}

	<div class="min-w-0 flex-1">
		{#if selectedId}
			<!-- Remount per note so the outgoing note flushes its own pending save. -->
			{#key selectedId}
				<NotePage
					{owner}
					noteId={selectedId}
					startInEdit={selectedId === editId}
					embedded
					leading={listToggle}
					onsaved={onSaved}
					ondeleted={() => onDeleted(selectedId!)}
				/>
			{/key}
		{:else if loaded}
			<div class="flex h-full flex-col items-center justify-center gap-3 px-6 text-center">
				<NotebookPen class="h-6 w-6 text-muted-foreground" />
				<p class="max-w-sm text-sm text-muted-foreground">
					No notes on this paper yet. Write one, or ask Claude to write one through the Re:OS
					MCP server. Quick notes live in the details panel.
				</p>
				<button
					type="button"
					class="inline-flex items-center gap-1.5 rounded-md border border-input bg-background px-3 py-1.5 text-xs font-medium transition-colors hover:bg-secondary"
					onclick={() => void createNote()}
				>
					<Plus class="h-3.5 w-3.5" />
					New note
				</button>
			</div>
		{/if}
	</div>
</div>
