import AppKit
import HavmCore

/// Answers the system's quit request — a logout, a restart, or Cmd+Q — with a
/// graceful guest shutdown.
///
/// The event loop this delegate lives in is what makes the process a *regular*
/// application. Every other kind (`.accessory`, `.prohibited`,
/// `LSBackgroundOnly`) is classified as a UI element or background app, and
/// loginwindow kills those about 0.2 s after a logout begins without ever
/// asking them to quit. A regular app is waited for, and returning
/// `.terminateLater` holds the quit until `ServiceRuntime` reports the guest
/// stopped.
///
/// The cost is the Dock icon: there is no public API to hide one while keeping
/// the app regular, so havm shows it for as long as it runs. That is the price
/// of the guest getting the chance to halt cleanly.
final class HavmApplicationDelegate: NSObject, NSApplicationDelegate, @unchecked Sendable {
    /// `nil` until the runtime exists — while the config loads, the first-run
    /// download runs, and the disk image is prepared there is no guest to stop,
    /// and a quit can end the process at once.
    private var runtime: ServiceRuntime?

    /// Hand the runtime to the delegate so quit requests reach it. Called once
    /// the runtime is built, from the main thread.
    func attach(runtime: ServiceRuntime) {
        self.runtime = runtime
        runtime.terminationHandler = { _ in
            // The shutdown work is finished by the time this runs; all that is
            // left is answering the quit Apple Event, which AppKit requires on
            // the main thread. Replying terminates the process.
            MainActor.assumeIsolated {
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
            } as Void
        }
        runtime.guestStatusChanged = { [weak self] status in
            self?.show(status)
        }
        runtime.homeNameChanged = { [weak self] name in
            MainActor.assumeIsolated {
                guard let self, let runtime = self.runtime else { return }
                self.homeField?.stringValue = Self.homeLine(for: runtime.guestStatus, name: name)
            } as Void
        }
        show(runtime.guestStatus)
    }

    /// The Dock tile is the one piece of UI havm has, so it carries the one
    /// piece of status worth showing: a badge while the guest has not answered
    /// yet, and nothing once it has (or once waiting has been given up on).
    private func show(_ status: GuestStatus) {
        MainActor.assumeIsolated {
            if let button = statusItem?.button {
                let symbol: String
                switch status {
                case .booting: symbol = "house"
                case .ready: symbol = "bolt.house.fill"
                case .unreachable: symbol = "house.badge.exclamationmark.fill"
                }
                let summary = Self.summary(for: status)
                // A symbol image defaults to body-text size, which sits visibly
                // smaller than its neighbours in the menu bar; 17 pt matches
                // the system's own status items.
                let image = NSImage(systemSymbolName: symbol, accessibilityDescription: summary)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 17, weight: .regular))
                image?.isTemplate = true
                button.image = image
                button.toolTip = summary
                return
            }
            let tile = NSApplication.shared.dockTile
            tile.badgeLabel = status == .booting ? "•" : nil
            tile.display()
        } as Void
    }

    // MARK: - Menu bar mode

    /// The menu bar item, when `ui.presentation: menubar` replaced the Dock
    /// icon. Its glyph is the status the Dock badge would carry: an outlined
    /// house while the guest boots, a filled one once Home Assistant answers,
    /// a warning triangle when it stopped answering.
    private var statusItem: NSStatusItem?
    /// The home-name line of the menu as last built, so a name that arrives
    /// while the menu is open can be written into it.
    private weak var homeField: NSTextField?
    private var powerOffObserver: NSObjectProtocol?

    /// Swap the Dock icon for a menu bar item. Called once, before the event
    /// loop starts.
    ///
    /// This gives up what the Dock icon pays for: an accessory app is not
    /// asked to quit at logout or restart — loginwindow sweeps it about 0.2 s
    /// in — so the guest may be cut off mid-write instead of halting. The
    /// power-off observer below narrows that window as far as an app can.
    func enterMenuBarMode() {
        NSApplication.shared.setActivationPolicy(.accessory)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        // Decided in `populate`, as for the Dock menu.
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        show(runtime?.guestStatus ?? .booting)

        // Posted when a logout, restart or shutdown begins, before apps are
        // asked to quit. Becoming a regular app again at that moment is the
        // one chance of being waited for, and starting the guest's shutdown
        // right away uses whatever time there is either way.
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.regular)
                self?.runtime?.requestTermination()
            } as Void
        }
    }

    // MARK: - Dock menu

    /// Right-clicking the Dock tile is where havm answers "what is it doing"
    /// and offers the two things you would otherwise reach for a browser or a
    /// terminal to do. Quit is not repeated here — the Dock adds its own, and
    /// with the formula's `keep_alive true` quitting just has launchd start
    /// havm again.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard runtime != nil else { return nil }
        let menu = NSMenu()
        // Decided here rather than by AppKit: what is available depends on the
        // guest, not on the responder chain.
        menu.autoenablesItems = false
        populate(menu)
        return menu
    }

    /// Fill `menu` with the status line and actions. Shared by the Dock menu
    /// and the menu bar item, so the two cannot drift apart.
    private func populate(_ menu: NSMenu) {
        guard let runtime else {
            // Menu bar item only: the Dock offers no menu this early. Config
            // load, a first-run download and disk preparation happen here.
            let starting = NSMenuItem(title: "Preparing the virtual machine…", action: nil, keyEquivalent: "")
            starting.isEnabled = false
            menu.addItem(starting)
            return
        }
        let status = runtime.guestStatus

        // The menu bar item is opened to answer "is it running?", so it spells
        // the answer out. The Dock menu stays the short one it was.
        if statusItem != nil {
            let vm = runtime.vmSummary
            menu.addItem(Self.label("Home Assistant", image: Self.homeAssistantLogo, emphasized: true).item)
            let home = Self.label(Self.homeLine(for: status, name: runtime.homeName))
            homeField = home.field
            menu.addItem(home.item)
            menu.addItem(Self.label(Self.vmLine(vm, now: Date())).item)
            // Asked for on every open, so a home renamed in Home Assistant
            // shows up here without a restart; the answer lands in `homeField`.
            runtime.refreshHomeName()
        } else {
            let summary = NSMenuItem(title: Self.summary(for: status), action: nil, keyEquivalent: "")
            summary.isEnabled = false
            menu.addItem(summary)
        }
        menu.addItem(.separator())

        menu.addItem(action("Open Home Assistant", #selector(openHomeAssistant), enabled: status.isReady))
        menu.addItem(action("Copy SSH Command", #selector(copySSHCommand), enabled: status.isReady))

        // Left out rather than greyed when no token is configured: an item that
        // can never be enabled is noise in a menu this short.
        if runtime.canRestartHomeAssistant {
            menu.addItem(.separator())
            menu.addItem(action("Restart Home Assistant", #selector(restartHomeAssistant), enabled: status.isReady))
        }
    }

    /// The one line at the top of the menu: what the guest is doing, and where.
    private static func summary(for status: GuestStatus) -> String {
        switch status {
        case .booting:
            return "Starting Home Assistant…"
        case .ready(let url):
            return "Home Assistant at \(url.host ?? url.absoluteString)"
        case .unreachable:
            return "Home Assistant is not responding"
        }
    }

    /// An informational line at full contrast. It is not something to click
    /// and must not highlight, but a disabled item is dimmed by the system —
    /// attributed title or not — which makes the one thing the menu is opened
    /// to read the hardest thing in it to read. A view-backed item is drawn as
    /// given and never highlights.
    private static func label(
        _ text: String, image: NSImage? = nil, emphasized: Bool = false
    ) -> (item: NSMenuItem, field: NSTextField) {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")

        let field = NSTextField(labelWithString: text)
        let size = NSFont.menuFont(ofSize: 0).pointSize
        field.font = emphasized ? .systemFont(ofSize: size, weight: .semibold) : .menuFont(ofSize: 0)
        field.textColor = .labelColor
        field.lineBreakMode = .byTruncatingTail

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        // 16 pt is where the system starts the titles of the items below.
        row.edgeInsets = NSEdgeInsets(top: 3, left: 16, bottom: 3, right: 16)
        if let image {
            let icon = NSImageView(image: image)
            icon.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(icon)
        }
        row.addArrangedSubview(field)
        row.setFrameSize(row.fittingSize)
        row.autoresizingMask = [.width]
        row.setAccessibilityLabel(text)

        item.view = row
        return (item, field)
    }

    /// The second line: the name the home was given in Home Assistant once it
    /// is known, the address until then, and what is wrong when it is not up.
    static func homeLine(for status: GuestStatus, name: String?) -> String {
        switch status {
        case .booting: return "Starting…"
        case .ready(let url): return name ?? url.host ?? url.absoluteString
        case .unreachable: return "Not responding"
        }
    }

    static func vmLine(_ vm: ServiceRuntime.VMSummary, now: Date) -> String {
        var line = vm.state.prefix(1).uppercased() + vm.state.dropFirst()
        if vm.state == "running", let startedAt = vm.startedAt {
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .abbreviated
            formatter.allowedUnits = [.day, .hour, .minute]
            formatter.maximumUnitCount = 2
            if let uptime = formatter.string(from: max(60, now.timeIntervalSince(startedAt))) {
                line += " \(uptime)"
            }
        }
        return line
    }


    /// The Home Assistant logo, for the menu's first line. Kept inline so the
    /// bundle needs no resource for one small mark.
    private static let homeAssistantLogo: NSImage? = {
        let svg = """
            <svg width="400" height="400" viewBox="60 60 280 280" fill="none" xmlns="http://www.w3.org/2000/svg">
            <path d="M320 301.762C320 310.012 313.25 316.762 305 316.762H95C86.75 316.762 80 310.012 80 301.762V211.762C80 203.512 84.77 191.993 90.61 186.153L189.39 87.3725C195.22 81.5425 204.77 81.5425 210.6 87.3725L309.39 186.162C315.22 191.992 320 203.522 320 211.772V301.772V301.762Z" fill="#F2F4F9"/>
            <path d="M309.39 186.153L210.61 87.3725C204.78 81.5425 195.23 81.5425 189.4 87.3725L90.61 186.153C84.78 191.983 80 203.512 80 211.762V301.762C80 310.012 86.75 316.762 95 316.762H187.27L146.64 276.132C144.55 276.852 142.32 277.262 140 277.262C128.7 277.262 119.5 268.062 119.5 256.762C119.5 245.462 128.7 236.262 140 236.262C151.3 236.262 160.5 245.462 160.5 256.762C160.5 259.092 160.09 261.322 159.37 263.412L191 295.042V179.162C184.2 175.822 179.5 168.842 179.5 160.772C179.5 149.472 188.7 140.272 200 140.272C211.3 140.272 220.5 149.472 220.5 160.772C220.5 168.842 215.8 175.822 209 179.162V260.432L240.46 228.972C239.84 227.012 239.5 224.932 239.5 222.772C239.5 211.472 248.7 202.272 260 202.272C271.3 202.272 280.5 211.472 280.5 222.772C280.5 234.072 271.3 243.272 260 243.272C257.5 243.272 255.12 242.802 252.91 241.982L209 285.892V316.772H305C313.25 316.772 320 310.022 320 301.772V211.772C320 203.522 315.23 192.002 309.39 186.162V186.153Z" fill="#18BCF2"/>
            </svg>
            """
        guard let image = NSImage(data: Data(svg.utf8)) else { return nil }
        image.size = NSSize(width: 16, height: 16)
        return image
    }()

    private func action(_ title: String, _ selector: Selector, enabled: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        return item
    }

    @objc private func openHomeAssistant() {
        guard let status = runtime?.guestStatus, case .ready(let url) = status else { return }
        MainActor.assumeIsolated {
            NSWorkspace.shared.open(url)
        } as Void
    }

    /// Copies the command havm prints in its startup banner, in the same form,
    /// so the two cannot drift apart.
    @objc private func copySSHCommand() {
        guard let status = runtime?.guestStatus, case .ready(let url) = status,
              let host = url.host else { return }
        MainActor.assumeIsolated {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString("ssh root@\(host) -p 22222", forType: .string)
        } as Void
    }

    @objc private func restartHomeAssistant() {
        runtime?.restartHomeAssistant()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let runtime else { return .terminateNow }
        // Idempotent: a second quit request while the guest is already halting
        // leaves the shutdown in progress and is answered when it completes.
        runtime.requestTermination()
        return .terminateLater
    }
}

extension HavmApplicationDelegate: NSMenuDelegate {
    /// Rebuilt each time the menu bar item is opened: the status line and
    /// which actions are enabled follow the guest, which changes underneath.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        populate(menu)
    }

}
