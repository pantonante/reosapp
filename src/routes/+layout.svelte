<script lang="ts">
	import '../app.css';
	import { onMount } from 'svelte';
	import { afterNavigate } from '$app/navigation';
	import { page } from '$app/state';
	import { config, papers, summaryMeta, threads, ui } from '$lib/stores.svelte';
	import { isS3Configured } from '$lib/types';
	import { theme } from '$lib/theme.svelte';
	import Sidebar from '$lib/components/Sidebar.svelte';
	import PaperTabs from '$lib/components/PaperTabs.svelte';
	import Breadcrumbs from '$lib/components/Breadcrumbs.svelte';
	import CommandPalette from '$lib/components/CommandPalette.svelte';
	import QuickOpenModal from '$lib/components/QuickOpenModal.svelte';
	import AddPaperModal from '$lib/components/AddPaperModal.svelte';
	import NewThreadModal from '$lib/components/NewThreadModal.svelte';
	import BulkSummaryModal from '$lib/components/BulkSummaryModal.svelte';
	import ThreadProposalModal from '$lib/components/ThreadProposalModal.svelte';
	import FirstRunWizard from '$lib/components/FirstRunWizard.svelte';
	import ThreadView from '$lib/components/ThreadView.svelte';
	import { cn } from '$lib/utils/cn';
	import { isS3Active } from '$lib/storage';
	import {
		LIBRARY_TOUCHED_EVENT,
		pruneMissingPapers,
		syncExternalChanges
	} from '$lib/tauri/external-sync';
	import { startSnapshots } from '$lib/tauri/snapshot';
	import { incoming } from '$lib/stores/incoming.svelte';
	import { notesSync } from '$lib/stores/notes.svelte';
	import { handleTextZoomKey } from '$lib/text-zoom.svelte';

	let { children } = $props();
	let booting = $state(true);

	// Changes made outside the app (the MCP server, the iPhone/iPad apps) land
	// on disk only. They are pulled into the cache when you do something: focus
	// the window, open a thread/paper/page, or press Cmd+R. There is deliberately
	// no timer: in S3 mode every check is a billed request (Backblaze caps free
	// ones per day), and an idle or sleeping app should make none.
	const AUTO_SYNC_MIN_INTERVAL_MS = 5000;
	let lastSyncAt = 0;
	let syncing = false;

	// Pruning lists every thread folder, so it runs on boot/focus (throttled)
	// rather than on every navigation — and whenever an outside writer bumped the
	// change stamp, since that is how deletions on other devices arrive.
	const PRUNE_MIN_INTERVAL_MS = 30_000;
	let lastPruneAt = 0;

	// `full` also compares every meta.json with the cache even when the change
	// stamp didn't move (throttled like pruning), to catch writers that can't
	// bump it. `now` skips the throttles (Cmd+R, or after a Claude run).
	let pendingNow = false;
	async function pullExternalChanges(opts: { full?: boolean; now?: boolean } = {}) {
		if (!papers.loaded) return;
		if (syncing) {
			// Don't drop an explicit refresh behind a routine check.
			if (opts.now) pendingNow = true;
			return;
		}
		if (!opts.now && Date.now() - lastSyncAt < AUTO_SYNC_MIN_INTERVAL_MS) return;
		lastSyncAt = Date.now();
		syncing = true;
		try {
			const due = opts.now || Date.now() - lastPruneAt >= PRUNE_MIN_INTERVAL_MS;
			const full = !!opts.full && due;
			const { stale, changed } = await syncExternalChanges({ force: full });
			let pruned = 0;
			if (stale || (full && !isS3Active())) {
				lastPruneAt = Date.now();
				pruned = await pruneMissingPapers();
			}
			if (pruned > 0) {
				await Promise.all([papers.reload(), threads.reload(), summaryMeta.reload()]);
			} else if (changed) await Promise.all([papers.reload(), threads.reload()]);
			if (stale) notesSync.revision++;
			// Only lists links saved from the iPhone; the Inbox offers to import them.
			if (opts.full) void incoming.check(opts.now);
		} catch (e) {
			console.error('[reos] external sync failed', e);
		} finally {
			syncing = false;
			if (pendingNow) {
				pendingNow = false;
				void pullExternalChanges({ full: true, now: true });
			}
		}
	}

	afterNavigate(() => void pullExternalChanges());

	// Cmd/Ctrl+R syncs in place, keeping tabs, scroll and unsaved typing.
	function handleRefreshKey(e: KeyboardEvent) {
		if (!(e.metaKey || e.ctrlKey) || e.shiftKey || e.altKey) return;
		if (e.key.toLowerCase() !== 'r') return;
		if (booting || needsWizard) return;
		e.preventDefault();
		if (!e.repeat) void pullExternalChanges({ full: true, now: true });
	}

	onMount(() => {
		const onFocus = () => void pullExternalChanges({ full: true });
		const onTouched = () => {
			notesSync.revision++;
			void pullExternalChanges({ full: true, now: true });
		};
		window.addEventListener('focus', onFocus);
		window.addEventListener(LIBRARY_TOUCHED_EVENT, onTouched);

		(async () => {
			theme.apply();
			await config.load();
			startSnapshots();
			if (config.value.papersDir || isS3Configured(config.value.s3)) {
				await Promise.all([papers.load(), threads.load(), summaryMeta.load()]);
				booting = false;
				// Sync external edits in the background without blocking first paint.
				void pullExternalChanges({ full: true });
				return;
			}
			booting = false;
		})();

		return () => {
			window.removeEventListener('focus', onFocus);
			window.removeEventListener(LIBRARY_TOUCHED_EVENT, onTouched);
		};
	});

	const needsWizard = $derived(
		!booting && !config.value.papersDir && !isS3Configured(config.value.s3)
	);

	// SvelteKit unmounts a route's page whenever the route changes, so a thread
	// page would rebuild from scratch every time you switch tabs. Instead the
	// layout keeps one ThreadView mounted per open thread tab (plus the current
	// thread, e.g. the Inbox, which has no tab) and only hides the inactive ones.
	// Closing the tab unmounts its view.
	const currentThreadId = $derived(page.url.pathname.match(/^\/threads\/([^/]+)$/)?.[1] ?? null);
	const keptThreadIds = $derived.by(() => {
		const ids = ui.openTabs.filter((t) => t.kind === 'thread').map((t) => t.id);
		if (currentThreadId && !ids.includes(currentThreadId)) ids.push(currentThreadId);
		return ids;
	});

	// Cmd/Ctrl+N opens "Add paper" from the Inbox or a thread page, targeting
	// that thread. Handled here rather than in ThreadView because several
	// ThreadViews stay mounted (one per open thread tab).
	function handleNewPaperKey(e: KeyboardEvent) {
		if (!(e.metaKey || e.ctrlKey) || e.shiftKey || e.altKey) return;
		if (e.key.toLowerCase() !== 'n') return;
		const onInbox = page.url.pathname === '/';
		if (!onInbox && !currentThreadId) return;
		if (booting || needsWizard) return;
		e.preventDefault();
		if (ui.addPaperOpen || ui.commandPaletteOpen || ui.quickOpenOpen) return;
		const thread = onInbox ? null : threads.get(currentThreadId!);
		if (!onInbox && !thread) return;
		ui.addPaperTargetThreadId = thread?.id ?? null;
		ui.addPaperOpen = true;
	}

	$effect(() => {
		const path = page.url.pathname;
		const paperChatMatch = path.match(/^\/paper\/([^/]+)\/chat$/);
		const threadChatMatch = path.match(/^\/threads\/([^/]+)\/chat$/);
		const noteMatch = path.match(/^\/threads\/([^/]+)\/notes\/([^/]+)$/);
		const paperNoteMatch = path.match(/^\/paper\/([^/]+)\/notes\/([^/]+)$/);
		const paperMatch = path.match(/^\/paper\/([^/]+)$/);
		const threadMatch = path.match(/^\/threads\/([^/]+)$/);
		if (paperChatMatch) ui.activeTab = { kind: 'paper-chat', id: paperChatMatch[1] };
		else if (threadChatMatch) ui.activeTab = { kind: 'thread-chat', id: threadChatMatch[1] };
		else if (noteMatch) ui.activeTab = { kind: 'note', id: `${noteMatch[1]}/${noteMatch[2]}` };
		else if (paperNoteMatch)
			ui.activeTab = { kind: 'note', id: `paper:${paperNoteMatch[1]}/${paperNoteMatch[2]}` };
		else if (paperMatch) ui.activeTab = { kind: 'paper', id: paperMatch[1] };
		else if (threadMatch) ui.activeTab = { kind: 'thread', id: threadMatch[1] };
		else ui.activeTab = null;
		if (!booting) ui.lastPath = path;
	});
</script>

<svelte:window
	onkeydown={(e) => {
		handleTextZoomKey(e);
		handleNewPaperKey(e);
		handleRefreshKey(e);
	}}
/>

{#if booting}
	<div class="flex min-h-screen w-full items-center justify-center text-sm text-muted-foreground">
		Booting…
	</div>
{:else if needsWizard}
	<FirstRunWizard />
{:else}
	<div class="flex h-screen w-full flex-col overflow-hidden" data-tauri-drag-region>
		<div class="h-7 shrink-0" data-tauri-drag-region></div>
		<div class="flex min-h-0 flex-1 gap-2 px-2 pb-2" data-tauri-drag-region>
			<Sidebar />
			<div
				class="panel flex min-w-0 flex-1 flex-col overflow-hidden"
				data-tauri-drag-region="false"
			>
				{#if !ui.pdfFullscreen}
					<PaperTabs />
					<Breadcrumbs />
				{/if}
				<div class="relative min-h-0 flex-1">
					<main class={cn('absolute inset-0 overflow-auto', currentThreadId && 'invisible')}>
						{@render children?.()}
					</main>
					{#each keptThreadIds as tid (tid)}
						<!-- visibility rather than display:none, so each view keeps its scroll offset -->
						<div
							class={cn('absolute inset-0 overflow-auto', tid !== currentThreadId && 'invisible')}
							inert={tid !== currentThreadId}
						>
							<ThreadView id={tid} />
						</div>
					{/each}
				</div>
			</div>
		</div>
	</div>
	<CommandPalette />
	<QuickOpenModal />
	<AddPaperModal />
	<NewThreadModal />
	<BulkSummaryModal />
	<ThreadProposalModal />
{/if}
