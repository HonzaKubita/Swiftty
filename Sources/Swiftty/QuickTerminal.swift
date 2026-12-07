import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

/// A system-wide hotkey, via Carbon's RegisterEventHotKey (no Accessibility permission needed).
@MainActor
final class GlobalHotkey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    /// False when the system refused the handler: no combination can work then.
    private var handlerInstalled = false
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // The handler is given this object without a retain: deinit removes the handler, so
        // it is never called for an object that is gone.
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hotkey = Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in hotkey.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        handlerInstalled = status == noErr
    }

    isolated deinit {
        unregister()
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    /// Claim a combination. False when the system refuses it (it is taken, or reserved).
    func register(_ hotkey: Hotkey) -> Bool {
        unregister()
        guard handlerInstalled else { return false }
        let id = EventHotKeyID(signature: OSType(0x5357_5459), id: 1) // 'SWTY'
        let status = RegisterEventHotKey(hotkey.keyCode, hotkey.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { hotKeyRef = nil }
        return status == noErr
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
    }
}

/// A panel that can take keyboard focus even though it has no title bar.
final class QuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The global-hotkey terminal: its own tabs, full screen on the display under the mouse.
/// Hiding it keeps the tabs; they live until Swiftty quits.
@MainActor
@Observable
final class QuickTerminalController: NSObject, NSWindowDelegate {
    /// Its tabs.
    let state: WindowState
    /// The system refused the hotkey (another app may hold the combination): Settings says so.
    private(set) var hotkeyRefused = false

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var panel: QuickPanel?
    @ObservationIgnored private var hotkey: GlobalHotkey?
    @ObservationIgnored private var hotkeySuspended = false
    @ObservationIgnored private var followingSettings: Task<Void, Never>?
    @ObservationIgnored private var previousApp: NSRunningApplication?
    @ObservationIgnored private var hideGeneration = 0

    init(app: AppModel) {
        self.app = app
        state = WindowState(app: app, isQuickTerminal: true)
        super.init()
        hotkey = GlobalHotkey { [weak self] in self?.toggle() }
        // Whether it is on, and which combination shows it: as the settings are now, and
        // again whenever one of them changes.
        let settings = app.settings
        followingSettings = Task { [weak self] in
            for await _ in Observations({ (settings.quickTerminalEnabled, settings.hotkey) }) {
                self?.applySettings()
            }
        }
    }

    isolated deinit {
        followingSettings?.cancel()
    }

    private func applySettings() {
        guard app.settings.quickTerminalEnabled else {
            hotkey?.unregister()
            hotkeyRefused = false
            hide()
            return
        }
        guard !hotkeySuspended else { return }
        hotkeyRefused = hotkey?.register(app.settings.hotkey) != true
    }

    /// Let go of the hotkey while Settings records a new one, so its keys reach the recorder.
    func suspendHotkey(_ suspended: Bool) {
        hotkeySuspended = suspended
        if suspended {
            hotkey?.unregister()
            hotkeyRefused = false
        } else {
            applySettings()
        }
    }

    var isVisible: Bool { panel?.isVisible == true }

    func toggle() {
        if let panel, panel.isVisible, panel.isKeyWindow, NSApp.isActive {
            hide()
        } else {
            show()
        }
    }

    func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        hideGeneration += 1   // a fade-out still in flight must not hide the panel again
        previousApp = NSApp.isActive ? nil : NSWorkspace.shared.frontmostApplication
        // The whole display, below the menu bar.
        var frame = screen.frame
        frame.size.height = screen.visibleFrame.maxY - frame.minY
        panel.setFrame(frame, display: true)
        panel.alphaValue = 0
        // The first time, and after its last tab was closed: start a shell.
        if state.tabs.isEmpty { state.newTab(on: app.local) }
        // The panel is a non-activating one so that it can come up over whatever is on
        // screen, another app's full-screen Space included. Swiftty is still made the active
        // app: only the active app has the menu bar, and with it ⌘T, ⌘W and the rest.
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        hideGeneration += 1
        let generation = hideGeneration
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, generation == self.hideGeneration else { return }
                panel.orderOut(nil)
                // Give focus back to the app the hotkey was pressed in.
                self.previousApp?.activate()
                self.previousApp = nil
            }
        }
    }

    private func makePanel() -> QuickPanel {
        let panel = QuickPanel(contentRect: NSScreen.main?.frame ?? .zero,
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        // Over the menu bar's level, so over every normal window and the Dock.
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.delegate = self
        // The panel's size is Swiftty's: the display under the pointer, set in `show`. A
        // hosting view that is a window's content view also sizes that window, to what its
        // content last laid out at, and that fought the frame `show` sets (the panel grew by
        // the menu bar's height on every layout pass until AppKit gave up and the app
        // crashed). So the SwiftUI content sits in a plain view that only follows the panel.
        let content = NSHostingView(rootView: QuickTerminalView(state: state, close: { [weak self] in self?.hide() })
            .environment(app))
        content.sizingOptions = []
        let container = NSView()
        content.frame = container.bounds
        content.autoresizingMask = [.width, .height]
        container.addSubview(content)
        panel.contentView = container
        return panel
    }

    // MARK: NSWindowDelegate

    /// The panel has the keyboard: the menu's commands act on its tabs. (Typing goes to
    /// whatever had the keys in it last: the panel keeps its first responder while hidden.)
    func windowDidBecomeKey(_ notification: Notification) {
        app.setActive(state, true)
    }

    func windowDidResignKey(_ notification: Notification) {
        app.setActive(state, false)
    }
}

/// The quick terminal's content: tabs on top, the terminal below, edge to edge.
struct QuickTerminalView: View {
    let state: WindowState
    let close: () -> Void
    @Environment(AppModel.self) private var app
    @State private var width: CGFloat = 1200

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if !state.tabs.isEmpty {
                    TabStrip(state: state)
                } else {
                    Spacer()
                }
                Button(action: close) {
                    Image(systemName: "chevron.up").font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .help("Hide (\(app.settings.hotkey.display))")
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)
            Group {
                if let tab = state.selectedTab {
                    TabPanes(tab: tab, window: state).id(tab.id)
                } else {
                    Color.clear
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .hostPicker(state)
        .closeConfirmation(state)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // The last tab closed: nothing left to show.
        .onChange(of: state.isEmpty) { if state.isEmpty { close() } }
    }
}
