import AppKit
import KomaCore
import SwiftUI
import UniformTypeIdentifiers

/// AppKit lifecycle delegate handling Finder "Open With" URLs, command-line startup paths,
/// regular macOS app activation, and clean Unix-socket IPC lifecycle.
@MainActor
public final class KomaAppDelegate: NSObject, NSApplicationDelegate {
    var model: StudioModel?
    var ipcBridge: StudioIPCBridge?
    private var pendingOpenURLs: [URL] = []

    func bind(model: StudioModel, ipcBridge: StudioIPCBridge) {
        self.model = model
        self.ipcBridge = ipcBridge

        // Flush any Finder Open-With URLs received before SwiftUI scene appeared
        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            if let first = urls.first {
                model.openURL(first)
            }
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        if let model {
            model.openURL(first)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        ipcBridge?.stop()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// Primary SwiftUI `App` entry point for Koma Studio (invoked by `KomaLauncher`).
public struct KomaStudioApp: App {
    @NSApplicationDelegateAdaptor(KomaAppDelegate.self) private var appDelegate
    @UIState private var model: StudioModel
    @UIState private var ipcBridge: StudioIPCBridge

    public init() {
        let studioModel = StudioModel()
        let customSocketPath = ProcessInfo.processInfo.environment["KOMA_IPC_SOCKET"]
        let socketURL = customSocketPath.map { URL(fileURLWithPath: $0) } ?? KomaIPCPaths.socketURL
        let bridge = StudioIPCBridge(model: studioModel, socketURL: socketURL)

        _model = UIState(initialValue: studioModel)
        _ipcBridge = UIState(initialValue: bridge)

        // Start live IPC server right away so MCP clients connect immediately on launch
        try? bridge.start()

        // Handle optional CLI path argument (e.g., `Koma /path/to/folder` or `Koma photo.raf`)
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        if let arg = args.first {
            let expanded = (arg as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            if FileManager.default.fileExists(atPath: url.path) {
                studioModel.openURL(url)
            }
        }
    }

    public var body: some Scene {
        WindowGroup("Koma Studio") {
            MainStudioView(model: model, ipcBridge: ipcBridge)
                .preferredColorScheme(.dark)
                .onAppear {
                    appDelegate.bind(model: model, ipcBridge: ipcBridge)
                    if !ipcBridge.isRunning {
                        try? ipcBridge.start()
                    }
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1440, height: 920)
        .commands {
            StudioCommands(model: model)
        }
    }
}

/// Root Studio window layout: top workspace header bar, Grid / Develop content switcher,
/// single-key shortcut monitor, Drag & Drop folder/photo support, sheets, and floating toasts.
struct MainStudioView: View {
    @Bindable var model: StudioModel
    let ipcBridge: StudioIPCBridge

    @UIState private var isDropTargeted: Bool = false
    @UIState private var eventMonitor: Any?

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                studioHeaderBar

                Group {
                    switch model.workspaceMode {
                    case .grid:
                        GridView(model: model)
                    case .develop:
                        DevelopView(model: model)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(KomaTheme.canvasBackground)

            // Drag & Drop highlight border
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(KomaTheme.emerald, lineWidth: 3)
                    .background(KomaTheme.emerald.opacity(0.08))
                    .padding(6)
                    .allowsHitTesting(false)
            }

            // Floating status toast at bottom center
            if let toast = model.statusToast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(KomaTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.82))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(KomaTheme.hairline, lineWidth: 1))
                        .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
                        .padding(.bottom, 22)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 1080, minHeight: 700)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers: providers)
        }
        .sheet(isPresented: $model.showExportSheet) {
            ExportSheet(model: model)
        }
        .sheet(isPresented: $model.showCopySyncSheet) {
            CopySyncSheet(model: model)
        }
        .sheet(isPresented: $model.showSnapshotSheet) {
            SnapshotSheet(model: model)
        }
        .sheet(isPresented: $model.showSavePresetSheet) {
            SavePresetSheet(model: model)
        }
        .sheet(isPresented: $model.showBatchReviewDrawer) {
            BatchReviewDrawer(model: model)
        }
        .alert("Koma Studio", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                model.errorMessage = nil
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .onAppear {
            installKeyboardMonitor()
        }
        .onDisappear {
            removeKeyboardMonitor()
        }
    }

    // MARK: - Top Studio Header Bar

    private var studioHeaderBar: some View {
        HStack(spacing: 12) {
            // Brand + Folder breadcrumb
            HStack(spacing: 8) {
                Text("KOMA")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .tracking(2.0)
                    .foregroundStyle(KomaTheme.emerald)

                if let folder = model.currentFolder {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(KomaTheme.textTertiary)
                    Text(folder.lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KomaTheme.textPrimary)
                        .lineLimit(1)
                    if let active = model.activeEntry, model.workspaceMode == .develop {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(KomaTheme.textTertiary)
                        Text(active.filename)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(KomaTheme.textSecondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("No Folder Open")
                        .font(.system(size: 11))
                        .foregroundStyle(KomaTheme.textTertiary)
                }
            }

            Spacer()

            // Grid (G) / Develop (D) Workspace Switcher
            HStack(spacing: 2) {
                workspaceModeTab(title: "Grid", shortcut: "G", mode: .grid, icon: "square.grid.2x2")
                workspaceModeTab(title: "Develop", shortcut: "D", mode: .develop, icon: "slider.horizontal.3")
            }
            .padding(2)
            .background(KomaTheme.canvasBackground)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(KomaTheme.hairline, lineWidth: 1)
            )

            Spacer()

            // Live MCP IPC status indicator
            HStack(spacing: 5) {
                Circle()
                    .fill(model.ipcServerActive ? KomaTheme.emerald : KomaTheme.textTertiary)
                    .frame(width: 7, height: 7)
                Text(model.ipcServerActive ? "MCP Live" : "IPC Off")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(model.ipcServerActive ? KomaTheme.textSecondary : KomaTheme.textTertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(KomaTheme.cardBackground)
            .clipShape(Capsule())
            .help(
                model.ipcServerActive
                    ? "Live Unix socket active at \(ipcBridge.socketURL.path). Antigravity / MCP agents can propose edits live."
                    : "Live IPC server is not running."
            )

            // Open Folder button
            Button {
                model.presentOpenFolderPanel()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Open Folder or Photo (⌘O)")

            // Export button
            Button {
                model.showExportSheet = true
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(KomaTheme.emerald)
            .controlSize(.small)
            .disabled(model.activeEntry == nil && model.selectedPaths.isEmpty)
            .help("Export Photo(s) (⌘E)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(KomaTheme.panelBackground)
        .overlay(
            Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline),
            alignment: .bottom
        )
    }

    private func workspaceModeTab(title: String, shortcut: String, mode: WorkspaceMode, icon: String) -> some View {
        let active = model.workspaceMode == mode
        return Button {
            model.workspaceMode = mode
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                Text(shortcut)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(active ? KomaTheme.emerald.opacity(0.9) : KomaTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(active ? KomaTheme.cardBackground : Color.clear)
            .foregroundStyle(active ? KomaTheme.textPrimary : KomaTheme.textSecondary)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Drag & Drop

    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let direct = item as? URL {
                url = direct
            } else if let nsurl = item as? NSURL {
                url = nsurl as URL
            } else {
                url = nil
            }
            guard let resolved = url else { return }
            Task { @MainActor in
                model.openURL(resolved)
            }
        }
        return true
    }

    // MARK: - Single-Key Studio Shortcuts (Lightroom / Capture One Ergonomics)

    private func installKeyboardMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            let handled: Bool = MainActor.assumeIsolated {
                handleKeyEvent(event)
            }
            return handled ? nil : event
        }
    }

    private func removeKeyboardMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    private func isTypingInTextField() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        // Don't intercept shortcuts while a modal sheet is presented or user is typing in a text field
        if model.showExportSheet || model.showCopySyncSheet || model.showSnapshotSheet
            || model.showSavePresetSheet || model.showBatchReviewDrawer
        {
            return false
        }
        if isTypingInTextField() {
            return false
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Release of `\` restores normal view from Before/After hold
        if event.type == .keyUp {
            if event.charactersIgnoringModifiers == "\\" && model.beforeAfterMode == .toggleHold {
                model.toggleBeforeAfterHold(active: false)
                return true
            }
            return false
        }

        // Ignore Command / Control / Option combos (handled by macOS menu bar Commands)
        if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) {
            return false
        }

        // Shift + `\` toggles split compare
        let relevantMods = mods.subtracting([.numericPad, .function, .capsLock])
        if relevantMods == .shift && (event.charactersIgnoringModifiers == "\\" || event.charactersIgnoringModifiers == "|") {
            if model.workspaceMode == .develop {
                model.toggleBeforeAfterSplit()
                return true
            }
            return false
        }

        guard relevantMods.isEmpty else {
            return false
        }

        // Navigation & mode keys (arrow keys set .numericPad/.function on macOS, already stripped above)
        if event.keyCode == 123 { // Left arrow
            model.selectAdjacentPhoto(delta: -1)
            return true
        }
        if event.keyCode == 124 { // Right arrow
            model.selectAdjacentPhoto(delta: 1)
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter opens Develop from Grid
            if model.workspaceMode == .grid, let entry = model.activeEntry {
                model.openInDevelop(entry)
                return true
            }
        }
        if event.keyCode == 53 { // Escape exits whichever canvas overlay mode is active
            if model.exitActiveCanvasModes() {
                return true
            }
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return false
        }

        switch chars {
        case "g":
            model.workspaceMode = .grid
            return true
        case "d":
            model.workspaceMode = .develop
            return true
        case "z":
            if model.workspaceMode == .develop {
                model.toggleZoomFit100()
                return true
            }
            return false
        case "\\":
            if model.workspaceMode == .develop && !event.isARepeat {
                model.toggleBeforeAfterHold(active: true)
            }
            return true
        case "0":
            model.setRating(0)
            return true
        case "1":
            model.setRating(1)
            return true
        case "2":
            model.setRating(2)
            return true
        case "3":
            model.setRating(3)
            return true
        case "4":
            model.setRating(4)
            return true
        case "5":
            model.setRating(5)
            return true
        case "p":
            model.setFlag(.pick)
            return true
        case "x":
            model.setFlag(.reject)
            return true
        case "u":
            model.setFlag(.unflagged)
            return true
        case "c":
            if model.workspaceMode == .develop {
                model.toggleCropMode()
                return true
            }
            return false
        case "j":
            if model.workspaceMode == .develop {
                model.toggleClippingOverlay()
                return true
            }
            return false
        default:
            return false
        }
    }
}
