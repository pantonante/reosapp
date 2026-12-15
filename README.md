# Re:OS

**A research operating system for people who read a lot of papers.**

Re:OS is a desktop app for organizing reading around the questions you're trying to answer. Instead of a flat pile of PDFs, you get *threads*: one per investigation, each with its own papers, notes, chats and synthesis. Claude helps along the way. It summarizes every paper, answers questions about one paper or a whole thread, and can work with your library from Claude Code or Claude Desktop.

Everything lives in plain folders on your disk. No account and no lock-in. The library is files you own.

---

## Organize by question, not by folder

- **Threads.** Start a thread for each thing you're figuring out, and give it a guiding research question. Nest threads into sub-threads by dragging one onto another. Mark each one active, paused, concluded or archived as the work moves on.
- **An Inbox for everything else.** Papers land in the Inbox until you file them. Drag a paper onto a thread to move it; its PDF, notes, highlights and chats go with it.
- **Library, Archive and Graph views** give you every paper at once, every finished thread, and the connections between them.

## Add papers from anywhere

Paste an **arXiv**, **AlphaXiv**, **bioRxiv** or **medRxiv** link or ID and Re:OS fetches the metadata and the PDF. You can also drop in **any PDF**; Claude reads it and fills in title, authors and abstract for you. Or save a **web page** as a paper: blog posts, docs and reports get the same summary and chat as a PDF.

## Summaries written for builders

Each paper gets a practical summary written by Claude. It covers what the paper does, what's new, and whether it matters, without the academic padding. Key figures and tables are cropped out of the PDF and placed inline. Summarize one paper or a whole thread in one go, and rate papers as you get through them.

Every summary is also tagged with **topics, domains and keywords** drawn from a shared library vocabulary. Tags stay consistent across hundreds of papers, which is what powers the Graph.

## See how your reading connects

The **Graph** view links papers that share topics, domains or keywords. That surfaces the "Gaussian splatting for robotics" paper sitting next to the "Gaussian splatting for space telescopes" one, even though they live in different threads.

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

Changes made through MCP show up in the open app within seconds. So you can say *"do a literature review on diffusion policies and put it in a new thread"* and watch the thread fill in.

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

## Getting started

Re:OS is a macOS app built with Tauri and SvelteKit. Paper summaries and chat use the [Claude Code](https://claude.com/claude-code) CLI, so you need it installed and signed in.

```sh
make install     # build ReOS.app and copy it to /Applications
npm run dev      # or run it in development
```

On first launch, Re:OS asks where to keep your papers folder. Settings live in `~/.reos/config.json`. See [`mcp/README.md`](mcp/README.md) to connect the MCP server to Claude.
