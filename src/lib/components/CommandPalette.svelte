<script lang="ts">
	import { Command, Dialog as DialogPrimitive } from 'bits-ui';
	import { goto } from '$app/navigation';
	import { ui } from '$lib/stores.svelte';
	import { rebuildCache } from '$lib/tauri/rebuild';
	import { generateAllMissingSummaries } from '$lib/summary-bulk.svelte';
	import {
		Inbox,
		Library,
		Layers,
		Archive,
		Plus,
		RefreshCw,
		Settings,
		FolderPlus,
		Sparkles,
		ListTodo
	} from 'lucide-svelte';

	let value = $state('');

	function close() {
		ui.commandPaletteOpen = false;
		value = '';
	}

	function run(fn: () => unknown) {
		close();
		void fn();
	}

	const navActions = [
		{ label: 'Inbox', icon: Inbox, run: () => goto('/') },
		{ label: 'Threads', icon: Layers, run: () => goto('/threads') },
		{ label: 'Queue', icon: ListTodo, run: () => goto('/queue') },
		{ label: 'Library', icon: Library, run: () => goto('/library') },
		{ label: 'Archive', icon: Archive, run: () => goto('/archive') },
		{ label: 'Settings', icon: Settings, run: () => goto('/settings') }
	];

	const commandActions = [
		{ label: 'Add paper', icon: Plus, run: () => (ui.addPaperOpen = true) },
		{ label: 'New thread', icon: FolderPlus, run: () => (ui.newThreadOpen = true) },
		{
			label: 'Suggest threads for Inbox',
			icon: Sparkles,
			run: () => ui.openThreadProposal([])
		},
		{
			label: 'Generate missing summaries',
			icon: Sparkles,
			run: () => {
				ui.bulkSummaryOpen = true;
				void generateAllMissingSummaries();
			}
		},
		{ label: 'Rebuild cache', icon: RefreshCw, run: () => rebuildCache() }
	];

	function handleKey(e: KeyboardEvent) {
		if ((e.metaKey || e.ctrlKey) && e.key === 'k') {
			e.preventDefault();
			const next = !ui.commandPaletteOpen;
			ui.commandPaletteOpen = next;
			if (next) ui.quickOpenOpen = false;
		}
	}
</script>

<svelte:window onkeydown={handleKey} />

<DialogPrimitive.Root bind:open={ui.commandPaletteOpen}>
	<DialogPrimitive.Portal>
		<DialogPrimitive.Overlay class="fixed inset-0 z-40 bg-black/70 backdrop-blur-xs" />
		<DialogPrimitive.Content
			class="panel fixed left-1/2 top-[20vh] z-50 w-full max-w-xl -translate-x-1/2 overflow-hidden"
		>
			<Command.Root label="Command palette" class="w-full">
				<Command.Input autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false"
					bind:value
					placeholder="Search commands…"
					class="w-full border-0 border-b border-border/60 bg-transparent px-4 py-3 text-sm focus:outline-hidden"
				/>
				<Command.List class="max-h-80 overflow-y-auto p-1">
					<Command.Empty class="px-4 py-8 text-center text-sm text-muted-foreground">
						No results.
					</Command.Empty>

					<Command.Group>
						<Command.GroupHeading class="px-2 py-1 text-[10px] uppercase tracking-wider text-muted-foreground">
							Navigate
						</Command.GroupHeading>
						<Command.GroupItems>
							{#each navActions as action (action.label)}
								{@const Icon = action.icon}
								<Command.Item
									value={`nav:${action.label}`}
									onSelect={() => run(action.run)}
									class="flex cursor-pointer items-center gap-2 rounded-[8px] px-2 py-1.5 text-sm text-foreground data-selected:bg-secondary data-selected:text-foreground"
								>
									<Icon class="h-3.5 w-3.5" />
									{action.label}
								</Command.Item>
							{/each}
						</Command.GroupItems>
					</Command.Group>

					<Command.Group>
						<Command.GroupHeading class="mt-1 px-2 py-1 text-[10px] uppercase tracking-wider text-muted-foreground">
							Commands
						</Command.GroupHeading>
						<Command.GroupItems>
							{#each commandActions as action (action.label)}
								{@const Icon = action.icon}
								<Command.Item
									value={`cmd:${action.label}`}
									onSelect={() => run(action.run)}
									class="flex cursor-pointer items-center gap-2 rounded-[8px] px-2 py-1.5 text-sm text-foreground data-selected:bg-secondary data-selected:text-foreground"
								>
									<Icon class="h-3.5 w-3.5" />
									{action.label}
								</Command.Item>
							{/each}
						</Command.GroupItems>
					</Command.Group>

				</Command.List>
			</Command.Root>
		</DialogPrimitive.Content>
	</DialogPrimitive.Portal>
</DialogPrimitive.Root>
