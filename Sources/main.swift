// Margin — highlight text anywhere, press ⌃⌥N, add a note, press Enter.
// Notes are stored in ~/Library/Application Support/Margin/notes.json

import Cocoa
import SwiftUI
import Carbon.HIToolbox
import ApplicationServices
import UniformTypeIdentifiers
import Combine
import Speech
import AVFoundation

// MARK: - Debug log (~/Library/Logs/Margin.log)

func mlog(_ msg: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Margin.log")
    let line = "\(Date().formatted(date: .omitted, time: .standard))  \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

// MARK: - Model & storage

struct Clip: Codable, Identifiable, Hashable {
    var id = UUID()
    var quote: String
    var source: String
    var page: String?
    var app: String
    var filePath: String?
    var url: String?
    var date: Date
    var note: String
}

final class Store: ObservableObject {
    static let shared = Store()
    @Published var clips: [Clip] = []
    let fileURL: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Margin", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("notes.json")
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        clips = (try? dec.decode([Clip].self, from: data)) ?? []
    }

    func save() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(clips) { try? data.write(to: fileURL, options: .atomic) }
    }

    func add(_ c: Clip) { clips.insert(c, at: 0); save() }
    func update(_ c: Clip) {
        if let i = clips.firstIndex(where: { $0.id == c.id }) { clips[i] = c; save() }
    }
    func delete(_ c: Clip) { clips.removeAll { $0.id == c.id }; save() }

    static func markdown(_ clips: [Clip]) -> String {
        var out = "# Reading notes\n\n"
        let groups = Dictionary(grouping: clips, by: \.source)
        for source in groups.keys.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            out += "## \(source)\n\n"
            for c in groups[source]!.sorted(by: { $0.date < $1.date }) {
                out += c.quote.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "> \($0)" }.joined(separator: "\n") + "\n\n"
                if !c.note.isEmpty { out += c.note + "\n\n" }
                var meta = c.date.formatted(date: .abbreviated, time: .shortened)
                if let p = c.page { meta = "p. \(p) · " + meta }
                if let u = c.url { meta += " · \(u)" }
                out += "_\(meta)_\n\n---\n\n"
            }
        }
        return out
    }
}

// MARK: - Capturing selected text + source

struct Captured {
    var text: String
    var source: String
    var page: String?
    var app: String
    var filePath: String?
    var url: String?
}

enum Capturer {
    private static func ax(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }

    static var lastClipboardCount = NSPasteboard.general.changeCount

    /// "_OceanofPDF.com_Made_to_Stick_-_Chip_Heath" → "Made to Stick – Chip Heath"
    static func cleanName(_ raw: String) -> String {
        var n = raw.replacingOccurrences(of: "_", with: " ")
        n = n.replacingOccurrences(of: #"(?i)\.(pdf|epub|mobi|azw3?)$"#, with: "", options: .regularExpression)
        n = n.replacingOccurrences(
            of: #"(?i)(oceanofpdf\.com|z-?lib(rary)?(\.\w+)?|libgen(\.\w+)?|pdfdrive(\.com)?|annas?-archive(\.\w+)?|www\.\S+)"#,
            with: "", options: .regularExpression)
        n = n.replacingOccurrences(of: #"\(\s*\)|\[\s*\]"#, with: "", options: .regularExpression)
        n = n.replacingOccurrences(of: #"\s+-\s+"#, with: " – ", options: .regularExpression)
        n = n.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return n.trimmingCharacters(in: CharacterSet(charactersIn: " -–_.,"))
    }

    /// Asks Preview / Safari / Chrome / Books directly for the document name, path or URL.
    /// Works without Accessibility (macOS asks once for permission to control that app).
    static func scriptedSource(_ bundleID: String?) -> (name: String?, path: String?, url: String?) {
        let script: String
        switch bundleID {
        case "com.apple.Preview":
            script = "tell application id \"com.apple.Preview\" to return {name of front document, path of front document, \"\"}"
        case "com.apple.Safari":
            script = "tell application id \"com.apple.Safari\" to return {name of front document, \"\", URL of front document}"
        case "com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser":
            script = "tell application id \"\(bundleID!)\" to tell active tab of front window to return {title, \"\", URL}"
        default:
            return (nil, nil, nil)
        }
        var err: NSDictionary?
        guard let res = NSAppleScript(source: script)?.executeAndReturnError(&err), res.numberOfItems >= 3 else {
            mlog("applescript failed for \(bundleID ?? "?"): \(err ?? [:])")
            return (nil, nil, nil)
        }
        func item(_ i: Int) -> String? {
            let v = res.atIndex(i)?.stringValue?.trimmingCharacters(in: .whitespaces)
            return (v?.isEmpty ?? true) ? nil : v
        }
        return (item(1), item(2), item(3))
    }

    static func capture(from front: NSRunningApplication?, provided: String? = nil, completion: @escaping (Captured) -> Void) {
        let appName = front?.localizedName ?? "Unknown app"
        var title: String?
        var filePath: String?
        var axSelected: String?

        if let pid = front?.processIdentifier, AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(pid)
            if let w = ax(axApp, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() {
                let win = w as! AXUIElement
                title = ax(win, kAXTitleAttribute) as? String
                if let doc = ax(win, kAXDocumentAttribute) as? String, let u = URL(string: doc), u.isFileURL {
                    filePath = u.path
                }
            }
            if let f = ax(axApp, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() {
                axSelected = ax(f as! AXUIElement, kAXSelectedTextAttribute) as? String
            }
        }

        let scripted = scriptedSource(front?.bundleIdentifier)
        if filePath == nil { filePath = scripted.path }
        let link = scripted.url
        if title == nil { title = scripted.name }

        // Work out a clean source name: PDF/document file name > window title > app name
        var source = appName
        if let fp = filePath {
            source = cleanName(URL(fileURLWithPath: fp).deletingPathExtension().lastPathComponent)
        } else if let t = title, !t.trimmingCharacters(in: .whitespaces).isEmpty {
            source = cleanName(t)
        }
        if source.isEmpty { source = appName }
        var page: String?
        if let t = title, let r = t.range(of: #"[Pp]age\s+(\d+)"#, options: .regularExpression) {
            page = String(t[r]).components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
        }

        mlog("capture: app=\(appName) trusted=\(AXIsProcessTrusted()) title=\(title ?? "nil") file=\(filePath ?? "nil") axSelected=\(axSelected?.count ?? -1) chars")
        func done(_ text: String) {
            completion(Captured(text: text, source: source, page: page, app: appName, filePath: filePath, url: link))
        }
        if let s = provided?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { done(s); return }
        if let s = axSelected?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { done(s); return }

        let pb = NSPasteboard.general
        // No Accessibility permission: we can't press ⌘C for you, so use whatever you copied
        // since the last capture.
        if !AXIsProcessTrusted() {
            var text = ""
            if pb.changeCount != lastClipboardCount {
                text = pb.string(forType: .string) ?? ""
                lastClipboardCount = pb.changeCount
            }
            mlog("no accessibility: using clipboard (\(text.count) chars)")
            done(text.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }

        // Fallback: press ⌘C in the reading app, read the clipboard, then put the old clipboard back.
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        let before = pb.changeCount
        sendCopy()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            var text = ""
            mlog("copy fallback: clipboard changed=\(pb.changeCount != before)")
            if pb.changeCount != before {
                text = (pb.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                pb.clearContents()
                if !saved.isEmpty { pb.writeObjects(saved) }
            }
            lastClipboardCount = pb.changeCount
            done(text)
        }
    }

    private static func sendCopy() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let key = CGKeyCode(kVK_ANSI_C)
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

// MARK: - Global hotkeys

final class HotKeys {
    static var handlers: [UInt32: () -> Void] = [:]
    static var refs: [EventHotKeyRef?] = []
    static var installed = false

    static func register(id: UInt32, key: Int, modifiers: Int, _ handler: @escaping () -> Void) {
        handlers[id] = handler
        if !installed {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                let id = hk.id
                mlog("hotkey pressed: \(id)")
                DispatchQueue.main.async { HotKeys.handlers[id]?() }
                return noErr
            }, 1, &spec, nil, nil)
            installed = true
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: OSType(0x4D52474E), id: id),
                            GetApplicationEventTarget(), 0, &ref)
        mlog("register hotkey \(id): status=\(status)")
        refs.append(ref)
    }
}

// MARK: - Voice notes (on-device speech-to-text)

final class VoiceRecorder: ObservableObject {
    @Published var isRecording = false
    @Published var partial = ""
    @Published var error: String?
    /// Fires once with the full transcript when a recording ends.
    let finished = PassthroughSubject<String, Never>()

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    func toggle() { isRecording ? stop() : start() }

    func start() {
        error = nil
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    self.error = "Speech recognition is off for Margin. Turn it on in System Settings → Privacy & Security → Speech Recognition."
                    mlog("speech auth: \(status.rawValue)")
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    DispatchQueue.main.async {
                        if ok { self.begin() } else {
                            self.error = "Microphone access is off for Margin. Turn it on in System Settings → Privacy & Security → Microphone."
                            mlog("mic denied")
                        }
                    }
                }
            }
        }
    }

    private func begin() {
        guard let recognizer, recognizer.isAvailable else {
            error = "Speech recognition isn't available right now."
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req

        let input = engine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buf, _ in
            req.append(buf)
        }
        engine.prepare()
        do { try engine.start() } catch {
            self.error = "Couldn't start the microphone: \(error.localizedDescription)"
            mlog("engine start failed: \(error)")
            return
        }
        partial = ""
        isRecording = true
        mlog("voice: recording (on-device=\(req.requiresOnDeviceRecognition))")

        task = recognizer.recognitionTask(with: req) { [weak self] result, err in
            DispatchQueue.main.async {
                guard let self else { return }
                if let r = result {
                    self.partial = r.bestTranscription.formattedString
                    if r.isFinal { self.complete() }
                }
                if let err {
                    mlog("voice: recognition ended: \(err.localizedDescription)")
                    self.complete()
                }
            }
        }
    }

    private func stopAudio() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
    }

    /// Stop listening; the final transcript arrives via `finished`.
    func stop() {
        stopAudio()
        isRecording = false
        // Safety net in case the recognizer never sends a final result.
        let current = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if let self, self.task != nil, self.task === current { self.complete() }
        }
    }

    private func complete() {
        guard task != nil else { return }
        stopAudio()
        task = nil
        request = nil
        isRecording = false
        let text = partial
        partial = ""
        mlog("voice: transcript \(text.count) chars")
        finished.send(text)
    }

    /// Stop without delivering anything (window closed or note already saved).
    func cancel() {
        task?.cancel()
        task = nil
        stopAudio()
        request = nil
        isRecording = false
        partial = ""
    }
}

// MARK: - Capture window

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct CaptureView: View {
    @State var quote: String
    @State var source: String
    @State var page: String
    let captured: Captured
    let date = Date()
    let needsAccess: Bool
    var onSave: (Clip) -> Void
    var onCancel: () -> Void

    @State private var note = ""
    @State private var didSave = false
    @StateObject private var voice = VoiceRecorder()
    @FocusState private var noteFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "book.closed.fill").foregroundStyle(Color.accentColor)
                TextField("Source", text: $source).textFieldStyle(.plain).font(.headline)
                TextField("Page", text: $page).textFieldStyle(.plain).frame(width: 50)
                    .multilineTextAlignment(.trailing).foregroundStyle(.secondary)
            }
            Text(date.formatted(date: .complete, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)

            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(width: 3)
                TextEditor(text: $quote)
                    .font(.system(size: 14, design: .serif))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 60, maxHeight: 160)
            }
            .fixedSize(horizontal: false, vertical: true)

            if quote.isEmpty {
                Text(needsAccess
                     ? "No text came through. Either press ⌘C before ⌃⌥N, or right-click the highlight → Services → Add to Margin. You can also paste it above."
                     : "Nothing was highlighted — paste or type the passage above.")
                    .font(.caption).foregroundStyle(.orange)
            }

            HStack(alignment: .top, spacing: 8) {
                TextField("Add your note… or press ⌘R to speak it", text: $note, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3...10)
                    .focused($noteFocused)
                    .onSubmit(save)
                Button { voice.toggle() } label: {
                    Image(systemName: voice.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(voice.isRecording ? Color.red : Color.accentColor)
                        .symbolEffect(.pulse, isActive: voice.isRecording)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("r", modifiers: .command)
                .help(voice.isRecording ? "Stop recording (⌘R)" : "Record a voice note (⌘R)")
            }

            if voice.isRecording {
                HStack(alignment: .top, spacing: 6) {
                    Circle().fill(Color.red).frame(width: 7, height: 7).padding(.top, 5)
                    Text(voice.partial.isEmpty ? "Listening…" : voice.partial)
                        .font(.callout).italic().foregroundStyle(.secondary)
                }
            }
            if let err = voice.error {
                Text(err).font(.caption).foregroundStyle(.orange)
            }

            HStack {
                Text("↩ save   ⌘R voice   ⌥↩ new line   esc cancel").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20).padding(.top, 26).padding(.bottom, 18)
        .frame(width: 540)
        .onAppear { DispatchQueue.main.async { noteFocused = true } }
        .onReceive(voice.finished) { appendSpoken($0) }
        .onDisappear { voice.cancel() }
    }

    func appendSpoken(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        note = note.trimmingCharacters(in: .whitespaces).isEmpty ? t : note + " " + t
    }

    func save() {
        guard !didSave else { return }
        didSave = true
        if voice.isRecording {          // Enter while still talking: keep what was heard so far
            appendSpoken(voice.partial)
            voice.cancel()
        }
        let p = page.trimmingCharacters(in: .whitespaces)
        onSave(Clip(quote: quote.trimmingCharacters(in: .whitespacesAndNewlines),
                    source: source.trimmingCharacters(in: .whitespaces).isEmpty ? captured.app : source,
                    page: p.isEmpty ? nil : p,
                    app: captured.app, filePath: captured.filePath, url: captured.url, date: date,
                    note: note.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
}

// MARK: - Library window

struct ClipCard: View {
    let clip: Clip
    @ObservedObject var store = Store.shared
    @State private var editing = false
    @State private var draft = ""
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(clip.source).font(.subheadline.weight(.semibold))
                if let p = clip.page { Text("p. \(p)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(clip.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            if !clip.quote.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(width: 3)
                    Text(clip.quote).font(.system(size: 14, design: .serif)).textSelection(.enabled)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if editing {
                TextField("Note", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...10)
                    .onSubmit(commit)
                HStack {
                    Button("Save", action: commit).keyboardShortcut(.defaultAction)
                    Button("Cancel") { editing = false }
                }
            } else if !clip.note.isEmpty {
                Text(clip.note).textSelection(.enabled)
            }
            HStack(spacing: 14) {
                Button(clip.note.isEmpty ? "Add note" : "Edit note") { draft = clip.note; editing = true }
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Store.markdown([clip]), forType: .string)
                }
                if let fp = clip.filePath {
                    Button("Open source") { NSWorkspace.shared.open(URL(fileURLWithPath: fp)) }
                } else if let u = clip.url, let url = URL(string: u) {
                    Button("Open link") { NSWorkspace.shared.open(url) }
                }
                Spacer()
                Button { confirmDelete = true } label: { Image(systemName: "trash") }
            }
            .buttonStyle(.borderless).font(.caption)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
        .confirmationDialog("Delete this note?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { store.delete(clip) }
        }
    }

    func commit() {
        var c = clip
        c.note = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        store.update(c)
        editing = false
    }
}

struct LibraryView: View {
    @ObservedObject var store = Store.shared
    @State private var selection: String? = "__all__"
    @State private var search = ""

    var sources: [(name: String, count: Int)] {
        Dictionary(grouping: store.clips, by: \.source)
            .map { ($0.key, $0.value.count) }
            .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    var filtered: [Clip] {
        store.clips.filter { c in
            (selection == nil || selection == "__all__" || c.source == selection) &&
            (search.isEmpty || [c.quote, c.note, c.source].contains { $0.localizedCaseInsensitiveContains(search) })
        }
        .sorted { $0.date > $1.date }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("All notes", systemImage: "tray.full").badge(store.clips.count).tag("__all__")
                Section("Sources") {
                    ForEach(sources, id: \.name) { s in
                        Label(s.name, systemImage: "doc.text").badge(s.count).tag(s.name)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            Group {
                if filtered.isEmpty {
                    ContentUnavailableView(store.clips.isEmpty ? "No notes yet" : "No matches",
                                           systemImage: "text.quote",
                                           description: Text("Highlight text in any app and press ⌃⌥N."))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(filtered) { ClipCard(clip: $0) }
                        }
                        .padding(20)
                    }
                }
            }
            .toolbar {
                Button { export() } label: { Label("Export Markdown", systemImage: "square.and.arrow.up") }
                    .help("Export the notes shown to a Markdown file")
            }
        }
        .searchable(text: $search, prompt: "Search notes")
    }

    func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        let name = (selection == nil || selection == "__all__") ? "Reading notes" : selection!
        panel.nameFieldStringValue = "\(name).md"
        if panel.runModal() == .OK, let url = panel.url {
            try? Store.markdown(filtered).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - MCP server (run as `Margin --mcp`; lets Claude Code read your notes)

enum MCPServer {
    static let tools: [[String: Any]] = [
        tool("list_sources",
             "List every book, PDF or web page that has notes in Margin, with note counts and the date of the latest note.",
             [:], []),
        tool("search_notes",
             "Search highlights and notes (case-insensitive) across all sources. Optionally limit to one source.",
             ["query": ["type": "string", "description": "Words to look for in the quote, note or source name"],
              "source": ["type": "string", "description": "Optional: only search this source (partial name is fine)"],
              "limit": ["type": "integer", "description": "Max results (default 25)"]],
             ["query"]),
        tool("get_source_notes",
             "Get every highlight and note for one book / PDF / web page, oldest first. Partial names match.",
             ["source": ["type": "string", "description": "Source name, e.g. 'Made to Stick'"]],
             ["source"]),
        tool("recent_notes",
             "Get the most recent highlights and notes across all sources, newest first.",
             ["limit": ["type": "integer", "description": "How many (default 10)"]],
             []),
    ]

    static func tool(_ name: String, _ desc: String, _ props: [String: Any], _ required: [String]) -> [String: Any] {
        ["name": name, "description": desc, "annotations": ["readOnlyHint": true],
         "inputSchema": ["type": "object", "properties": props, "required": required] as [String: Any]]
    }

    static func loadClips() -> [Clip] {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Margin/notes.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Clip].self, from: data)) ?? []
    }

    static func render(_ clips: [Clip], showSource: Bool = true) -> String {
        clips.map { c in
            var lines: [String] = []
            var head = showSource ? "**\(c.source)**" : ""
            if let p = c.page { head += head.isEmpty ? "p. \(p)" : " · p. \(p)" }
            let stamp = ISO8601DateFormatter().string(from: c.date)
            lines.append(head.isEmpty ? stamp : "\(head) · \(stamp)")
            if !c.quote.isEmpty { lines.append(c.quote.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")) }
            if !c.note.isEmpty { lines.append("Note: \(c.note)") }
            if let u = c.url { lines.append("Link: \(u)") } else if let f = c.filePath { lines.append("File: \(f)") }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n---\n\n")
    }

    static func matches(_ c: Clip, source: String) -> Bool {
        c.source.localizedCaseInsensitiveContains(source)
    }

    static func call(_ name: String, _ args: [String: Any]) -> (String, Bool) {
        let clips = loadClips()
        let limit = (args["limit"] as? Int) ?? (args["limit"] as? String).flatMap(Int.init)
        switch name {
        case "list_sources":
            if clips.isEmpty { return ("No notes saved yet.", false) }
            let groups = Dictionary(grouping: clips, by: \.source)
            let rows = groups.map { (src, cs) -> (String, Int, Date) in (src, cs.count, cs.map(\.date).max()!) }
                .sorted { $0.2 > $1.2 }
                .map { "- \($0.0) — \($0.1) note\($0.1 == 1 ? "" : "s"), latest \($0.2.formatted(date: .abbreviated, time: .omitted))" }
            return ("\(clips.count) notes across \(groups.count) sources:\n" + rows.joined(separator: "\n"), false)

        case "search_notes":
            guard let q = (args["query"] as? String)?.trimmingCharacters(in: .whitespaces), !q.isEmpty else {
                return ("`query` is required.", true)
            }
            let src = (args["source"] as? String) ?? ""
            let words = q.lowercased().split(separator: " ").map(String.init)
            let hits = clips.filter { c in
                (src.isEmpty || matches(c, source: src)) &&
                words.allSatisfy { w in [c.quote, c.note, c.source].contains { $0.lowercased().contains(w) } }
            }.sorted { $0.date > $1.date }.prefix(limit ?? 25)
            return hits.isEmpty ? ("No notes match \"\(q)\".", false)
                                : ("\(hits.count) match(es):\n\n" + render(Array(hits)), false)

        case "get_source_notes":
            guard let src = args["source"] as? String, !src.isEmpty else { return ("`source` is required.", true) }
            let hits = clips.filter { matches($0, source: src) }.sorted { $0.date < $1.date }
            if hits.isEmpty {
                let names = Set(clips.map(\.source)).sorted().joined(separator: ", ")
                return ("No source matches \"\(src)\". Sources: \(names)", false)
            }
            let names = Set(hits.map(\.source)).sorted()
            return ("# \(names.joined(separator: " / "))\n\(hits.count) note\(hits.count == 1 ? "" : "s")\n\n" + render(hits, showSource: names.count > 1), false)

        case "recent_notes":
            let hits = clips.sorted { $0.date > $1.date }.prefix(limit ?? 10)
            return hits.isEmpty ? ("No notes saved yet.", false) : (render(Array(hits)), false)

        default:
            return ("Unknown tool: \(name)", true)
        }
    }

    static func send(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        FileHandle.standardOutput.write(d + Data("\n".utf8))
    }

    static func run() -> Never {
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let id = msg["id"] else { continue }       // notifications need no reply
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            var resp: [String: Any] = ["jsonrpc": "2.0", "id": id]
            switch method {
            case "initialize":
                resp["result"] = [
                    "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "margin", "version": "1.1"],
                    "instructions": "Margin holds the user's reading highlights and notes (quotes from books, PDFs and web pages, each with a personal note, source, page and date). Use list_sources to see what's there, then search_notes or get_source_notes.",
                ] as [String: Any]
            case "ping":
                resp["result"] = [String: Any]()
            case "tools/list":
                resp["result"] = ["tools": tools]
            case "tools/call":
                let (text, isError) = call(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:])
                resp["result"] = ["content": [["type": "text", "text": text]], "isError": isError] as [String: Any]
            default:
                resp["error"] = ["code": -32601, "message": "Method not found: \(method)"] as [String: Any]
            }
            send(resp)
        }
        exit(0)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var capturePanel: NSPanel?
    var libraryWindow: NSWindow?
    var previousApp: NSRunningApplication?
    var lastOtherApp: NSRunningApplication? = NSWorkspace.shared.frontmostApplication

    /// The reading app — when a Service runs, macOS may already have switched focus to Margin.
    func readingApp() -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        if let f = front, f.bundleIdentifier != Bundle.main.bundleIdentifier { return f }
        return lastOtherApp
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        mlog("launch: path=\(Bundle.main.bundlePath) trusted=\(AXIsProcessTrusted())")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: "Margin")
        let menu = NSMenu()
        menu.addItem(item("Capture highlighted text   ⌃⌥N", #selector(capture)))
        menu.addItem(item("Open notes library   ⌃⌥L", #selector(openLibrary)))
        menu.addItem(.separator())
        menu.addItem(item("Allow text capture (Accessibility)…", #selector(askAccess)))
        menu.addItem(item("Show notes file in Finder", #selector(revealFile)))
        menu.addItem(.separator())
        menu.addItem(item("Quit Margin", #selector(quit)))
        statusItem.menu = menu

        let mods = controlKey | optionKey
        HotKeys.register(id: 1, key: kVK_ANSI_N, modifiers: mods) { [weak self] in self?.capture() }
        HotKeys.register(id: 2, key: kVK_ANSI_L, modifiers: mods) { [weak self] in self?.openLibrary() }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               a.bundleIdentifier != Bundle.main.bundleIdentifier { self?.lastOtherApp = a }
        }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        if !AXIsProcessTrusted() { askAccess() }
    }

    /// macOS Services menu: right-click highlighted text → Services → Add to Margin.
    /// The reading app hands the text over directly, so no Accessibility permission is needed.
    @objc func addToMargin(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let text = pboard.string(forType: .string) ?? ""
        mlog("service invoked: \(text.count) chars")
        previousApp = readingApp()
        Capturer.capture(from: previousApp, provided: text) { [weak self] c in self?.showCapture(c, needsAccess: false) }
    }

    func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc func capture() {
        previousApp = readingApp()
        let trusted = AXIsProcessTrusted()
        Capturer.capture(from: previousApp) { [weak self] c in self?.showCapture(c, needsAccess: !trusted) }
    }

    func showCapture(_ c: Captured, needsAccess: Bool) {
        capturePanel?.close()
        let view = CaptureView(quote: c.text, source: c.source, page: c.page ?? "", captured: c,
                               needsAccess: needsAccess && c.text.isEmpty,
                               onSave: { [weak self] clip in
                                   Store.shared.add(clip)
                                   self?.closeCapture()
                               },
                               onCancel: { [weak self] in self?.closeCapture() })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = .preferredContentSize
        let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 320),
                             styleMask: [.titled, .fullSizeContentView],
                             backing: .buffered, defer: false)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { panel.standardWindowButton($0)?.isHidden = true }
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.contentViewController = host
        panel.center()
        capturePanel = panel
        mlog("panel shown: \(c.text.count) chars, source=\(c.source)")
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func closeCapture() {
        capturePanel?.orderOut(nil)
        capturePanel = nil
        previousApp?.activate()
    }

    @objc func openLibrary() {
        if libraryWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Margin — Reading Notes"
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: LibraryView())
            w.setContentSize(NSSize(width: 960, height: 640))
            w.center()
            w.setFrameAutosaveName("MarginLibrary")
            libraryWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        libraryWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func askAccess() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    @objc func revealFile() {
        if !FileManager.default.fileExists(atPath: Store.shared.fileURL.path) { Store.shared.save() }
        NSWorkspace.shared.activateFileViewerSelecting([Store.shared.fileURL])
    }

    @objc func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--mcp") { MCPServer.run() }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
