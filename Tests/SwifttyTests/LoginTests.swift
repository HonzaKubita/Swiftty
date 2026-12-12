import AppKit
import CoreServices
import Testing
@testable import Swiftty

/// How Swiftty starts at login: the choice in Settings, how a launch is recognised as a
/// login launch, and what it opens then.
@Suite struct LoginTests {
    /// An open-application event, as macOS sends one at launch; `property` is its keyAEPropData.
    private func openApplication(property: OSType?) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        if let property { event.setParam(NSAppleEventDescriptor(enumCode: property), forKeyword: AEKeyword(keyAEPropData)) }
        return event
    }

    @Test func aLoginLaunchIsKnownByItsOpenApplicationEvent() {
        #expect(LaunchPlan.isLoginLaunch(openApplication(property: OSType(keyAELaunchedAsLogInItem))))
        // Opened by hand (Finder, the Dock, `open`): no such property.
        #expect(!LaunchPlan.isLoginLaunch(openApplication(property: nil)))
        // Started for another reason macOS names.
        #expect(!LaunchPlan.isLoginLaunch(openApplication(property: OSType(keyAELaunchedAsServiceItem))))
        #expect(!LaunchPlan.isLoginLaunch(nil))
    }

    @Test func onlyAnOpenApplicationEventCanBeALoginLaunch() {
        let reopen = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
                                            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                            transactionID: AETransactionID(kAnyTransactionID))
        reopen.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))
        #expect(!LaunchPlan.isLoginLaunch(reopen))
    }

    @Test func anOrdinaryLaunchBringsTheWindowSwiftUIOpens() {
        for opens in [LoginOpens.menuBar, .window] {
            let plan = LaunchPlan(atLogin: false, loginOpens: opens)
            #expect(plan.firstWindowComes)
            #expect(!plan.opensWindowItself)
        }
    }

    @Test func aLoginLaunchToTheMenuBarBringsNoWindow() {
        let plan = LaunchPlan(atLogin: true, loginOpens: .menuBar)
        #expect(!plan.firstWindowComes)
        #expect(!plan.opensWindowItself)
    }

    @Test func aLoginLaunchThatShouldShowAWindowAsksForIt() {
        // SwiftUI opens none at a login launch: Swiftty has to.
        let plan = LaunchPlan(atLogin: true, loginOpens: .window)
        #expect(plan.firstWindowComes)
        #expect(plan.opensWindowItself)
    }

    @Test func theChoiceIsDontStartWheneverMacOSDoesntStartSwiftty() {
        #expect(LoginChoice.current(registered: false, opens: .menuBar) == .dontStart)
        #expect(LoginChoice.current(registered: false, opens: .window) == .dontStart)
        #expect(LoginChoice.current(registered: true, opens: .menuBar) == .menuBar)
        #expect(LoginChoice.current(registered: true, opens: .window) == .window)
    }

    @Test func eachChoiceSaysWhatALoginLaunchShows() {
        #expect(LoginChoice.dontStart.opens == nil)
        #expect(LoginChoice.menuBar.opens == .menuBar)
        #expect(LoginChoice.window.opens == .window)
        // Every choice reads back as itself.
        for choice in LoginChoice.allCases {
            #expect(LoginChoice.current(registered: choice != .dontStart, opens: choice.opens ?? .window) == choice)
        }
    }

    @MainActor
    @Test func whatALoginLaunchShowsIsSaved() {
        let storage = MemorySettings()
        #expect(AppSettings(storage: storage).loginOpens == .window)
        AppSettings(storage: storage).loginOpens = .menuBar
        #expect(storage.values["loginOpens"] as? String == "menuBar")
        #expect(AppSettings(storage: storage).loginOpens == .menuBar)
        // Something that isn't one of the choices reads as the default.
        storage.values["loginOpens"] = "somewhere"
        #expect(AppSettings(storage: storage).loginOpens == .window)
    }
}

/// The menu bar item's icon: the arrow of the app's icon.
@MainActor
@Suite struct AppMarkTests {
    @Test(arguments: MenuBarIconStyle.allCases)
    func everyMenuBarIconIsATemplateOfMenuBarHeight(style: MenuBarIconStyle) {
        let image = style.image()
        // A template: macOS colors it for the menu bar (white on a dark one).
        #expect(image.isTemplate)
        #expect(image.size.height == 16)
    }

    @Test func theMenuBarChevronIsAboutAsWideAsItIsTall() {
        #expect(abs(MenuBarIconStyle.chevron.image().size.width - 16) <= 1)
    }

    @Test func theClassicDockIconIsTheBundles() {
        // nil gives the Dock back the app bundle's own icon.
        #expect(DockIconStyle.classic.dockImage == nil)
        for style in DockIconStyle.allCases where style != .classic {
            #expect(style.dockImage?.size == NSSize(width: 512, height: 512))
        }
    }

    @Test func theIconChoicesAreSaved() {
        let storage = MemorySettings()
        #expect(AppSettings(storage: storage).dockIcon == .classic)
        #expect(AppSettings(storage: storage).menuBarIcon == .chevron)
        let settings = AppSettings(storage: storage)
        settings.dockIcon = .blueprint
        settings.menuBarIcon = .badge
        #expect(AppSettings(storage: storage).dockIcon == .blueprint)
        #expect(AppSettings(storage: storage).menuBarIcon == .badge)
        // A style this version doesn't know (from a newer one) reads as the default.
        storage.values["dockIcon"] = "holographic"
        #expect(AppSettings(storage: storage).dockIcon == .classic)
    }

    @Test func theArrowIsTheIconsOutline() {
        // The chevron sits inside the icon's 1024-point square, as make-icon.swift draws it.
        let bounds = AppMark.chevron().boundingBoxOfPath
        #expect(bounds.minX == 250 && bounds.minY == 250)
        #expect(bounds.maxX == 776 && bounds.maxY == 774)
    }
}
