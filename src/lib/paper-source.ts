import { canonicalizeArxivInput, downloadArxivPdf, extractArxivId, fetchArxivPaper } from './arxiv';
import { biorxivPaperId, downloadBiorxivPdf, extractBiorxivRef, fetchBiorxivPaper } from './biorxiv';
import { prepareWebSource } from './web';
import type { Paper } from './types';

/** What a pasted or saved link/ID points at, and how to fetch it. */
export type PaperSource =
	| {
			kind: 'preprint';
			arxivId: string;
			fetchPaper: () => Promise<Paper>;
			downloadPdf: (paper: Paper) => Promise<Uint8Array>;
	  }
	| { kind: 'web'; webId: string; url: string };

export async function resolvePaperSource(raw: string): Promise<PaperSource | null> {
	const input = canonicalizeArxivInput(raw);
	// bioRxiv/medRxiv links (and bare dated DOIs) get the preprint pipeline,
	// not the generic webpage one.
	const biorxivRef = extractBiorxivRef(input);
	if (biorxivRef) {
		return {
			kind: 'preprint',
			arxivId: biorxivPaperId(biorxivRef),
			fetchPaper: () => fetchBiorxivPaper(biorxivRef),
			downloadPdf: (paper) => downloadBiorxivPdf(paper.arxivUrl)
		};
	}
	// If the input is a non-arxiv URL, take the webpage path even when the
	// Arxiv regex happens to match a number pattern inside the URL (e.g.
	// `example.com/2024.0123/...`). Only short-circuit to Arxiv when the
	// URL host is arxiv.org or the input isn't a URL at all.
	const prepared = await prepareWebSource(input);
	const isArxivHost = prepared
		? /(^|\.)arxiv\.org$/i.test(new URL(prepared.normalizedUrl).hostname)
		: false;
	const arxivId = extractArxivId(input);
	if (arxivId && (isArxivHost || !prepared)) {
		return {
			kind: 'preprint',
			arxivId,
			fetchPaper: () => fetchArxivPaper(arxivId),
			downloadPdf: () => downloadArxivPdf(arxivId)
		};
	}
	return prepared ? { kind: 'web', webId: prepared.webId, url: prepared.normalizedUrl } : null;
}
