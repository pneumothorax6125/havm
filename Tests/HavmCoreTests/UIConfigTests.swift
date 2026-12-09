import Foundation
import Testing
@testable import HavmCore

@Suite struct UIConfigTests {
    private func config(_ yaml: String) throws -> HavmConfig {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("havm-ui-test-\(UUID().uuidString).yml")
        try yaml.write(toFile: path.path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: path) }
        return try loadConfig(path: path.path)
    }

    @Test("The Dock icon is the default: it is what makes logout halt the guest cleanly")
    func defaultsToDock() throws {
        #expect(HavmConfig().effectiveUIPresentation == .dock)
        #expect(try config("vm:\n  cpu_count: 2\n").effectiveUIPresentation == .dock)
    }

    @Test("ui.presentation: menubar selects the menu bar item")
    func menuBar() throws {
        #expect(try config("ui:\n  presentation: menubar\n").effectiveUIPresentation == .menuBar)
        #expect(try config("ui:\n  presentation: dock\n").effectiveUIPresentation == .dock)
    }

    @Test("An unknown presentation is a config error, not a silent default")
    func unknownValueIsRejected() {
        #expect(throws: (any Error).self) {
            _ = try config("ui:\n  presentation: tray\n")
        }
    }
}
