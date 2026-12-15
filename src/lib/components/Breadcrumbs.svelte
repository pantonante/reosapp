<script lang="ts">
	import { page } from '$app/state';
	import { goto } from '$app/navigation';
	import { noteTabId, papers, threads, threadAncestors, ui } from '$lib/stores.svelte';
	import { ChevronRight } from 'lucide-svelte';

	type Crumb = { label: string; href?: string };

	const crumbs = $derived.by<Crumb[]>(() => {
		const path = page.url.pathname;
		const segs = path.split('/').filter(Boolean);

		if (segs.length === 0) return [{ label: 'inbox' }];
		if (segs[0] === 'library') return [{ label: 'library' }];
		if (segs[0] === 'graph') return [{ label: 'graph' }];

		if (segs[0] === 'threads') {
			const out: Crumb[] = [{ label: 'threads', href: '/threads' }];
			if (segs.length === 1) return [{ label: 'threads' }];
			const t = threads.get(segs[1]);
			const title = t?.title ?? segs[1];
			if (t) {
				for (const a of threadAncestors(t.id)) {
					out.push({ label: a.title, href: `/threads/${a.id}` });
				}
			}
			if (segs.length === 2) {
				out.push({ label: title });
				return out;
			}
			out.push({ label: title, href: `/threads/${segs[1]}` });
			if (segs[2] === 'chat') out.push({ label: 'chat' });
			else if (segs[2] === 'notes' && segs[3]) {
				const id = noteTabId(segs[1], segs[3]);
				const ref = ui.openTabs.find((r) => r.kind === 'note' && r.id === id);
				out.push({ label: (ref?.kind === 'note' && ref.title) || 'note' });
			} else out.push({ label: segs[2] });
			return out;
		}

		if (segs[0] === 'paper' && segs[1]) {
			const p = papers.get(segs[1]);
			const title = p?.title ?? 'paper';
			// Sub-pages (chat, a note) link back to the paper.
			const tail: Crumb[] = [];
			if (segs[2] === 'notes' && segs[3]) {
				const id = noteTabId(`paper:${segs[1]}`, segs[3]);
				const ref = ui.openTabs.find((r) => r.kind === 'note' && r.id === id);
				tail.push({ label: (ref?.kind === 'note' && ref.title) || 'note' });
			} else if (segs[2]) tail.push({ label: segs[2] });
			const paperCrumb: Crumb = tail.length
				? { label: title, href: `/paper/${segs[1]}` }
				: { label: title };
			if (!p) return [{ label: 'library', href: '/library' }, paperCrumb, ...tail];
			if (p.threadId && p.threadId !== 'inbox') {
				const t = threads.get(p.threadId);
				const out: Crumb[] = [{ label: 'threads', href: '/threads' }];
				if (t) {
					for (const a of threadAncestors(t.id)) {
						out.push({ label: a.title, href: `/threads/${a.id}` });
					}
				}
				out.push({ label: t?.title ?? p.threadId, href: `/threads/${p.threadId}` });
				return [...out, paperCrumb, ...tail];
			}
			if (p.threadId === 'inbox') {
				return [{ label: 'inbox', href: '/' }, paperCrumb, ...tail];
			}
			return [{ label: 'library', href: '/library' }, paperCrumb, ...tail];
		}

		return [{ label: segs[0] }];
	});
</script>

<nav
	class="flex h-8 shrink-0 items-center gap-1.5 border-b border-border/60 px-5 font-mono text-xs"
	aria-label="Breadcrumb"
>
	{#each crumbs as c, i (i)}
		{#if i > 0}
			<ChevronRight class="h-3 w-3 text-muted-foreground/60" />
		{/if}
		{#if c.href && i < crumbs.length - 1}
			<button
				type="button"
				class="max-w-[40ch] truncate text-muted-foreground transition-colors hover:text-foreground"
				title={c.label}
				onclick={() => c.href && goto(c.href)}
			>
				{c.label}
			</button>
		{:else}
			<span
				class="max-w-[60ch] truncate tracking-wider text-foreground"
				title={c.label}
			>
				{c.label}
			</span>
		{/if}
	{/each}
</nav>
