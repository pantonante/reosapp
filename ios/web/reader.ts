// Renders one summary.md or note inside the iPad app's web view. Swift calls
// window.reos.render(…) / window.reos.style(…); links go back through
// WKNavigationDelegate. Library files are served at reos://app/lib/<path>.
import 'katex/dist/katex.min.css';
import './reader.css';
import { Marked } from 'marked';
import { katexExtension } from '$lib/utils/markdown-katex';
import { parseSummaryFrontmatter } from '$lib/summary-meta';
import { BARE_MEDIA_PATH, isVideoPath, PAPER_LINK_SCHEME } from '$lib/note-format';

type Payload = {
	kind: 'summary' | 'note';
	markdown: string;
	/** Library folder that relative media paths start from. */
	base: string;
	title?: string;
	date?: string;
	/** Paper ids (and app ids) in the library, to mark dead links. */
	papers: string[];
};

const marked = new Marked({ async: false });
marked.use(katexExtension());
const SPACED_IMAGE_RE = new RegExp(
	String.raw`^!\[([^\]]*)\]\(\s*(${BARE_MEDIA_PATH})(?:\s+"([^"]*)")?\s*\)`
);
marked.use({
	extensions: [
		{
			name: 'spacedImage',
			level: 'inline',
			start: (src) => src.match(/!\[/)?.index,
			tokenizer(src) {
				const m = SPACED_IMAGE_RE.exec(src);
				if (!m || !/\s/.test(m[2])) return undefined;
				return { type: 'image', raw: m[0], text: m[1], href: m[2], title: m[3] ?? null };
			}
		}
	]
});

function decode(s: string): string {
	try {
		return decodeURIComponent(s);
	} catch {
		return s;
	}
}

/** URL of a local media file. Absolute Mac paths are cut down to the library path. */
function mediaUrl(src: string, base: string): string | null {
	const path = decode(src.replace(/^file:\/\//i, ''));
	let key: string;
	if (path.startsWith('/')) {
		const at = path.indexOf('/threads/');
		if (at === -1) return null;
		key = path.slice(at + 1);
	} else {
		key = `${base}/${path}`;
	}
	const parts: string[] = [];
	for (const p of key.split('/')) {
		if (p === '..') parts.pop();
		else if (p && p !== '.') parts.push(p);
	}
	return `reos://app/lib/${parts.map(encodeURIComponent).join('/')}`;
}

const contentNodes = (el: Element) =>
	[...el.childNodes].filter(
		(n) => n.nodeName !== 'BR' && !(n.nodeType === Node.TEXT_NODE && !n.textContent?.trim())
	);
const isCaption = (nodes: Node[]) => nodes.length === 1 && nodes[0].nodeName === 'EM';

/** `![…](figure)` plus the italic line under it becomes a <figure>, as on the Mac. */
function buildFigures(root: DocumentFragment) {
	for (const p of [...root.querySelectorAll('p')]) {
		const [img, ...rest] = contentNodes(p);
		if (img?.nodeName !== 'IMG') continue;
		let caption: Node | null = null;
		if (isCaption(rest)) caption = rest[0];
		else if (rest.length > 0) continue;
		else {
			const next = p.nextElementSibling;
			if (next?.nodeName === 'P' && isCaption(contentNodes(next))) {
				caption = contentNodes(next)[0];
				next.remove();
			}
		}
		const figure = document.createElement('figure');
		figure.append(img);
		if (caption) {
			const el = document.createElement('figcaption');
			el.append(...caption.childNodes);
			figure.append(el);
		}
		p.replaceWith(figure);
	}
}

function chipRow(label: string, items: string[], cls: string): HTMLElement | null {
	if (!items.length) return null;
	const row = document.createElement('div');
	row.className = 'chips';
	const name = document.createElement('span');
	name.className = 'meta-label';
	name.textContent = label;
	row.append(name);
	for (const item of items) {
		const chip = document.createElement('span');
		chip.className = `chip ${cls}`;
		chip.textContent = item;
		row.append(chip);
	}
	return row;
}

function render(p: Payload) {
	const doc = document.getElementById('doc')!;
	doc.className = p.kind;
	doc.replaceChildren();

	let body = p.markdown;
	if (p.kind === 'summary') {
		const parsed = parseSummaryFrontmatter(body);
		body = parsed.body;
		const meta = document.createElement('div');
		meta.className = 'summary-meta';
		for (const row of [
			chipRow('Topics', parsed.meta?.topics ?? [], 'chip-topic'),
			chipRow('Domains', parsed.meta?.domains ?? [], ''),
			chipRow('Keywords', parsed.meta?.keywords ?? [], 'chip-keyword')
		])
			if (row) meta.append(row);
		if (meta.childElementCount) doc.append(meta);
	} else {
		if (p.title && !new RegExp('^\\s*#\\s').test(body)) {
			const h = document.createElement('h1');
			h.textContent = p.title;
			doc.append(h);
		}
		if (p.date) {
			const d = document.createElement('div');
			d.className = 'note-date';
			const text = document.createElement('span'); // its own font: the line's width is in ch
			text.textContent = `Updated ${p.date}`;
			d.append(text);
			doc.append(d);
		}
	}

	const tpl = document.createElement('template');
	tpl.innerHTML = marked.parse(body) as string;
	for (const img of [...tpl.content.querySelectorAll('img[src]')]) {
		const src = img.getAttribute('src')!;
		if (!isVideoPath(src)) continue;
		const video = document.createElement('video');
		video.controls = true;
		video.playsInline = true;
		video.setAttribute('src', src);
		img.replaceWith(video);
	}
	for (const el of tpl.content.querySelectorAll('img[src], video[src], source[src]')) {
		const src = el.getAttribute('src')!;
		if (/^(https?:|data:)/i.test(src)) continue;
		const url = mediaUrl(src, p.base);
		if (url) el.setAttribute('src', url);
		else el.removeAttribute('src');
		el.addEventListener('error', () => {
			el.classList.add('missing');
			if (!el.getAttribute('alt')) el.setAttribute('alt', 'Figure not available offline');
		});
	}
	if (p.kind === 'summary') buildFigures(tpl.content);
	const known = new Set(p.papers);
	for (const a of tpl.content.querySelectorAll(`a[href^="${PAPER_LINK_SCHEME}"]`)) {
		const ref = decode(a.getAttribute('href')!.slice(PAPER_LINK_SCHEME.length));
		if (!known.has(ref)) a.classList.add('paper-link-missing');
	}
	doc.append(tpl.content);
	document.documentElement.dataset.ready = 'true';
}

function style(theme: string, size: number) {
	document.documentElement.dataset.theme = theme;
	document.documentElement.style.setProperty('--size', `${size}px`);
}

(window as unknown as { reos: unknown }).reos = { render, style };
