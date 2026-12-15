// The library's folder layout, as library paths (see ./types.ts). Shared by
// every storage backend and, in spirit, by the MCP server (mcp/src), which
// writes the same layout.

export const INBOX_SLUG = 'inbox';

export function joinPath(...parts: string[]): string {
	return parts
		.filter((p) => p !== '')
		.map((p, i) => (i === 0 ? p.replace(/\/+$/, '') : p.replace(/^\/+|\/+$/g, '')))
		.join('/');
}

export const layout = {
	threads: 'threads',
	thread: (slug: string) => joinPath('threads', slug),
	threadMeta: (slug: string) => joinPath('threads', slug, 'meta.json'),
	threadPapers: (slug: string) => joinPath('threads', slug, 'papers'),
	threadChats: (slug: string) => joinPath('threads', slug, 'chats'),
	paper: (slug: string, arxivId: string) => joinPath('threads', slug, 'papers', arxivId),
	paperFile: (slug: string, arxivId: string, name: string) =>
		joinPath('threads', slug, 'papers', arxivId, name),
	/** Shared meta folder: vocabulary, the change stamp, the cache snapshot. */
	reosMeta: '_reos',
	/** Bumped by anything that writes the library behind the Mac app's back. */
	changeStamp: '_reos/external-changes.json',
	/** Read-only copy of the Mac app's SQLite cache, for other devices. */
	snapshot: '_reos/index.db',
	snapshotTmp: '_reos/index.tmp.db'
};
