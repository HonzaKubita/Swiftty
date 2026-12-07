import AppKit
import Observation
import ServiceManagement

/// What Swiftty shows when macOS starts it at login.
enum LoginOpens: String, Sendable {
    /// No window: the menu bar item and the Quick Terminal's hotkey.
    case menuBar
    /// A window, as when Swiftty is opened by hand.
    case window
}

/// Settings › General › When you log in.
enum LoginChoice: Hashable, CaseIterable, Sendable {
    case dontStart, menuBar, window

    var title: String {
        switch self {
        case .dontStart: "Don't start Swiftty"
        case .menuBar: "Only the menu bar"
        case .window: "Open a window"
        }
    }

    /// What a login launch shows with this choice; nil when there is no login launch.
    var opens: LoginOpens? {
        switch self {
        case .dontStart: nil
        case .menuBar: .menuBar
        case .window: .window
        }
    }

    /// The choice as things are: whether Swiftty starts at login is macOS's to say (the
    /// person can take it off the list in System Settings), what it shows then is a setting.
    static func current(registered: Bool, opens: LoginOpens) -> LoginChoice {
        guard registered else { return .dontStart }
        return opens == .menuBar ? .menuBar : .window
    }
}

/// How this launch of Swiftty began, and what that means for its first window.
struct LaunchPlan: Equatable, Sendable {
    /// macOS started Swiftty as a login item.
    let atLogin: Bool
    /// What a login launch shows (the setting as it was at launch).
    let loginOpens: LoginOpens

    /// A window comes up at launch. On an ordinary launch SwiftUI opens it; on a login
    /// launch it opens none (as AppKit apps don't), so Swiftty asks for one itself when
    /// the setting says so (`opensWindowItself`).
    var firstWindowComes: Bool { !atLogin || loginOpens == .window }

    /// Swiftty has to ask for its first window: a login launch that should show one.
    var opensWindowItself: Bool { atLogin && loginOpens == .window }

    /// Whether the launch's open-application Apple Event says macOS started the app as a
    /// login item. (`NSAppleEventManager.currentAppleEvent` is that event while
    /// `applicationDidFinishLaunching` runs.)
    static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }
}

/// Swiftty as a login item of the person's account (`SMAppService.mainApp`).
///
/// Whether it is one is read from macOS, never kept: System Settings › General › Login
/// Items can change it while Swiftty isn't looking, so Settings reads it again when it opens.
@MainActor
@Observable
final class LoginItem {
    private(set) var status: SMAppService.Status
    /// Why the last change didn't happen, for Settings to show.
    private(set) var problem: String?

    @ObservationIgnored private let service = SMAppService.mainApp

    init() {
        status = service.status
    }

    /// macOS starts Swiftty at login, or will once the person allows it.
    var isRegistered: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        status = service.status
    }

    /// Start at login (true) or don't.
    func setRegistered(_ registered: Bool) {
        refresh()
        guard registered != isRegistered else { problem = nil; return }
        do {
            if registered { try service.register() } else { try service.unregister() }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        refresh()
    }

    /// Settings › General › When you log in: whether macOS starts Swiftty, and what it shows then.
    func choose(_ choice: LoginChoice, settings: AppSettings) {
        if let opens = choice.opens { settings.loginOpens = opens }
        setRegistered(choice != .dontStart)
    }

    func choice(settings: AppSettings) -> LoginChoice {
        LoginChoice.current(registered: isRegistered, opens: settings.loginOpens)
    }
}
