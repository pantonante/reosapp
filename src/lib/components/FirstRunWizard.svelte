<script lang="ts">
	import { Button, Card, Input } from '$lib/components/ui';
	import { config } from '$lib/stores.svelte';
	import { rebuildCache } from '$lib/tauri/rebuild';
	import { ensureRootLayout } from '$lib/tauri/fs';
	import { refreshS3Index, testS3Connection } from '$lib/storage';
	import { open as openDialog } from '@tauri-apps/plugin-dialog';
	import { homeDir, join } from '@tauri-apps/api/path';
	import { Cloud, FolderOpen, HardDrive, Loader2 } from 'lucide-svelte';
	import { cn } from '$lib/utils/cn';

	let mode = $state<'s3' | 'local'>('s3');
	let endpoint = $state('');
	let bucket = $state('');
	let accessKeyId = $state('');
	let secretAccessKey = $state('');

	let pickedPath = $state<string>('');
	let busy = $state(false);
	let error = $state<string | null>(null);

	async function suggestDefault() {
		try {
			const home = await homeDir();
			pickedPath = await join(home, 'Documents', 'reos');
		} catch {
			pickedPath = '';
		}
	}

	async function pickFolder() {
		try {
			const result = await openDialog({
				directory: true,
				multiple: false,
				title: 'Choose your papers folder'
			});
			if (typeof result === 'string') pickedPath = result;
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
		}
	}

	const canContinue = $derived(
		mode === 's3'
			? !!(endpoint.trim() && bucket.trim() && accessKeyId.trim() && secretAccessKey.trim())
			: !!pickedPath.trim()
	);

	async function finish() {
		busy = true;
		error = null;
		try {
			if (mode === 's3') {
				const s3 = {
					enabled: true,
					endpoint: endpoint.trim(),
					region: '',
					bucket: bucket.trim(),
					accessKeyId: accessKeyId.trim(),
					secretAccessKey: secretAccessKey.trim(),
					maxCacheMb: 250
				};
				await testS3Connection(s3);
				await config.update({ papersDir: null, s3 });
				await refreshS3Index(true);
			} else {
				await config.update({ papersDir: pickedPath.trim() });
			}
			await ensureRootLayout();
			await rebuildCache();
			window.location.reload();
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
			busy = false;
		}
	}

	$effect(() => {
		void suggestDefault();
	});
</script>

<div class="flex min-h-screen w-full items-center justify-center p-12">
	<Card class="w-full max-w-xl p-8">
		<h1 class="font-mono text-2xl font-light tracking-tight">
			<span class="text-accent">Re:</span>OS
		</h1>
		<p class="mt-1 text-sm text-muted-foreground">First-run setup</p>

		<div class="mt-6 grid grid-cols-2 gap-2">
			<button
				type="button"
				class={cn(
					'flex items-center gap-2 rounded-[10px] border p-3 text-left text-xs transition-colors',
					mode === 's3'
						? 'border-border bg-secondary font-medium'
						: 'border-border/60 text-muted-foreground hover:border-border'
				)}
				onclick={() => (mode = 's3')}
			>
				<Cloud class="h-4 w-4 shrink-0" />
				<span>Backblaze B2 / S3</span>
			</button>
			<button
				type="button"
				class={cn(
					'flex items-center gap-2 rounded-[10px] border p-3 text-left text-xs transition-colors',
					mode === 'local'
						? 'border-border bg-secondary font-medium'
						: 'border-border/60 text-muted-foreground hover:border-border'
				)}
				onclick={() => (mode = 'local')}
			>
				<HardDrive class="h-4 w-4 shrink-0" />
				<span>Local folder</span>
			</button>
		</div>

		<div class="mt-6 space-y-4">
			{#if mode === 's3'}
				<p class="text-xs text-muted-foreground">
					Connect your Backblaze B2 (or S3-compatible) bucket. Papers stream on demand into a
					self-cleaning local cache at
					<code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">~/.reos/cache</code>.
				</p>
				<div class="grid gap-3 sm:grid-cols-2">
					<div>
						<label for="wiz-endpoint" class="text-xs font-medium">S3 Endpoint</label>
						<Input
							id="wiz-endpoint"
							bind:value={endpoint}
							placeholder="s3.us-west-004.backblazeb2.com"
							class="mt-1 font-mono text-xs"
						/>
					</div>
					<div>
						<label for="wiz-bucket" class="text-xs font-medium">Bucket Name</label>
						<Input
							id="wiz-bucket"
							bind:value={bucket}
							placeholder="reos-papers"
							class="mt-1 font-mono text-xs"
						/>
					</div>
					<div>
						<label for="wiz-key" class="text-xs font-medium">Key ID</label>
						<Input
							id="wiz-key"
							bind:value={accessKeyId}
							placeholder="004..."
							class="mt-1 font-mono text-xs"
						/>
					</div>
					<div>
						<label for="wiz-secret" class="text-xs font-medium">Application Key</label>
						<Input
							id="wiz-secret"
							type="password"
							bind:value={secretAccessKey}
							placeholder="K004..."
							class="mt-1 font-mono text-xs"
						/>
					</div>
				</div>
			{:else}
				<div>
					<label for="papers-folder" class="text-sm font-medium">Papers folder</label>
					<p class="mt-1 text-xs text-muted-foreground">
						Where Re:OS stores your library on disk. Pick an empty folder, or one that
						already contains a Re:OS layout.
					</p>
					<div class="mt-3 flex gap-2">
						<Input
							id="papers-folder"
							bind:value={pickedPath}
							placeholder="/Users/you/Documents/reos"
							class="font-mono text-xs"
						/>
						<Button variant="outline" onclick={pickFolder}>
							<FolderOpen class="h-4 w-4" />
							Browse
						</Button>
					</div>
				</div>
			{/if}

			{#if error}
				<p class="text-sm text-destructive">{error}</p>
			{/if}

			<div class="flex justify-end gap-2 pt-2">
				<Button onclick={finish} disabled={busy || !canContinue}>
					{#if busy}
						<Loader2 class="h-4 w-4 animate-spin" />
					{/if}
					Continue
				</Button>
			</div>
		</div>
	</Card>
</div>
