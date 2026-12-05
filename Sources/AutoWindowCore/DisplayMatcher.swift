import CoreGraphics
import Foundation

/// Puts a layout saved with one set of monitors onto the monitors connected now.
public enum DisplayMatcher {
    /// For each saved display (by UUID), the connected display its windows go to: the same display if it's
    /// there; else one with the same name and size, the same name, or the same size; else a connected display
    /// nothing else maps to (largest first); else the main display. Empty only when nothing is connected.
    public static func map(saved: [DisplaySnapshot], current: [DisplaySnapshot]) -> [String: DisplaySnapshot] {
        guard let main = current.first(where: \.isMain) ?? current.first else { return [:] }
        var result: [String: DisplaySnapshot] = [:]
        var free = current
        func take(_ s: DisplaySnapshot, where match: (DisplaySnapshot) -> Bool) {
            guard result[s.uuid] == nil, let i = free.firstIndex(where: match) else { return }
            result[s.uuid] = free.remove(at: i)
        }
        // Main display first in each round, so the laptop screen pairs with the laptop screen.
        let ordered = saved.sorted { $0.isMain && !$1.isMain }
        for s in ordered { take(s) { $0.uuid == s.uuid } }
        for s in ordered { take(s) { $0.name == s.name && $0.bounds.size == s.bounds.size } }
        for s in ordered { take(s) { $0.name == s.name } }
        for s in ordered { take(s) { $0.bounds.size == s.bounds.size } }
        for s in ordered { take(s) { $0.isMain == s.isMain } }
        free.sort { $0.bounds.width * $0.bounds.height > $1.bounds.width * $1.bounds.height }
        for s in ordered { take(s) { _ in true } }
        for s in ordered where result[s.uuid] == nil { result[s.uuid] = main }
        return result
    }

    /// True when every saved display is connected now (and nothing else is).
    public static func isExact(saved: [DisplaySnapshot], current: [DisplaySnapshot]) -> Bool {
        Layout.signature(for: saved) == Layout.signature(for: current)
    }
}
