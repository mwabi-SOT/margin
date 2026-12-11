# Margin

Margin is a small macOS menu-bar app for taking notes while you read. Highlight a passage in a PDF, web page or ebook and send it to Margin. A window opens with the text, the source (book or page name), the date and a box for your note. Press **Enter** to save.

Your saved notes are grouped by source. You can search them, edit them, export them to Markdown, add voice notes, and read them from Claude Code over MCP.

## Capturing text

| How | Steps |
| --- | --- |
| Services menu | Highlight → right-click → **Services → Add to Margin** |
| Copy + shortcut | Highlight → **⌘C** → **⌃⌥N** |
| Shortcut only | Highlight → **⌃⌥N** (needs Accessibility permission) |

Press **⌃⌥L** to open the notes library.

To capture with a single shortcut, go to System Settings → Keyboard → Keyboard Shortcuts → Services → Text → *Add to Margin* and assign one.

The source name comes from the app you're reading in: the PDF file name in Preview, or the page title and URL in Safari and Chrome. The first time, macOS asks whether Margin may control that app. Margin uses this only to read the document's name.

## Voice notes

In the capture window, press **⌘R** or click the mic, then speak. You'll see the transcript appear as you talk. Press **⌘R** again to stop, and the text is added to your note. Pressing **Enter** while you're still talking saves what Margin has heard so far.

Margin uses Apple's speech recognition, and the audio stays on your Mac where that's supported. The first time, macOS asks for microphone and speech-recognition access.

## Use your notes from Claude Code (MCP)

Margin includes an MCP server, so Claude Code can read your notes. To connect it:

```bash
claude mcp add margin --scope user -- ~/Applications/Margin.app/Contents/MacOS/Margin --mcp
```

The server has four tools. All of them are read-only:

| Tool | What it does |
| --- | --- |
| `list_sources` | Lists every book or page that has notes, with counts and the latest date |
| `search_notes` | Searches quotes, notes and source names, optionally within one source |
| `get_source_notes` | Returns every highlight and note for one book or page |
| `recent_notes` | Returns your latest highlights and notes |

You can then ask Claude Code things like "What did I note about Made to Stick?" or "Pull my notes on storytelling into a script outline."

## Build

Needs macOS 14 or later and Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh
```

This compiles `Sources/main.swift`, builds `Margin.app`, installs it to `~/Applications` and registers the Services menu item.

## Where things are stored

- Notes: `~/Library/Application Support/Margin/notes.json`
- Debug log: `~/Library/Logs/Margin.log`
