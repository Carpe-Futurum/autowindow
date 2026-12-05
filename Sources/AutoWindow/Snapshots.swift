import AppKit
import AutoWindowCore

/// Named snapshots: every window on every display and desktop, restored the same way.
@MainActor
enum Snapshots {
    /// Captures all windows on all desktops, plus the apps that didn't answer (their windows are unknown, not gone).
    static func capture(name: String, id: String = UUID().uuidString) async -> (layout: Layout, unreachable: Set<String>) {
        let displays = Displays.current()
        let found = await WindowManager.catalog()
        let spaces = Spaces.displays()
        var layout = Layout(
            signature: Layout.signature(for: displays),
            name: name,
            displays: displays,
            windows: WindowManager.records(for: found.entries, displays: displays, spaces: spaces)
        )
        layout.id = id
        layout.session = BootSession.current
        layout.spaceCounts = Dictionary(spaces.map { ($0.uuid, max($0.desktops.count, 1)) }, uniquingKeysWith: { a, _ in a })
        layout.activeSpaces = Dictionary(spaces.compactMap { s in s.currentIndex.map { (s.uuid, $0) } }, uniquingKeysWith: { a, _ in a })
        if !found.unreachable.isEmpty { EventLog.write("capture: no answer from \(found.unreachable.sorted().joined(separator: ", "))") }
        return (layout, found.unreachable)
    }

    struct Report {
        var opened = 0
        var placed = 0
        var total = 0
        var movedDesktop = 0
        var revealed = 0
        var notFound = 0
        var fullScreen = 0
        var fitted = false
        var problems: [String] = []

        var summary: String {
            var parts = [placed == total ? "placed \(placed) windows" : "placed \(placed) of \(total) windows"]
            if fitted { parts.append("fitted onto these monitors") }
            if opened > 0 { parts.append("opened \(opened) apps or windows") }
            if movedDesktop > 0 { parts.append("\(movedDesktop) moved to another desktop") }
            if revealed > 0 { parts.append("\(revealed) brought back from minimized or hidden") }
            if notFound > 0 { parts.append("\(notFound) not found (closed or unreachable)") }
            if fullScreen > 0 { parts.append("\(fullScreen) full-screen left alone") }
            return parts.joined(separator: ", ") + (problems.isEmpty ? "" : ". " + problems.joined(separator: " "))
        }
    }

    /// Unhides apps and takes windows out of the Dock, then waits until they're really there (2 seconds at most).
    private static func reveal(apps: [NSRunningApplication], windows: [(window: AXWindow, id: CGWindowID)]) async {
        guard !apps.isEmpty || !windows.isEmpty else { return }
        for app in apps { app.unhide() }
        for w in windows { w.window.unminimize() }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            if apps.allSatisfy({ !$0.isHidden }),
               windows.allSatisfy({ !$0.window.isMinimized && !Spaces.spaces(forWindow: $0.id).isEmpty }) { break }
        }
        try? await Task.sleep(for: .milliseconds(400)) // let the Dock animation finish
        EventLog.write("revealed \(apps.count) hidden apps, \(windows.count) minimized windows (\(windows.filter { $0.window.isMinimized }.count) still minimized)")
    }

    /// Makes sure the snapshot's windows exist before they're placed: opens apps that aren't running, asks running
    /// apps with no window for one (as clicking their Dock icon does), and opens a window for each browser profile
    /// the snapshot has and that has none. Waits until the windows are up: each app has as many as were saved, or
    /// its count has stopped changing (20 seconds at most; holding Esc ends the wait).
    private static func openMissing(_ records: [WindowRecord]) async -> (opened: Int, problems: [String]) {
        let wanted = Dictionary(grouping: records, by: \.bundleID)
        var problems: [String] = []
        var opened: Set<String> = []
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var notInstalled: [String] = []
        for id in Set(wanted.keys).subtracting(running).sorted() {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
                notInstalled.append(wanted[id]?.first?.appName ?? id); continue
            }
            if await launch(url) { opened.insert(id) }
        }
        if !notInstalled.isEmpty { problems.append("Not installed: \(notInstalled.joined(separator: ", ")).") }
        var count = 0
        if !opened.isEmpty {
            await waitForWindows(of: opened, wanted: wanted, timeout: 20)
            count += opened.count
            EventLog.write("opened \(opened.count) apps that weren't running: \(opened.sorted().joined(separator: ", "))")
        }

        // Running apps (just opened or not) that still lack windows the snapshot has.
        let found = await WindowManager.catalog(includeOutOfSight: true)
        let live = Dictionary(grouping: found.entries, by: \.bundleID)
        var asked: Set<String> = []
        for (id, saved) in wanted where !found.unreachable.contains(id) {
            let have = live[id] ?? []
            let savedProfiles = Set(saved.compactMap(\.profile))
            if BrowserProfiles.isBrowser(id), !savedProfiles.isEmpty {
                let liveProfiles = Set(have.compactMap { $0.liveInfo.profile })
                let missing = savedProfiles.subtracting(liveProfiles)
                // A window whose title can't be read (on another desktop, often) may be one of the missing
                // profiles: then only open what's needed to reach the saved number of windows.
                let unknown = have.count - have.filter { $0.liveInfo.profile != nil }.count
                let room = unknown == 0 ? missing.count : max(0, saved.count - have.count)
                for profile in missing.sorted().prefix(room) where BrowserProfiles.openWindow(bundleID: id, profile: profile) {
                    asked.insert(id); count += 1
                }
            } else if have.isEmpty, !opened.contains(id), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
                      NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == id }) {
                if await launch(url) { asked.insert(id); count += 1 } // a running app gets "reopen": it shows a window
            }
        }
        if !asked.isEmpty {
            EventLog.write("asked for windows: \(asked.sorted().joined(separator: ", "))")
            await waitForWindows(of: asked, wanted: wanted, timeout: 10)
        }
        return (count, problems)
    }

    private static func launch(_ url: URL) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        return (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil
    }

    /// Waits until each app has as many windows as the snapshot has for it, or has shown at least one and its
    /// count hasn't changed for two seconds. Then a moment more: apps often size a window just after showing it.
    private static func waitForWindows(of apps: Set<String>, wanted: [String: [WindowRecord]], timeout: TimeInterval) async {
        let start = Date()
        var last: [String: (count: Int, since: Date)] = [:]
        while Date().timeIntervalSince(start) < timeout, !SpaceMover.escapeHeld() {
            try? await Task.sleep(for: .milliseconds(500))
            let counts = Dictionary(grouping: await WindowManager.catalog(includeOutOfSight: true).entries, by: \.bundleID).mapValues(\.count)
            var done = true
            for id in apps {
                let n = counts[id] ?? 0
                if last[id]?.count != n { last[id] = (n, Date()) }
                let enough = n >= (wanted[id]?.count ?? 1)
                let settled = n > 0 && Date().timeIntervalSince(last[id]!.since) >= 2
                if !enough && !settled { done = false }
            }
            if done { break }
        }
        try? await Task.sleep(for: .milliseconds(700))
        EventLog.write(String(format: "waited %.1fs for windows of %@", Date().timeIntervalSince(start), apps.sorted().joined(separator: ", ")))
    }

    /// Puts every window back on its saved display, desktop, position and size, then shows the desktops that
    /// were showing at capture. Saved with other monitors, it's fitted onto the ones connected now (same
    /// display if it's there, else one alike; positions scaled to the screen size).
    /// Windows change desktop by being carried across displays or dragged while the desktop switches, so the
    /// screen visibly flips through desktops while this runs; the pointer is put back after.
    /// Holding Esc stops it after the window being moved.
    /// `openMissing`: first open what the snapshot has and isn't open (see `openMissing(_:)`).
    static func restore(_ layout: Layout, openMissing: Bool = false) async -> Report {
        var report = Report()
        SpaceMover.cancelled = false
        // Ignored apps are left alone, and don't count as "not found".
        let records = layout.recordsForMatching(session: BootSession.current)
            .filter { !WindowManager.userIgnored.contains($0.bundleID) }
        if openMissing {
            let result = await Self.openMissing(records)
            report.opened = result.opened
            report.problems += result.problems
        }
        let current = Displays.current()
        let displayMap = DisplayMatcher.map(saved: layout.displays, current: current)
        let savedDisplays = Dictionary(layout.displays.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
        report.fitted = !DisplayMatcher.isExact(saved: layout.displays, current: current)
        let catalog = await WindowManager.catalog(includeOutOfSight: true).entries
        let desktops = Set(Spaces.displays().flatMap(\.desktops))
        let pairs = Matcher.match(records: records, live: catalog.map(\.liveInfo))
        report.notFound = records.count - pairs.count
        let pointer = CGEvent(source: nil)?.location
        let startCurrent = Dictionary(Spaces.displays().map { ($0.uuid, $0.current) }, uniquingKeysWith: { a, _ in a })

        struct Job { let window: AXWindow; let id: CGWindowID; let app: String; let target: CGRect; let display: DisplaySnapshot; let desktop: Int?; let staysHidden: Bool }
        var jobs: [Job] = []
        var hiddenApps: [pid_t: NSRunningApplication] = [:]
        var minimized: [(window: AXWindow, id: CGWindowID)] = []
        for (liveIndex, record) in pairs {
            // A record whose display isn't in the layout's list (kept from an older save) goes to the same
            // display if connected, else the main one.
            guard let display = displayMap[record.displayUUID] ?? current.first(where: { $0.uuid == record.displayUUID })
                    ?? current.first(where: \.isMain) ?? current.first else { continue }
            let relative = savedDisplays[record.displayUUID].map {
                Geometry.scaled(record.relativeFrame, from: $0.bounds.size, to: display.bounds.size)
            } ?? record.relativeFrame
            let entry = catalog[liveIndex]
            // Full-screen windows are left alone: no resize, and no drag (their title bar isn't where a click would land).
            if !entry.isMinimized, WindowManager.isFullScreen(entry, desktops: desktops) { report.fullScreen += 1; continue }
            let app = entry.window.app
            let staysHidden = app.isHidden && record.hidden == true
            // Was hidden and still is, and in the Dock on top of that: leave it there.
            if staysHidden, entry.isMinimized { continue }
            jobs.append(Job(window: entry.window, id: entry.id, app: entry.appName,
                            target: Geometry.absolute(relative, on: display),
                            display: display, desktop: record.spaceIndex, staysHidden: staysHidden))
            if entry.isMinimized { minimized.append((entry.window, entry.id)) }
            if app.isHidden, !staysHidden { hiddenApps[app.processIdentifier] = app }
            if entry.isMinimized || (app.isHidden && !staysHidden) { report.revealed += 1 }
        }
        report.total = jobs.count
        await reveal(apps: Array(hiddenApps.values), windows: minimized)

        // Fewer desktops on a display than the snapshot uses: those windows go to its last desktop.
        for display in Spaces.displays() {
            let needed = jobs.filter { $0.display.uuid == display.uuid }.compactMap(\.desktop).max() ?? 0
            if needed > max(display.desktops.count, 1) {
                let name = current.first { $0.uuid == display.uuid }?.name ?? "A display"
                report.problems.append("\(name) has \(display.desktops.count) desktops and this snapshot uses \(needed): add desktops in Mission Control (Ctrl-↑, then +) and restore again.")
            }
        }

        // Pass 1: position and size. Windows already on the right desktop are done after this.
        for job in jobs { job.window.setFrame(job.target) }
        // A window carried to another display reports its new desktop a moment later.
        try? await Task.sleep(for: .milliseconds(350))

        // Pass 2: windows on the wrong desktop (or display) are moved across, grouped by where they are now.
        var missingShortcuts = Set<Int>()
        var failed: [Job] = []
        // Moving would bring a hidden app back, so windows that stay hidden aren't moved between desktops.
        let order = jobs.filter { !$0.staysHidden }.map { ($0, Spaces.spaces(forWindow: $0.id).first ?? 0) }.sorted { $0.1 < $1.1 }.map(\.0)
        func moveIfNeeded(_ job: Job) async -> SpaceMover.Result? {
            guard let targetDisplay = Spaces.displays().first(where: { $0.uuid == job.display.uuid }),
                  !targetDisplay.desktops.isEmpty else { return nil }
            let wanted = min(max(job.desktop ?? targetDisplay.currentIndex ?? 1, 1), targetDisplay.desktops.count)
            let windowSpaces = Spaces.spaces(forWindow: job.id)
            if windowSpaces.contains(targetDisplay.desktops[wanted - 1])
                || (job.desktop == nil && windowSpaces.contains(where: targetDisplay.desktops.contains)) { return nil }
            return await SpaceMover.move(job.window, id: job.id, app: job.app, to: job.target, display: job.display, desktop: wanted)
        }
        for job in order {
            if SpaceMover.escapeHeld() { SpaceMover.cancelled = true }
            if SpaceMover.cancelled { break }
            switch await moveIfNeeded(job) {
            case .moved?: report.movedDesktop += 1
            case .noShortcut(let n)?: missingShortcuts.insert(n)
            case .failed?: failed.append(job)
            case .cancelled?: SpaceMover.cancelled = true
            case nil: break
            }
        }
        // One more try for the ones that wouldn't go: an app that was busy or a window that was covered.
        var stillFailed = 0
        for job in failed {
            if SpaceMover.escapeHeld() { SpaceMover.cancelled = true }
            if SpaceMover.cancelled { break }
            EventLog.write("second try for \(job.app) window \(job.id)")
            switch await moveIfNeeded(job) {
            case .moved?: report.movedDesktop += 1
            case .noShortcut(let n)?: missingShortcuts.insert(n)
            case .failed?: stillFailed += 1
            case .cancelled?: SpaceMover.cancelled = true
            case nil: break
            }
        }

        // Show the desktops that were showing at capture; else the ones showing before the restore.
        if !SpaceMover.cancelled {
            for display in Spaces.displays() where display.desktops.count > 1 {
                let saved = layout.displays.first { displayMap[$0.uuid]?.uuid == display.uuid }
                let wanted = saved.flatMap { layout.activeSpaces?[$0.uuid] }
                    ?? startCurrent[display.uuid].flatMap { display.index(of: $0) }
                if let wanted, wanted <= display.desktops.count, display.currentIndex != wanted {
                    _ = await SpaceMover.switchTo(display: display.uuid, desktop: wanted)
                }
            }
        }
        if let pointer { CGWarpMouseCursorPosition(pointer) }

        // Check every window landed where it belongs; put back the ones an app moved or sized again.
        if report.opened > 0 { try? await Task.sleep(for: .seconds(1)) }
        var off: [Job] = []
        for job in jobs where !Self.isPlaced(job.window.frame, job.target) {
            job.window.setFrame(job.target)
            off.append(job)
        }
        if !off.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
        let misplaced = off.filter { !Self.isPlaced($0.window.frame, $0.target) }
        for job in misplaced {
            EventLog.write("\(job.app) window \(job.id) is at \(job.window.frame.map { "\($0)" } ?? "?"), wanted \(job.target)")
        }
        report.placed = jobs.count - misplaced.count

        if SpaceMover.cancelled { report.problems.append("Stopped with Esc.") }
        if !missingShortcuts.isEmpty {
            let list = missingShortcuts.sorted().map(String.init).joined(separator: ", ")
            report.problems.append("Turn on \"Switch to Desktop \(list)\" or \"Move left/right a space\" in System Settings → Keyboard → Keyboard Shortcuts → Mission Control to move windows there.")
        }
        if stillFailed > 0 { report.problems.append("\(stillFailed) windows wouldn't move to their desktop.") }
        if !misplaced.isEmpty {
            report.problems.append("\(misplaced.count) windows kept another size or position (\(Set(misplaced.map(\.app)).sorted().joined(separator: ", ")) limits it).")
        }
        if layout.hasDesktops, Spaces.reordersAutomatically {
            report.problems.append("macOS is set to rearrange desktops automatically, so desktop numbers may have shifted since this was saved.")
        }
        return report
    }

    /// Within a few points of where it should be (apps round sizes to their own steps, e.g. terminal rows).
    private static func isPlaced(_ frame: CGRect?, _ target: CGRect) -> Bool {
        guard let frame else { return true } // can't read it (another desktop, busy app): nothing to correct
        return abs(frame.minX - target.minX) <= 8 && abs(frame.minY - target.minY) <= 8
            && abs(frame.width - target.width) <= 24 && abs(frame.height - target.height) <= 24
    }
}

/// Moves a window to another desktop the way a person does: hold its title bar, switch desktop, let go.
@MainActor
enum SpaceMover {
    enum Result { case moved, noShortcut(Int), failed, cancelled }

    /// Set when Esc was held during a restore; the restore stops after the current window.
    static var cancelled = false

    static func escapeHeld() -> Bool { CGEventSource.keyState(.combinedSessionState, key: 53) }

    static func move(_ window: AXWindow, id: CGWindowID, app: String, to target: CGRect, display: DisplaySnapshot, desktop: Int) async -> Result {
        let label = "\(app) window \(id)"
        // 1. Show the desktop the window is on now.
        if let current = Spaces.spaces(forWindow: id).first,
           let holder = Spaces.displays().first(where: { $0.desktops.contains(current) }),
           holder.current != current, let index = holder.index(of: current) {
            let shown = await switchTo(display: holder.uuid, desktop: index)
            guard case .moved = shown else { return shown }
        }

        // 2. With several displays no mouse is needed: a window put on another display joins the desktop showing there.
        if let carried = await carry(window, id: id, label: label, to: target, display: display, desktop: desktop) {
            return carried
        }

        // 3. Otherwise drag it: bring it to the front and take hold of its top strip.
        guard let frame = window.frame, let hold = await takeHold(of: window, id: id, label: label, frame: frame) else {
            window.setFrame(target)
            EventLog.write("move \(label): couldn't take hold of its title bar, left on its desktop")
            return .failed
        }
        // Carry it to where it belongs (possibly another display). Stay off the very top edge of the
        // display: dragging a window there opens Mission Control.
        let drop = CGPoint(x: target.minX + hold.offset.x, y: max(target.minY + hold.offset.y, display.bounds.minY + 12))
        post(.leftMouseDragged, at: drop)
        try? await Task.sleep(for: .milliseconds(120))

        // 4. Switch that display to the right desktop while holding, then let go (always, even on failure).
        let result = await switchTo(display: display.uuid, desktop: desktop, holding: drop)
        post(.leftMouseUp, at: drop)
        try? await Task.sleep(for: .milliseconds(200))
        window.setFrame(target)

        guard case .moved = result else {
            EventLog.write("move \(label) to desktop \(desktop) by dragging: \(result)")
            return result
        }
        let arrived = await arrives(id, on: display.uuid, desktop: desktop)
        EventLog.write("move \(label) to desktop \(desktop) by dragging: \(arrived ? "moved" : "switched, but the window stayed behind")")
        return arrived ? .moved : .failed
    }

    /// Polls up to a second for the window to be on that desktop (the window server updates a moment later).
    private static func arrives(_ id: CGWindowID, on uuid: String, desktop: Int) async -> Bool {
        for _ in 0..<10 {
            if let d = Spaces.displays().first(where: { $0.uuid == uuid }), (1...d.desktops.count).contains(desktop),
               Spaces.spaces(forWindow: id).contains(d.desktops[desktop - 1]) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Moves a window to a desktop without the mouse, by way of another display: a window put on a display
    /// joins the desktop showing there. To another display: show the wanted desktop there, then move the
    /// window over. To another desktop of its own display: park it on a second display, switch, bring it back.
    /// Nil when that's not possible (one display, or displays sharing one set of desktops) or didn't work;
    /// the caller then drags. `defaults write nl.carpefuturum.autowindow dragOnly -bool true` always drags.
    private static func carry(_ window: AXWindow, id: CGWindowID, label: String, to target: CGRect,
                              display: DisplaySnapshot, desktop: Int) async -> Result? {
        guard !UserDefaults.standard.bool(forKey: "dragOnly") else { return nil }
        let spaces = Spaces.displays()
        guard spaces.count > 1, let here = Spaces.spaces(forWindow: id).first,
              let from = spaces.first(where: { $0.desktops.contains(here) }) else { return nil }
        if from.uuid == display.uuid {
            // Park it on a display showing an ordinary desktop (not a full-screen app).
            guard let park = spaces.first(where: { $0.uuid != display.uuid && $0.desktops.contains($0.current) }),
                  let parkIndex = park.currentIndex,
                  let parkBounds = Displays.current().first(where: { $0.uuid == park.uuid }) else { return nil }
            let size = window.frame?.size ?? target.size
            window.setFrame(Geometry.absolute(CGRect(origin: CGPoint(x: 40, y: 60), size: size), on: parkBounds))
            guard await arrives(id, on: park.uuid, desktop: parkIndex) else {
                EventLog.write("move \(label): parking it on another display didn't change its desktop; dragging instead")
                window.setFrame(target)
                return nil
            }
        }
        let shown = await switchTo(display: display.uuid, desktop: desktop)
        guard case .moved = shown else { window.setFrame(target); return shown }
        window.setFrame(target)
        let arrived = await arrives(id, on: display.uuid, desktop: desktop)
        EventLog.write("move \(label) to desktop \(desktop) by way of another display: \(arrived ? "moved" : "didn't arrive; dragging instead")")
        return arrived ? .moved : nil
    }

    /// Shows desktop `desktop` (1-based) on a display. Tries the "Switch to Desktop N" shortcut first; if it's
    /// off, or lands somewhere else (the numbering across displays is Mission Control's, not ours), steps there
    /// with "Move left/right a space", which acts on the display under the pointer.
    static func switchTo(display uuid: String, desktop: Int, holding: CGPoint? = nil) async -> Result {
        let all = Spaces.displays()
        guard let display = all.first(where: { $0.uuid == uuid }), (1...max(display.desktops.count, 1)).contains(desktop),
              desktop <= display.desktops.count else { return .failed }
        let target = display.desktops[desktop - 1]
        if display.current == target { return .moved }

        let number = Spaces.globalNumber(display: uuid, index: desktop, in: all)
        // `defaults write nl.carpefuturum.autowindow arrowShortcutsOnly -bool true` skips the number shortcuts
        // (for testing the arrow path, or if the numbered ones misbehave on some setup).
        let arrowsOnly = UserDefaults.standard.bool(forKey: "arrowShortcutsOnly")
        if !arrowsOnly, let number, let shortcut = DesktopShortcuts.shortcut(forDesktop: number) {
            EventLog.write("switch display \(uuid.prefix(8)) to desktop \(desktop) (Desktop \(number) shortcut), showing \(display.currentIndex ?? 0)")
            DesktopShortcuts.press(shortcut)
            switch await wait(holding: holding, timeout: 2, until: { showing(uuid) == target }) {
            case .met: return .moved
            case .cancelled: return .cancelled
            case .timedOut: EventLog.write("  didn't get there with the number shortcut; stepping with arrows")
            }
        }

        // Step there one desktop at a time.
        guard let previous = DesktopShortcuts.previousDesktop, let next = DesktopShortcuts.nextDesktop else {
            return number.map { .noShortcut($0) } ?? .failed
        }
        if holding == nil, let bounds = Displays.current().first(where: { $0.uuid == uuid })?.bounds {
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            CGWarpMouseCursorPosition(center)
            post(.mouseMoved, at: center)
            try? await Task.sleep(for: .milliseconds(80))
        }
        for _ in 0...display.desktops.count {
            guard let now = Spaces.displays().first(where: { $0.uuid == uuid }), let index = now.currentIndex else { return .failed }
            if index == desktop { return .moved }
            EventLog.write("step display \(uuid.prefix(8)) from desktop \(index) toward \(desktop)")
            DesktopShortcuts.press(index < desktop ? next : previous)
            switch await wait(holding: holding, timeout: 1.5, until: { showing(uuid) != now.current }) {
            case .met: continue
            case .cancelled: return .cancelled
            case .timedOut:
                EventLog.write("  step timed out")
                return number.flatMap { DesktopShortcuts.shortcut(forDesktop: $0) == nil ? .noShortcut($0) : nil } ?? .failed
            }
        }
        return .failed
    }

    /// Brings the window to the front, presses the mouse on its top strip and nudges it. Returns where the pointer
    /// is and its offset from the window's corner once the window is following; nil if no spot worked.
    /// Following means: same size, moved sideways with the pointer. Chrome keeps a window that's flush under the
    /// menu bar there until the pointer has gone further down, so the vertical part doesn't have to follow yet.
    private static func takeHold(of window: AXWindow, id: CGWindowID, label: String, frame: CGRect) async -> (point: CGPoint, offset: CGPoint)? {
        let nudge = CGPoint(x: 14, y: 10)
        for attempt in 0..<2 {
            window.app.activate()
            window.raise()
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 250 : 700))
            // Only once the window is in front: a covered window's spots would all read as the cover, and the
            // fallback (middle of the top strip) can be a Chrome tab that a drag tears off.
            let spots = grabSpots(in: window, frame: window.frame ?? frame)
            var covered = 0
            for press in spots {
                // A press that failed may still have nudged the window: measure from where it is now.
                let frame = window.frame ?? frame
                // If raising the window didn't work (a sheet, a floating panel, a slow app), something else is there.
                guard topWindow(at: press)?.id == id else { covered += 1; continue }
                post(.mouseMoved, at: press)
                post(.leftMouseDown, at: press)
                try? await Task.sleep(for: .milliseconds(60))
                let held = CGPoint(x: press.x + nudge.x, y: press.y + nudge.y)
                post(.leftMouseDragged, at: CGPoint(x: press.x + nudge.x / 2, y: press.y + nudge.y / 2))
                try? await Task.sleep(for: .milliseconds(40))
                post(.leftMouseDragged, at: held)
                try? await Task.sleep(for: .milliseconds(200))
                let now = window.frame
                if let now, abs(now.width - frame.width) <= 1, abs(now.height - frame.height) <= 1,
                   abs(now.minX - frame.minX - nudge.x) <= 4,
                   abs(now.minY - frame.minY - nudge.y) <= 4 || abs(now.minY - frame.minY) <= 1 {
                    // Offset from where the corner is once the window follows fully.
                    return (held, CGPoint(x: held.x - now.minX, y: held.y - (frame.minY + nudge.y)))
                }
                post(.leftMouseUp, at: held)
                try? await Task.sleep(for: .milliseconds(80))
                let delta = now.map { "moved \(Int($0.minX - frame.minX)),\(Int($0.minY - frame.minY)), resized \(Int($0.width - frame.width)),\(Int($0.height - frame.height))" } ?? "frame unreadable"
                EventLog.write("  \(label) didn't follow a press at \(Int(press.x)),\(Int(press.y)): \(delta)")
            }
            guard covered > 0 else { break } // pressed every spot and none took: raising again won't help
            let owner = spots.first.flatMap(topWindow(at:))?.owner ?? "?"
            EventLog.write("  \(label) is covered by \(owner) at \(covered) of \(spots.count) spots" + (attempt == 0 ? "; raising it again" : ""))
        }
        return nil
    }

    /// Up to three spots in the window's top strip to press for a drag, at least 24 points apart (two presses
    /// close together would be a double-click, which zooms the window).
    ///
    /// Not every empty-looking spot drags: in Chrome, the toolbar right next to its buttons does nothing, and
    /// with vertical tabs the middle of the top strip is all toolbar. So each spot is checked with Accessibility:
    /// the point and a few around it must be plain background (title bar, toolbar, group), never a control,
    /// where a failed drag would be a click.
    private static func grabSpots(in window: AXWindow, frame: CGRect) -> [CGPoint] {
        let app = AXUIElementCreateApplication(window.app.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        func isBackground(_ p: CGPoint) -> Bool {
            var element: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &element) == .success, let element else { return false }
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            return (role as? String).map(backgroundRoles.contains) ?? false
        }
        func isClear(_ p: CGPoint) -> Bool {
            [(0, 0), (-6, 0), (6, 0), (0, -4), (0, 6)].allSatisfy { isBackground(CGPoint(x: p.x + $0.0, y: p.y + $0.1)) }
        }
        let preferred = [0.5, 0.3, 0.7].map { CGPoint(x: frame.minX + frame.width * $0, y: frame.minY + 6) }
        let scan = [6.0, 22.0].flatMap { dy in
            stride(from: frame.minX + 80, through: frame.maxX - 12, by: 24).map { CGPoint(x: $0, y: frame.minY + dy) }
        }
        var spots: [CGPoint] = []
        let deadline = Date().addingTimeInterval(1.5)
        for p in preferred + scan where Date() < deadline {
            guard spots.allSatisfy({ abs($0.x - p.x) >= 24 || abs($0.y - p.y) >= 16 }), isClear(p) else { continue }
            spots.append(p)
            if spots.count == 3 { break }
        }
        if spots.isEmpty { EventLog.write("  no clear spot in the top strip; trying its very top") }
        // Nothing reads as background (an app with no Accessibility there): the top 6 points, above any tabs.
        return spots.isEmpty ? preferred : spots
    }

    private static let backgroundRoles: Set<String> = [
        kAXWindowRole, kAXGroupRole, kAXToolbarRole, kAXTabGroupRole, kAXSplitGroupRole, kAXUnknownRole,
    ]

    /// The frontmost ordinary or floating window at a point (menu bar, Dock and screen overlays are ignored).
    private static func topWindow(at point: CGPoint) -> (id: CGWindowID, owner: String)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list { // front to back
            guard let layer = w[kCGWindowLayer as String] as? Int, (0..<20).contains(layer),
                  (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                  let bounds = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  bounds.contains(point) else { continue }
            guard let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            return (id, w[kCGWindowOwnerName as String] as? String ?? "?")
        }
        return nil
    }

    private static func showing(_ uuid: String) -> UInt64? {
        Spaces.displays().first { $0.uuid == uuid }?.current
    }

    private enum Wait { case met, timedOut, cancelled }

    /// Polls `condition`, keeping a drag alive at `holding`; ends early if Esc is held.
    private static func wait(holding: CGPoint?, timeout: TimeInterval, until condition: () -> Bool) async -> Wait {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            if escapeHeld() { cancelled = true; return .cancelled }
            if let holding { post(.leftMouseDragged, at: holding) }
            if condition() {
                try? await Task.sleep(for: .milliseconds(350)) // let the slide animation finish
                return .met
            }
        }
        return .timedOut
    }

    /// No modifier keys on these: after a desktop shortcut the system can still think Control is down, and a
    /// Control-press is a right-click, which doesn't drag.
    private static func post(_ type: CGEventType, at point: CGPoint) {
        let event = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: type,
                            mouseCursorPosition: point, mouseButton: .left)
        event?.flags = []
        event?.post(tap: .cghidEventTap)
    }
}
