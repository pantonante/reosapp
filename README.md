# Re:OS

**A research operating system for people who read a lot of papers.**

Re:OS is a desktop app for organizing reading around the questions you're trying to answer. Instead of a flat pile of PDFs, you get *threads*: one per investigation, each with its own papers, notes, chats and synthesis. Claude helps along the way. It summarizes every paper, answers questions about one paper or a whole thread, and can work with your library from Claude Code or Claude Desktop.

Everything lives in plain folders on your disk. No account and no lock-in. The library is files you own.

---

## Organize by question, not by folder

- **Threads.** Start a thread for each thing you're figuring out, and give it a guiding research question. Nest threads into sub-threads by dragging one onto another. Mark each one active, paused, concluded or archived as the work moves on.
- **An Inbox for everything else.** Papers land in the Inbox until you file them. Drag a paper onto a thread to move it; its PDF, notes, highlights and chats go with it.
- **Library and Archive views** give you every paper at once and every finished thread.

## Add papers from anywhere

Paste an **arXiv**, **AlphaXiv**, **bioRxiv** or **medRxiv** link or ID and Re:OS fetches the metadata and the PDF. You can also drop in **any PDF**; Claude reads it and fills in title, authors and abstract for you. Or save a **web page** as a paper: blog posts, docs and reports get the same summary and chat as a PDF.

On an **iPhone**, save the page you're reading straight from Safari's share sheet. With a library in Backblaze B2, **Settings → Save from iPhone** creates a Shortcut for it, no app needed. The Shortcut saves only the link. It shows up in your Inbox on the Mac, where you choose to import it, open it or delete it.

## Summaries written for builders

Each paper gets a practical summary written by Claude. It covers what the paper does, what's new, and whether it matters, without the academic padding. Key figures and tables are cropped out of the PDF and placed inline. Summarize one paper or a whole thread in one go, and rate papers as you get through them.

Every summary is also tagged with **topics, domains and keywords** drawn from a shared library vocabulary, keeping tags consistent across hundreds of papers.

## Read properly

- A sharp, fast **PDF reader** with selectable text, **persistent highlights**, clickable links, and it remembers where you left off.
- **LaTeX everywhere**: titles, summaries, notes and chats render math properly.
- **Tabs that behave like your editor's**: preview tabs, drag to reorder, ⌘T quick-open, ⌘W to close, middle-click to open in the background. Re:OS reopens where you were.
- **Text zoom** (⌘+ / ⌘− / ⌘0) for notes, summaries and chats.
- Reading statuses (unread, reading, skimmed, read) so you always know where you stand.

## Chat with a paper, or a whole thread

Ask Claude about a single paper, or open a **thread chat** that can read across every paper, note and past conversation in the thread. Ask it to compare methods, find which paper covers an idea, or draft the thread's synthesis. Chats are saved, can be reopened as tabs, and let you pick **Sonnet or Opus** per conversation.

## Notes that cite their sources

Write markdown notes on a thread or on a single paper, with embedded images and video. Each paper has a Notes view for longer documents (yours, or ones Claude writes through MCP) plus a quick-notes scratchpad in its side panel, and both travel with the paper when you move it. Link papers inline, and the links open the paper. Notes are plain `.md` files, so they work with any other tool you use.

## A reading Queue with due dates

Queue papers you mean to read and give them a due date, with one-click picks for *Tomorrow*, *This week* or *Next week*. The Queue groups them into Overdue, Today, Tomorrow, Next 7 days and Later, and the sidebar shows a dot when something is due. Mark a paper as read straight from the list, and undo it if you clicked too soon.

## Use your library from Claude Code and Claude Desktop

Re:OS ships an **MCP server** (`mcp/`) that gives Claude direct access to your library from outside the app. Claude can:

- browse threads, search papers, and read summaries, notes, highlights and past chats;
- add papers from arXiv, bioRxiv, medRxiv, DOIs, publisher pages, PubMed Central or local PDFs. It hunts down an open-access PDF when there is one, and it never adds a paper twice;
- create threads, file papers into them, and write notes — on a thread or on a single paper — that cite papers inline.

Changes made through MCP show up when you switch back to the app, open a thread, or press ⌘R. So you can say *"do a literature review on diffusion policies and put it in a new thread"* and find the thread filled in.

## Your files, your library

```
<papers folder>/threads/<thread>/
├── meta.json
├── notes/                 # thread notes (markdown + media)
├── chats/                 # thread chats
└── papers/<id>/
    ├── paper.pdf
    ├── summary.md         # Claude's summary, tagged
    ├── notes.md           # quick notes
    ├── notes/             # paper notes (markdown + media)
    ├── highlights.json
    └── chats/
```

The folder is the source of truth; the app's database is only a cache you can rebuild any time. Put the folder in **Google Drive** to sync it across machines (Re:OS can even AirDrop a paper's Drive link), back it up however you like, or point other tools at it.

---

## Install

Re:OS runs on Apple Silicon Macs (M1 or later). Intel Macs aren't supported.

### 1. Install Claude Code

Paper summaries and chat run through the [Claude Code](https://claude.com/claude-code) CLI, on your own Claude subscription. Install it and sign in once:

```sh
curl -fsSL https://claude.ai/install.sh | bash
claude        # follow the sign-in prompt, then quit with /exit
```

For figures in summaries, also install poppler: `brew install poppler` (needs [Homebrew](https://brew.sh)). Without it, summaries still work, just without images. If macOS asks to install the command line developer tools the first time a summary runs, say yes; that provides `python3`.

### 2. Download Re:OS

Grab `ReOS_<version>_aarch64.dmg` from the [latest release](https://github.com/pantonante/reosapp/releases/latest), open it, and drag **ReOS** into **Applications**.

### 3. Open it the first time

Re:OS isn't signed with an Apple Developer ID, so the first time you open it macOS says it can't verify the app. To allow it:

1. Open ReOS from Applications. When the warning appears, click **Done** (not *Move to Trash*).
2. Open **System Settings → Privacy & Security**, scroll down to the message about ReOS, and click **Open Anyway**.
3. Open ReOS again and confirm with **Open Anyway**.

Or skip all that with one Terminal command:

```sh
xattr -dr com.apple.quarantine /Applications/ReOS.app
```

You only do this once per version. On first launch, Re:OS asks where to keep your papers folder. Settings live in `~/.reos/config.json`.

### 4. Optional: use your library from Claude Code or Claude Desktop

Each release also has `reos-mcp.mjs`, the MCP server in a single file. It needs [Node.js](https://nodejs.org) 18 or later. Save it somewhere stable, for example `~/.reos/reos-mcp.mjs`, then register it with Claude Code:

```sh
claude mcp add --scope user reos -- node ~/.reos/reos-mcp.mjs
```

For Claude Desktop, add this to `~/Library/Application Support/Claude/claude_desktop_config.json` (use the full path, `~` doesn't work here):

```json
{
  "mcpServers": {
    "reos": {
      "command": "node",
      "args": ["/Users/<you>/.reos/reos-mcp.mjs"]
    }
  }
}
```

### Updating

Download the new `.dmg` from [Releases](https://github.com/pantonante/reosapp/releases) and drag ReOS into Applications again, replacing the old one. Your papers and settings aren't touched. If you use the MCP server, replace `reos-mcp.mjs` too.

---

## Building from source

Needs Node.js, Rust, [`just`](https://github.com/casey/just) and the Claude Code CLI.

```sh
just install     # build ReOS.app and copy it to /Applications
npm run dev      # or run it in development
just dmg         # build the .dmg that releases ship
```

See [`mcp/README.md`](mcp/README.md) to build and connect the MCP server from source.

### Publishing a release

Releases are automatic. Every push to `main` runs the [Release workflow](.github/workflows/release.yml): if the version in `package.json` hasn't been released yet, it builds the `.dmg` and `reos-mcp.mjs` on GitHub and publishes them as release `v<version>` (about 10 minutes). If the version was already released, it does nothing. So bump the version in a commit, push, and friends get the update.
