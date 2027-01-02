<script lang="ts">
	import { Button, Card, Input } from '$lib/components/ui';
	import IphoneShortcutCard from '$lib/components/IphoneShortcutCard.svelte';
	import { config, papers, summaryMeta, threads } from '$lib/stores.svelte';
	import { rebuildCache, type RebuildResult } from '$lib/tauri/rebuild';
	import { db } from '$lib/tauri/db';
	import { INBOX_SLUG, ensureRootLayout, readPaperSummary } from '$lib/tauri/fs';
	import { parseSummaryFrontmatter, isMetaEmpty } from '$lib/summary-meta';
	import {
		cleanS3Cache,
		getS3CacheStats,
		refreshS3Index,
		testS3Connection,
		type S3CacheStats
	} from '$lib/storage';
	import { isS3Configured, type S3Config } from '$lib/types';
	import { open as openDialog } from '@tauri-apps/plugin-dialog';
	import {
		FolderOpen,
		RefreshCw,
		Loader2,
		Tags,
		Check,
		Cloud,
		Trash2,
		Eye,
		EyeOff,
		HardDrive
	} from 'lucide-svelte';
	import { onMount } from 'svelte';
	import { theme, THEMES, type Theme } from '$lib/theme.svelte';
	import { cn } from '$lib/utils/cn';
	import { APP_VERSION } from '$lib/version';
	import { CHAT_MODELS, DEFAULT_CHAT_MODEL, isChatModel } from '$lib/tauri/chat';

	type StorageTab = 'local' | 's3';
	const CACHE_BUDGET_OPTIONS = [50, 100, 250, 500, 1024];

	const chatModel = $derived(
		isChatModel(config.value.chatModel) ? config.value.chatModel : DEFAULT_CHAT_MODEL
	);
	const s3Active = $derived(isS3Configured(config.value.s3));

	// Selected tab in the Storage switch ('local' vs 's3'). Defaults to whichever backend is active.
	let selectedBackend = $state<StorageTab>('local');
	let switchingBackend = $state(false);

	let rebuilding = $state(false);
	let lastResult = $state<RebuildResult | null>(null);
	let builtAt = $state<string | null>(null);
	let error = $state<string | null>(null);

	let reindexing = $state(false);
	let reindexResult = $state<{ scanned: number; indexed: number; cleared: number } | null>(null);
	let reindexError = $state<string | null>(null);

	// --- S3 / Backblaze B2 state ---
	let s3Endpoint = $state('');
	let s3Region = $state('');
	let s3Bucket = $state('');
	let s3AccessKeyId = $state('');
	let s3SecretAccessKey = $state('');
	let s3HasKeychainSecret = $state(false);
	let s3KeychainAccount = $state('');
	let s3MaxCacheMb = $state(250);
	let showSecret = $state(false);

	let testingS3 = $state(false);
	let testMessage = $state<{ ok: boolean; text: string } | null>(null);
	let savingS3 = $state(false);

	let cacheStats = $state<S3CacheStats | null>(null);
	let cleaningCache = $state(false);
	let cleanMessage = $state<string | null>(null);

	function syncFormFromConfig() {
		selectedBackend = isS3Configured(config.value.s3) ? 's3' : 'local';
		const s3 = config.value.s3;
		if (s3) {
			s3Endpoint = s3.endpoint ?? '';
			s3Region = s3.region ?? '';
			s3Bucket = s3.bucket ?? '';
			s3AccessKeyId = s3.accessKeyId ?? '';
			s3SecretAccessKey = '';
			s3HasKeychainSecret = !!s3.hasSecret;
			s3KeychainAccount = s3.hasSecret ? (s3.accessKeyId ?? '') : '';
			s3MaxCacheMb = s3.maxCacheMb ?? 250;
		}
	}

	const hasUsableSecret = $derived(
		!!s3SecretAccessKey.trim() ||
			(s3HasKeychainSecret && s3AccessKeyId.trim() === s3KeychainAccount)
	);

	function draftS3Config(enabled: boolean): S3Config {
		return {
			enabled,
			endpoint: s3Endpoint.trim(),
			region: s3Region.trim(),
			bucket: s3Bucket.trim(),
			accessKeyId: s3AccessKeyId.trim(),
			secretAccessKey: s3SecretAccessKey.trim(),
			hasSecret: hasUsableSecret,
			maxCacheMb: s3MaxCacheMb
		};
	}

	const canSubmitS3 = $derived(
		!!(
			s3Endpoint.trim() &&
			s3Bucket.trim() &&
			s3AccessKeyId.trim() &&
			hasUsableSecret
		)
	);

	function formatBytes(bytes: number): string {
		if (bytes < 1024) return `${bytes} B`;
		if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
		if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
		return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
	}

	async function refreshCacheStats() {
		try {
			cacheStats = await getS3CacheStats();
		} catch {
			// ignore when not initialized yet
		}
	}

	onMount(async () => {
		syncFormFromConfig();
		builtAt = await db.getMeta('builtAt');
		await refreshCacheStats();
	});

	async function selectBackendTab(tab: StorageTab) {
		selectedBackend = tab;
		testMessage = null;
		if (tab === 'local' && s3Active && config.value.papersDir) {
			// Switch back to the remembered local/Google Drive folder immediately.
			switchingBackend = true;
			try {
				const disabledS3 = config.value.s3
					? { ...config.value.s3, enabled: false }
					: draftS3Config(false);
				await config.update({ s3: disabledS3 });
				lastResult = await rebuildCache();
				builtAt = await db.getMeta('builtAt');
				await Promise.all([papers.reload(), threads.reload(), summaryMeta.reload()]);
			} catch (e) {
				error = e instanceof Error ? e.message : String(e);
			} finally {
				switchingBackend = false;
			}
		} else if (tab === 's3') {
			await refreshCacheStats();
			// If S3 credentials were already saved earlier and user toggles back to S3, re-enable automatically.
			if (!s3Active && canSubmitS3 && config.value.s3?.bucket) {
				await doSaveAndConnectS3();
			}
		}
	}

	async function pickFolder() {
		const result = await openDialog({
			directory: true,
			multiple: false,
			title: 'Choose your papers folder'
		});
		if (typeof result === 'string') await setPapersDir(result);
	}

	// PDF paths are stored relative to this folder, so reloading/rebuilding points
	// at the new location (works for plain folders and Google Drive mounts alike).
	async function setPapersDir(dir: string | null) {
		if (dir === config.value.papersDir && !s3Active) return;
		switchingBackend = true;
		error = null;
		try {
			const disabledS3 = config.value.s3 ? { ...config.value.s3, enabled: false } : null;
			await config.update({ papersDir: dir, ...(disabledS3 ? { s3: disabledS3 } : {}) });
			if (dir) {
				lastResult = await rebuildCache();
				builtAt = await db.getMeta('builtAt');
				await Promise.all([papers.reload(), threads.reload(), summaryMeta.reload()]);
			}
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
		} finally {
			switchingBackend = false;
		}
	}

	async function doTestS3() {
		testingS3 = true;
		testMessage = null;
		try {
			const res = await testS3Connection(draftS3Config(true));
			testMessage = {
				ok: true,
				text: `Connected to ${res.bucket} at ${res.endpoint} (${res.sampleObjects > 0 ? 'existing objects found' : 'bucket is empty & ready'}).`
			};
		} catch (e) {
			testMessage = {
				ok: false,
				text: e instanceof Error ? e.message : String(e)
			};
		} finally {
			testingS3 = false;
		}
	}

	async function doSaveAndConnectS3() {
		savingS3 = true;
		testMessage = null;
		try {
			const nextS3 = draftS3Config(true);
			await testS3Connection(nextS3);
			// Keep `papersDir` preserved in config so toggling back to Local folder is 1 click.
			await config.update({ s3: nextS3 });
			await config.load();
			syncFormFromConfig();
			await refreshS3Index(true);
			await ensureRootLayout();
			lastResult = await rebuildCache();
			builtAt = await db.getMeta('builtAt');
			await Promise.all([papers.reload(), threads.reload(), summaryMeta.reload()]);
			await refreshCacheStats();
			selectedBackend = 's3';
			testMessage = {
				ok: true,
				text: `Using S3 bucket "${nextS3.bucket}" (${lastResult.papers} papers in ${lastResult.threads} threads).`
			};
		} catch (e) {
			testMessage = {
				ok: false,
				text: e instanceof Error ? e.message : String(e)
			};
		} finally {
			savingS3 = false;
		}
	}

	async function setCacheBudget(mb: number) {
		s3MaxCacheMb = mb;
		cleanMessage = null;
		if (config.value.s3) {
			await config.update({ s3: { ...config.value.s3, maxCacheMb: mb } });
		}
		const cleaned = await cleanS3Cache(mb);
		await refreshCacheStats();
		if (cleaned.removedFiles > 0) {
			cleanMessage = `Trimmed ${cleaned.removedFiles} cached file(s) (${formatBytes(cleaned.freedBytes)} freed).`;
		}
	}

	async function doCleanCacheNow() {
		cleaningCache = true;
		cleanMessage = null;
		try {
			const res = await cleanS3Cache(0);
			await refreshCacheStats();
			cleanMessage =
				res.removedFiles > 0
					? `Cleaned ${res.removedFiles} cached file(s), freeing ${formatBytes(res.freedBytes)}.`
					: 'Cache is already clean.';
		} catch (e) {
			cleanMessage = e instanceof Error ? e.message : String(e);
		} finally {
			cleaningCache = false;
		}
	}

	async function doRebuild() {
		rebuilding = true;
		error = null;
		try {
			if (s3Active) await refreshS3Index(true);
			lastResult = await rebuildCache();
			builtAt = await db.getMeta('builtAt');
			await papers.reload();
			await threads.reload();
			await summaryMeta.reload();
			await refreshCacheStats();
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
		} finally {
			rebuilding = false;
		}
	}

	async function doReindexSummaryMeta() {
		reindexing = true;
		reindexError = null;
		reindexResult = null;
		let scanned = 0;
		let indexed = 0;
		let cleared = 0;
		try {
			const now = new Date().toISOString();
			for (const p of papers.items) {
				scanned++;
				const text = await readPaperSummary(p.threadId ?? INBOX_SLUG, p.arxivId);
				if (!text) {
					if (summaryMeta.has(p.id)) {
						await summaryMeta.remove(p.id);
						cleared++;
					}
					continue;
				}
				const { meta } = parseSummaryFrontmatter(text);
				if (isMetaEmpty(meta)) {
					if (summaryMeta.has(p.id)) {
						await summaryMeta.remove(p.id);
						cleared++;
					}
					continue;
				}
				await summaryMeta.set({
					paperId: p.id,
					topics: meta!.topics,
					domains: meta!.domains,
					keywords: meta!.keywords,
					updatedAt: now
				});
				indexed++;
			}
			reindexResult = { scanned, indexed, cleared };
			await refreshCacheStats();
		} catch (e) {
			reindexError = e instanceof Error ? e.message : String(e);
		} finally {
			reindexing = false;
		}
	}
</script>

<div class="mx-auto max-w-3xl space-y-6 p-4 sm:p-8">
	<header>
		<h1 class="font-mono text-2xl font-light tracking-tight">Settings</h1>
		<p class="mt-1 text-sm text-muted-foreground">App configuration and cache management.</p>
	</header>

	<Card class="p-6">
		<div class="flex items-center justify-between gap-2">
			<div>
				<h2 class="text-sm font-semibold">Library storage</h2>
				<p class="mt-1 text-xs text-muted-foreground">
					Choose where your papers live: a local folder (including Google Drive) or an S3-compatible
					bucket (Backblaze B2, Cloudflare R2, S3).
				</p>
			</div>
			{#if switchingBackend}
				<Loader2 class="h-4 w-4 animate-spin text-muted-foreground" />
			{/if}
		</div>

		<!-- Storage Backend Switch -->
		<div
			class="mt-3 grid gap-2 sm:grid-cols-2"
			role="radiogroup"
			aria-label="Library storage backend"
		>
			<button
				type="button"
				role="radio"
				aria-checked={selectedBackend === 'local'}
				disabled={switchingBackend}
				class={cn(
					'flex items-center gap-3 rounded-[10px] border p-3 text-left transition-colors',
					selectedBackend === 'local'
						? 'border-border bg-secondary'
						: 'border-border/60 hover:border-border hover:bg-secondary/40'
				)}
				onclick={() => selectBackendTab('local')}
			>
				<HardDrive class="h-4 w-4 shrink-0 text-muted-foreground" />
				<span class="min-w-0 flex-1">
					<span class="flex items-center gap-2 text-sm font-medium">
						Local folder
						{#if !s3Active && config.value.papersDir}
							<span class="rounded-full bg-emerald-500/15 px-1.5 py-0.5 font-mono text-[10px] text-emerald-500">
								Active
							</span>
						{/if}
					</span>
					<span class="block text-[11px] text-muted-foreground">
						Disk folder, Google Drive, or iCloud Drive.
					</span>
				</span>
				{#if selectedBackend === 'local'}
					<Check class="h-4 w-4 text-foreground" />
				{/if}
			</button>

			<button
				type="button"
				role="radio"
				aria-checked={selectedBackend === 's3'}
				disabled={switchingBackend}
				class={cn(
					'flex items-center gap-3 rounded-[10px] border p-3 text-left transition-colors',
					selectedBackend === 's3'
						? 'border-border bg-secondary'
						: 'border-border/60 hover:border-border hover:bg-secondary/40'
				)}
				onclick={() => selectBackendTab('s3')}
			>
				<Cloud class="h-4 w-4 shrink-0 text-muted-foreground" />
				<span class="min-w-0 flex-1">
					<span class="flex items-center gap-2 text-sm font-medium">
						S3 bucket
						{#if s3Active}
							<span class="rounded-full bg-emerald-500/15 px-1.5 py-0.5 font-mono text-[10px] text-emerald-500">
								Active
							</span>
						{/if}
					</span>
					<span class="block text-[11px] text-muted-foreground">
						Backblaze B2, R2, or S3 with bounded local cache.
					</span>
				</span>
				{#if selectedBackend === 's3'}
					<Check class="h-4 w-4 text-foreground" />
				{/if}
			</button>
		</div>

		{#if selectedBackend === 'local'}
			<!-- Local / Google Drive folder configuration -->
			<div class="mt-4 border-t border-border/60 pt-4">
				<label for="local-papers-dir" class="block text-xs font-medium">Papers folder</label>
				<p class="mt-0.5 text-xs text-muted-foreground">
					Point at any folder on your Mac, including a mounted Google Drive folder.
				</p>
				<div class="mt-2.5 flex flex-wrap gap-2">
					<Input
						id="local-papers-dir"
						value={config.value.papersDir ?? ''}
						onchange={(e: Event) =>
							setPapersDir((e.target as HTMLInputElement).value.trim() || null)}
						placeholder="/Users/you/Documents/reos"
						class="min-w-0 flex-1 font-mono text-xs"
					/>
					<Button variant="outline" onclick={pickFolder} disabled={switchingBackend}>
						<FolderOpen class="h-4 w-4" />
						Browse
					</Button>
				</div>
				{#if s3Active && config.value.papersDir}
					<div class="mt-3">
						<Button
							onclick={() => setPapersDir(config.value.papersDir)}
							disabled={switchingBackend}
						>
							Use this local folder
						</Button>
					</div>
				{/if}
			</div>
		{:else}
			<!-- S3 / Backblaze B2 sync settings -->
			<div class="mt-4 space-y-4 border-t border-border/60 pt-4">
				<div class="grid gap-3 sm:grid-cols-2">
					<div>
						<label for="s3-endpoint" class="block text-xs font-medium">S3 Endpoint</label>
						<Input
							id="s3-endpoint"
							bind:value={s3Endpoint}
							placeholder="s3.us-west-004.backblazeb2.com"
							class="mt-1 font-mono text-xs"
						/>
					</div>
					<div>
						<label for="s3-bucket" class="block text-xs font-medium">Bucket Name</label>
						<Input
							id="s3-bucket"
							bind:value={s3Bucket}
							placeholder="reos-papers"
							class="mt-1 font-mono text-xs"
						/>
					</div>
					<div>
						<label for="s3-key-id" class="block text-xs font-medium">Key ID (Access Key)</label>
						<Input
							id="s3-key-id"
							bind:value={s3AccessKeyId}
							placeholder="004..."
							class="mt-1 font-mono text-xs"
						/>
					</div>
					<div>
						<label for="s3-secret" class="block text-xs font-medium">
							Application Key (stored in macOS Keychain)
						</label>
						<div class="mt-1 flex gap-1.5">
							<Input
								id="s3-secret"
								type={showSecret ? 'text' : 'password'}
								bind:value={s3SecretAccessKey}
								placeholder={s3HasKeychainSecret && s3AccessKeyId.trim() === s3KeychainAccount
									? 'Saved in macOS Keychain (leave blank to keep)'
									: 'K004...'}
								class="min-w-0 flex-1 font-mono text-xs"
							/>
							<Button
								variant="outline"
								onclick={() => (showSecret = !showSecret)}
								title={showSecret ? 'Hide secret key' : 'Show secret key'}
							>
								{#if showSecret}
									<EyeOff class="h-4 w-4" />
								{:else}
									<Eye class="h-4 w-4" />
								{/if}
							</Button>
						</div>
					</div>
				</div>

				<div class="flex flex-wrap items-center gap-2">
					<Button
						variant="outline"
						onclick={doTestS3}
						disabled={!canSubmitS3 || testingS3}
					>
						{#if testingS3}
							<Loader2 class="h-4 w-4 animate-spin" />
						{/if}
						Test connection
					</Button>
					<Button
						onclick={doSaveAndConnectS3}
						disabled={!canSubmitS3 || savingS3}
					>
						{#if savingS3}
							<Loader2 class="h-4 w-4 animate-spin" />
						{:else}
							<Cloud class="h-4 w-4" />
						{/if}
						{s3Active ? 'Save S3 settings' : 'Save & use S3 bucket'}
					</Button>
				</div>

				{#if testMessage}
					<p class={cn('text-xs', testMessage.ok ? 'text-emerald-500' : 'text-destructive')}>
						{testMessage.text}
					</p>
				{/if}

				<!-- Bounded LRU file cache controls -->
				<div class="rounded-[10px] border border-border/70 bg-secondary/20 p-4">
					<div class="flex flex-wrap items-center justify-between gap-2">
						<div>
							<h3 class="text-xs font-semibold">Local On-Demand Cache</h3>
							<p class="mt-0.5 text-xs text-muted-foreground">
								Lives at <code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">~/.reos/cache/files</code>.
								Oldest cached PDFs are evicted automatically when the cache exceeds your limit.
							</p>
						</div>
						<Button
							variant="outline"
							onclick={doCleanCacheNow}
							disabled={cleaningCache || (cacheStats?.totalBytes ?? 0) === 0}
						>
							{#if cleaningCache}
								<Loader2 class="h-4 w-4 animate-spin" />
							{:else}
								<Trash2 class="h-4 w-4" />
							{/if}
							Clean cache now
						</Button>
					</div>

					<div class="mt-3 grid grid-cols-3 gap-4 text-xs">
						<div>
							<div class="text-muted-foreground">Total cached</div>
							<div class="mt-0.5 font-mono">
								{formatBytes(cacheStats?.totalBytes ?? 0)} / {s3MaxCacheMb >= 1024 ? `${s3MaxCacheMb / 1024} GB` : `${s3MaxCacheMb} MB`}
							</div>
						</div>
						<div>
							<div class="text-muted-foreground">Cached PDFs</div>
							<div class="mt-0.5 font-mono">
								{formatBytes(cacheStats?.pdfBytes ?? 0)} ({cacheStats?.pdfCount ?? 0})
							</div>
						</div>
						<div>
							<div class="text-muted-foreground">Metadata & figures</div>
							<div class="mt-0.5 font-mono">{formatBytes(cacheStats?.otherBytes ?? 0)}</div>
						</div>
					</div>

					<div class="mt-3">
						<div class="text-[11px] text-muted-foreground">Max cache size</div>
						<div class="mt-1.5 flex flex-wrap gap-1.5">
							{#each CACHE_BUDGET_OPTIONS as mb (mb)}
								<button
									type="button"
									class={cn(
										'rounded-[8px] border px-2.5 py-1 font-mono text-xs transition-colors',
										s3MaxCacheMb === mb
											? 'border-border bg-secondary font-medium text-foreground'
											: 'border-border/60 text-muted-foreground hover:border-border hover:text-foreground'
									)}
									onclick={() => setCacheBudget(mb)}
								>
									{mb >= 1024 ? `${mb / 1024} GB` : `${mb} MB`}
								</button>
							{/each}
						</div>
					</div>

					{#if cleanMessage}
						<p class="mt-2.5 text-xs text-muted-foreground">{cleanMessage}</p>
					{/if}
				</div>
			</div>
		{/if}
	</Card>

	<IphoneShortcutCard />

	<Card class="p-6">
		<h2 class="text-sm font-semibold">Theme</h2>
		<p class="mt-1 text-xs text-muted-foreground">
			Choose the look of the app. Saved per device.
		</p>
		<div class="mt-3 grid gap-2 sm:grid-cols-2">
			{#each THEMES as t (t.id)}
				{@const active = theme.current === t.id}
				<button
					type="button"
					class={cn(
						'flex items-center gap-3 rounded-[10px] border p-3 text-left transition-colors',
						active
							? 'border-border bg-secondary'
							: 'border-border/60 hover:border-border hover:bg-secondary/40'
					)}
					onclick={() => theme.set(t.id as Theme)}
				>
					<span
						class={cn(
							'flex h-9 w-9 shrink-0 items-center justify-center rounded-[8px] border border-border/60',
							t.id === 'dracula' && 'bg-[hsl(222_24%_4%)]',
							t.id === 'dark' && 'bg-[hsl(0_0%_5%)]',
							t.id === 'light' && 'bg-[hsl(220_14%_96%)]',
							t.id === 'solarized' && 'bg-[hsl(44_87%_94%)]'
						)}
					>
						<span
							class={cn(
								'h-3.5 w-3.5 rounded-full',
								t.id === 'dracula' && 'bg-[hsl(210_80%_62%)]',
								t.id === 'dark' && 'bg-[hsl(210_80%_62%)]',
								t.id === 'light' && 'bg-[hsl(210_80%_50%)]',
								t.id === 'solarized' && 'bg-[hsl(18_80%_44%)]'
							)}
						></span>
					</span>
					<span class="min-w-0 flex-1">
						<span class="block text-sm font-medium">{t.label}</span>
						<span class="block text-[11px] text-muted-foreground">{t.description}</span>
					</span>
					{#if active}
						<Check class="h-4 w-4 text-foreground" />
					{/if}
				</button>
			{/each}
		</div>
	</Card>

	<Card class="p-6">
		<h2 class="text-sm font-semibold">Chat model</h2>
		<p class="mt-1 text-xs text-muted-foreground">
			The model paper and thread chats start with. You can switch it for a single chat from its
			composer.
		</p>
		<div class="mt-3 grid gap-2 sm:grid-cols-2" role="radiogroup" aria-label="Default chat model">
			{#each CHAT_MODELS as m (m.id)}
				{@const active = chatModel === m.id}
				<button
					type="button"
					role="radio"
					aria-checked={active}
					class={cn(
						'flex items-center gap-3 rounded-[10px] border p-3 text-left transition-colors',
						active
							? 'border-border bg-secondary'
							: 'border-border/60 hover:border-border hover:bg-secondary/40'
					)}
					onclick={() => config.update({ chatModel: m.id })}
				>
					<span class="min-w-0 flex-1">
						<span class="block text-sm font-medium">{m.label}</span>
						<span class="block text-[11px] text-muted-foreground">{m.description}</span>
					</span>
					{#if active}
						<Check class="h-4 w-4 text-foreground" />
					{/if}
				</button>
			{/each}
		</div>
	</Card>

	<Card class="p-6">
		<h2 class="text-sm font-semibold">SQLite cache</h2>
		<p class="mt-1 text-xs text-muted-foreground">
			Lives at <code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">~/.reos/cache/reos.db</code>.
			Rebuild from {s3Active ? 'your S3 bucket' : 'your papers folder'} if files were edited externally.
		</p>
		<div class="mt-3 grid grid-cols-2 gap-4 text-xs sm:grid-cols-3">
			<div>
				<div class="text-muted-foreground">Papers</div>
				<div class="mt-0.5 font-mono">{papers.items.length}</div>
			</div>
			<div>
				<div class="text-muted-foreground">Threads</div>
				<div class="mt-0.5 font-mono">{threads.items.length}</div>
			</div>
			<div>
				<div class="text-muted-foreground">Last built</div>
				<div class="mt-0.5 font-mono">{builtAt?.slice(0, 19).replace('T', ' ') ?? '—'}</div>
			</div>
		</div>
		{#if lastResult}
			<p class="mt-3 text-xs text-muted-foreground">
				Last rebuild: {lastResult.papers} papers in {lastResult.threads} threads
				({lastResult.durationMs}ms).
			</p>
		{/if}
		{#if error}
			<p class="mt-3 text-xs text-destructive">{error}</p>
		{/if}
		<div class="mt-4">
			<Button variant="outline" onclick={doRebuild} disabled={rebuilding}>
				{#if rebuilding}
					<Loader2 class="h-4 w-4 animate-spin" />
				{:else}
					<RefreshCw class="h-4 w-4" />
				{/if}
				Rebuild cache
			</Button>
		</div>
	</Card>

	<Card class="p-6">
		<h2 class="text-sm font-semibold">Summary metadata</h2>
		<p class="mt-1 text-xs text-muted-foreground">
			Re-parses YAML frontmatter from every <code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">summary.md</code>
			into the tag vocabulary cache. Run after editing summaries by hand
			or when you've upgraded summaries from older versions without metadata.
		</p>
		<div class="mt-3 grid grid-cols-2 gap-4 text-xs sm:grid-cols-3">
			<div>
				<div class="text-muted-foreground">Indexed</div>
				<div class="mt-0.5 font-mono">{summaryMeta.items.length}</div>
			</div>
			<div>
				<div class="text-muted-foreground">Papers total</div>
				<div class="mt-0.5 font-mono">{papers.items.length}</div>
			</div>
			<div>
				<div class="text-muted-foreground">Coverage</div>
				<div class="mt-0.5 font-mono">
					{papers.items.length === 0
						? '—'
						: `${Math.round((summaryMeta.items.length / papers.items.length) * 100)}%`}
				</div>
			</div>
		</div>
		{#if reindexResult}
			<p class="mt-3 text-xs text-muted-foreground">
				Scanned {reindexResult.scanned} papers · indexed {reindexResult.indexed}
				{#if reindexResult.cleared > 0}
					· cleared {reindexResult.cleared} stale
				{/if}.
			</p>
		{/if}
		{#if reindexError}
			<p class="mt-3 text-xs text-destructive">{reindexError}</p>
		{/if}
		<div class="mt-4">
			<Button variant="outline" onclick={doReindexSummaryMeta} disabled={reindexing}>
				{#if reindexing}
					<Loader2 class="h-4 w-4 animate-spin" />
				{:else}
					<Tags class="h-4 w-4" />
				{/if}
				Reindex summary metadata
			</Button>
		</div>
	</Card>

	<Card class="p-6">
		<h2 class="text-sm font-semibold">MCP server</h2>
		<p class="mt-1 text-xs text-muted-foreground">
			Chat with your papers and threads from Claude Code or Claude Desktop, and let it file new
			papers and threads. It follows whichever storage mode (Local folder or S3 bucket) is active in
			<code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">~/.reos/config.json</code>.
			It ships with the Re:OS repo under
			<code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">mcp/</code>.
		</p>

		<h3 class="mt-4 text-xs font-semibold">1. Build it once</h3>
		<pre class="mt-1.5 select-text overflow-x-auto rounded-[8px] bg-muted p-3 font-mono text-[11px] leading-relaxed">cd &lt;reos-repo&gt;/mcp
npm install
npm run build</pre>

		<h3 class="mt-4 text-xs font-semibold">2. Register it</h3>
		<p class="mt-1 text-xs text-muted-foreground">Claude Code (available in every project):</p>
		<pre class="mt-1.5 select-text overflow-x-auto rounded-[8px] bg-muted p-3 font-mono text-[11px] leading-relaxed">claude mcp add --scope user reos -- node &lt;reos-repo&gt;/mcp/dist/index.js</pre>
		<p class="mt-2 text-xs text-muted-foreground">
			Claude Desktop — add to
			<code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px]">~/Library/Application Support/Claude/claude_desktop_config.json</code>:
		</p>
		<pre class="mt-1.5 select-text overflow-x-auto rounded-[8px] bg-muted p-3 font-mono text-[11px] leading-relaxed">{`{
  "mcpServers": {
    "reos": {
      "command": "node",
      "args": ["<reos-repo>/mcp/dist/index.js"]
    }
  }
}`}</pre>
	</Card>

	<Card class="p-6">
		<h2 class="text-sm font-semibold">About</h2>
		<div class="mt-3 flex items-baseline gap-2">
			<span class="text-xs text-muted-foreground">Version</span>
			<span class="font-mono text-sm">v{APP_VERSION}</span>
		</div>
		<p class="mt-2 text-xs text-muted-foreground">
			Re:OS standalone · Tauri 2 · SvelteKit 5
		</p>
	</Card>
</div>
