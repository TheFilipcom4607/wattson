import AppKit
import Combine
import SwiftUI

/// Whether the app currently wants a Dock icon and a menu bar.
///
/// An accessory app has neither, so opening a window means asking for
/// `.regular` and closing one means giving it back. Each window controller used
/// to do that on its own, which meant closing either of them dropped the policy
/// while the *other* one was still on screen — a Settings window left with no
/// menu bar above it and no ⌘W to close it with. The policy belongs to the app,
/// so the decision is made once, here, by counting what is left.
@MainActor
enum ActivationPolicy {
    static func claim() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A closing window is still in `NSApp.windows` when its delegate hears
    /// about it, so it is excluded by identity rather than by visibility.
    ///
    /// `canBecomeMain` is what separates a real window from the app's other
    /// surfaces: the popover's window and the toast panel are both visible and
    /// neither is a reason to keep a menu bar on screen.
    static func relinquish(after closing: NSWindow?) {
        let remaining = NSApp.windows.contains {
            $0 !== closing && $0.isVisible && $0.canBecomeMain
        }
        guard !remaining else { return }
        NSApp.setActivationPolicy(.accessory)
    }
}

/// Owns the menu bar item and the popover.
///
/// This is AppKit rather than SwiftUI's `MenuBarExtra` on purpose: MenuBarExtra
/// renders a `Label` as icon-only, so the wattage text never appeared.
/// `NSStatusItem` lets us set image and title directly.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    /// Made on the first opening and kept for good; its contents come and go
    /// with each opening instead. See `panelPopover` and `teardownPanelContent`.
    private var popover: NSPopover?
    private let model = DeviceModel()
    /// The panel's expansion and search state, kept out here so it survives the
    /// view being discarded.
    private let panelState = PanelState()
    private let settings = SettingsWindowController()
    private let diagnostics = DiagnosticsWindowController()
    private var cancellables = Set<AnyCancellable>()
    /// What the button's image is currently drawn from.
    private var shownIcon: MenuBarIcon?
    /// The width the title is held to, what it was measured for, and when a
    /// reading last needed all of it. See `holdWidth`.
    private var heldWidth: (key: String, width: CGFloat, lastNeeded: Date)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        // Monospaced digits stop the item resizing every time a digit changes;
        // `holdWidth` covers the digit count and the sign.
        statusItem.button?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)

        // objectWillChange fires *before* the value changes, so hop a runloop
        // turn to read the new one.
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.updateStatusItem() }
            .store(in: &cancellables)

        // The debug capture command must genuinely disappear until the user
        // turns it on in Settings, including from the app's normal menu.
        // `@Published` emits in `willSet`, so pass the new value rather than
        // reading `model.showDebugOptions`, which still holds the old one.
        model.$showDebugOptions
            .dropFirst()
            .sink { [weak self] show in
                guard NSApp.mainMenu != nil else { return }
                self?.installMainMenu(showDebugOptions: show)
            }
            .store(in: &cancellables)

        updateStatusItem()
    }

    /// An accessory app has no menu bar of its own, but opening Settings flips
    /// the activation policy to `.regular` — which used to hand the user a
    /// completely empty menu bar and no ⌘W to close the window with.
    ///
    /// Installed on the panel's first opening rather than at launch. Handing
    /// AppKit a main menu has it fill in text input, window tab, AutoFill and
    /// Writing Tools items with their symbol images — 0.95 MB measured — and
    /// nothing uses the menu until something with a text field or a close box
    /// is on screen. Every way to Settings or Diagnostics passes through the
    /// panel or through this menu itself, so the panel opening first is enough.
    private func installMainMenu(showDebugOptions: Bool) {
        let main = NSMenu()

        let appMenu = NSMenu(title: "Wattson")
        appMenu.addItem(
            withTitle: String(localized: "About Wattson"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        if showDebugOptions {
            appMenu.addItem(withTitle: String(localized: "Capture Raw Hardware Data…"), action: #selector(openDiagnostics), keyEquivalent: "")
        }
        appMenu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: String(localized: "Quit Wattson"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        // Text fields in Settings need these to work at all.
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(
            withTitle: String(localized: "Select All"),
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )

        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(
            withTitle: String(localized: "Close"),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )

        for menu in [appMenu, editMenu, windowMenu] {
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    @objc private func openSettings() {
        settings.show(model: model)
    }

    @objc private func openDiagnostics() {
        diagnostics.show(model: model)
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }

        // The battery is drawn rather than looked up, and this runs on every
        // power tick, so redraw only when the picture would actually differ.
        let icon = model.drawsIcon(for: model.titleMode) ? model.menuBarIcon : nil
        if icon != shownIcon {
            shownIcon = icon
            switch icon {
            case .battery(let percent, let charging, let lowPower):
                button.image = BatteryGlyph.menuBarImage(
                    percent: percent, charging: charging, lowPower: lowPower
                )
            case .symbol(let name):
                button.image = NSImage(systemSymbolName: name, accessibilityDescription: "Wattson")
                button.image?.isTemplate = true
            case nil:
                button.image = nil
            }
        }

        if let title = model.titleText {
            // The space is what separates the text from the icon; on its own it
            // would only be a gap at the start.
            button.title = icon == nil ? title : " " + title
            button.imagePosition = icon == nil ? .noImage : .imageLeading
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }
        holdWidth(button)
    }

    /// Keeps the item one width while the reading changes underneath it.
    ///
    /// A variable-length item sizes itself to its contents, so going from
    /// 9.8 W to 10.2 W, or the sign appearing, nudged every item to its left.
    /// Fixing the item's length was tried first and only half worked: the
    /// button centres its contents in whatever length it is given, whatever its
    /// `alignment` says, so the neighbours held still while the battery slid a
    /// pixel or two inside the item each time a sign came or went. So it is the
    /// text that is held to one width instead — the reading, followed by
    /// however much space makes it as wide as the mode's templates (see
    /// `DeviceModel.titleTemplates`). With contents that never change width,
    /// nothing can move.
    ///
    /// Measured afresh when what it was measured for changes — the mode, the
    /// icon, or the charger coming and going, which changes what the mode can
    /// say. Otherwise a reading that needs more room widens the item at once,
    /// and the item gives the room back only after a minute in which nothing
    /// needed it. Growing for good was tried first: one launch-time spike past
    /// 10 W left a digit of empty menu bar after "68% -8.7 W" for the rest of
    /// the session. A minute is far longer than the seconds a load hovering
    /// around 10 W takes to cross back, so that still moves the bar once
    /// rather than every time, and settling down costs one move, not a gap.
    private func holdWidth(_ button: NSStatusBarButton) {
        let shown = button.title
        guard model.titleText != nil, let font = button.font, let last = shown.indices.last else {
            heldWidth = nil
            return
        }
        func width(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        let key = [
            model.titleMode.rawValue,
            "\(model.power.externalConnected)",
            button.image.map { "\($0.size.width)" } ?? "-",
        ].joined(separator: " ")
        let prefix = button.image == nil ? "" : " "
        let needed = max(
            width(shown),
            model.titleTemplates(for: model.titleMode).map { width(prefix + $0) }.max() ?? 0
        )
        let now = Date()
        let held: CGFloat
        if let previous = heldWidth, previous.key == key, needed < previous.width - 0.01,
           now.timeIntervalSince(previous.lastNeeded) < 60 {
            held = previous.width
        } else {
            held = needed
            heldWidth = (key, needed, now)
        }

        // Kerning after the last character is space that belongs to the text,
        // so it counts towards the button's size like any other.
        let padding = held - width(shown)
        guard padding > 0.01 else { return }
        let title = NSMutableAttributedString(string: shown, attributes: [.font: font])
        title.addAttribute(.kern, value: padding, range: NSRange(last..<shown.endIndex, in: shown))
        button.attributedTitle = title
    }

    @objc private func togglePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem.button else { return }
        if NSApp.mainMenu == nil { installMainMenu(showDebugOptions: model.showDebugOptions) }
        model.refresh()
        model.isPresented = true
        panelState.availableHeight = availablePanelHeight(below: button)

        let popover = panelPopover()
        popover.contentViewController = makePanelController()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Without this the first click inside the popover only brings it forward.
        popover.contentViewController?.view.window?.makeKey()
    }

    /// Room for the panel's contents between the status item and the bottom
    /// of the screen it is on — with a menu bar on every display, the one the
    /// click came from, which is where the item's window is. The margin covers
    /// the popover's arrow and frame (44 pt between content and window,
    /// measured) and a gap above the Dock.
    private func availablePanelHeight(below button: NSStatusBarButton) -> CGFloat {
        guard let window = button.window,
              let screen = window.screen ?? NSScreen.main else { return 800 }
        return window.frame.minY - screen.visibleFrame.minY - 56
    }

    /// The popover itself, made once and kept.
    ///
    /// Kept rather than rebuilt per opening on purpose. `NSPopover` owns a
    /// window, and a window owns backing surfaces the render server allocates;
    /// throwing the popover away and making another one leaves those surfaces
    /// behind to be collected in their own time, and opening the panel twenty
    /// times ran the process up by tens of megabytes of `IOSurface` that way.
    /// Reusing one popover keeps one window and one set of surfaces for good.
    private func panelPopover() -> NSPopover {
        if let popover { return popover }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        self.popover = popover
        return popover
    }

    /// The panel's contents, built fresh each time it is opened.
    ///
    /// This is the expensive half and the half that need not persist: a SwiftUI
    /// hosting controller holds a view tree, a layer tree and the caches behind
    /// them, none of which a closed panel needs. Building it takes a few
    /// milliseconds, against a popover that does not animate.
    private func makePanelController() -> NSHostingController<MenuContentView> {
        let hosting = NSHostingController(
            rootView: MenuContentView(
                model: model,
                ui: panelState,
                onOpenSettings: { [weak self] in
                    guard let self else { return }
                    self.popover?.performClose(nil)
                    self.settings.show(model: self.model)
                },
                onOpenDiagnostics: { [weak self] in
                    guard let self else { return }
                    self.popover?.performClose(nil)
                    self.diagnostics.show(model: self.model)
                },
                // Escape reaches the panel's own handler first, so closing has
                // to be something it can ask for.
                onClose: { [weak self] in self?.popover?.performClose(nil) }
            )
        )
        // Let the popover follow the panel as sections expand and collapse.
        hosting.sizingOptions = [.preferredContentSize]
        return hosting
    }

    /// Give the panel's contents back once it is off screen, keeping the
    /// popover and its window.
    ///
    /// Deliberately a runloop turn late: AppKit is still inside its own close
    /// when the delegate hears about it, and pulling the content view out from
    /// under it there is not safe.
    private func teardownPanelContent() {
        guard let popover, !popover.isShown else { return }
        releaseHostedContent { popover.contentViewController = $0 }
    }
}

/// Swap a closed surface's SwiftUI contents for nothing and hand their memory
/// back — the panel, Settings and the diagnostics window all close this way.
///
/// An empty controller rather than nil: it collapses the surface's window to
/// nothing, where nil leaves AppKit holding a backing surface the size of what
/// just closed. `malloc_zone_pressure_relief` is the second half of the job —
/// releasing the objects only marks the pages free, and this is what hands them
/// back to the kernel rather than leaving them on the heap's free list, where
/// they still count against the process.
@MainActor
func releaseHostedContent(_ install: (NSViewController) -> Void) {
    let empty = NSViewController()
    empty.view = NSView(frame: .zero)
    install(empty)
    malloc_zone_pressure_relief(nil, 0)
}

extension NSWindow {
    /// Size the window to what `view` needs, keeping its title bar where it
    /// is — or at `topLeft`, for a window whose contents were given back and
    /// have just been rebuilt, since collapsing to nothing moved it.
    ///
    /// Settings windows grow downwards from the title bar; AppKit's own
    /// resizing keeps the bottom edge still instead.
    func fit(to view: NSView, topLeft: NSPoint? = nil, animate: Bool = false) {
        view.layoutSubtreeIfNeeded()
        let target = frameRect(forContentRect: NSRect(origin: .zero, size: view.fittingSize))
        let top = topLeft ?? NSPoint(x: frame.minX, y: frame.maxY)
        let frame = NSRect(
            x: top.x, y: top.y - target.height, width: target.width, height: target.height
        )
        setFrame(frame, display: true, animate: animate)
    }
}

extension AppDelegate: NSPopoverDelegate {
    /// Sampling slows back down once nobody is looking.
    nonisolated func popoverDidClose(_ notification: Notification) {
        Task { @MainActor in
            model.isPresented = false
            teardownPanelContent()
        }
    }
}
