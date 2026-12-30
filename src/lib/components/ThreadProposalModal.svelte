<script lang="ts">
	import { untrack } from 'svelte';
	import { config, papers, summaryMeta, threads, ui } from '$lib/stores.svelte';
	import { Badge, Button, Dialog, Input } from '$lib/components/ui';
	import {
		proposeThreadAssignments,
		threadPathLabel,
		type ThreadProposal
	} from '$lib/tauri/propose-threads';
	import { DEFAULT_CHAT_MODEL, isChatModel } from '$lib/tauri/chat';
	import { renderTitleHtml } from '$lib/utils/render-title';
	import { cn } from '$lib/utils/cn';
	import type { Paper, Thread } from '$lib/types';
	import {
		Check,
		FolderPlus,
		Layers,
		Loader2,
		RefreshCw,
		Sparkles
	} from 'lucide-svelte';

	interface EditableProposalRow {
		paper: Paper;
		selected: boolean;
		kind: 'existing' | 'new';
		threadId: string;
		alternativeThreadId: string | null;
		newThreadKey: string;
		reason: string;
		contextNote: string;
	}

	interface EditableNewThreadDraft {
		key: string;
		title: string;
		question: string;
		parentId: string; // '' for root thread
	}

	let loading = $state(false);
	let applying = $state(false);
	let error = $state<string | null>(null);
	let rows = $state<EditableProposalRow[]>([]);
	let newThreads = $state<Record<string, EditableNewThreadDraft>>({});
	let runToken = 0;

	const activeThreads = $derived(
		threads.items
			.filter((t) => t.status !== 'archived' && t.id !== 'inbox')
			.map((t) => ({
				thread: t,
				label: threadPathLabel(t, threads.items)
			}))
			.sort((a, b) => a.label.localeCompare(b.label))
	);

	const rootThreads = $derived(
		threads.items
			.filter((t) => t.status !== 'archived' && !t.parentId && t.id !== 'inbox')
			.sort((a, b) => a.title.localeCompare(b.title))
	);

	function targetPapersList(): Paper[] {
		const explicit = ui.threadProposalPaperIds;
		if (explicit.length > 0) {
			return explicit.map((id) => papers.get(id)).filter((p): p is Paper => !!p);
		}
		return [...papers.items.filter((p) => !p.threadId || p.threadId === 'inbox')].sort((a, b) =>
			a.addedAt > b.addedAt ? -1 : 1
		);
	}

	function labelForThread(id: string | null): string {
		if (!id) return '';
		const found = activeThreads.find((x) => x.thread.id === id);
		return found ? found.label : id;
	}

	function hydrateRows(targets: Paper[], proposals: ThreadProposal[]) {
		const byPaper = new Map(proposals.map((p) => [p.paperId, p]));
		const fallbackThreadId = activeThreads[0]?.thread.id ?? '';
		const nextNewThreads: Record<string, EditableNewThreadDraft> = {};
		const nextRows: EditableProposalRow[] = [];

		targets.forEach((paper, idx) => {
			const p = byPaper.get(paper.id);
			const key = p?.newThread?.key || `new-${idx + 1}`;
			if (p?.newThread && !nextNewThreads[key]) {
				nextNewThreads[key] = {
					key,
					title: p.newThread.title,
					question: p.newThread.question,
					parentId: p.newThread.parentId ?? ''
				};
			} else if (!nextNewThreads[key]) {
				nextNewThreads[key] = {
					key,
					title: '',
					question: '',
					parentId: ''
				};
			}

			const kind: 'existing' | 'new' =
				p?.kind === 'new' || !fallbackThreadId ? 'new' : 'existing';
			const chosenTid =
				p?.threadId && activeThreads.some((t) => t.thread.id === p.threadId)
					? p.threadId
					: fallbackThreadId;

			nextRows.push({
				paper,
				selected: true,
				kind,
				threadId: chosenTid,
				alternativeThreadId: p?.alternativeThreadId ?? null,
				newThreadKey: key,
				reason: p?.reason ?? '',
				contextNote: p?.contextNote || paper.contextNote || ''
			});
		});

		newThreads = nextNewThreads;
		rows = nextRows;
	}

	async function runProposal() {
		const targets = targetPapersList();
		if (targets.length === 0) {
			rows = [];
			error = 'No unfiled papers to analyze.';
			return;
		}
		const token = ++runToken;
		loading = true;
		error = null;
		rows = [];
		try {
			const model = isChatModel(config.value.chatModel)
				? config.value.chatModel
				: DEFAULT_CHAT_MODEL;
			const proposals = await proposeThreadAssignments({
				targetPapers: targets,
				allThreads: threads.items,
				allPapers: papers.items,
				summaryMetas: summaryMeta.items,
				model
			});
			if (token !== runToken) return;
			hydrateRows(targets, proposals);
		} catch (e) {
			if (token !== runToken) return;
			error = e instanceof Error ? e.message : String(e);
		} finally {
			if (token === runToken) loading = false;
		}
	}

	$effect(() => {
		const isOpen = ui.threadProposalOpen;
		if (isOpen) {
			untrack(() => {
				void runProposal();
			});
		} else {
			untrack(() => {
				runToken++;
				loading = false;
				applying = false;
				error = null;
				rows = [];
			});
		}
	});

	const selectedRows = $derived(rows.filter((r) => r.selected));
	const allSelected = $derived(rows.length > 0 && selectedRows.length === rows.length);

	const canApply = $derived.by(() => {
		if (loading || applying || selectedRows.length === 0) return false;
		for (const r of selectedRows) {
			if (r.kind === 'existing') {
				if (!r.threadId) return false;
			} else {
				const draft = newThreads[r.newThreadKey];
				if (!draft || !draft.title.trim()) return false;
			}
		}
		return true;
	});

	function toggleSelectAll() {
		const next = !allSelected;
		rows = rows.map((r) => ({ ...r, selected: next }));
	}

	function switchRowToNew(idx: number) {
		const row = rows[idx];
		if (!row) return;
		// Ensure this row has its own editable draft if none exists yet.
		const key = row.newThreadKey || `new-manual-${idx}`;
		if (!newThreads[key]) {
			newThreads = {
				...newThreads,
				[key]: { key, title: '', question: '', parentId: '' }
			};
		}
		rows[idx].newThreadKey = key;
		rows[idx].kind = 'new';
	}

	let lastGeneratedTs = 0;
	function freshThreadId(): string {
		lastGeneratedTs = Math.max(Date.now(), lastGeneratedTs + 1);
		return `t${lastGeneratedTs}`;
	}

	async function applySelected() {
		if (!canApply) return;
		applying = true;
		error = null;
		try {
			// Deduplicate new threads by `(parentId, lowerTitle)` so two papers given the
			// same new thread title land in ONE new thread instead of duplicates.
			const createdBySignature = new Map<string, string>();
			const now = new Date().toISOString();

			for (const r of selectedRows) {
				let destThreadId = r.threadId;
				if (r.kind === 'new') {
					const draft = newThreads[r.newThreadKey];
					const title = draft.title.trim();
					const parentId = draft.parentId || null;
					const sig = `${parentId ?? 'root'}::${title.toLowerCase()}`;

					// Also reuse an existing thread if user typed an existing title under the same parent.
					const existingMatch = threads.items.find(
						(t) =>
							t.status !== 'archived' &&
							(t.parentId ?? null) === parentId &&
							t.title.trim().toLowerCase() === title.toLowerCase()
					);
					if (existingMatch) {
						destThreadId = existingMatch.id;
					} else if (createdBySignature.has(sig)) {
						destThreadId = createdBySignature.get(sig)!;
					} else {
						const id = freshThreadId();
						const newThread: Thread = {
							id,
							title,
							question: draft.question.trim(),
							status: 'active',
							papers: [],
							createdAt: now,
							updatedAt: now,
							parentId
						};
						await threads.add(newThread);
						createdBySignature.set(sig, id);
						destThreadId = id;
					}
				}

				await papers.move(r.paper.id, destThreadId, {
					contextNote: r.contextNote.trim()
				});
			}

			ui.threadProposalOpen = false;
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
		} finally {
			applying = false;
		}
	}
</script>

<Dialog
	bind:open={ui.threadProposalOpen}
	title="Thread assignment proposals"
	description="Review, adjust, or create suggested threads before moving any papers."
	class="max-w-3xl"
>
	{#if loading}
		<div class="flex flex-col items-center justify-center gap-3 py-14 text-center">
			<Loader2 class="h-6 w-6 animate-spin text-accent" />
			<div class="text-sm font-medium">Analyzing papers against your thread hierarchy…</div>
			<div class="text-xs text-muted-foreground">
				Matching abstracts and tags to existing threads & sub-threads (nothing is moved automatically).
			</div>
		</div>
	{:else if error && rows.length === 0}
		<div class="space-y-4 py-6">
			<p class="rounded-md border border-destructive/40 bg-destructive/10 p-3 text-xs text-destructive">
				{error}
			</p>
			<div class="flex justify-end gap-2">
				<Button variant="ghost" onclick={() => (ui.threadProposalOpen = false)}>Close</Button>
				<Button variant="outline" onclick={runProposal}>
					<RefreshCw class="h-3.5 w-3.5" />
					Try again
				</Button>
			</div>
		</div>
	{:else if rows.length > 0}
		<div class="space-y-4">
			<div class="flex flex-wrap items-center justify-between gap-2 border-b border-border/60 pb-2.5 text-xs">
				<button
					type="button"
					class="inline-flex items-center gap-2 text-muted-foreground hover:text-foreground"
					onclick={toggleSelectAll}
				>
					<span
						class={cn(
							'flex h-4 w-4 items-center justify-center rounded border transition-colors',
							allSelected
								? 'border-accent bg-accent text-accent-foreground'
								: 'border-border bg-background'
						)}
					>
						{#if allSelected}<Check class="h-3 w-3" />{/if}
					</span>
					<span>
						{selectedRows.length} of {rows.length} selected
					</span>
				</button>

				<Button variant="ghost" size="sm" onclick={runProposal} disabled={applying}>
					<RefreshCw class="h-3.5 w-3.5" />
					Re-run
				</Button>
			</div>

			<div class="max-h-[58vh] space-y-3 overflow-y-auto pr-1">
				{#each rows as row, idx (row.paper.id)}
					{@const draft = newThreads[row.newThreadKey]}
					{@const sharedNewCount =
						row.kind === 'new'
							? rows.filter((r) => r.kind === 'new' && r.newThreadKey === row.newThreadKey).length
							: 0}
					<div
						class={cn(
							'rounded-lg border p-3.5 transition-colors',
							row.selected
								? 'border-border/80 bg-secondary/20'
								: 'border-border/40 bg-card/40 opacity-60'
						)}
					>
						<div class="flex items-start gap-3">
							<button
								type="button"
								class={cn(
									'mt-0.5 flex h-4 w-4 shrink-0 items-center justify-center rounded border transition-colors',
									row.selected
										? 'border-accent bg-accent text-accent-foreground'
										: 'border-border bg-background'
								)}
								onclick={() => (row.selected = !row.selected)}
								aria-label={row.selected ? 'Unselect paper' : 'Select paper'}
							>
								{#if row.selected}<Check class="h-3 w-3" />{/if}
							</button>

							<div class="min-w-0 flex-1 space-y-2.5">
								<div>
									<div class="flex flex-wrap items-center gap-2">
										<span class="font-mono text-[10px] text-muted-foreground">
											{row.paper.arxivId}
										</span>
										{#if row.kind === 'new'}
											<Badge variant="outline" class="border-accent/50 text-[10px] text-accent">
												New thread
											</Badge>
										{/if}
									</div>
									<div class="mt-0.5 text-sm font-medium leading-snug">
										{@html renderTitleHtml(row.paper.title)}
									</div>
									{#if row.reason}
										<p class="mt-1 text-xs text-muted-foreground">{row.reason}</p>
									{/if}
								</div>

								<!-- Mode toggle + Destination picker -->
								<div class="space-y-2 rounded-md border border-border/60 bg-background/70 p-2.5">
									<div class="flex flex-wrap items-center gap-1.5">
										<button
											type="button"
											class={cn(
												'inline-flex items-center gap-1 rounded px-2 py-1 text-[11px] font-medium transition-colors',
												row.kind === 'existing'
													? 'bg-secondary text-foreground'
													: 'text-muted-foreground hover:text-foreground'
											)}
											disabled={activeThreads.length === 0}
											onclick={() => (row.kind = 'existing')}
										>
											<Layers class="h-3 w-3" />
											Existing thread
										</button>
										<button
											type="button"
											class={cn(
												'inline-flex items-center gap-1 rounded px-2 py-1 text-[11px] font-medium transition-colors',
												row.kind === 'new'
													? 'bg-secondary text-foreground'
													: 'text-muted-foreground hover:text-foreground'
											)}
											onclick={() => switchRowToNew(idx)}
										>
											<FolderPlus class="h-3 w-3" />
											New thread
										</button>

										{#if row.kind === 'existing' && row.alternativeThreadId && row.alternativeThreadId !== row.threadId}
											<button
												type="button"
												class="ml-auto inline-flex items-center gap-1 truncate rounded border border-border/60 px-2 py-0.5 text-[10px] text-muted-foreground transition-colors hover:border-border hover:bg-secondary/50 hover:text-foreground"
												title="Switch to 2nd suggested thread"
												onclick={() => {
													const prev = row.threadId;
													row.threadId = row.alternativeThreadId!;
													row.alternativeThreadId = prev;
												}}
											>
												Alt: {labelForThread(row.alternativeThreadId)}
											</button>
										{/if}
									</div>

									{#if row.kind === 'existing'}
										<select
											class="h-8 w-full rounded-md border border-input bg-background px-2.5 text-xs"
											bind:value={row.threadId}
										>
											{#each activeThreads as opt (opt.thread.id)}
												<option value={opt.thread.id}>
													{opt.label} ({opt.thread.papers.length})
												</option>
											{/each}
										</select>
									{:else if draft}
										<div class="grid gap-2 sm:grid-cols-2">
											<div>
												<label
													for={`nt-title-${row.paper.id}`}
													class="block text-[10px] text-muted-foreground"
												>
													New thread title
													{#if sharedNewCount > 1}
														<span class="text-accent">(shared by {sharedNewCount} papers)</span>
													{/if}
												</label>
												<Input
													id={`nt-title-${row.paper.id}`}
													bind:value={draft.title}
													placeholder="e.g. Tactile Teleoperation"
													class="mt-0.5 h-8 text-xs"
												/>
											</div>
											<div>
												<label
													for={`nt-parent-${row.paper.id}`}
													class="block text-[10px] text-muted-foreground"
												>
													Parent thread (optional)
												</label>
												<select
													id={`nt-parent-${row.paper.id}`}
													class="mt-0.5 h-8 w-full rounded-md border border-input bg-background px-2 text-xs"
													bind:value={draft.parentId}
												>
													<option value="">(Top-level root thread)</option>
													{#each rootThreads as rt (rt.id)}
														<option value={rt.id}>Sub-thread of {rt.title}</option>
													{/each}
												</select>
											</div>
											<div class="sm:col-span-2">
												<label
													for={`nt-q-${row.paper.id}`}
													class="block text-[10px] text-muted-foreground"
												>
													Guiding question (optional)
												</label>
												<Input
													id={`nt-q-${row.paper.id}`}
													bind:value={draft.question}
													placeholder="What question does this thread investigate?"
													class="mt-0.5 h-8 text-xs"
												/>
											</div>
										</div>
									{/if}
								</div>

								<div>
									<Input
										bind:value={row.contextNote}
										placeholder="Optional context note in thread…"
										class="h-7 text-xs text-muted-foreground focus:text-foreground"
									/>
								</div>
							</div>
						</div>
					</div>
				{/each}
			</div>

			{#if error}
				<p class="text-xs text-destructive">{error}</p>
			{/if}

			<div class="flex items-center justify-between gap-2 border-t border-border/60 pt-3">
				<span class="text-xs text-muted-foreground">
					Unchecked papers remain untouched in your Inbox.
				</span>
				<div class="flex items-center gap-2">
					<Button
						variant="ghost"
						onclick={() => (ui.threadProposalOpen = false)}
						disabled={applying}
					>
						Cancel
					</Button>
					<Button onclick={applySelected} disabled={!canApply}>
						{#if applying}
							<Loader2 class="h-4 w-4 animate-spin" />
						{:else}
							<Sparkles class="h-4 w-4" />
						{/if}
						Apply selected ({selectedRows.length})
					</Button>
				</div>
			</div>
		</div>
	{/if}
</Dialog>
