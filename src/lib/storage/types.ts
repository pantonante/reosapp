// Where the library lives. Everything that touches library files goes through
// a LibraryStorage so the same code can run against a local folder (the Mac
// app, including a Google Drive for desktop folder) or a remote backend (the
// Google Drive API, for the iOS apps).
//
// Paths are *library paths*: POSIX, relative to the library root, e.g.
// `threads/inbox/papers/2401.01234/meta.json`. A backend with a local folder
// also accepts absolute paths, which is what Paper.pdfPath and the other
// resolved paths hold on the Mac.

export type DirEntry = { name: string; isDirectory: boolean; isFile: boolean };

export interface LibraryStorage {
	/**
	 * The path other code should hold on to: an absolute path when the library
	 * is a local folder (needed by the Claude CLI, Finder, and pdfPath), the
	 * library path unchanged otherwise. Every method below accepts it.
	 */
	resolve(path: string): Promise<string>;
	/** Inverse of resolve: the library path for a resolved path under the root. */
	relative(path: string): Promise<string>;
	exists(path: string): Promise<boolean>;
	/** File contents, or null when the file does not exist. */
	readText(path: string): Promise<string | null>;
	readBytes(path: string): Promise<Uint8Array<ArrayBuffer> | null>;
	/** Writes a file, creating its parent folders. */
	writeText(path: string, content: string): Promise<void>;
	writeBytes(path: string, bytes: Uint8Array): Promise<void>;
	/** Creates a folder (and its parents) if missing. */
	ensureDir(path: string): Promise<void>;
	/** Entries of a folder; [] when it does not exist. Throws when listing fails. */
	list(path: string): Promise<DirEntry[]>;
	/** Last-modified time, or null when unknown or missing. */
	modifiedAt(path: string): Promise<Date | null>;
	/** Removes a file or a folder with its contents; no-op when missing. */
	remove(path: string): Promise<void>;
	/** Moves a file or folder, replacing anything already at `to`. */
	move(from: string, to: string): Promise<void>;
}
