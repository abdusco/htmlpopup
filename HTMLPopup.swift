import Cocoa
import WebKit
import CommonCrypto
import UniformTypeIdentifiers

var currentVersion = "dev"
let files = FileManager.default
typealias Object = [String: Any]
func logError(_ message: String) { fputs("ERROR: \(message)\n", stderr) }

let usage = """
Usage: htmlpopup [OPTIONS] content
  content: HTML, a file, an HTTP(S) URL, a directory (index.html or listing),
           or '-' to read HTML from stdin. Use -- to end option parsing.
  --id <id>              Set the storage identity.
  --keep-alive           Hide on close; reuse the webview for this --id (required).
  --title <title>        Window title (default: empty)
  --width <width>        Window width (default: 800)
  --height <height>      Window height (default: 600)
  --env <json_object>    Inject window.env at document start.
  --env.<key> <value>    Override one key with JSON or a plain string.
  --version              Print the version of htmlpopup.
  --help                 Print this help message.

JavaScript API (window.app):
  theme: 'light' | 'dark', onThemeChange(theme)
  finish(message) prints to stdout and quits; writeLine(text) prints a line.
  setSize(width, height), setFullscreen(enabled), setFloating(enabled), setTitle(title)
  revealInFinder(path), selectFolder(), selectFile(options), saveFile(content, fileName?)
  readFile(filePath), readFileAsDataURL(filePath)
  Select, save and read return promises for strings (or paths[] for multiple files).
  selectFile options: canChooseFiles, canChooseDirectories, allowsMultipleSelection,
                      allowedFileTypes (array of extensions)
  Events: files-dropped (detail.files), themechange (detail.theme)
  CSS: --htmlpopup-background, --htmlpopup-text, --htmlpopup-border,
       --htmlpopup-surface, --htmlpopup-link, --htmlpopup-muted

Examples:
  htmlpopup "<h1>Hello, World!</h1>"
  htmlpopup --width 1024 --height 768 --title "My App" ./static/
  htmlpopup --env.DEBUG true app.html
  echo "<p>From stdin</p>" | htmlpopup -

"""

func invalid(_ message: String) -> Never {
    logError(message)
    fputs(usage, stderr)
    exit(1)
}

// Storage origins and instance locks depend on the exact SHA-256 prefix and UUID casing.
func stableID(_ text: String) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    var input = text
    input.withUTF8 { _ = CC_SHA256($0.baseAddress, CC_LONG($0.count), &digest) }
    return digest.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)).uuidString }
}

struct Options: Codable {
    var html = "", title = "", environment = "{}"
    var width = 800.0, height = 600.0
    var url: URL?, filePath: String?, storageID: String?
    var root = URL(fileURLWithPath: files.currentDirectoryPath, isDirectory: true)
    var directory = false, keepAlive = false
    var size: NSSize { NSSize(width: width, height: height) }

    init() throws {
        let args = CommandLine.arguments.dropFirst()
        if args.contains("--version") {
            print("htmlpopup version: \(currentVersion)")
            exit(0)
        }
        if args.contains("--help") {
            fputs(usage, stderr)
            exit(0)
        }
        var iterator = args.makeIterator(), flags = true
        var env = Object(), overrides = Object(), content: String?
        while let arg = iterator.next() {
            if arg == "--" { flags = false; continue }
            guard flags && arg.hasPrefix("--") else {
                guard content == nil else { invalid("Unexpected argument: \(arg)") }
                content = arg
                continue
            }
            if arg == "--keep-alive" { keepAlive = true; continue }
            guard let value = iterator.next() else { invalid("Missing value for \(arg)") }
            switch arg {
            case "--id": storageID = value
            case "--title": title = value
            case "--width": width = Double(value) ?? 800
            case "--height": height = Double(value) ?? 600
            case "--env":
                guard let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? Object
                else { invalid("Invalid JSON for --env") }
                env = object
            case _ where arg.hasPrefix("--env."):
                let json = try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
                overrides[String(arg.dropFirst(6))] = json ?? value
            default: invalid("Unknown option: \(arg)")
            }
        }
        if keepAlive && (storageID ?? "").isEmpty { invalid("--keep-alive requires a nonempty --id.") }
        env.merge(overrides) { _, override in override }
        if !env.isEmpty {
            environment = String(decoding: try JSONSerialization.data(withJSONObject: env), as: UTF8.self)
        }
        let arg = content ?? ""
        var isDirectory: ObjCBool = false
        if arg == "-" {
            let bytes = FileHandle.standardInput.readDataToEndOfFile()
            html = String(decoding: bytes, as: UTF8.self)
            // Match readLine's newline normalization so existing storage IDs still resolve.
            if bytes.contains(13) { html = html.replacingOccurrences(of: "\r\n", with: "\n") }
            if !bytes.isEmpty && bytes.last != 10 { html.append("\n") }
        } else if let remote = URL(string: arg), ["http", "https"].contains(remote.scheme?.lowercased()) {
            url = remote
        } else if files.fileExists(atPath: arg, isDirectory: &isDirectory) {
            directory = isDirectory.boolValue
            let path = URL(fileURLWithPath: arg, isDirectory: directory).standardizedFileURL
            root = directory ? path : path.deletingLastPathComponent()
            if !directory {
                filePath = path.path
                html = try String(contentsOf: path, encoding: .utf8)
            }
        } else {
            if arg.hasSuffix(".html") || arg.hasSuffix(".htm") {
                logError("Warning: '\(arg)' looks like a file but was not found. Treating as raw string.")
            }
            html = arg
        }
        if html.isEmpty && url == nil && !directory { invalid("No content provided (HTML string, file, or URL).") }
    }
}

// Only a random token crosses the notification center. The payload may contain secrets.
final class Instance: NSObject {
    let directory: URL
    let receive: (Options) -> Void
    private let center = DistributedNotificationCenter.default()
    private var lock: Int32 = -1

    init(_ options: Options, receive: @escaping (Options) -> Void) throws {
        self.receive = receive
        let key = stableID(options.storageID!).lowercased()
        let base = files.temporaryDirectory.appendingPathComponent("htmlpopup-\(getuid())-\(key)")
        directory = base.appendingPathExtension("requests")
        super.init()
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try files.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
            invalid("Instance request directory must be owned by you with permissions 0700.")
        }
        // Register before locking to cover launches during window setup.
        let name = Notification.Name("htmlpopup.\(getuid()).\(key).show")
        center.addObserver(self, selector: #selector(reload), name: name, object: nil, suspensionBehavior: .deliverImmediately)
        lock = open(base.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { invalid("Cannot open instance lock: \(String(cString: strerror(errno)))") }
        if flock(lock, LOCK_EX | LOCK_NB) == 0 { return }
        guard errno == EWOULDBLOCK else { invalid("Cannot lock instance: \(String(cString: strerror(errno)))") }
        let token = UUID().uuidString
        try JSONEncoder().encode(options).write(to: directory.appendingPathComponent(token), options: .atomic)
        center.postNotificationName(name, object: token, userInfo: nil, deliverImmediately: true)
        exit(0)
    }

    @objc private func reload(_ note: Notification) {
        guard let token = note.object as? String, UUID(uuidString: token) != nil else { return }
        let path = directory.appendingPathComponent(token)
        DispatchQueue.main.async { [self] in
            defer { try? files.removeItem(at: path) }
            do { receive(try JSONDecoder().decode(Options.self, from: Data(contentsOf: path))) }
            catch { logError("Cannot read launch request: \(error.localizedDescription)") }
        }
    }

    deinit {
        center.removeObserver(self)
        if lock >= 0 { close(lock) }
    }
}

let mimeTypes = [
    "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif",
    "webp": "image/webp", "svg": "image/svg+xml", "ico": "image/x-icon", "txt": "text/plain",
    "html": "text/html", "htm": "text/html", "css": "text/css", "json": "application/json",
    "js": "text/javascript", "mjs": "text/javascript", "wasm": "application/wasm",
    "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf"
]

final class Assets: NSObject, WKURLSchemeHandler {
    var root: URL!

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path
        else { return task.didFailWithError(URLError(.badURL)) }
        let file = root.appendingPathComponent(path).resolvingSymlinksInPath()
        func respond(_ status: Int, _ mime: String, _ data: Data) {
            let headers = ["Content-Type": mime, "Content-Length": "\(data.count)", "Cache-Control": "no-store"]
            task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
            task.didReceive(data)
            task.didFinish()
        }
        var directory: ObjCBool = false
        guard file.pathComponents.starts(with: root.pathComponents),
              files.fileExists(atPath: file.path, isDirectory: &directory), !directory.boolValue else {
            return respond(404, "text/html", Data("<h1>404 Not Found</h1>".utf8))
        }
        var mime = mimeTypes[file.pathExtension.lowercased()] ?? "application/octet-stream"
        if mime.hasPrefix("text/") || mime == "application/json" { mime += "; charset=utf-8" }
        do { respond(200, mime, try Data(contentsOf: file, options: .mappedIfSafe)) }
        catch { task.didFailWithError(error) }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    func listing() -> String {
        guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return "<h1>Error reading directory</h1>" }
        var html = """
        <!doctype html><title>Directory Listing</title><style>
        body { font-family: -apple-system, sans-serif; padding: 20px } h1 { color: #333 }
        ul { list-style: none; padding: 0 } li { padding: 5px 0 }
        a { color: #0066cc; text-decoration: none } a:hover { text-decoration: underline }
        </style><h1>Directory Listing</h1><ul>
        """
        let safe = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: ":&"))
        for name in names {
            let link = name.addingPercentEncoding(withAllowedCharacters: safe) ?? ""
            let label = name.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            html += "<li><a href=\"\(link)\">\(label)</a></li>\n"
        }
        return html + "</ul>"
    }
}

final class DropView: WKWebView {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.types?.contains(.fileURL) == true ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] else { return false }
        callAsyncJavaScript("dispatchEvent(new CustomEvent('files-dropped', {detail: {files}}))",
                            arguments: ["files": urls.map(\.path)], in: nil, in: .page, completionHandler: nil)
        return true
    }
}

final class Popup: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var options: Options
    var instance: Instance?
    private let assets = Assets()
    private var window: NSWindow!
    private var view: DropView!
    private lazy var pin = NSButton(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
    private var monitor: Any?
    private var appearance: NSKeyValueObservation?

    init(_ options: Options) throws {
        self.options = options
        super.init()
        if options.keepAlive {
            instance = try Instance(options) { [weak self] updated in
                guard let self, updated.keepAlive, updated.storageID == self.options.storageID else { return }
                self.options = updated
                if self.view != nil { self.load() }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMenu()
        window = NSWindow(contentRect: NSRect(origin: .zero, size: options.size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .fullScreenPrimary]
        window.delegate = self
        window.center()
        setupPin()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self else { return event }
            if self.options.keepAlive { NSApp.hide(nil) }
            else {
                self.pinned = false
                self.window.orderBack(nil)
            }
            return nil
        }

        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        config.setURLSchemeHandler(assets, forURLScheme: "app")
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "app")
        view = DropView(frame: window.contentView!.bounds, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        view.registerForDraggedTypes([.fileURL, .string])
        window.contentView = view
        appearance = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateTheme() }
        }
        load()
    }

    private func setupMenu() {
        let bar = NSMenu()
        NSApp.mainMenu = bar
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let file = submenu("File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.addItem(.separator())
        file.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    }

    private var pinned = true {
        didSet {
            window.level = pinned && !window.styleMask.contains(.fullScreen) ? .floating : .normal
            pin.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin",
                                accessibilityDescription: pinned ? "Unpin Window" : "Pin Window")
        }
    }

    private func setupPin() {
        pinned = true
        guard let close = window.standardWindowButton(.closeButton), let bar = close.superview else { return }
        pin.isBordered = false
        pin.imagePosition = .imageOnly
        pin.toolTip = "Keep window floating on top"
        pin.target = self
        pin.action = #selector(togglePin)
        pin.frame.origin = CGPoint(x: bar.frame.width - 22, y: close.frame.minY)
        pin.autoresizingMask = .minXMargin
        bar.addSubview(pin)
    }

    @objc private func togglePin() { pinned.toggle() }
    func windowDidExitFullScreen(_ notification: Notification) { window.level = pinned ? .floating : .normal }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if options.keepAlive { NSApp.hide(nil) }
        return !options.keepAlive
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !options.keepAlive }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    func applicationWillTerminate(_ notification: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        instance = nil
    }

    private func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.unhide(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func load() {
        view.stopLoading()
        window.title = options.title
        window.setContentSize(options.size)
        assets.root = options.root.resolvingSymlinksInPath()
        let scripts = view.configuration.userContentController
        scripts.removeAllUserScripts()
        scripts.addUserScript(WKUserScript(source: bootstrap, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if options.directory {
            let base = URL(string: "app://localhost/")!
            if files.fileExists(atPath: assets.root.appendingPathComponent("index.html").path) {
                view.load(URLRequest(url: base.appendingPathComponent("index.html")))
            } else {
                view.loadHTMLString(assets.listing(), baseURL: base)
            }
        } else if let url = options.url {
            view.load(URLRequest(url: url))
        } else {
            let identity = options.storageID ?? options.filePath ?? "html-\(stableID(options.html))"
            let host = stableID(identity).lowercased().replacingOccurrences(of: "-", with: "")
            view.loadHTMLString(options.html, baseURL: URL(string: "app://\(host).local/"))
        }
        show()
    }

    private var theme: String {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "dark" : "light"
    }

    private func updateTheme() {
        view.evaluateJavaScript("""
            window.app?.onThemeChange?.('\(theme)');
            dispatchEvent(new CustomEvent('themechange', {detail: {theme: '\(theme)'}}));
            """)
    }

    private var bootstrap: String {
        """
        (() => {
            window.env = \(options.environment);
            const send = (action, args) => window.webkit.messageHandlers.app.postMessage({action, ...args})
                .catch(error => { throw error.message ?? error; });
            window.app = {
                theme: '\(theme)', onThemeChange: null,
                finish(message) { send('finish', {message}); },
                writeLine(text) { send('writeLine', {text}); },
                setTitle(title) { send('setTitle', {title}); },
                setSize(width, height) { send('setSize', {width, height}); },
                setFloating(enabled) { send('setFloating', {enabled: !!enabled}); },
                setFullscreen(enabled) { send('setFullscreen', {enabled: !!enabled}); },
                revealInFinder(path) { send('revealInFinder', {path}); },
                selectFolder: () => send('selectFile', {options: {canChooseFiles:false, canChooseDirectories:true}}),
                selectFile: (options = {}) => send('selectFile', {options}),
                saveFile: (content, fileName) => send('saveFile', {content, fileName}),
                readFile: filePath => send('readFile', {filePath}),
                readFileAsDataURL: filePath => send('readFileAsDataURL', {filePath})
            };
            const apply = theme => {
                window.app.theme = theme;
                document.documentElement.dataset.theme = theme;
                document.documentElement.classList.toggle('dark', theme === 'dark');
            };
            document.addEventListener('DOMContentLoaded', () => apply(window.app.theme));
            window.addEventListener('themechange', e => apply(e.detail.theme));
            const style = document.createElement('style');
            style.id = 'htmlpopup-theme-style';
            style.textContent = `
                :root {
                    color-scheme: light dark;
                    --htmlpopup-background: #ffffff; --htmlpopup-text: #1c1c1e;
                    --htmlpopup-border: #d1d1d6; --htmlpopup-surface: rgba(249,249,251,.9);
                    --htmlpopup-link: #0a84ff; --htmlpopup-muted: #6e6e73;
                }
                :root[data-theme='dark'], .dark {
                    color-scheme: dark;
                    --htmlpopup-background: #1c1c1e; --htmlpopup-text: #f5f5f7;
                    --htmlpopup-border: #2c2c2e; --htmlpopup-surface: rgba(44,44,46,.85);
                    --htmlpopup-link: #63a4ff; --htmlpopup-muted: #8e8e93;
                }
                body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
                       background-color: var(--htmlpopup-background); color: var(--htmlpopup-text); }
                a, button { color: inherit; cursor: pointer }
                input, textarea, select, code, pre { color: inherit }
            `;
            (document.head || document.documentElement).appendChild(style);
        })();
        """
    }
}

extension Popup: WKScriptMessageHandlerWithReply {
    typealias Reply = (Any?, String?) -> Void

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler reply: @escaping Reply) {
        guard let body = message.body as? Object, let action = body["action"] as? String else {
            return reply(nil, "Invalid message")
        }
        let enabled = body["enabled"] as? Bool ?? false
        switch action {
        case "finish":
            reply(nil, nil)
            print(body["message"] as? String ?? "")
            NSApp.terminate(nil)
            return
        case "writeLine":
            if let text = body["text"] as? String { print(text) }
        case "setTitle":
            if let title = body["title"] as? String { window.title = title }
        case "setSize":
            if let w = body["width"] as? CGFloat, let h = body["height"] as? CGFloat {
                window.setContentSize(NSSize(width: w, height: h))
            }
        case "setFloating": pinned = enabled
        case "setFullscreen":
            if enabled != window.styleMask.contains(.fullScreen) {
                if enabled { window.level = .normal }
                window.toggleFullScreen(nil)
            }
        case "revealInFinder":
            if let path = body["path"] as? String { NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "") }
        case "selectFile": return select(body["options"] as? Object ?? [:], reply)
        case "saveFile":
            let panel = NSSavePanel()
            if let name = body["fileName"] as? String { panel.nameFieldStringValue = name }
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return reply(nil, "Cancelled") }
                let content = body["content"] as? String ?? ""
                self.performIO(reply) {
                    try content.write(to: url, atomically: true, encoding: .utf8)
                    return url.path
                }
            }
            return
        case "readFile", "readFileAsDataURL":
            guard let path = body["filePath"] as? String else { return reply(nil, "Invalid path") }
            return performIO(reply) {
                let url = URL(fileURLWithPath: path, isDirectory: false)
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                if action == "readFile" { return String(data: data, encoding: .utf8) ?? "" }
                let ext = url.pathExtension.lowercased()
                let mime: String
                switch ext {
                case "pdf": mime = "application/pdf"
                case "jpg", "jpeg", "png", "gif", "webp", "svg", "txt", "json": mime = mimeTypes[ext]!
                default: mime = "application/octet-stream"
                }
                return "data:\(mime);base64,\(data.base64EncodedString())"
            }
        default: logError("Unknown action: \(action)")
        }
        reply(nil, nil)
    }

    private func performIO(_ reply: @escaping Reply, work: @escaping () throws -> String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result(catching: work)
            DispatchQueue.main.async {
                switch result {
                case .success(let value): reply(value, nil)
                case .failure(let error): reply(nil, error.localizedDescription)
                }
            }
        }
    }

    private func select(_ settings: Object, _ reply: @escaping Reply) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = settings["canChooseDirectories"] as? Bool ?? false
        panel.canChooseFiles = settings["canChooseFiles"] as? Bool ?? true
        panel.allowsMultipleSelection = settings["allowsMultipleSelection"] as? Bool ?? false
        if let extensions = settings["allowedFileTypes"] as? [String] {
            panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return reply(nil, "Cancelled") }
            let paths = panel.urls.map(\.path)
            let value: Any = panel.allowsMultipleSelection ? paths : (paths.first ?? "")
            reply(value, nil)
        }
    }
}

extension Popup: WKUIDelegate {
    private func alert(_ text: String, cancel: Bool = true) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = text
        alert.addButton(withTitle: "OK")
        if cancel { alert.addButton(withTitle: "Cancel") }
        return alert
    }

    func webView(_ view: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler done: @escaping () -> Void) {
        alert(message, cancel: false).beginSheetModal(for: window) { _ in done() }
    }

    func webView(_ view: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler done: @escaping (Bool) -> Void) {
        alert(message).beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn) }
    }

    func webView(_ view: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler done: @escaping (String?) -> Void) {
        let dialog = alert(prompt)
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = defaultText ?? ""
        dialog.accessoryView = input
        dialog.window.initialFirstResponder = input
        dialog.beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn ? input.stringValue : nil) }
    }
}

extension Popup: WKNavigationDelegate {
    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler decide: @escaping (WKNavigationActionPolicy) -> Void) {
        if #available(macOS 11.3, *), action.shouldPerformDownload { return decide(.download) }
        guard let url = action.request.url, url.host?.lowercased().hasSuffix(".local") != true,
              !["http", "https", "about", "app", "blob", "data"].contains(url.scheme?.lowercased() ?? "")
        else { return decide(.allow) }
        if !NSWorkspace.shared.open(url) { logError("Failed to open URL: \(url)") }
        decide(.cancel)
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler decide: @escaping (WKNavigationResponsePolicy) -> Void) {
        let header = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        if #available(macOS 11.3, *), !response.canShowMIMEType || header?.lowercased().hasPrefix("attachment") == true {
            return decide(.download)
        }
        decide(.allow)
    }

    @available(macOS 11.3, *)
    func webView(_ view: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    @available(macOS 11.3, *)
    func webView(_ view: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }
}

@available(macOS 11.3, *)
extension Popup: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler done: @escaping (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return done(nil) }
            // WebKit requires a nonexistent destination even after overwrite confirmation.
            try? files.removeItem(at: url)
            done(url)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        logError("Download failed: \(error.localizedDescription)")
    }
}

do {
    let popup = try Popup(Options())
    let app = NSApplication.shared
    app.delegate = popup
    withExtendedLifetime(popup) { app.run() }
} catch {
    logError(error.localizedDescription)
    exit(1)
}
