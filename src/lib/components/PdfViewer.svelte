<script module lang="ts">
	// Cache of fully-loaded PDFs, keyed by paper id. When the route unmounts on
	// tab switch we stash the parsed pdf doc + rendered canvas DOM here so a
	// remount can reattach them instantly instead of re-reading and rasterizing
	// every page. Lives for the app session; cleared on app restart.
	type CachedPdf = {
		// eslint-disable-next-line @typescript-eslint/no-explicit-any
		pdfDoc: any;
		// eslint-disable-next-line @typescript-eslint/no-explicit-any
		pdfjsLib: any;
		// PDF.js' viewer-level builders own the selection boundary helpers for
		// each text layer. Keep them with the cached DOM so selection still works
		// after switching away from and back to a paper tab.
		// eslint-disable-next-line @typescript-eslint/no-explicit-any
		textLayerBuilders: any[];
		fragment: DocumentFragment;
		path: string;
		scale: number;
		zoomRatio: number;
		baseWidth: number;
		scrollTop: number;
		totalPages: number;
		currentPage: number;
		revision: number;
	};
	const pdfCache = new Map<string, CachedPdf>();
	// Bumped when a paper's PDF file is replaced in place (same path), so a
	// stash of the old document is never reattached.
	const pdfRevisions = new Map<string, number>();

	export function invalidatePdfCache(paperId: string) {
		pdfRevisions.set(paperId, (pdfRevisions.get(paperId) ?? 0) + 1);
		pdfCache.delete(paperId);
	}
</script>

<script lang="ts">
	import { onMount, onDestroy, tick, untrack } from 'svelte';
	import { storage } from '$lib/storage';
	import { Button } from '$lib/components/ui';
	import { ChevronLeft, ChevronRight, ZoomIn, ZoomOut, Maximize2, Minimize2, Highlighter, Contrast } from 'lucide-svelte';
	import { ui } from '$lib/stores.svelte';
	import { readPaperHighlights, writePaperHighlights } from '$lib/tauri/fs';
	import { openExternal } from '$lib/tauri/shell';
	import type { PaperHighlight, PaperHighlightArea } from '$lib/types';

	let {
		path,
		paperId,
		threadSlug,
		arxivId
	}: { path: string; paperId?: string; threadSlug: string; arxivId: string } = $props();
	// Revision of this paper's file at mount; see invalidatePdfCache.
	const revision = untrack(() => (paperId ? (pdfRevisions.get(paperId) ?? 0) : 0));

	let scrollContainer = $state<HTMLDivElement | undefined>();
	let canvasContainer = $state<HTMLDivElement | undefined>();
	// eslint-disable-next-line @typescript-eslint/no-explicit-any
	let pdfDoc: any = null;
	// eslint-disable-next-line @typescript-eslint/no-explicit-any
	let pdfjsLib: any = null;
	// eslint-disable-next-line @typescript-eslint/no-explicit-any
	let TextLayerBuilderCtor: any = null;
	// eslint-disable-next-line @typescript-eslint/no-explicit-any
	let textLayerBuilders: any[] = [];
	let totalPages = $state(0);
	let currentPage = $state(1);
	let scale = $state(1.2);
	// Zoom relative to fit-to-width (1 = page fills the pane). Kept separately
	// from `scale` so resizing the pane refits while preserving manual zoom.
	let zoomRatio = 1;
	// Width of page 1 at scale 1, cached so fit scale can be computed sync.
	let baseWidth = 0;
	let loading = $state(true);
	let error = $state<string | null>(null);
	let restored = $state(false);
	let highlights = $state<PaperHighlight[]>([]);
	let highlightsLoadedFor = $state<string | null>(null);
	let highlightSelectionActive = $state(false);
	let highlightSaveFailed = $state(false);

	let pageObserver: IntersectionObserver | null = null;
	let renderToken = 0;
	let highlightLoadToken = 0;
	let highlightWriteQueue = Promise.resolve();

	function posKey(id: string) {
		return `reos:pdfPos:${id}`;
	}
	function readSavedPage(id: string): number | null {
		try {
			const raw = localStorage.getItem(posKey(id));
			if (!raw) return null;
			const parsed = JSON.parse(raw) as { page?: number };
			return typeof parsed.page === 'number' ? parsed.page : null;
		} catch {
			return null;
		}
	}
	function writeSavedPage(id: string, page: number) {
		try {
			localStorage.setItem(posKey(id), JSON.stringify({ page }));
		} catch {
			// quota or storage unavailable — ignore
		}
	}

	function renderHighlightLayers() {
		if (!canvasContainer) return;
		for (const wrapper of canvasContainer.querySelectorAll<HTMLElement>('[data-page-number]')) {
			const page = Number(wrapper.dataset.pageNumber);
			let layer = wrapper.querySelector<HTMLDivElement>('.paperHighlightLayer');
			if (!layer) {
				layer = document.createElement('div');
				layer.className = 'paperHighlightLayer';
				layer.setAttribute('aria-hidden', 'true');
				wrapper.appendChild(layer);
			}
			layer.replaceChildren();
			for (const highlight of highlights) {
				for (const area of highlight.areas) {
					if (area.page !== page) continue;
					const mark = document.createElement('div');
					mark.className = 'paperHighlight';
					mark.dataset.highlightId = highlight.id;
					mark.style.left = `${area.x * 100}%`;
					mark.style.top = `${area.y * 100}%`;
					mark.style.width = `${area.width * 100}%`;
					mark.style.height = `${area.height * 100}%`;
					layer.appendChild(mark);
				}
			}
		}
	}

	async function goToPdfDestination(destination: string | unknown[]) {
		if (!pdfDoc || !canvasContainer || !scrollContainer) return;
		try {
			const explicitDestination =
				typeof destination === 'string' ? await pdfDoc.getDestination(destination) : destination;
			if (!Array.isArray(explicitDestination) || explicitDestination.length === 0) return;

			const pageRef = explicitDestination[0];
			const pageIndex =
				typeof pageRef === 'number' ? pageRef : await pdfDoc.getPageIndex(pageRef);
			const pageNumber = pageIndex + 1;
			const wrapper = canvasContainer.querySelector<HTMLElement>(
				`[data-page-number="${pageNumber}"]`
			);
			if (!wrapper) return;

			let pageOffset = 0;
			const destinationKind = explicitDestination[1] as { name?: string } | undefined;
			const pdfTop =
				destinationKind?.name === 'XYZ'
					? explicitDestination[3]
					: destinationKind?.name === 'FitH' || destinationKind?.name === 'FitBH'
						? explicitDestination[2]
						: null;
			if (typeof pdfTop === 'number') {
				const targetPage = await pdfDoc.getPage(pageNumber);
				const targetViewport = targetPage.getViewport({ scale });
				pageOffset = targetViewport.convertToViewportPoint(0, pdfTop)[1];
			}

			scrollContainer.scrollTo({
				top: Math.max(0, wrapper.offsetTop + pageOffset - 12),
				behavior: 'smooth'
			});
			wrapper.classList.remove('pdfLinkTarget');
			// Restart the subtle arrival pulse even when repeatedly following links
			// to the same page.
			void wrapper.offsetWidth;
			wrapper.classList.add('pdfLinkTarget');
			setTimeout(() => wrapper.classList.remove('pdfLinkTarget'), 900);
		} catch {
			// A malformed destination should not break the rest of the PDF viewer.
		}
	}

	function followNamedPdfAction(action: string): boolean {
		switch (action) {
			case 'FirstPage':
				scrollToPage(1);
				return true;
			case 'LastPage':
				scrollToPage(totalPages);
				return true;
			case 'NextPage':
				nextPage();
				return true;
			case 'PrevPage':
				prevPage();
				return true;
			default:
				return false;
		}
	}

	// eslint-disable-next-line @typescript-eslint/no-explicit-any
	async function renderLinkLayer(page: any, viewport: any, wrapper: HTMLElement, token: number) {
		let layer = wrapper.querySelector<HTMLDivElement>('.pdfLinkLayer');
		if (!layer) {
			layer = document.createElement('div');
			layer.className = 'pdfLinkLayer';
			wrapper.appendChild(layer);
		}
		layer.replaceChildren();

		const annotations = await page.getAnnotations({ intent: 'display' });
		if (token !== renderToken || !wrapper.isConnected) return;
		for (const annotation of annotations) {
			if (annotation.subtype !== 'Link' || !Array.isArray(annotation.rect)) continue;
			const [x1, y1, x2, y2] = viewport.convertToViewportRectangle(annotation.rect);
			const left = Math.max(0, Math.min(x1, x2));
			const top = Math.max(0, Math.min(y1, y2));
			const right = Math.min(viewport.width, Math.max(x1, x2));
			const bottom = Math.min(viewport.height, Math.max(y1, y2));
			if (right - left < 1 || bottom - top < 1) continue;

			const link = document.createElement('button');
			link.type = 'button';
			link.className = 'pdfLinkAnnotation';
			link.style.left = `${(left / viewport.width) * 100}%`;
			link.style.top = `${(top / viewport.height) * 100}%`;
			link.style.width = `${((right - left) / viewport.width) * 100}%`;
			link.style.height = `${((bottom - top) / viewport.height) * 100}%`;

			const externalUrl = typeof annotation.url === 'string' ? annotation.url : null;
			const destination = annotation.dest as string | unknown[] | undefined;
			const action = typeof annotation.action === 'string' ? annotation.action : null;
			if (!externalUrl && !destination && !action) continue;
			link.title = externalUrl ?? (destination ? 'Go to reference' : action ?? 'Open link');
			link.setAttribute('aria-label', link.title);
			link.addEventListener('click', (event) => {
				event.preventDefault();
				if (event.altKey) return;
				if (externalUrl) {
					void openExternal(externalUrl);
				} else if (destination) {
					void goToPdfDestination(destination);
				} else if (action) {
					followNamedPdfAction(action);
				}
			});
			layer.appendChild(link);
		}
	}

	async function rebuildLinkLayers() {
		if (!pdfDoc || !canvasContainer) return;
		const token = renderToken;
		canvasContainer
			.querySelectorAll('.pdfLinkLayer')
			.forEach((layer) => layer.remove());
		for (let pageNumber = 1; pageNumber <= totalPages; pageNumber++) {
			if (token !== renderToken) return;
			const wrapper = canvasContainer.querySelector<HTMLElement>(
				`[data-page-number="${pageNumber}"]`
			);
			if (!wrapper) continue;
			const page = await pdfDoc.getPage(pageNumber);
			const viewport = page.getViewport({ scale });
			await renderLinkLayer(page, viewport, wrapper, token);
		}
	}

	function queueHighlightWrite(next: PaperHighlight[]) {
		const snapshot = next.map((highlight) => ({
			...highlight,
			areas: highlight.areas.map((area) => ({ ...area }))
		}));
		highlightWriteQueue = highlightWriteQueue
			.catch(() => undefined)
			.then(() => writePaperHighlights(threadSlug, arxivId, snapshot))
			.then(() => {
				highlightSaveFailed = false;
			})
			.catch(() => {
				highlightSaveFailed = true;
			});
	}

	function roundArea(area: PaperHighlightArea): PaperHighlightArea {
		return {
			page: area.page,
			x: Number(area.x.toFixed(6)),
			y: Number(area.y.toFixed(6)),
			width: Number(area.width.toFixed(6)),
			height: Number(area.height.toFixed(6))
		};
	}

	function mergeHighlightAreas(areas: PaperHighlightArea[]): PaperHighlightArea[] {
		const sorted = [...areas].sort((a, b) => a.page - b.page || a.y - b.y || a.x - b.x);
		const merged: PaperHighlightArea[] = [];
		for (const area of sorted) {
			const previous = merged.at(-1);
			if (previous && previous.page === area.page) {
				const previousMid = previous.y + previous.height / 2;
				const areaMid = area.y + area.height / 2;
				const sameLine = Math.abs(previousMid - areaMid) < Math.max(previous.height, area.height) * 0.55;
				const gap = area.x - (previous.x + previous.width);
				if (sameLine && gap < 0.015) {
					const right = Math.max(previous.x + previous.width, area.x + area.width);
					const bottom = Math.max(previous.y + previous.height, area.y + area.height);
					previous.x = Math.min(previous.x, area.x);
					previous.y = Math.min(previous.y, area.y);
					previous.width = right - previous.x;
					previous.height = bottom - previous.y;
					continue;
				}
			}
			merged.push({ ...area });
		}
		return merged.map(roundArea);
	}

	function selectionAreas(selection: Selection): PaperHighlightArea[] {
		if (!canvasContainer) return [];
		const rangeRects: DOMRect[] = [];
		for (let i = 0; i < selection.rangeCount; i++) {
			rangeRects.push(...Array.from(selection.getRangeAt(i).getClientRects()));
		}
		const areas: PaperHighlightArea[] = [];
		for (const wrapper of canvasContainer.querySelectorAll<HTMLElement>('[data-page-number]')) {
			const page = Number(wrapper.dataset.pageNumber);
			const pageRect = wrapper.getBoundingClientRect();
			if (!page || pageRect.width <= 0 || pageRect.height <= 0) continue;
			for (const rect of rangeRects) {
				const left = Math.max(rect.left, pageRect.left);
				const top = Math.max(rect.top, pageRect.top);
				const right = Math.min(rect.right, pageRect.right);
				const bottom = Math.min(rect.bottom, pageRect.bottom);
				const width = right - left;
				const height = bottom - top;
				if (width < 1.5 || height < 2) continue;
				// Ignore the builder's temporary full-page selection sentinel.
				if (width > pageRect.width * 0.98 && height > pageRect.height * 0.1) continue;
				areas.push({
					page,
					x: (left - pageRect.left) / pageRect.width,
					y: (top - pageRect.top) / pageRect.height,
					width: width / pageRect.width,
					height: height / pageRect.height
				});
			}
		}
		return mergeHighlightAreas(areas);
	}

	function highlightAtPoint(wrapper: HTMLElement, clientX: number, clientY: number): string | null {
		const page = Number(wrapper.dataset.pageNumber);
		const rect = wrapper.getBoundingClientRect();
		if (!page || rect.width <= 0 || rect.height <= 0) return null;
		const x = (clientX - rect.left) / rect.width;
		const y = (clientY - rect.top) / rect.height;
		for (let i = highlights.length - 1; i >= 0; i--) {
			const highlight = highlights[i];
			if (
				highlight.areas.some(
					(area) =>
						area.page === page &&
						x >= area.x &&
						x <= area.x + area.width &&
						y >= area.y &&
						y <= area.y + area.height
				)
			) {
				return highlight.id;
			}
		}
		return null;
	}

	function handleHighlightPointerDown(event: PointerEvent) {
		if (!event.altKey || event.button !== 0) return;
		if (highlightsLoadedFor !== `${threadSlug}/${arxivId}`) return;
		const target = event.target;
		if (!(target instanceof Element)) return;
		const wrapper = target.closest<HTMLElement>('[data-page-number]');
		if (!wrapper || !canvasContainer?.contains(wrapper)) return;

		const existingId = highlightAtPoint(wrapper, event.clientX, event.clientY);
		if (existingId) {
			event.preventDefault();
			event.stopPropagation();
			highlightSelectionActive = false;
			highlights = highlights.filter((highlight) => highlight.id !== existingId);
			renderHighlightLayers();
			queueHighlightWrite(highlights);
			window.getSelection()?.removeAllRanges();
			return;
		}

		highlightSelectionActive = true;
	}

	function captureHighlightSelection() {
		const selection = window.getSelection();
		if (!selection || selection.isCollapsed) return;
		const text = selection.toString().replaceAll('\u0000', '').trim();
		const areas = selectionAreas(selection);
		if (!text || areas.length === 0) return;
		const highlight: PaperHighlight = {
			id: crypto.randomUUID?.() ?? `${Date.now()}-${Math.random().toString(36).slice(2)}`,
			text,
			createdAt: new Date().toISOString(),
			areas
		};
		highlights = [...highlights, highlight];
		renderHighlightLayers();
		queueHighlightWrite(highlights);
		selection.removeAllRanges();
	}

	function scrollToPageInstant(n: number) {
		if (!scrollContainer || !canvasContainer) return;
		const el = canvasContainer.querySelector<HTMLElement>(`[data-page-number="${n}"]`);
		if (el) scrollContainer.scrollTop = el.offsetTop;
	}

	function attachPageObserver() {
		if (!canvasContainer) return;
		pageObserver?.disconnect();
		pageObserver = new IntersectionObserver(
			(entries) => {
				let best: IntersectionObserverEntry | null = null;
				for (const entry of entries) {
					if (!entry.isIntersecting) continue;
					if (!best || entry.intersectionRatio > best.intersectionRatio) best = entry;
				}
				if (best) {
					const n = Number((best.target as HTMLElement).dataset.pageNumber);
					if (n) currentPage = n;
				}
			},
			{ root: scrollContainer, threshold: [0.25, 0.5, 0.75] }
		);
		canvasContainer
			.querySelectorAll<HTMLElement>('[data-page-number]')
			.forEach((el) => pageObserver!.observe(el));
	}

	async function restoreFromCache(cached: CachedPdf): Promise<boolean> {
		if (!canvasContainer || !scrollContainer) return false;
		pdfDoc = cached.pdfDoc;
		pdfjsLib = cached.pdfjsLib;
		textLayerBuilders = cached.textLayerBuilders;
		totalPages = cached.totalPages;
		scale = cached.scale;
		zoomRatio = cached.zoomRatio;
		baseWidth = cached.baseWidth;
		currentPage = cached.currentPage;
		canvasContainer.innerHTML = '';
		canvasContainer.appendChild(cached.fragment);
		// The fragment is empty now (children moved into the container). Drop
		// the cache entry so a stray duplicate loadPdf() in the same lifecycle
		// can't re-run this branch and wipe the container with empty content.
		if (paperId) pdfCache.delete(paperId);
		attachPageObserver();
		// Unhide the canvas container before assigning scrollTop — while
		// `loading` is true the container has display:none and the scroll
		// range collapses to 0, silently clamping any scrollTop we set here.
		loading = false;
		await tick();
		scrollContainer.scrollTop = cached.scrollTop;
		renderHighlightLayers();
		void rebuildLinkLayers();
		// The pane may have changed width while this paper was unmounted.
		refitToContainer();
		return true;
	}

	async function loadPdf() {
		loading = true;
		error = null;
		restored = false;
		try {
			// Fast path: a previous mount of this paper left its parsed doc and
			// rendered canvases in the cache. Reattach them and skip the file
			// read + rasterize entirely.
			const cached = paperId ? pdfCache.get(paperId) : null;
			if (cached && cached.path === path && cached.revision === revision) {
				const ok = await restoreFromCache(cached);
				if (ok) return;
			}

			if (!pdfjsLib) {
				pdfjsLib = await import('pdfjs-dist');
				// Inline the worker for Tauri (no remote URL fetch needed).
				const workerSrc = await import('pdfjs-dist/build/pdf.worker.min.mjs?url');
				pdfjsLib.GlobalWorkerOptions.workerSrc = workerSrc.default;
			}
			if (!TextLayerBuilderCtor) {
				const pdfjsViewer = await import('pdfjs-dist/web/pdf_viewer.mjs');
				TextLayerBuilderCtor = pdfjsViewer.TextLayerBuilder;
			}

			const bytes = await storage.readBytes(path);
			if (!bytes) throw new Error(`PDF not found: ${path}`);
			pdfDoc = await pdfjsLib.getDocument({ data: bytes }).promise;
			totalPages = pdfDoc.numPages;
			currentPage = 1;
			// New document — drop any stale wrappers from a previous PDF so the
			// in-place re-render path in renderAll() doesn't try to reuse them.
			if (canvasContainer) canvasContainer.innerHTML = '';
			for (const builder of textLayerBuilders) builder?.cancel?.();
			textLayerBuilders = [];
			pageObserver?.disconnect();
			pageObserver = null;
			await fitToWidth();
			await renderAll();
			// Unhide the canvas before doing the scroll restore — see the same
			// note in restoreFromCache(). Without this the scrollTop snaps to 0.
			loading = false;
			await tick();
			// Restore the user's last position for this paper, if any. Set
			// currentPage explicitly so the save effect doesn't briefly persist
			// page=1 before the IntersectionObserver catches up after scrolling.
			const saved = paperId ? readSavedPage(paperId) : null;
			if (saved && saved > 1 && saved <= totalPages) {
				currentPage = saved;
				scrollToPageInstant(saved);
			}
		} catch (e) {
			error = e instanceof Error ? e.message : String(e);
		} finally {
			loading = false;
			restored = true;
		}
	}

	function fitScale(): number | null {
		if (!baseWidth || !scrollContainer) return null;
		// scrollContainer has p-4 (16px) on each side.
		const available = scrollContainer.clientWidth - 32;
		return available > 0 ? available / baseWidth : null;
	}

	async function fitToWidth() {
		if (!pdfDoc || !scrollContainer) return;
		const page = await pdfDoc.getPage(1);
		baseWidth = page.getViewport({ scale: 1 }).width;
		zoomRatio = 1;
		const fit = fitScale();
		if (fit) scale = fit;
	}

	// Re-render at the current zoom ratio when the pane width changes
	// (window resize, sidebar/split drag, fullscreen toggle).
	function refitToContainer() {
		if (!pdfDoc || loading) return;
		const fit = fitScale();
		if (!fit) return;
		const target = fit * zoomRatio;
		if (Math.abs(target - scale) / scale < 0.005) return;
		scale = target;
		void renderAll();
	}

	function syncZoomRatio() {
		const fit = fitScale();
		if (fit) zoomRatio = scale / fit;
	}

	type ScrollAnchor = { el: HTMLElement; fx: number; fy: number };

	// The point under the viewport center, as a fraction of the page it sits
	// on. Restoring it after a resize keeps whatever the user was looking at
	// in place, instead of only pinning the page's top edge.
	function captureAnchor(): ScrollAnchor | null {
		if (!scrollContainer || !canvasContainer) return null;
		const box = scrollContainer.getBoundingClientRect();
		const cx = box.left + scrollContainer.clientWidth / 2;
		const cy = box.top + scrollContainer.clientHeight / 2;
		for (const el of canvasContainer.querySelectorAll<HTMLElement>('[data-page-number]')) {
			const r = el.getBoundingClientRect();
			if (r.bottom < cy || r.height === 0) continue;
			return { el, fx: (cx - r.left) / r.width, fy: (cy - r.top) / r.height };
		}
		return null;
	}

	function restoreAnchor(anchor: ScrollAnchor) {
		if (!scrollContainer) return;
		const box = scrollContainer.getBoundingClientRect();
		const r = anchor.el.getBoundingClientRect();
		scrollContainer.scrollTop +=
			r.top + anchor.fy * r.height - (box.top + scrollContainer.clientHeight / 2);
		scrollContainer.scrollLeft +=
			r.left + anchor.fx * r.width - (box.left + scrollContainer.clientWidth / 2);
	}

	// Page size at scale 1, recorded on the wrapper when it's rendered. Falls
	// back to deriving it from the current CSS size for wrappers rendered
	// before this was tracked.
	function baseSize(wrapper: HTMLElement): { w: number; h: number } | null {
		const w = Number(wrapper.dataset.baseWidth);
		const h = Number(wrapper.dataset.baseHeight);
		if (w && h) return { w, h };
		const canvas = wrapper.querySelector('canvas');
		const factor = parseFloat(wrapper.style.getPropertyValue('--scale-factor'));
		if (!canvas || !factor) return null;
		return { w: parseFloat(canvas.style.width) / factor, h: parseFloat(canvas.style.height) / factor };
	}

	// Resize every page to the current scale synchronously. The old bitmap is
	// stretched (briefly soft) until rasterizePage() replaces it, but layout,
	// text selection, highlights and links all land at the new size at once.
	function applyScaleToLayout(wrappers: HTMLElement[]) {
		for (const wrapper of wrappers) {
			const base = baseSize(wrapper);
			const canvas = wrapper.querySelector('canvas');
			if (!base || !canvas) continue;
			const cssWidth = Math.floor(base.w * scale);
			const cssHeight = Math.floor(base.h * scale);
			wrapper.style.width = `${cssWidth}px`;
			wrapper.style.setProperty('--scale-factor', String(scale));
			canvas.style.width = `${cssWidth}px`;
			canvas.style.height = `${cssHeight}px`;
		}
	}

	// Rasterize one page at the current scale into a fresh canvas and swap it
	// in when done, so the page never flashes blank mid-render.
	async function rasterizePage(wrapper: HTMLElement, i: number, token: number) {
		const page = await pdfDoc.getPage(i);
		if (token !== renderToken) return;
		const viewport = page.getViewport({ scale });
		const base = page.getViewport({ scale: 1 });
		wrapper.dataset.baseWidth = String(base.width);
		wrapper.dataset.baseHeight = String(base.height);

		// HiDPI/Retina: render to a backing-store-sized canvas so the
		// rasterized PDF matches the screen's physical pixels, then let CSS
		// scale it back down to the logical viewport size. Without this the
		// browser upscales a 1x canvas on a 2x display and the result looks
		// soft.
		const outputScale = typeof window !== 'undefined' ? (window.devicePixelRatio || 1) : 1;
		const cssWidth = Math.floor(viewport.width);
		const cssHeight = Math.floor(viewport.height);
		const canvas = document.createElement('canvas');
		canvas.className = 'block rounded shadow-lg';
		canvas.width = Math.floor(viewport.width * outputScale);
		canvas.height = Math.floor(viewport.height * outputScale);
		canvas.style.width = `${cssWidth}px`;
		canvas.style.height = `${cssHeight}px`;
		const ctx = canvas.getContext('2d');
		if (ctx) {
			const transform = outputScale !== 1 ? [outputScale, 0, 0, outputScale, 0, 0] : undefined;
			await page.render({ canvasContext: ctx, viewport, transform }).promise;
		}
		if (token !== renderToken) return;

		// TextLayerBuilder expresses font sizes and marked-content positions
		// relative to this PDF.js variable. Keeping it on the page wrapper also
		// makes the overlay track the canvas exactly after zooming.
		wrapper.style.setProperty('--scale-factor', String(viewport.scale));
		wrapper.style.width = `${cssWidth}px`;
		const old = wrapper.querySelector('canvas');
		if (old) old.replaceWith(canvas);
		else wrapper.prepend(canvas);

		let textLayerBuilder = textLayerBuilders[i - 1];
		if (textLayerBuilder?.div?.parentNode !== wrapper) {
			// Handles a layer rendered before the builder-backed selection fix
			// (notably during hot reload) without leaving stale overlay nodes.
			wrapper.querySelector('.textLayer')?.remove();
			if (!TextLayerBuilderCtor) {
				const pdfjsViewer = await import('pdfjs-dist/web/pdf_viewer.mjs');
				TextLayerBuilderCtor = pdfjsViewer.TextLayerBuilder;
			}
			textLayerBuilder = new TextLayerBuilderCtor({ pdfPage: page });
			textLayerBuilders[i - 1] = textLayerBuilder;
			canvas.after(textLayerBuilder.div);
		}
		// Use PDF.js' viewer builder rather than the low-level TextLayer alone.
		// Besides positioning spans, the builder manages an end-of-content
		// sentinel while dragging. That keeps selection bounded to the active
		// line/paragraph instead of jumping across absolutely-positioned spans.
		await textLayerBuilder.render(viewport);
		if (token !== renderToken) return;
		void renderLinkLayer(page, viewport, wrapper, token);
	}

	async function renderAll() {
		if (!pdfDoc || !canvasContainer) return;
		const token = ++renderToken;

		// Re-use existing wrappers when the page count matches. This keeps
		// scrollTop stable across zoom and resize re-renders — wiping the
		// container collapses content height to 0 and the browser snaps the
		// user back to the top.
		const existing = Array.from(
			canvasContainer.querySelectorAll<HTMLDivElement>('[data-page-number]')
		);

		if (existing.length === totalPages) {
			const anchor = captureAnchor();
			applyScaleToLayout(existing);
			if (anchor) restoreAnchor(anchor);
			renderHighlightLayers();
			// Re-rasterize the visible page first, then work outward, so the
			// page the user is looking at sharpens immediately.
			const anchorIndex = anchor ? existing.indexOf(anchor.el as HTMLDivElement) : 0;
			const order = existing
				.map((_, idx) => idx)
				.sort((a, b) => Math.abs(a - anchorIndex) - Math.abs(b - anchorIndex));
			for (const idx of order) {
				if (token !== renderToken) return;
				await rasterizePage(existing[idx], idx + 1, token);
			}
			return;
		}

		canvasContainer.innerHTML = '';
		pageObserver?.disconnect();
		pageObserver = new IntersectionObserver(
			(entries) => {
				// Pick the most-visible page as the current one.
				let best: IntersectionObserverEntry | null = null;
				for (const entry of entries) {
					if (!entry.isIntersecting) continue;
					if (!best || entry.intersectionRatio > best.intersectionRatio) best = entry;
				}
				if (best) {
					const n = Number((best.target as HTMLElement).dataset.pageNumber);
					if (n) currentPage = n;
				}
			},
			{ root: scrollContainer, threshold: [0.25, 0.5, 0.75] }
		);
		for (let i = 1; i <= totalPages; i++) {
			if (token !== renderToken) return;
			const wrapper = document.createElement('div');
			wrapper.dataset.pageNumber = String(i);
			wrapper.className = 'relative mx-auto';
			canvasContainer.appendChild(wrapper);
			pageObserver.observe(wrapper);
			await rasterizePage(wrapper, i, token);
		}
		renderHighlightLayers();
	}

	function scrollToPage(n: number) {
		if (!canvasContainer) return;
		const el = canvasContainer.querySelector<HTMLElement>(`[data-page-number="${n}"]`);
		el?.scrollIntoView({ behavior: 'smooth', block: 'start' });
	}

	function nextPage() {
		if (currentPage < totalPages) scrollToPage(currentPage + 1);
	}
	function prevPage() {
		if (currentPage > 1) scrollToPage(currentPage - 1);
	}
	const ZOOM_STEP = 1.15;
	const MIN_SCALE = 0.25;
	const MAX_SCALE = 5;
	// Multiplicative steps so each click feels the same at any zoom level.
	// Never step the wrong way: if fit-to-width already put the scale past a
	// limit, a click toward that limit is a no-op rather than a jump back.
	function setZoom(next: number) {
		if (next === scale) return;
		scale = next;
		syncZoomRatio();
		void renderAll();
	}
	function zoomIn() {
		if (scale < MAX_SCALE) setZoom(Math.min(scale * ZOOM_STEP, MAX_SCALE));
	}
	function zoomOut() {
		if (scale > MIN_SCALE) setZoom(Math.max(scale / ZOOM_STEP, MIN_SCALE));
	}

	onMount(() => {
		// loadPdf is triggered by the path-watching $effect below.
		const onKey = (e: KeyboardEvent) => {
			if (e.key === 'Escape') {
				if (ui.pdfFullscreen) ui.pdfFullscreen = false;
				highlightSelectionActive = false;
			}
		};
		const onPointerUp = () => {
			if (!highlightSelectionActive) return;
			highlightSelectionActive = false;
			// Let WebKit and PDF.js finish settling the selection range before
			// reading its client rectangles.
			requestAnimationFrame(captureHighlightSelection);
		};
		const onPointerCancel = () => {
			highlightSelectionActive = false;
		};
		window.addEventListener('keydown', onKey);
		window.addEventListener('pointerup', onPointerUp);
		window.addEventListener('pointercancel', onPointerCancel);
		return () => {
			window.removeEventListener('keydown', onKey);
			window.removeEventListener('pointerup', onPointerUp);
			window.removeEventListener('pointercancel', onPointerCancel);
		};
	});

	let lastLoadedPath = $state<string | null>(null);
	$effect(() => {
		if (path && path !== lastLoadedPath) {
			lastLoadedPath = path;
			loadPdf();
		}
	});

	$effect(() => {
		const storageKey = `${threadSlug}/${arxivId}`;
		if (storageKey === highlightsLoadedFor) return;
		const token = ++highlightLoadToken;
		void readPaperHighlights(threadSlug, arxivId)
			.then(async (loaded) => {
				if (token !== highlightLoadToken) return;
				highlights = loaded;
				highlightsLoadedFor = storageKey;
				highlightSaveFailed = false;
				await tick();
				renderHighlightLayers();
			})
			.catch(() => {
				if (token !== highlightLoadToken) return;
				highlights = [];
				highlightsLoadedFor = storageKey;
				highlightSaveFailed = true;
			});
	});

	$effect(() => {
		if (!restored || !paperId) return;
		writeSavedPage(paperId, currentPage);
	});

	// Refit when the pane resizes. Debounced: every renderAll() re-rasterizes
	// all pages, so only re-render once the drag settles.
	$effect(() => {
		const el = scrollContainer;
		if (!el) return;
		let timer: ReturnType<typeof setTimeout> | null = null;
		let lastWidth = el.clientWidth;
		const observer = new ResizeObserver(() => {
			if (el.clientWidth === lastWidth) return;
			lastWidth = el.clientWidth;
			if (timer) clearTimeout(timer);
			timer = setTimeout(() => {
				timer = null;
				refitToContainer();
			}, 120);
		});
		observer.observe(el);
		return () => {
			observer.disconnect();
			if (timer) clearTimeout(timer);
		};
	});

	onDestroy(() => {
		pageObserver?.disconnect();
		// Link callbacks belong to this component instance. Rebuild the lightweight
		// annotation layers after a cached PDF DOM is attached to its next instance.
		canvasContainer
			?.querySelectorAll('.pdfLinkLayer')
			.forEach((layer) => layer.remove());
		// If we own a fully-loaded PDF for a known paper, stash it for the next
		// mount instead of destroying. Switching paper tabs will reattach the
		// rendered canvases without a re-read or re-rasterize.
		if (paperId && pdfDoc && canvasContainer && totalPages > 0 && restored && !error) {
			const fragment = document.createDocumentFragment();
			while (canvasContainer.firstChild) fragment.appendChild(canvasContainer.firstChild);
			pdfCache.set(paperId, {
				pdfDoc,
				pdfjsLib,
				textLayerBuilders,
				fragment,
				path,
				scale,
				zoomRatio,
				baseWidth,
				scrollTop: scrollContainer?.scrollTop ?? 0,
				totalPages,
				currentPage,
				revision
			});
		} else {
			for (const builder of textLayerBuilders) builder?.cancel?.();
			pdfDoc?.destroy?.();
		}
	});
</script>

<div class="flex h-full flex-col">
	<div class="relative flex h-10 items-center justify-between border-b border-border/60 px-3">
		<div class="flex items-center gap-1">
			<Button variant="ghost" size="icon" onclick={prevPage} disabled={currentPage <= 1}>
				<ChevronLeft class="h-4 w-4" />
			</Button>
			<span class="font-mono text-xs text-muted-foreground">
				{currentPage} / {totalPages || '—'}
			</span>
			<Button
				variant="ghost"
				size="icon"
				onclick={nextPage}
				disabled={currentPage >= totalPages}
			>
				<ChevronRight class="h-4 w-4" />
			</Button>
		</div>
		<div
			class="absolute left-1/2 hidden -translate-x-1/2 items-center gap-1.5 text-[10px] text-muted-foreground md:flex"
			class:text-destructive={highlightSaveFailed}
			title={highlightSaveFailed
				? 'Highlights could not be saved'
				: 'Option/Alt-drag to highlight · Option/Alt-click a highlight to remove it'}
		>
			<Highlighter class="h-3 w-3" />
			<span><kbd class="font-mono text-foreground/70">⌥/Alt</kbd> drag to highlight</span>
			{#if highlights.length > 0}
				<span class="rounded-full bg-amber-400/15 px-1.5 font-mono text-amber-500">
					{highlights.length}
				</span>
			{/if}
		</div>
		<div class="flex items-center gap-1">
			<Button variant="ghost" size="icon" onclick={zoomOut}>
				<ZoomOut class="h-4 w-4" />
			</Button>
			<span class="font-mono text-xs text-muted-foreground">{Math.round(scale * 100)}%</span>
			<Button variant="ghost" size="icon" onclick={zoomIn}>
				<ZoomIn class="h-4 w-4" />
			</Button>
			<Button
				variant="ghost"
				size="icon"
				onclick={() => (ui.pdfInverted = !ui.pdfInverted)}
				aria-label="Invert page colors"
				aria-pressed={ui.pdfInverted}
				title={ui.pdfInverted ? 'Show original colors' : 'Invert colors (light text on dark)'}
				class={ui.pdfInverted ? 'bg-accent/15 text-accent' : ''}
			>
				<Contrast class="h-4 w-4" />
			</Button>
			<Button
				variant="ghost"
				size="icon"
				onclick={() => (ui.pdfFullscreen = !ui.pdfFullscreen)}
				aria-label="Toggle fullscreen"
			>
				{#if ui.pdfFullscreen}
					<Minimize2 class="h-4 w-4" />
				{:else}
					<Maximize2 class="h-4 w-4" />
				{/if}
			</Button>
		</div>
	</div>

	<div bind:this={scrollContainer} class="flex-1 overflow-auto bg-muted/30 p-4">
		{#if loading}
			<div class="flex h-full items-center justify-center text-sm text-muted-foreground">
				Loading PDF…
			</div>
		{:else if error}
			<div class="flex h-full items-center justify-center text-sm text-destructive">
				{error}
			</div>
		{/if}
		<div
			bind:this={canvasContainer}
			class="space-y-4"
			class:hidden={loading || !!error}
			class:pdf-highlight-mode={highlightSelectionActive}
			class:pdf-inverted={ui.pdfInverted}
			onpointerdown={handleHighlightPointerDown}
			role="presentation"
		></div>
	</div>
</div>

<style>
	/* PDF.js text layer: invisible spans positioned over the canvas so the user
	   can select and copy text from the rendered page. */
	:global(.textLayer) {
		position: absolute;
		inset: 0;
		overflow: clip;
		line-height: 1;
		opacity: 1;
		text-align: initial;
		text-size-adjust: none;
		forced-color-adjust: none;
		transform-origin: 0 0;
		caret-color: CanvasText;
		z-index: 2;
	}

	:global(.textLayer :is(span, br)) {
		color: transparent;
		position: absolute;
		white-space: pre;
		cursor: text;
		transform-origin: 0% 0%;
	}

	:global(.textLayer > :not(.markedContent)),
	:global(.textLayer .markedContent span:not(.markedContent)) {
		z-index: 1;
	}

	:global(.textLayer span.markedContent) {
		top: 0;
		height: 0;
	}

	:global(.textLayer span[role='img']) {
		user-select: none;
		cursor: default;
	}

	:global(.textLayer ::selection) {
		background: rgba(0, 100, 250, 0.3);
	}

	:global(.textLayer br::selection) {
		background: transparent;
	}

	/* TextLayerBuilder moves this full-page sentinel beside the active range
	   during a drag, which gives WebKit a stable selection boundary at the end
	   of short lines and paragraphs. */
	:global(.textLayer .endOfContent) {
		display: block;
		position: absolute;
		inset: 100% 0 0;
		z-index: 0;
		cursor: default;
		user-select: none;
	}

	:global(.textLayer.selecting .endOfContent) {
		top: 0;
	}

	:global(.paperHighlightLayer) {
		position: absolute;
		inset: 0;
		overflow: hidden;
		pointer-events: none;
		z-index: 1;
	}

	:global(.paperHighlight) {
		position: absolute;
		border-radius: 2px;
		background: rgba(250, 204, 21, 0.42);
		box-shadow: inset 0 0 0 1px rgba(202, 138, 4, 0.08);
		mix-blend-mode: multiply;
	}

	/* Inverted reading mode. Only the page canvas is filtered, so highlights,
	   selection and link hovers keep their real colors. hue-rotate undoes the
	   hue flip from invert, so figures keep roughly their original colors. */
	:global(.pdf-inverted canvas) {
		filter: invert(1) hue-rotate(180deg);
	}

	/* multiply on a dark page darkens the highlight to near-black; draw it
	   as a plain translucent overlay instead. */
	:global(.pdf-inverted .paperHighlight) {
		background: rgba(250, 204, 21, 0.3);
		mix-blend-mode: normal;
	}

	:global(.pdfLinkLayer) {
		position: absolute;
		inset: 0;
		pointer-events: none;
		z-index: 3;
	}

	:global(.pdfLinkAnnotation) {
		position: absolute;
		margin: 0;
		border: 0;
		border-radius: 2px;
		background: transparent;
		padding: 0;
		pointer-events: auto;
		cursor: pointer;
		transition:
			background-color 120ms ease,
			box-shadow 120ms ease;
	}

	:global(.pdfLinkAnnotation:hover) {
		background: hsl(var(--accent) / 0.1);
		box-shadow: inset 0 0 0 1px hsl(var(--accent) / 0.24);
	}

	:global(.pdfLinkAnnotation:focus-visible) {
		outline: 2px solid hsl(var(--accent) / 0.8);
		outline-offset: 1px;
	}

	:global(.pdfLinkTarget) {
		animation: pdf-link-arrival 900ms ease-out;
	}

	@keyframes pdf-link-arrival {
		0% {
			box-shadow: 0 0 0 3px hsl(var(--accent) / 0.5);
		}
		100% {
			box-shadow: 0 0 0 10px hsl(var(--accent) / 0);
		}
	}

	:global(.pdf-highlight-mode .textLayer :is(span, br)) {
		cursor: crosshair;
	}

	:global(.pdf-highlight-mode .textLayer ::selection) {
		background: rgba(250, 204, 21, 0.45);
	}
</style>
