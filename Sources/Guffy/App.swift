#if canImport(AppKit)
import AppKit
import GuffyCore
import UniformTypeIdentifiers
import WebKit

@MainActor
func runApp() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.mainMenu = Menus.main()
    withExtendedLifetime(delegate) { app.run() }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windows: [ModelWindow] = []
    private var welcome: WelcomeWindow?

    /// macOS calls this for a double-click, "Open With", a drop on the Dock icon and `open file.gguf`.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.isFileURL { open(url) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        // A double-clicked file arrives around the same time. Give it a moment before greeting.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, self.windows.isEmpty else { return }
            self.showWelcome()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showWelcome() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        for window in windows { window.session.close() }
    }

    func open(_ url: URL) {
        if let already = windows.first(where: { $0.session.path == url.path }) {
            already.window?.makeKeyAndOrderFront(nil)
            return
        }
        let window = ModelWindow(url: url) { [weak self] closed in
            self?.windows.removeAll { $0 === closed }
        }
        windows.append(window)
        window.showWindow(nil)
        welcome?.close()
        welcome = nil
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    private func showWelcome() {
        if welcome == nil { welcome = WelcomeWindow { [weak self] url in self?.open(url) } }
        welcome?.showWindow(nil)
    }

    @objc func chooseFile(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.gguf]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { open(url) }
    }

    /// macOS asks the person itself before it changes anything.
    @objc func becomeDefault(_ sender: Any?) {
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: .gguf) { error in
            guard let error else { return }
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Guffy isn't the default yet"
                alert.informativeText = "Select a .gguf file in Finder, choose File > Get Info, pick Guffy under “Open with” and click Change All.\n\n(\(error.localizedDescription))"
                alert.runModal()
            }
        }
    }
}

extension UTType {
    /// Declared in Info.plist.
    static let gguf = UTType(importedAs: "org.ggml.gguf", conformingTo: .data)
}

/// One window for one file. It passes messages between the page and the session, and nothing else.
final class ModelWindow: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private(set) var session: Session!
    private let web: WKWebView
    private let onClose: (ModelWindow) -> Void
    private var loaded = false
    /// Events that arrive before the page is ready.
    private var early: [String] = []

    init(url: URL, onClose: @escaping (ModelWindow) -> Void) {
        self.onClose = onClose
        let setup = WKWebViewConfiguration()
        setup.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 420), configuration: setup)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = url.lastPathComponent
        window.representedURL = url
        window.contentMinSize = NSSize(width: 480, height: 220)
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        session = Session(path: url.path) { [weak self] line in
            guard let self else { return }
            DispatchQueue.main.async { self.toPage(line) }
        }
        setup.userContentController.add(Messenger(self), name: "guffy")
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        guard let file = Bundle.main.url(forResource: "popup", withExtension: "html"),
              let page = try? String(contentsOf: file, encoding: .utf8) else {
            fatalError("popup.html is missing from the app")
        }
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        web.loadHTMLString(page.replacingOccurrences(of: "NONCE", with: nonce), baseURL: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func toPage(_ line: String) {
        guard loaded else { early.append(line); return }
        web.callAsyncJavaScript("guffy.receive(line)", arguments: ["line": line], in: nil, in: .page, completionHandler: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let line = message.body as? String else { return }
        struct Resize: Decodable { var `do`: String; var view: String?; var height: Double? }
        if let ask = try? JSONDecoder().decode(Resize.self, from: Data(line.utf8)), ask.do == "size" {
            resize(view: ask.view ?? "", height: ask.height ?? 0)
        } else {
            session.receive(line)
        }
    }

    private var view = ""
    private func resize(view: String, height: Double) {
        guard let window, view != self.view else { return }
        self.view = view
        let size = view == "popup"
            ? NSSize(width: 600, height: min(max(height, 220), 720))
            : NSSize(width: max(760, web.frame.width), height: max(620, web.frame.height))
        // Grow and shrink from the top left corner, where the person is looking.
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true, animate: window.isVisible)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        for line in early { toPage(line) }
        early = []
    }

    /// The page never goes anywhere else.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(loaded || action.request.url?.absoluteString != "about:blank" ? .cancel : .allow)
    }

    func windowWillClose(_ notification: Notification) {
        session.close()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "guffy")
        onClose(self)
    }

    /// WebKit holds on to its message handler. This keeps it from holding on to the window.
    private final class Messenger: NSObject, WKScriptMessageHandler {
        weak var window: ModelWindow?
        init(_ window: ModelWindow) { self.window = window }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            window?.userContentController(controller, didReceive: message)
        }
    }
}

/// Shown when Guffy is started without a file.
final class WelcomeWindow: NSWindowController {
    init(open: @escaping (URL) -> Void) {
        let size = NSRect(x: 0, y: 0, width: 420, height: 300)
        let window = NSWindow(contentRect: size, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Guffy"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 96).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 96).isActive = true
        let title = NSTextField(labelWithString: "Double-click a .gguf file in Finder")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let text = NSTextField(labelWithString: "Or drop one here.")
        text.textColor = .secondaryLabelColor
        let choose = NSButton(title: "Choose a File…", target: nil, action: #selector(AppDelegate.chooseFile(_:)))
        choose.keyEquivalent = "\r"
        let stack = NSStackView(views: [icon, title, text, choose])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.setCustomSpacing(18, after: text)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let drop = DropView(frame: size, open: open)
        drop.addSubview(stack)
        stack.centerXAnchor.constraint(equalTo: drop.centerXAnchor).isActive = true
        stack.centerYAnchor.constraint(equalTo: drop.centerYAnchor).isActive = true
        window.contentView = drop
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

final class DropView: NSView {
    private let open: (URL) -> Void

    init(frame: NSRect, open: @escaping (URL) -> Void) {
        self.open = open
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func files(_ info: NSDraggingInfo) -> [URL] {
        let found = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return (found ?? []).filter { $0.pathExtension.lowercased() == "gguf" }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { files(sender).isEmpty ? [] : .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(sender)
        // The drag has to finish before the window it ended on goes away.
        DispatchQueue.main.async { urls.forEach(self.open) }
        return !urls.isEmpty
    }
}

@MainActor
enum Menus {
    static func main() -> NSMenu {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem()
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            bar.addItem(holder)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "") -> NSMenuItem {
            NSMenuItem(title: title, action: action, keyEquivalent: key)
        }
        menu("Guffy", [
            item("About Guffy", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Open GGUF Files with Guffy by Default…", #selector(AppDelegate.becomeDefault(_:))),
            .separator(),
            item("Hide Guffy", #selector(NSApplication.hide(_:)), "h"),
            .separator(),
            item("Quit Guffy", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("File", [
            item("Open…", #selector(AppDelegate.chooseFile(_:)), "o"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        // Without these, copy and paste don't work in the page.
        menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "Z"),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
        ])
        return bar
    }
}
#endif
