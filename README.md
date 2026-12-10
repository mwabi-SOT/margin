# Margin

Margin is a small macOS menu-bar app for taking notes while you read. Highlight a passage in a PDF, web page or ebook and send it to Margin. A window opens with the text, the source (book or page name), the date and a box for your note. Press **Enter** to save.

Your saved notes are grouped by source. You can search them, edit them, and export them to Markdown.

## Capturing text

| How | Steps |
| --- | --- |
| Services menu | Highlight → right-click → **Services → Add to Margin** |
| Copy + shortcut | Highlight → **⌘C** → **⌃⌥N** |
| Shortcut only | Highlight → **⌃⌥N** (needs Accessibility permission) |

Press **⌃⌥L** to open the notes library.

To capture with a single shortcut, go to System Settings → Keyboard → Keyboard Shortcuts → Services → Text → *Add to Margin* and assign one.

The source name comes from the app you're reading in: the PDF file name in Preview, or the page title and URL in Safari and Chrome. The first time, macOS asks whether Margin may control that app. Margin uses this only to read the document's name.

## Build

Needs macOS 14 or later and Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh
```

This compiles `Sources/main.swift`, builds `Margin.app`, installs it to `~/Applications` and registers the Services menu item.

## Where things are stored

- Notes: `~/Library/Application Support/Margin/notes.json`
- Debug log: `~/Library/Logs/Margin.log`
