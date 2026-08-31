import Cocoa
import Carbon.HIToolbox
import UniformTypeIdentifiers

// MARK: - Config

struct Provider {
    var name: String
    var baseURL: String
    var apiKey: String
    var model: String
    var fallbackModels: [String]

    var isOpenRouter: Bool { baseURL.contains("openrouter") }

    static func from(_ json: [String: Any]) -> Provider {
        Provider(name: json["name"] as? String ?? "?",
                 baseURL: json["base_url"] as? String ?? "",
                 apiKey: json["api_key"] as? String ?? "",
                 model: json["model"] as? String ?? "",
                 fallbackModels: json["fallback_models"] as? [String] ?? [])
    }

    var json: [String: Any] {
        ["name": name, "base_url": baseURL, "api_key": apiKey,
         "model": model, "fallback_models": fallbackModels]
    }
}

struct Config {
    var providers: [Provider]
    var systemPrompt: String
    var fontSize: CGFloat
    var useGemini: Bool   // off (default): OpenRouter only; on: Gemini first with OpenRouter fallback

    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quickassist")
    static let file = dir.appendingPathComponent("config.json")

    // Providers are tried in order (first with a non-empty api_key wins; on
    // failure the next one is tried). Gemini's free tier (~1,500 req/day on
    // 3.5 Flash) is far more generous than OpenRouter's free pool, so it goes
    // first. All listed models are vision-capable.
    static let defaultProviders: [Provider] = [
        Provider(name: "gemini",
                 baseURL: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
                 apiKey: "",
                 model: "gemini-3.5-flash",
                 fallbackModels: ["gemini-3.1-flash-lite", "gemini-2.5-flash"]),
        // OpenRouter allows at most 3 models per request (primary + 2 fallbacks),
        // routed server-side.
        Provider(name: "openrouter",
                 baseURL: "https://openrouter.ai/api/v1/chat/completions",
                 apiKey: "",
                 model: "google/gemma-4-31b-it:free",
                 fallbackModels: ["google/gemma-4-26b-a4b-it:free", "nvidia/nemotron-nano-12b-v2-vl:free"]),
    ]
    static let defaultPrompt = "You are a concise assistant helping a software engineer who is in the middle of work. Answer directly and briefly; prefer short explanations and code snippets over long prose. If screenshots are attached, use them as the primary context for the question."
    static let defaultFontSize: CGFloat = 15

    static func load() -> Config {
        guard let data = try? Data(contentsOf: file),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let c = Config(providers: defaultProviders, systemPrompt: defaultPrompt,
                           fontSize: defaultFontSize, useGemini: false)
            save(c)
            return c
        }
        var providers: [Provider]
        if let arr = json["providers"] as? [[String: Any]], !arr.isEmpty {
            providers = arr.map(Provider.from)
        } else {
            // Migrate legacy single-provider (OpenRouter) config files.
            providers = defaultProviders
            if let i = providers.firstIndex(where: { $0.name == "openrouter" }) {
                providers[i].apiKey = json["api_key"] as? String ?? ""
                providers[i].model = json["model"] as? String ?? providers[i].model
                providers[i].fallbackModels = json["fallback_models"] as? [String] ?? providers[i].fallbackModels
            }
        }
        let c = Config(
            providers: providers,
            systemPrompt: json["system_prompt"] as? String ?? defaultPrompt,
            fontSize: json["font_size"] as? CGFloat ?? defaultFontSize,
            useGemini: json["use_gemini"] as? Bool ?? false
        )
        if json["providers"] == nil { save(c) }
        return c
    }

    static func save(_ c: Config) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json: [String: Any] = ["providers": c.providers.map { $0.json },
                                   "system_prompt": c.systemPrompt, "font_size": c.fontSize,
                                   "use_gemini": c.useGemini]
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: file)
        }
    }
}

// MARK: - Streaming OpenRouter client (SSE)

final class StreamingClient: NSObject, URLSessionDataDelegate {
    var onDelta: ((String) -> Void)?
    var onModel: ((String) -> Void)?   // fired once with the model that actually answered
    var onDone: ((String?) -> Void)?   // error description, or nil on success
    private var reportedModel = false

    private var buffer = ""
    private var errorBody = Data()
    private var statusCode = 200
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private var task: URLSessionDataTask?

    func start(_ request: URLRequest) {
        task = session.dataTask(with: request)
        task?.resume()
    }

    func cancel() {
        task?.cancel()
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if statusCode != 200 {
            errorBody.append(data)
            return
        }
        buffer += String(data: data, encoding: .utf8) ?? ""
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<nl]).trimmingCharacters(in: .whitespaces)
            buffer.removeSubrange(...nl)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard payload != "[DONE]", !payload.isEmpty else { continue }
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { continue }
            if !reportedModel, let model = obj["model"] as? String {
                reportedModel = true
                DispatchQueue.main.async { self.onModel?(model) }
            }
            guard let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let text = delta["content"] as? String, !text.isEmpty else { continue }
            DispatchQueue.main.async { self.onDelta?(text) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var message: String? = nil
        if let error = error, (error as NSError).code != NSURLErrorCancelled {
            message = error.localizedDescription
        } else if statusCode != 200 {
            let body = String(data: errorBody, encoding: .utf8) ?? ""
            message = "HTTP \(statusCode): \(body.prefix(500))"
        }
        DispatchQueue.main.async { self.onDone?(message) }
        session.finishTasksAndInvalidate()
    }
}

// MARK: - Panel (borderless, can take keyboard focus without activating the app)

final class AssistantPanel: NSPanel {
    var onPasteImage: (() -> Bool)?

    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "v",
           let handler = onPasteImage, handler() {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

// MARK: - Content view with image drag & drop

final class DropEffectView: NSView {
    var onDropImages: (([NSImage]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL, .tiff, .png])
    }

    required init?(coder: NSCoder) { fatalError() }

    // Opaque, appearance-aware background — translucency made text unreadable
    // over busy content behind the panel.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        var images: [NSImage] = []
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingContentsConformToTypes: [UTType.image.identifier]
        ]
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty {
            images = urls.compactMap { NSImage(contentsOf: $0) }
        } else if let imgs = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage] {
            images = imgs
        }
        guard !images.isEmpty else { return false }
        onDropImages?(images)
        return true
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSTextViewDelegate, NSWindowDelegate, NSMenuDelegate {
    struct Attachment {
        let b64: String
        let thumb: NSImage
        let auto: Bool      // auto-captured on panel open (replaced on next open if unsent)
        var attached: Bool  // only attached images are sent; click a chip to toggle
    }

    let maxAttachments = 6
    let panelWidth: CGFloat = 620

    var statusItem: NSStatusItem!
    var panel: AssistantPanel!
    var inputField: NSTextField!
    var geminiCheck: NSButton!
    var statusLabel: NSTextField!
    var transcript: NSTextView!
    var scroll: NSScrollView!
    var chipsStack: NSStackView!
    var chipsHeight: NSLayoutConstraint!
    var chipsTopGap: NSLayoutConstraint!
    var scrollHeight: NSLayoutConstraint!
    var scrollTopGap: NSLayoutConstraint!
    var scrollBottom: NSLayoutConstraint!
    var hotKeyRef: EventHotKeyRef?
    var chatMode = false
    var userSize = NSSize(width: 620, height: 560)   // remembered chat-mode size
    var programmaticResize = false

    var messages: [[String: Any]] = []
    var attachments: [Attachment] = []
    var client: StreamingClient?
    var assistantBuffer = ""
    var assistantBodyStart: Int?      // where the streaming body began, for post-stream re-render
    var codeSnippets: [String] = []   // targets of qa-copy:// links
    var responseCopies: [String] = [] // targets of qa-copyresp:// links
    var statusTimer: Timer?           // "thinking Ns · provider · model" ticker
    var attemptLabel = ""
    var attemptStart = Date()
    var thinkingDotsRange: NSRange?   // pulsing ●∙∙ placeholder while waiting for first token
    var dotsTimer: Timer?
    var dotsPhase = 0

    let idleHint = "↩ send · esc hide · ⌘V / drop images"
    var fs: CGFloat = Config.defaultFontSize   // base font size, from config "font_size"

    // MARK: - Free models (OpenRouter)
    struct FreeModel {
        let id: String
        let name: String
        let isVision: Bool
    }
    var freeModels: [FreeModel] = []
    var freeModelsMenu: NSMenu!
    var isFetchingFreeModels = false
    static let freeModelsCacheFile = Config.dir.appendingPathComponent("free_models_cache.json")

    // MARK: lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        fs = Config.load().fontSize // also creates the config file on first run
        setupMainMenu()
        setupStatusItem()
        setupPanel()
        registerHotKey()
        // Free models: show cached immediately, then refresh from OpenRouter
        _ = loadCachedFreeModels()
        refreshFreeModelsMenu()
        fetchFreeModels()
        // Without Screen Recording permission macOS silently returns wallpaper-only
        // captures. This triggers the system prompt / adds us to the Settings list.
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
        if ProcessInfo.processInfo.environment["QA_SHOW_ON_LAUNCH"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.togglePanel() }
        }
    }

    // An Edit menu is required for ⌘X/C/V/A to work in a background (LSUIElement) app.
    func setupMainMenu() {
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = mainMenu
    }

    // MARK: menu bar

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "QuickAssist")
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "Ask (⌥ Space)", action: #selector(togglePanelAction), keyEquivalent: "")
        // Free models submenu (OpenRouter)
        let fmItem = NSMenuItem(title: "Free Models", action: nil, keyEquivalent: "")
        freeModelsMenu = NSMenu()
        fmItem.submenu = freeModelsMenu
        menu.addItem(fmItem)
        refreshFreeModelsMenu() // shows Loading… until fetch completes
        menu.addItem(withTitle: "Prompt Designer…", action: #selector(openPromptDesigner), keyEquivalent: "")
        menu.addItem(withTitle: "Set API Keys…", action: #selector(setAPIKey), keyEquivalent: "")
        menu.addItem(withTitle: "Open Config File", action: #selector(openConfig), keyEquivalent: "")
        menu.addItem(withTitle: "Screen Recording Settings…", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
        menu.addItem(withTitle: "Relaunch", action: #selector(relaunch), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit QuickAssist", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        statusItem.menu = menu
    }

    @objc func togglePanelAction() { togglePanel() }

    @objc func setAPIKey() {
        var config = Config.load()
        let alert = NSAlert()
        alert.messageText = "API Keys"
        alert.informativeText = "Providers are tried top to bottom; leave a key empty to skip that provider.\nGemini (free): aistudio.google.com/apikey\nOpenRouter (free): openrouter.ai/keys"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let rowH: CGFloat = 30
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 410, height: rowH * CGFloat(config.providers.count)))
        var fields: [NSTextField] = []
        for (i, p) in config.providers.enumerated() {
            let y = CGFloat(config.providers.count - 1 - i) * rowH + 3
            let label = NSTextField(labelWithString: p.name)
            label.frame = NSRect(x: 0, y: y + 3, width: 100, height: 20)
            label.alignment = .right
            let field = NSTextField(frame: NSRect(x: 106, y: y, width: 300, height: 24))
            field.stringValue = p.apiKey
            field.placeholderString = "api key (empty = skip)"
            container.addSubview(label)
            container.addSubview(field)
            fields.append(field)
        }
        alert.accessoryView = container
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            for (i, field) in fields.enumerated() {
                config.providers[i].apiKey = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            Config.save(config)
        }
    }

    @objc func openConfig() {
        NSWorkspace.shared.open(Config.file)
    }

    @objc func openPromptDesigner() {
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/personal-assistance/PromptDesigner/PromptDesigner.app"),
            URL(fileURLWithPath: "/Applications/PromptDesigner.app"),
            URL(fileURLWithPath: "/Users/tharsanan/Documents/personal-assistance/PromptDesigner/PromptDesigner.app")
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url); return
        }
        // Fallback: reveal folder so user can build
        NSWorkspace.shared.open(URL(fileURLWithPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/personal-assistance/PromptDesigner").path))
    }

    @objc func toggleUseGemini() {
        var config = Config.load()
        config.useGemini = geminiCheck.state == .on
        Config.save(config)
        statusLabel.stringValue = config.useGemini
            ? "Gemini first · OpenRouter fallback"
            : "OpenRouter only"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.client == nil else { return }
            self.statusLabel.stringValue = self.idleHint
        }
    }

    @objc func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; /usr/bin/open \"\(path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: - Free models (OpenRouter)

    func refreshFreeModelsMenu() {
        guard let menu = freeModelsMenu else { return }
        menu.removeAllItems()
        let current = Config.load().providers.first(where: { $0.name == "openrouter" })?.model ?? ""
        if isFetchingFreeModels && freeModels.isEmpty {
            let item = NSMenuItem(title: "Loading…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else if freeModels.isEmpty {
            let item = NSMenuItem(title: "No models (offline)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for m in freeModels {
                let title = m.isVision ? "\(m.name)  ·  👁" : m.name
                let item = NSMenuItem(title: title, action: #selector(selectFreeModel(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = m.id
                // Show checkmark for the active model, fallback models as dot
                let config = Config.load()
                let openRouter = config.providers.first(where: { $0.name == "openrouter" })
                if openRouter?.model == m.id {
                    item.state = .on
                } else if openRouter?.fallbackModels.contains(m.id) == true {
                    item.state = .mixed
                }
                menu.addItem(item)
            }
        }
        menu.addItem(NSMenuItem.separator())
        let refresh = NSMenuItem(title: "Refresh list…", action: #selector(refreshFreeModels), keyEquivalent: "")
        refresh.target = self
        menu.addItem(refresh)
        let browse = NSMenuItem(title: "Browse on openrouter.ai…", action: #selector(openOpenRouterModelsPage), keyEquivalent: "")
        browse.target = self
        menu.addItem(browse)
        if !current.isEmpty {
            let cur = NSMenuItem(title: "Current: \(current)", action: nil, keyEquivalent: "")
            cur.isEnabled = false
            menu.addItem(cur)
        }
    }

    func fetchFreeModels() {
        guard !isFetchingFreeModels else { return }
        isFetchingFreeModels = true
        refreshFreeModelsMenu()
        // GET https://openrouter.ai/api/v1/models?max_price=0 — no auth needed, returns pricing.prompt/completion=="0" for free
        guard let url = URL(string: "https://openrouter.ai/api/v1/models?max_price=0") else {
            isFetchingFreeModels = false
            refreshFreeModelsMenu()
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("QuickAssist", forHTTPHeaderField: "X-Title")
        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isFetchingFreeModels = false
                if let error = error {
                    NSLog("QuickAssist free models fetch error: \(error.localizedDescription)")
                    self.refreshFreeModelsMenu()
                    return
                }
                guard let data = data,
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let arr = json["data"] as? [[String: Any]] else {
                    NSLog("QuickAssist free models: bad response")
                    self.refreshFreeModelsMenu()
                    return
                }
                var models: [FreeModel] = []
                for obj in arr {
                    guard let id = obj["id"] as? String,
                          let name = obj["name"] as? String,
                          let pricing = obj["pricing"] as? [String: Any],
                          let prompt = pricing["prompt"] as? String,
                          let completion = pricing["completion"] as? String,
                          prompt == "0", completion == "0" else { continue }
                    let arch = obj["architecture"] as? [String: Any]
                    let modalities = arch?["input_modalities"] as? [String] ?? []
                    let isVision = modalities.contains("image")
                    models.append(FreeModel(id: id, name: name, isVision: isVision))
                }
                // Sort: vision first (screenshots need vision), then alphabetically
                models.sort { a, b in
                    if a.isVision != b.isVision { return a.isVision && !b.isVision }
                    return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                }
                if !models.isEmpty {
                    self.freeModels = models
                    self.saveCachedFreeModels()
                    self.refreshFreeModelsMenu()
                } else {
                    NSLog("QuickAssist free models: empty after filter")
                    self.refreshFreeModelsMenu()
                }
            }
        }.resume()
    }

    func loadCachedFreeModels() -> Bool {
        guard let data = try? Data(contentsOf: Self.freeModelsCacheFile),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return false }
        var cached: [FreeModel] = []
        for obj in arr {
            if let id = obj["id"] as? String, let name = obj["name"] as? String {
                cached.append(FreeModel(id: id, name: name, isVision: obj["isVision"] as? Bool ?? false))
            }
        }
        if !cached.isEmpty {
            freeModels = cached
            return true
        }
        return false
    }

    func saveCachedFreeModels() {
        let arr: [[String: Any]] = freeModels.map { ["id": $0.id, "name": $0.name, "isVision": $0.isVision] }
        if let data = try? JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
            try? data.write(to: Self.freeModelsCacheFile, options: .atomic)
        }
    }

    @objc func selectFreeModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        var config = Config.load()
        if let idx = config.providers.firstIndex(where: { $0.name == "openrouter" }) {
            config.providers[idx].model = id
            Config.save(config)
            refreshFreeModelsMenu()
            statusLabel.stringValue = "Model: \(id)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.client == nil else { return }
                self.statusLabel.stringValue = self.idleHint
            }
        }
    }

    @objc func refreshFreeModels() {
        fetchFreeModels()
    }

    @objc func openOpenRouterModelsPage() {
        NSWorkspace.shared.open(URL(string: "https://openrouter.ai/models?max_price=0")!)
    }

    func menuWillOpen(_ menu: NSMenu) {
        // Refresh if we have no models or cache is older than 1 hour
        let stale: Bool = {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: Self.freeModelsCacheFile.path),
                  let mtime = attrs[.modificationDate] as? Date else { return true }
            return Date().timeIntervalSince(mtime) > 3600
        }()
        if freeModels.isEmpty || stale {
            fetchFreeModels()
        } else {
            refreshFreeModelsMenu()
        }
    }

    // MARK: panel UI

    func setupPanel() {
        panel = AssistantPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 100),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered, defer: false)
        panel.level = .floating
        panel.delegate = self
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.onPasteImage = { [weak self] in self?.pasteImageIfAny() ?? false }

        let effect = DropEffectView(frame: .zero)
        effect.layer?.cornerRadius = 16
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.onDropImages = { [weak self] images in
            for image in images { self?.addAttachment(image: image, auto: false) }
        }
        panel.contentView = effect

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        inputField = NSTextField()
        inputField.placeholderString = "Ask anything…"
        inputField.font = NSFont.systemFont(ofSize: fs + 3)
        inputField.focusRingType = .none
        inputField.isBezeled = false
        inputField.drawsBackground = false
        inputField.cell?.usesSingleLineMode = true
        (inputField.cell as? NSTextFieldCell)?.isScrollable = true
        inputField.target = self
        inputField.action = #selector(sendAction)
        inputField.delegate = self
        inputField.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        chipsStack = NSStackView()
        chipsStack.orientation = .horizontal
        chipsStack.spacing = 8
        chipsStack.alignment = .centerY
        chipsStack.translatesAutoresizingMaskIntoConstraints = false

        func toolButton(_ title: String, _ symbol: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
            b.imagePosition = .imageLeading
            b.bezelStyle = .accessoryBarAction
            b.font = NSFont.systemFont(ofSize: 11.5)
            b.contentTintColor = .secondaryLabelColor
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }
        let regionBtn = toolButton("Region", "crop", #selector(captureRegionAction))
        let screenBtn = toolButton("Screen", "macwindow", #selector(captureScreenAction))
        let fileBtn = toolButton("File", "folder", #selector(pickFilesAction))
        let clearBtn = toolButton("Clear", "arrow.counterclockwise", #selector(newChat))

        geminiCheck = NSButton(checkboxWithTitle: "Gemini first", target: self, action: #selector(toggleUseGemini))
        geminiCheck.font = NSFont.systemFont(ofSize: 11)
        geminiCheck.controlSize = .small
        geminiCheck.state = Config.load().useGemini ? .on : .off
        geminiCheck.toolTip = "On: Gemini answers first, OpenRouter is the fallback. Off: OpenRouter only."
        geminiCheck.translatesAutoresizingMaskIntoConstraints = false

        statusLabel = NSTextField(labelWithString: idleHint)
        statusLabel.font = NSFont.systemFont(ofSize: 10.5)
        statusLabel.textColor = .tertiaryLabelColor
        statusLabel.alignment = .right
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        transcript = NSTextView()
        transcript.isEditable = false
        transcript.isSelectable = true
        transcript.delegate = self
        transcript.drawsBackground = false
        transcript.font = NSFont.systemFont(ofSize: fs)
        transcript.textContainerInset = NSSize(width: 2, height: 6)
        transcript.minSize = NSSize(width: 0, height: 0)
        transcript.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        transcript.isVerticallyResizable = true
        transcript.isHorizontallyResizable = false
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        transcript.linkTextAttributes = [
            .foregroundColor: NSColor.secondaryLabelColor,
            .underlineStyle: 0,
            .cursor: NSCursor.pointingHand,
        ]
        scroll.documentView = transcript

        for v in [icon, inputField, separator, chipsStack, regionBtn, screenBtn, fileBtn, clearBtn, geminiCheck, statusLabel, scroll] as [NSView] {
            effect.addSubview(v)
        }

        chipsHeight = chipsStack.heightAnchor.constraint(equalToConstant: 0)
        chipsTopGap = chipsStack.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 0)
        scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        scrollTopGap = scroll.topAnchor.constraint(equalTo: regionBtn.bottomAnchor, constant: 0)
        // Chat mode pins the transcript to the panel bottom so it flexes on resize.
        scrollBottom = scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: inputField.centerYAnchor),

            inputField.topAnchor.constraint(equalTo: effect.topAnchor, constant: 15),
            inputField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            inputField.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -16),

            separator.topAnchor.constraint(equalTo: inputField.bottomAnchor, constant: 12),
            separator.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 0),
            separator.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: 0),

            chipsTopGap,
            chipsHeight,
            chipsStack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            chipsStack.trailingAnchor.constraint(lessThanOrEqualTo: effect.trailingAnchor, constant: -16),

            regionBtn.topAnchor.constraint(equalTo: chipsStack.bottomAnchor, constant: 8),
            regionBtn.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            screenBtn.centerYAnchor.constraint(equalTo: regionBtn.centerYAnchor),
            screenBtn.leadingAnchor.constraint(equalTo: regionBtn.trailingAnchor, constant: 6),
            fileBtn.centerYAnchor.constraint(equalTo: regionBtn.centerYAnchor),
            fileBtn.leadingAnchor.constraint(equalTo: screenBtn.trailingAnchor, constant: 6),
            clearBtn.centerYAnchor.constraint(equalTo: regionBtn.centerYAnchor),
            clearBtn.leadingAnchor.constraint(equalTo: fileBtn.trailingAnchor, constant: 14),

            geminiCheck.centerYAnchor.constraint(equalTo: regionBtn.centerYAnchor),
            geminiCheck.leadingAnchor.constraint(equalTo: clearBtn.trailingAnchor, constant: 14),

            statusLabel.centerYAnchor.constraint(equalTo: regionBtn.centerYAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -16),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: geminiCheck.trailingAnchor, constant: 12),

            scrollTopGap,
            scrollHeight,
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -16),
        ])
    }

    // Esc hides the panel while typing in the input field.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            hidePanel()
            return true
        }
        return false
    }

    @objc func newChat() {
        client?.cancel()   // Clear is the way to abort a runaway answer
        client = nil
        stopStatusTicker()
        removeThinkingDots()
        inputField.isEnabled = true
        messages.removeAll()
        codeSnippets.removeAll()
        responseCopies.removeAll()
        transcript.string = ""
        statusLabel.stringValue = idleHint
        setBusy(false)
        updateLayout()
    }

    // Menu-bar icon shows progress while an answer is streaming (visible even
    // when the panel is hidden).
    func setBusy(_ busy: Bool) {
        statusItem.button?.image = NSImage(
            systemSymbolName: busy ? "ellipsis.circle" : "sparkles",
            accessibilityDescription: "QuickAssist")
    }

    // MARK: dynamic sizing — collapsed like Spotlight, user-resizable once chatting

    func compactHeight() -> CGFloat {
        let hasChips = !attachments.isEmpty
        let inputBlock: CGFloat = 15 + 24 + 12 + 1          // top pad + field + gap + separator
        let chipsBlock: CGFloat = hasChips ? 10 + 52 : 2    // gap + chips
        let buttonsBlock: CGFloat = 8 + 24                  // gap + buttons row
        return inputBlock + chipsBlock + buttonsBlock + 12
    }

    func setFrameProgrammatically(_ frame: NSRect) {
        programmaticResize = true
        panel.setFrame(frame, display: true, animate: panel.isVisible)
        programmaticResize = false
    }

    func updateLayout() {
        let hasChips = !attachments.isEmpty
        chipsHeight.constant = hasChips ? 52 : 0
        chipsTopGap.constant = hasChips ? 10 : 2
        chipsStack.isHidden = !hasChips

        let hasChat = !transcript.string.isEmpty
        scrollTopGap.constant = hasChat ? 10 : 0
        scroll.isHidden = !hasChat

        var frame = panel.frame
        let top = frame.maxY
        if hasChat {
            scrollHeight.isActive = false
            scrollBottom.isActive = true
            panel.minSize = NSSize(width: 480, height: 320)
            panel.maxSize = NSSize(width: 4000, height: 4000)
            if !chatMode {   // entering chat mode: restore the remembered size
                frame.size = userSize
                frame.origin.y = top - frame.size.height
                setFrameProgrammatically(frame)
            }
        } else {
            scrollBottom.isActive = false
            scrollHeight.isActive = true
            scrollHeight.constant = 0
            let h = compactHeight()
            panel.minSize = NSSize(width: 480, height: h)
            panel.maxSize = NSSize(width: 4000, height: h)   // width-only resizing when compact
            frame.size = NSSize(width: frame.width, height: h)
            frame.origin.y = top - h
            setFrameProgrammatically(frame)
        }
        chatMode = hasChat
    }

    // Remember the size the user prefers (chat mode remembers both dimensions,
    // compact mode only the width).
    func windowDidResize(_ notification: Notification) {
        guard !programmaticResize, panel != nil else { return }
        if chatMode {
            userSize = panel.frame.size
        } else {
            userSize.width = panel.frame.width
        }
    }

    // MARK: attachments

    func addAttachment(image: NSImage, auto: Bool) {
        guard attachments.count < maxAttachments else {
            statusLabel.stringValue = "max \(maxAttachments) images"
            return
        }
        guard let b64 = Self.jpegB64(image) else { return }
        // Deliberately added images attach immediately; the auto screenshot is
        // only an offer — the user clicks it to include it.
        attachments.append(Attachment(b64: b64, thumb: image, auto: auto, attached: !auto))
        rebuildChips()
    }

    @objc func removeAttachment(_ sender: NSButton) {
        guard attachments.indices.contains(sender.tag) else { return }
        attachments.remove(at: sender.tag)
        rebuildChips()
    }

    @objc func toggleAttachment(_ sender: NSButton) {
        guard attachments.indices.contains(sender.tag) else { return }
        attachments[sender.tag].attached.toggle()
        rebuildChips()
    }

    func rebuildChips() {
        for v in chipsStack.arrangedSubviews {
            chipsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        for (i, att) in attachments.enumerated() {
            let chip = NSView()
            chip.translatesAutoresizingMaskIntoConstraints = false

            let iv = NSButton(title: "", target: self, action: #selector(toggleAttachment(_:)))
            iv.image = att.thumb
            iv.isBordered = false
            iv.tag = i
            (iv.cell as? NSButtonCell)?.imageScaling = .scaleProportionallyUpOrDown
            iv.wantsLayer = true
            iv.layer?.cornerRadius = 8
            iv.layer?.masksToBounds = true
            iv.layer?.borderWidth = att.attached ? 1.5 : 0.5
            iv.layer?.borderColor = att.attached
                ? NSColor.controlAccentColor.cgColor
                : NSColor.separatorColor.cgColor
            iv.alphaValue = att.attached ? 1.0 : 0.45
            iv.toolTip = att.attached
                ? "Will be sent — click to exclude"
                : "Not included — click to attach"
            iv.translatesAutoresizingMaskIntoConstraints = false
            chip.addSubview(iv)

            let x = NSButton(title: "", target: self, action: #selector(removeAttachment(_:)))
            x.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove")?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .bold))
            x.isBordered = false
            x.contentTintColor = .secondaryLabelColor
            x.tag = i
            x.translatesAutoresizingMaskIntoConstraints = false
            chip.addSubview(x)

            NSLayoutConstraint.activate([
                chip.widthAnchor.constraint(equalToConstant: 76),
                chip.heightAnchor.constraint(equalToConstant: 52),
                iv.leadingAnchor.constraint(equalTo: chip.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: chip.trailingAnchor),
                iv.topAnchor.constraint(equalTo: chip.topAnchor),
                iv.bottomAnchor.constraint(equalTo: chip.bottomAnchor),
                x.topAnchor.constraint(equalTo: chip.topAnchor, constant: 2),
                x.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -2),
                x.widthAnchor.constraint(equalToConstant: 16),
                x.heightAnchor.constraint(equalToConstant: 16),
            ])
            chipsStack.addArrangedSubview(chip)
        }
        updateLayout()
    }

    func pasteImageIfAny() -> Bool {
        let pb = NSPasteboard.general
        guard let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
              !images.isEmpty else { return false }
        for image in images { addAttachment(image: image, auto: false) }
        return true
    }

    // MARK: capture actions

    @objc func captureRegionAction() {
        panel.orderOut(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            usleep(250_000)
            let image = Self.runScreencapture(interactive: true)
            DispatchQueue.main.async {
                if let image { self.addAttachment(image: image, auto: false) }
                self.showPanel(recenter: false)
            }
        }
    }

    @objc func captureScreenAction() {
        panel.orderOut(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            usleep(250_000)
            let image = Self.runScreencapture(interactive: false)
            DispatchQueue.main.async {
                if let image { self.addAttachment(image: image, auto: false) }
                self.showPanel(recenter: false)
            }
        }
    }

    @objc func pickFilesAction() {
        let open = NSOpenPanel()
        open.allowsMultipleSelection = true
        open.allowedContentTypes = [.image]
        open.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        open.begin { [weak self] response in
            guard response == .OK else { return }
            for url in open.urls {
                if let image = NSImage(contentsOf: url) {
                    self?.addAttachment(image: image, auto: false)
                }
            }
            self?.panel.makeKeyAndOrderFront(nil)
            self?.panel.makeFirstResponder(self?.inputField)
        }
    }

    // MARK: show / hide

    func togglePanel() {
        if panel.isVisible {
            hidePanel()
            return
        }
        // Refresh the auto screenshot: drop unsent auto captures, take a new one
        // BEFORE the panel appears so the panel itself isn't in the shot.
        attachments.removeAll(where: { $0.auto })
        guard CGPreflightScreenCaptureAccess() else {
            // Without permission the capture would silently contain only the wallpaper.
            CGRequestScreenCaptureAccess()
            rebuildChips()
            statusLabel.stringValue = "⚠️ enable QuickAssist in Screen Recording settings, then relaunch (✨ menu)"
            showPanel(recenter: true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let image = Self.runScreencapture(interactive: false)
            DispatchQueue.main.async {
                if let image {
                    self.addAttachment(image: image, auto: true)
                    self.statusLabel.stringValue = "click the screenshot to attach it"
                } else {
                    self.rebuildChips()
                    self.statusLabel.stringValue = "screenshot failed"
                }
                self.showPanel(recenter: true)
            }
        }
    }

    func showPanel(recenter: Bool) {
        updateLayout()
        if recenter, let screen = NSScreen.main {
            let f = screen.visibleFrame
            let size = panel.frame.size
            let origin = NSPoint(x: f.midX - size.width / 2,
                                 y: f.origin.y + f.height * 0.78 - size.height)
            setFrameProgrammatically(NSRect(origin: origin, size: size))
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(inputField)
    }

    // Hiding does NOT cancel an in-flight request — the answer keeps streaming
    // into the transcript and is there when the panel is reopened.
    func hidePanel() {
        panel.orderOut(nil)
    }

    // MARK: screenshot helpers

    static func runScreencapture(interactive: Bool) -> NSImage? {
        let path = NSTemporaryDirectory() + "quickassist-\(ProcessInfo.processInfo.globallyUniqueString).jpg"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let cap = Process()
        cap.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        cap.arguments = (interactive ? ["-i"] : ["-m"]) + ["-x", "-t", "jpg", path]
        do { try cap.run(); cap.waitUntilExit() } catch { return nil }
        guard cap.terminationStatus == 0 else { return nil }
        return NSImage(contentsOfFile: path)  // nil if user cancelled interactive capture
    }

    /// Downscale to ≤1568px on the long side and encode as JPEG base64 (keeps request small).
    static func jpegB64(_ image: NSImage) -> String? {
        guard var cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let maxDim: CGFloat = 1568
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let scale = min(1, maxDim / max(w, h))
        if scale < 1 {
            let nw = Int(w * scale), nh = Int(h * scale)
            if let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: nw, height: nh))
                if let scaled = ctx.makeImage() { cg = scaled }
            }
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else { return nil }
        return data.base64EncodedString()
    }

    // MARK: send / stream

    struct Attempt {
        let provider: Provider
        let model: String
    }

    // One attempt per model for direct providers; OpenRouter gets a single
    // attempt because its `models` param does the fallback server-side.
    // Gemini (and any non-OpenRouter provider) participates only when the
    // "Gemini first" toggle is on.
    func buildAttempts(_ config: Config) -> [Attempt] {
        var attempts: [Attempt] = []
        for p in config.providers where !p.apiKey.trimmingCharacters(in: .whitespaces).isEmpty {
            if !config.useGemini && !p.isOpenRouter { continue }
            if p.isOpenRouter {
                attempts.append(Attempt(provider: p, model: p.model))
            } else {
                for m in [p.model] + p.fallbackModels {
                    attempts.append(Attempt(provider: p, model: m))
                }
            }
        }
        return attempts
    }

    @objc func sendAction() {
        let text = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, client == nil else { return }

        let config = Config.load()
        fs = config.fontSize
        let attempts = buildAttempts(config)
        guard !attempts.isEmpty else {
            appendNote("No API key set. ✨ menu → “Set API Keys…”. Free keys: aistudio.google.com/apikey (Gemini) or openrouter.ai/keys")
            updateLayout()
            return
        }

        var content: Any = text
        let toSend = attachments.filter { $0.attached }
        let attachedCount = toSend.count
        if !toSend.isEmpty {
            var parts: [[String: Any]] = [["type": "text", "text": text]]
            for att in toSend {
                parts.append(["type": "image_url",
                              "image_url": ["url": "data:image/jpeg;base64,\(att.b64)"]])
            }
            content = parts
            attachments.removeAll { $0.attached }
            rebuildChips()
        }
        messages.append(["role": "user", "content": content])
        appendUserMessage(text, attachmentCount: attachedCount)
        inputField.stringValue = ""
        inputField.isEnabled = false
        appendHeader("Assistant")
        assistantBuffer = ""
        assistantBodyStart = nil
        showThinkingDots()
        setBusy(true)
        updateLayout()
        startAttempt(0, attempts: attempts, config: config)
    }

    // A ticking status so a slow provider never looks like a frozen app.
    func startStatusTicker() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.client != nil else { return }
            let secs = Int(Date().timeIntervalSince(self.attemptStart))
            self.statusLabel.stringValue = "thinking \(secs)s · \(self.attemptLabel)"
        }
    }

    func stopStatusTicker() {
        statusTimer?.invalidate()
        statusTimer = nil
    }

    func startAttempt(_ i: Int, attempts: [Attempt], config: Config) {
        let a = attempts[i]
        attemptLabel = "\(a.provider.name) · \(a.model)"
        attemptStart = Date()
        statusLabel.stringValue = "thinking… \(attemptLabel)"
        startStatusTicker()

        var body: [String: Any] = [
            "model": a.model,
            "stream": true,
            "messages": [["role": "system", "content": config.systemPrompt]] + messages.suffix(12),
        ]
        if a.provider.isOpenRouter {
            // OpenRouter's server-side fallback routing (max 3 models).
            body["models"] = Array(([a.provider.model] + a.provider.fallbackModels).prefix(3))
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: a.provider.baseURL) else {
            finishResponse(error: "bad provider config: \(a.provider.name)")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.timeoutInterval = 45   // give up on a silent attempt sooner; fallbacks are waiting
        request.setValue("Bearer \(a.provider.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("QuickAssist", forHTTPHeaderField: "X-Title")

        let c = StreamingClient()
        c.onModel = { [weak self] model in
            guard let self else { return }
            self.stopStatusTicker()
            self.statusLabel.stringValue = "\(a.provider.name) · \(model)"
            // Stamp which provider/model is answering under the "Assistant" header.
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: self.fs - 3.5),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
            self.insertBeforeDots(NSAttributedString(string: "\(a.provider.name) · \(model)\n", attributes: attrs))
        }
        c.onDelta = { [weak self] chunk in
            guard let self else { return }
            self.removeThinkingDots()
            if self.assistantBodyStart == nil {
                self.assistantBodyStart = self.transcript.textStorage?.length ?? 0
            }
            self.assistantBuffer += chunk
            self.appendBody(chunk)
        }
        c.onDone = { [weak self] error in
            guard let self else { return }
            // Failed before producing anything → quietly try the next attempt.
            if error != nil, self.assistantBuffer.isEmpty, i + 1 < attempts.count, self.client != nil {
                self.statusLabel.stringValue = "\(a.provider.name) · \(a.model) unavailable — trying next…"
                self.startAttempt(i + 1, attempts: attempts, config: config)
                return
            }
            self.finishResponse(error: error)
        }
        client = c
        c.start(request)
    }

    func finishResponse(error: String?) {
        stopStatusTicker()
        removeThinkingDots()
        if let error {
            appendNote("⚠️ \(error)")
        } else if !assistantBuffer.isEmpty {
            messages.append(["role": "assistant", "content": assistantBuffer])
            // Replace the plain streamed text with the rendered version
            // (monospace code blocks + copy links).
            if let start = assistantBodyStart, let storage = transcript.textStorage {
                let rendered = NSMutableAttributedString(attributedString: renderAssistant(assistantBuffer))
                responseCopies.append(assistantBuffer)
                rendered.append(NSAttributedString(string: "\n"))
                rendered.append(copyLink("⧉ copy response", url: "qa-copyresp://\(responseCopies.count - 1)"))
                storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: rendered)
            }
        }
        appendBody("\n")
        statusLabel.stringValue = idleHint
        inputField.isEnabled = true
        client = nil
        setBusy(false)
        if panel.isVisible { panel.makeFirstResponder(inputField) }
    }

    // MARK: transcript rendering

    func appendHeader(_ who: String) {
        let ps = NSMutableParagraphStyle()
        ps.paragraphSpacingBefore = transcript.string.isEmpty ? 0 : 16
        ps.paragraphSpacing = 5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: fs - 2),
            .foregroundColor: who.hasPrefix("You") ? NSColor.secondaryLabelColor : NSColor.controlAccentColor,
            .paragraphStyle: ps,
        ]
        append(NSAttributedString(string: who + "\n", attributes: attrs))
    }

    // A bare NSTextBlock collapses to minimal width; a one-cell NSTextTable
    // block lays out full-width with padding and background.
    func paddedBlock(background: NSColor) -> NSTextBlock {
        let table = NSTextTable()
        table.numberOfColumns = 1
        let block = NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1,
                                     startingColumn: 0, columnSpan: 1)
        block.backgroundColor = background
        block.setWidth(7, type: .absoluteValueType, for: .padding)
        block.setValue(100, type: .percentageValueType, for: .width)
        return block
    }

    // The user's turn renders as a subtly tinted, padded bubble.
    func appendUserMessage(_ text: String, attachmentCount: Int) {
        appendHeader("You" + (attachmentCount > 0 ? "  ·  📎\(attachmentCount)" : ""))
        let block = paddedBlock(background: NSColor.controlAccentColor.withAlphaComponent(0.09))
        let ps = NSMutableParagraphStyle()
        ps.textBlocks = [block]
        ps.lineSpacing = 2.5
        append(NSAttributedString(string: text + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: fs),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: ps,
        ]))
    }

    // MARK: pulsing thinking indicator (until the first token arrives)

    func showThinkingDots() {
        guard let storage = transcript.textStorage else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fs),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let loc = storage.length
        append(NSAttributedString(string: "●∙∙", attributes: attrs))
        thinkingDotsRange = NSRange(location: loc, length: 3)
        dotsPhase = 0
        dotsTimer?.invalidate()
        dotsTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self, let r = self.thinkingDotsRange,
                  let storage = self.transcript.textStorage,
                  r.location + r.length <= storage.length else { return }
            self.dotsPhase = (self.dotsPhase + 1) % 3
            let frames = ["●∙∙", "∙●∙", "∙∙●"]
            storage.replaceCharacters(in: r, with: NSAttributedString(string: frames[self.dotsPhase], attributes: attrs))
        }
    }

    func removeThinkingDots() {
        dotsTimer?.invalidate()
        dotsTimer = nil
        if let r = thinkingDotsRange, let storage = transcript.textStorage,
           r.location + r.length <= storage.length {
            storage.deleteCharacters(in: r)
        }
        thinkingDotsRange = nil
    }

    // Insert (e.g. the model stamp) before the dots so they stay at the tail.
    func insertBeforeDots(_ s: NSAttributedString) {
        guard let storage = transcript.textStorage else { return }
        if let r = thinkingDotsRange, r.location <= storage.length {
            storage.insert(s, at: r.location)
            thinkingDotsRange = NSRange(location: r.location + s.length, length: r.length)
        } else {
            append(s)
        }
    }

    func appendBody(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fs),
            .foregroundColor: NSColor.labelColor,
        ]
        append(NSAttributedString(string: text, attributes: attrs))
    }

    func appendNote(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fs - 1),
            .foregroundColor: NSColor.systemOrange,
        ]
        append(NSAttributedString(string: "\n" + text + "\n", attributes: attrs))
    }

    func append(_ s: NSAttributedString) {
        transcript.textStorage?.append(s)
        transcript.scrollToEndOfDocument(nil)
    }

    // MARK: response rendering with copyable code blocks

    let codeBg = NSColor.labelColor.withAlphaComponent(0.07)

    func copyLink(_ title: String, url: String) -> NSAttributedString {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fs - 3.5, weight: .medium),
            .foregroundColor: NSColor.controlAccentColor,
            .link: URL(string: url)!,
        ]
        return NSAttributedString(string: title, attributes: attrs)
    }

    var bodyParagraphStyle: NSParagraphStyle {
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = 2.5
        ps.paragraphSpacing = 4
        return ps
    }

    /// Inline markdown: **bold** and `code` spans.
    func renderInline(_ s: String, font: NSFont, ps: NSParagraphStyle) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let mono: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1.5, weight: .regular),
            .foregroundColor: NSColor.labelColor, .backgroundColor: codeBg, .paragraphStyle: ps]
        for (i, seg) in s.components(separatedBy: "`").enumerated() {
            if i % 2 == 1 {
                out.append(NSAttributedString(string: seg, attributes: mono))
                continue
            }
            for (j, b) in seg.components(separatedBy: "**").enumerated() {
                let f = j % 2 == 1
                    ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    : font
                out.append(NSAttributedString(string: b, attributes: [
                    .font: f, .foregroundColor: NSColor.labelColor, .paragraphStyle: ps]))
            }
        }
        return out
    }

    /// Prose with markdown headings, bullets, bold and inline code.
    func renderProse(_ text: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let ps = bodyParagraphStyle
        let lines = text.components(separatedBy: "\n")
        for (i, raw) in lines.enumerated() {
            var line = raw
            var font = NSFont.systemFont(ofSize: fs)

            var level = 0
            while level < line.count, line[line.index(line.startIndex, offsetBy: level)] == "#" { level += 1 }
            if level > 0, level <= 6, line.dropFirst(level).first == " " {
                line = String(line.dropFirst(level + 1))
                font = NSFont.boldSystemFont(ofSize: fs + max(1, 4 - CGFloat(level)))
            } else {
                let trimmed = line.drop(while: { $0 == " " })
                if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    let indent = String(repeating: " ", count: line.count - trimmed.count)
                    line = indent + "•  " + trimmed.dropFirst(2)
                }
            }
            out.append(renderInline(line, font: font, ps: ps))
            if i < lines.count - 1 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: ps]))
            }
        }
        return out
    }

    /// Full answer: ``` fenced blocks become padded background blocks with a "⧉ copy" link.
    func renderAssistant(_ text: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let parts = text.components(separatedBy: "```")
        for (i, part) in parts.enumerated() {
            if i % 2 == 0 {
                out.append(renderProse(part))
                continue
            }
            var code = part
            // Drop the language tag on the fence line (```swift etc.)
            if let nl = code.firstIndex(of: "\n") {
                let firstLine = String(code[..<nl])
                if firstLine.count <= 24 && !firstLine.contains(" ") {
                    code = String(code[code.index(after: nl)...])
                }
            }
            code = code.trimmingCharacters(in: .newlines)
            codeSnippets.append(code)
            out.append(copyLink("⧉ copy code", url: "qa-copy://\(codeSnippets.count - 1)"))
            out.append(NSAttributedString(string: "\n"))

            // One-cell table block draws a real padded, full-width background behind the code.
            let block = paddedBlock(background: NSColor.labelColor.withAlphaComponent(0.06))
            let codePS = NSMutableParagraphStyle()
            codePS.textBlocks = [block]
            codePS.lineSpacing = 2
            let codeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: fs - 1.5, weight: .regular),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: codePS]
            out.append(NSAttributedString(string: code + "\n", attributes: codeAttrs))
        }
        return out
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, let idx = Int(url.host ?? "") else { return false }
        switch url.scheme {
        case "qa-copy" where codeSnippets.indices.contains(idx):
            copyToClipboard(codeSnippets[idx])
            return true
        case "qa-copyresp" where responseCopies.indices.contains(idx):
            copyToClipboard(responseCopies[idx])
            return true
        default:
            return false
        }
    }

    func copyToClipboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        statusLabel.stringValue = "copied ✓"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if self.client == nil { self.statusLabel.stringValue = self.idleHint }
        }
    }

    // MARK: global hotkey (⌥ Space) — Carbon, no Accessibility permission needed

    func registerHotKey() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { delegate.togglePanel() }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)

        let hotKeyID = EventHotKeyID(signature: 0x51415354 /* 'QAST' */, id: 1)
        let optionModifier: UInt32 = 1 << 11  // optionKey
        let spaceKeyCode: UInt32 = 49         // kVK_Space
        RegisterEventHotKey(spaceKeyCode, optionModifier, hotKeyID,
                            GetEventDispatcherTarget(), 0, &hotKeyRef)
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
