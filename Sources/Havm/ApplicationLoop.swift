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

        let summary = NSMenuItem(title: Self.summary(for: status), action: nil, keyEquivalent: "")
        summary.isEnabled = false
        menu.addItem(summary)
        // The menu bar item is opened to answer "is it running?", so it spells
        // the answer out. The Dock menu stays the short one it was.
        if statusItem != nil {
            Self.makeReadable(summary)
            for line in Self.statusLines(guest: status, vm: runtime.vmSummary, now: Date()) {
                let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                item.isEnabled = false
                Self.makeReadable(item)
                menu.addItem(item)
            }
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

    /// Draw an informational line at full contrast. It stays disabled — it is
    /// not something to click, and must not highlight — but a disabled item's
    /// plain title is dimmed, which makes the one thing the menu is opened to
    /// read the hardest thing in it to read. An attributed title with an
    /// explicit colour is drawn as given.
    private static func makeReadable(_ item: NSMenuItem) {
        item.attributedTitle = NSAttributedString(
            string: item.title,
            attributes: [
                .foregroundColor: NSColor.labelColor,
                .font: NSFont.menuFont(ofSize: 0),
            ]
        )
    }

    /// The detail lines under the summary in the menu bar item's menu.
    static func statusLines(guest: GuestStatus, vm: ServiceRuntime.VMSummary, now: Date) -> [String] {
        let homeAssistant: String
        switch guest {
        case .booting: homeAssistant = "Starting"
        case .ready: homeAssistant = "Running"
        case .unreachable: homeAssistant = "Not responding"
        }
        var machine = "Virtual machine: \(vm.state.prefix(1).uppercased() + vm.state.dropFirst())"
        if vm.state == "running", let startedAt = vm.startedAt {
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .abbreviated
            formatter.allowedUnits = [.day, .hour, .minute]
            formatter.maximumUnitCount = 2
            let seconds = max(60, now.timeIntervalSince(startedAt))
            if let uptime = formatter.string(from: seconds) {
                machine += " for \(uptime)"
            }
        }
        return [
            "Home Assistant: \(homeAssistant)",
            machine,
            "\(vm.cpuCount) CPUs · \(vm.memory) · \(vm.network)",
        ]
    }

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
