<script lang="ts">
	import { Button, Card, Input } from '$lib/components/ui';
	import { config } from '$lib/stores.svelte';
	import { isS3Configured } from '$lib/types';
	import { airdropFile, createIosShortcut } from '$lib/tauri/ios-shortcut';
	import { openExternal, revealInFinder } from '$lib/tauri/shell';
	import { FolderOpen, Loader2, Share, Smartphone } from 'lucide-svelte';

	const PREFIX = '_reos/incoming/';
	const KEYS_PAGE = 'https://secure.backblaze.com/app_keys.htm';

	const s3 = $derived(config.value.s3);
	const usesB2 = $derived(
		isS3Configured(s3) && /\.backblazeb2\.com\/?$/i.test(s3?.endpoint.trim() ?? '')
	);

	let keyId = $state('');
	let key = $state('');
	let creating = $state(false);
	let path = $state<string | null>(null);
	let error = $state<string | null>(null);

	async function create() {
		creating = true;
		error = null;
		path = null;
		try {
			path = await createIosShortcut(keyId, key);
			keyId = '';
			key = '';
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
		} finally {
			creating = false;
		}
	}

	async function run(action: (path: string) => Promise<void>) {
		if (!path) return;
		error = null;
		try {
			await action(path);
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
		}
	}
</script>

{#snippet code(text: string)}
	<code class="select-text rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">{text}</code>
{/snippet}

<Card class="p-6">
	<h2 class="text-sm font-semibold">Save from iPhone</h2>
	<p class="mt-1 text-xs text-muted-foreground">
		Create a Shortcut that saves the page you're reading in Safari. The link shows up in the
		Inbox on this Mac, where you can import, open or delete it.
	</p>

	{#if !usesB2}
		<p class="mt-3 text-xs text-muted-foreground">
			This needs your library to be stored in Backblaze B2.
		</p>
	{:else}
		<h3 class="mt-4 text-xs font-semibold">1. Create a key for the Shortcut</h3>
		<p class="mt-1 text-xs text-muted-foreground">
			The key is readable by anyone who gets the Shortcut, so make a separate one that can't reach
			your papers. On Backblaze's
			<button type="button" class="underline" onclick={() => openExternal(KEYS_PAGE)}>
				Application Keys page
			</button>, add a key with:
		</p>
		<ul class="mt-1.5 list-disc space-y-1 pl-5 text-xs text-muted-foreground">
			<li>Bucket: only {@render code(s3?.bucket ?? '')}</li>
			<li>Access: Read and Write</li>
			<li>File name prefix: {@render code(PREFIX)}</li>
			<li>No expiration</li>
		</ul>

		<h3 class="mt-4 text-xs font-semibold">2. Create the Shortcut</h3>
		<div class="mt-2 grid gap-3 sm:grid-cols-2">
			<div>
				<label for="shortcut-key-id" class="block text-xs font-medium">Key ID</label>
				<Input id="shortcut-key-id" bind:value={keyId} class="mt-1 font-mono text-xs" />
			</div>
			<div>
				<label for="shortcut-key" class="block text-xs font-medium">Application key</label>
				<Input
					id="shortcut-key"
					type="password"
					bind:value={key}
					class="mt-1 font-mono text-xs"
				/>
			</div>
		</div>
		<div class="mt-3">
			<Button onclick={create} disabled={creating || !keyId.trim() || !key.trim()}>
				{#if creating}
					<Loader2 class="h-4 w-4 animate-spin" />
					Testing the key…
				{:else}
					<Smartphone class="h-4 w-4" />
					Create Shortcut
				{/if}
			</Button>
		</div>

		{#if path}
			<h3 class="mt-4 text-xs font-semibold">3. Send it to your iPhone</h3>
			<p class="mt-1 text-xs text-muted-foreground">
				The key works. AirDrop the Shortcut and tap Add Shortcut on the iPhone. Then, in Safari, tap
				Share → Save to ReOS. The first time, allow it to connect to Backblaze.
			</p>
			<div class="mt-2 flex flex-wrap gap-2">
				<Button variant="outline" onclick={() => run(airdropFile)}>
					<Share class="h-4 w-4" />
					AirDrop
				</Button>
				<Button variant="outline" onclick={() => run(revealInFinder)}>
					<FolderOpen class="h-4 w-4" />
					Show in Finder
				</Button>
			</div>
		{/if}
	{/if}

	{#if error}
		<p class="mt-3 select-text text-xs text-destructive">{error}</p>
	{/if}
</Card>
