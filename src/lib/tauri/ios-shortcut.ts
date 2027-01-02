import { invoke } from '@tauri-apps/api/core';

/** A link saved by the iPhone Shortcut, waiting in `_reos/incoming/`. */
export interface IncomingLink {
	fileName: string;
	fileId: string;
	url: string;
}

/** Empty when the library isn't in Backblaze B2. */
export async function listIncomingLinks(): Promise<IncomingLink[]> {
	return invoke<IncomingLink[]>('incoming_links');
}

export async function removeIncomingLink(link: IncomingLink): Promise<void> {
	await invoke('remove_incoming_link', { fileName: link.fileName, fileId: link.fileId });
}

/** Builds the signed Shortcut with this key inside; returns the file's path. */
export async function createIosShortcut(keyId: string, key: string): Promise<string> {
	return invoke<string>('create_ios_shortcut', { keyId, key });
}

export async function airdropFile(path: string): Promise<void> {
	await invoke('airdrop_file', { path });
}
