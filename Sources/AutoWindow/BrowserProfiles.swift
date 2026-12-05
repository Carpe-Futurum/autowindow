import AppKit
import AutoWindowCore

/// Chrome-family browser profiles: which profile a window belongs to (from its title), and opening a window
/// for a profile that has none (through the browser's Profiles menu). Never reads the browser's own files:
/// macOS guards other apps' data, and asking for it would be one more permission for little gain.
enum BrowserProfiles {
    /// Browsers that put the profile in window titles and list profiles in a Profiles menu, with the name
    /// they use in titles.
    static let titleNames: [String: String] = [
        "com.google.Chrome": "Google Chrome",
        "com.google.Chrome.beta": "Google Chrome Beta",
        "com.google.Chrome.dev": "Google Chrome Dev",
        "com.google.Chrome.canary": "Google Chrome Canary",
        "org.chromium.Chromium": "Chromium",
        "com.brave.Browser": "Brave",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.vivaldi.Vivaldi": "Vivaldi",
    ]

    static func isBrowser(_ bundleID: String) -> Bool { titleNames[bundleID] != nil }

    /// The profile a browser window belongs to, nil if the title doesn't say (not a browser, or one profile only).
    static func profile(bundleID: String, title: String) -> String? {
        guard let name = titleNames[bundleID], !title.isEmpty else { return nil }
        return BrowserProfile.profile(forTitle: title, appName: name)
    }

    /// Opens a window for a profile by choosing it in the running browser's menu bar (the Profiles menu).
    @discardableResult
    static func openWindow(bundleID: String, profile: String) -> Bool {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 1.0)
        guard let bar: AXUIElement = attribute(element, kAXMenuBarAttribute) else { return false }
        // Only the Profiles menu: the one that also has "Add Profile…" or "Manage Profiles…". A bookmark or
        // history entry can carry the same name as a profile.
        for top in children(bar) {
            for menu in children(top) {
                let items = children(menu)
                let titles = items.map { (attribute($0, kAXTitleAttribute) as String?) ?? "" }
                guard titles.contains(where: { $0.localizedCaseInsensitiveContains("profile") || $0.localizedCaseInsensitiveContains("profiel") || $0.localizedCaseInsensitiveContains("profil") }) else { continue }
                for (item, title) in zip(items, titles) where title == profile {
                    let ok = AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                    EventLog.write("asked \(bundleID) for a window of profile \(profile): \(ok ? "ok" : "failed")")
                    return ok
                }
            }
        }
        EventLog.write("\(bundleID) has no profile \(profile) in its menus")
        return false
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        (attribute(element, kAXChildrenAttribute) as [AXUIElement]?) ?? []
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
