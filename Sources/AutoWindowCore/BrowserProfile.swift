import Foundation

/// Chrome-family browsers end a window's title with its profile when there are several:
/// "Inbox - Google Chrome – Ian (zein.nl)". The same label is the profile's item in the browser's Profiles menu.
public enum BrowserProfile {
    /// The profile label ending the title, after "<app name> – "; nil when there's none (one profile only).
    public static func profile(forTitle title: String, appName: String) -> String? {
        for separator in [" – ", " - ", " — "] {
            guard let range = title.range(of: "\(appName)\(separator)", options: .backwards) else { continue }
            let label = title[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if !label.isEmpty { return label }
        }
        return nil
    }
}
