import AppKit
import Testing

@testable import ClipboardCleaner

@MainActor
struct AppDelegateMenuTests {
    @Test(arguments: [true, false])
    func historyMenuDropsEntriesImmediately(disable: Bool) throws {
        let delegate = AppDelegate()
        let menu = delegate.buildMenu()
        let history = try #require(menu.item(withTitle: "History"))
        delegate.setHistoryEnabled(true)
        delegate.historyStore.record(original: "https://example.org/?utm_source=x", cleaned: "https://example.org/")
        delegate.menuNeedsUpdate(menu)
        #expect(history.submenu?.items.first?.representedObject != nil)
        if disable {
            delegate.setHistoryEnabled(false)
        } else {
            delegate.clearConfirmedHistory()
        }
        #expect(delegate.historyStore.entries.isEmpty)
        #expect(history.submenu?.items.allSatisfy { $0.representedObject == nil && !$0.title.contains("example.org") } == true)
    }

    @Test func settingsSubmenuContainsAllPreferences() {
        let delegate = AppDelegate()
        let menu = delegate.buildMenu()

        let topLevelTitles = menu.items.map(\.title)
        #expect(topLevelTitles.contains("Clean Current Clipboard"))
        #expect(topLevelTitles.contains("History"))
        #expect(topLevelTitles.contains("Settings"))
        #expect(topLevelTitles.contains("Reset Statistics…"))
        let updateItem = try! #require(menu.items.first { $0.title == "Check for Updates…" })
        #expect(updateItem.target as? AppDelegate === delegate)
        #expect(updateItem.action == NSSelectorFromString("checkForUpdates"))
        #expect(updateItem.isEnabled)
        #expect(!topLevelTitles.contains("Enable Monitoring"))
        #expect(!topLevelTitles.contains("Keep History"))
        #expect(!topLevelTitles.contains("Show Statistics"))

        let settingsItem = try! #require(menu.items.first { $0.title == "Settings" })
        let settingsTitles = settingsItem.submenu!.items.map(\.title)
        #expect(settingsTitles.starts(with: [
            "Enable Monitoring",
            "Keep History",
            "Show Statistics",
        ]))

        if #available(macOS 13.0, *) {
            #expect(settingsTitles.contains("Launch at Login"))
        }
    }
}
