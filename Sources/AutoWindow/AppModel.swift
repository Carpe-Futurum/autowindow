import AppKit
import AutoWindowCore
import Combine
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var isTrusted = AXWindow.isTrusted
    @Published private(set) var currentSignature = ""
    @Published private(set) var currentName = ""
    /// Automatic layouts, one per display set.
    @Published private(set) var layouts: [Layout] = []
    /// Named snapshots, newest first.
    @Published private(set) var snapshots: [Layout] = []
    @Published private(set) var isRestoring = false
    /// macOS is set to reorder desktops by recent use while a display has several: snapshots can't rely on desktop numbers.
    @Published private(set) var desktopsReorder = false
    @Published private(set) var lastEvent = "Started"

    @Published var autoRestore: Bool { didSet { defaults.set(autoRestore, forKey: Keys.autoRestore) } }
    @Published var autoSave: Bool { didSet { defaults.set(autoSave, forKey: Keys.autoSave) } }
    @Published var restoreOnAppLaunch: Bool { didSet { defaults.set(restoreOnAppLaunch, forKey: Keys.restoreOnAppLaunch) } }
    /// autowindow:// links can save and restore snapshots. Off by default: any app or web page can open a link.
    @Published var allowLinks: Bool { didSet { defaults.set(allowLinks, forKey: Keys.allowLinks) } }
    /// Snapshot restores first open the snapshot's apps that aren't running, and windows it has that aren't open
    /// (a running app with none, a browser profile with none). On by default.
    @Published var launchMissingApps: Bool { didSet { defaults.set(launchMissingApps, forKey: Keys.launchMissingApps) } }
    /// When the monitors change to a set a snapshot was saved with, offer to restore it (one click). On by default.
    @Published var offerSnapshots: Bool { didSet { defaults.set(offerSnapshots, forKey: Keys.offerSnapshots); if !offerSnapshots { SetupOffer.hide() } } }
    /// Global ⌃⌥ shortcuts that snap the front window (halves, quarters, thirds, displays).
    @Published var snapShortcuts: Bool {
        didSet { defaults.set(snapShortcuts, forKey: Keys.snapShortcuts); Snapper.setShortcutsEnabled(snapShortcuts) }
    }
    /// Rest the pointer on a window's green button to get a list of snap positions beside it.
    @Published var greenButtonPanel: Bool {
        didSet { defaults.set(greenButtonPanel, forKey: Keys.greenButtonPanel); GreenButtonPanel.setEnabled(greenButtonPanel) }
    }
    /// Other window apps running now (Magnet, Rectangle…), by name. They answer the same keys and the green
    /// button; while one runs, which app acts is up to macOS.
    @Published private(set) var otherWindowApps: [String] = []
    /// Apps AutoWindow never records or moves (bundle IDs).
    @Published private(set) var ignoredApps: Set<String> {
        didSet {
            defaults.set(ignoredApps.sorted(), forKey: Keys.ignoredApps)
            WindowManager.userIgnored = ignoredApps
        }
    }
    /// Running apps and ignored ones, by name: the choices in the Ignored Apps menu.
    @Published private(set) var appChoices: [AppChoice] = []
    /// Where the windows were before the last restore the user asked for; nil when there's nothing to undo.
    @Published private(set) var undoState: Layout?
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    private let store = LayoutStore()
    private let snapshotStore = LayoutStore(fileURL: LayoutStore.snapshotsURL)
    private let defaults = UserDefaults.standard
    private var observers: [NSObjectProtocol] = []
    /// Watches every app starting and quitting, menu bar apps included (the launch and quit notifications skip those).
    private var runningAppsObservation: NSKeyValueObservation?
    private var autosaveTimer: Timer?
    private var trustTimer: Timer?
    private var pendingDisplayChange: DispatchWorkItem?
    /// No autosave until this time: right after a display change macOS has scrambled
    /// the windows, and saving then would overwrite the good layout.
    private var autosaveSuppressedUntil = Date()
    private var isAutosaving = false
    /// Display set whose windows macOS just scrambled and nothing restored (auto-restore is off):
    /// autosave stays off for it until the user restores or updates the layout, so the scramble isn't saved.
    private var autosavePausedFor: String?
    private var lastLinkAt = Date.distantPast
    /// Display set when the monitors last settled: a wake with the same monitors offers nothing.
    private var settledSignature = ""

    private enum Keys {
        static let autoRestore = "autoRestore"
        static let autoSave = "autoSave"
        static let restoreOnAppLaunch = "restoreOnAppLaunch"
        static let allowLinks = "allowLinks"
        static let launchMissingApps = "launchMissingApps"
        static let lastSnapshotID = "lastSnapshotID"
        static let offerSnapshots = "offerSnapshots"
        static let seenGuide = "seenGuide"
        static let ignoredApps = "ignoredBundleIDs"
        static let snapShortcuts = "snapShortcuts"
        static let greenButtonPanel = "greenButtonPanel"
    }

    struct AppChoice: Identifiable, Hashable {
        let id: String
        let name: String
    }

    static let autosaveInterval: TimeInterval = 30
    static let displaySettleDelay: TimeInterval = 2.5
    /// Wait after launch before the startup snapshot, so apps opened at login have their windows up.
    static let startupSnapshotDelay: TimeInterval = 20
    static let startupSnapshotID = "startup"
    /// Never stored: the id of the in-memory state kept for Undo.
    static let undoSnapshotID = "undo"

    init() {
        defaults.register(defaults: [Keys.autoRestore: true, Keys.autoSave: true, Keys.restoreOnAppLaunch: true, Keys.launchMissingApps: true, Keys.offerSnapshots: true, Keys.snapShortcuts: true, Keys.greenButtonPanel: true])
        autoRestore = defaults.bool(forKey: Keys.autoRestore)
        autoSave = defaults.bool(forKey: Keys.autoSave)
        restoreOnAppLaunch = defaults.bool(forKey: Keys.restoreOnAppLaunch)
        allowLinks = defaults.bool(forKey: Keys.allowLinks)
        launchMissingApps = defaults.bool(forKey: Keys.launchMissingApps)
        offerSnapshots = defaults.bool(forKey: Keys.offerSnapshots)
        snapShortcuts = defaults.bool(forKey: Keys.snapShortcuts)
        greenButtonPanel = defaults.bool(forKey: Keys.greenButtonPanel)
        ignoredApps = Set(defaults.stringArray(forKey: Keys.ignoredApps) ?? [])
        WindowManager.userIgnored = ignoredApps

        refreshDisplays()
        refreshAppChoices()
        reloadLayouts()
        settledSignature = currentSignature
        observe()
        Snapper.setShortcutsEnabled(snapShortcuts)
        GreenButtonPanel.setEnabled(greenButtonPanel)
        if let problem = store.loadProblem ?? snapshotStore.loadProblem {
            lastEvent = problem
            EventLog.write(problem)
        }

        if !isTrusted { startTrustPolling() }
        // First launch, or no access yet: explain what the app does and what it needs, rather than
        // leaving a bare system prompt and an icon in the menu bar.
        if !isTrusted || !defaults.bool(forKey: Keys.seenGuide) {
            DispatchQueue.main.async { [weak self] in self?.showGuide() }
        }
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: Self.autosaveInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.autosaveTick() }
        }
        AppDelegate.onURL = { [weak self] url in self?.handleURL(url) }
        EventLog.write("AutoWindow \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") started")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startupSnapshotDelay) { [weak self] in
            Task { @MainActor in self?.saveStartupSnapshot() }
        }
    }

    var currentLayout: Layout? { store.layout(for: currentSignature) }

    // MARK: - Actions

    /// Updates the automatic layout for these displays right now (what autosave does every 30 seconds).
    /// Apps that aren't running keep their remembered place.
    func saveNow() {
        guard isTrusted else { return requestAccess() }
        refreshDisplays()
        Task {
            let (fresh, unreachable) = await WindowManager.capture()
            guard !fresh.windows.isEmpty else {
                lastEvent = "Nothing remembered: no windows found"
                return
            }
            let running = Set(WindowManager.regularApps().compactMap(\.bundleIdentifier)).subtracting(unreachable)
            let merged = currentLayout.map { $0.merging(fresh, runningBundleIDs: running) } ?? fresh
            store.save(merged)
            autosavePausedFor = nil
            reloadLayouts()
            lastEvent = "Remembered \(merged.windows.count) window positions at \(Self.time())"
        }
    }

    func rename(_ layout: Layout) {
        guard let name = Self.promptForName(
            title: layout.isSnapshot ? "Rename Snapshot" : "Rename Layout",
            message: "New name for \"\(layout.name)\".",
            initial: layout.name,
            confirm: "Rename"
        ) else { return }
        rename(layout, to: name)
    }

    /// Renames a layout or snapshot. A snapshot's name is how you pick it (menu, Save, links), so a name another
    /// snapshot has is refused. Returns whether it was renamed.
    @discardableResult
    func rename(_ layout: Layout, to name: String) -> Bool {
        // Rename the stored copy: `layout` may be older than the latest autosave.
        let target = storeFor(layout)
        guard var stored = target.layout(for: layout.storeKey) else { return false }
        if layout.isSnapshot, let other = Layout.named(name, in: snapshots.filter { $0.id != layout.id }) {
            let alert = NSAlert()
            alert.messageText = "There's already a snapshot called \"\(other.name)\""
            alert.informativeText = "Choose another name, or delete or rename that one first."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return false
        }
        stored.name = name
        target.save(stored)
        reloadLayouts()
        lastEvent = "Renamed to \"\(name)\""
        return true
    }

    func restoreNow() {
        guard isTrusted else { return requestAccess() }
        guard !isRestoring else { return }
        autosavePausedFor = nil
        guard let layout = currentLayout else {
            lastEvent = "Nothing remembered for these monitors yet"
            return
        }
        autosaveSuppressedUntil = Date().addingTimeInterval(8)
        Task {
            let before = await WindowManager.capture().layout
            let moved = await WindowManager.restore(layout)
            if moved > 0 { undoState = before }
            lastEvent = "Put \(moved) windows back at \(Self.time())"
        }
    }

    /// Moves windows back to where they were before the last restore the user asked for (menu, editor or link).
    /// Automatic restores (monitors changed, app opened) aren't undoable: what was there before is the pile-up.
    func undoLastRestore() {
        guard isTrusted else { return requestAccess() }
        guard !isRestoring, let before = undoState else { return }
        refreshDisplays()
        guard before.signature == currentSignature else {
            undoState = nil
            lastEvent = "Can't undo: the monitors changed"
            return
        }
        if before.isSnapshot {
            runSnapshotRestore(before, undoing: true)
        } else {
            undoState = nil
            autosaveSuppressedUntil = Date().addingTimeInterval(8)
            Task {
                let moved = await WindowManager.restore(before)
                lastEvent = "Undone: moved \(moved) windows back"
            }
        }
    }

    /// Stores window positions edited in the Saved Layouts window. With these displays connected it also
    /// moves the windows there; otherwise the next autosave would capture the live positions over the edits.
    func saveEdits(_ edited: Layout) {
        let target = storeFor(edited)
        guard var stored = target.layout(for: edited.storeKey) else { return }
        stored.windows = edited.windows
        stored.updatedAt = Date()
        target.save(stored)
        reloadLayouts()
        if stored.isSnapshot {
            if stored.signature == currentSignature { restoreSnapshot(stored) } else { lastEvent = "Saved edits to \"\(stored.name)\"" }
            return
        }
        if edited.signature == currentSignature, isTrusted, !isRestoring {
            autosaveSuppressedUntil = Date().addingTimeInterval(8)
            Task {
                let before = await WindowManager.capture().layout
                let moved = await WindowManager.restore(stored)
                if moved > 0 { undoState = before }
                lastEvent = "Applied edits to \"\(stored.name)\", moved \(moved) windows"
            }
        } else {
            lastEvent = "Saved edits to \"\(stored.name)\""
        }
    }

    func forget(_ layout: Layout) {
        storeFor(layout).remove(key: layout.storeKey)
        reloadLayouts()
    }

    /// Asks first; for the menu, where a slip of the mouse would otherwise delete a layout.
    func confirmForget(_ layout: Layout) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete \"\(layout.name)\"?"
        alert.informativeText = layout.isSnapshot
            ? "This snapshot's saved window positions are deleted. This can't be undone."
            : "The saved positions for these displays are deleted. Autosave starts a new layout next time they're connected."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { forget(layout) }
    }

    func openDesktopSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension")!)
    }

    // MARK: - Snapshots

    /// Asks for a name, then saves every window on every display and desktop. A name that's already used
    /// (any capitals) replaces that snapshot; the prompt says so before you press Save.
    func saveSnapshot() {
        guard isTrusted else { return requestAccess() }
        refreshDisplays()
        let stamp = Date().formatted(date: .abbreviated, time: .shortened)
        let saved = snapshots.filter { $0.id != Self.startupSnapshotID }
        // Offer the snapshot last saved or restored with these monitors: saving it again is the usual move.
        let last = defaults.string(forKey: Keys.lastSnapshotID).flatMap { id in saved.first { $0.id == id } }
        let initial = last.flatMap { $0.signature == currentSignature ? $0.name : nil }
            ?? saved.first { $0.signature == currentSignature }?.name
            ?? "\(currentName) – \(stamp)"
        guard let name = Self.promptForSnapshotName(
            existing: saved, currentSignature: currentSignature, initial: initial,
            warning: desktopsReorder ? "macOS is set to rearrange your desktops automatically, so desktop numbers can shift after saving. Turn that off in System Settings → Desktop & Dock → Mission Control." : nil
        ) else { return }
        let replacing = Layout.named(name, in: saved)
        lastEvent = "Saving snapshot \"\(replacing?.name ?? name)\"…"
        Task {
            if let replacing, let id = replacing.id {
                let (fresh, unreachable) = await Snapshots.capture(name: replacing.name, id: id)
                guard !fresh.windows.isEmpty else {
                    lastEvent = "\"\(replacing.name)\" not replaced: no windows found"
                    return
                }
                let updated = replacing.replaced(by: fresh, unreachable: unreachable)
                snapshotStore.save(updated)
                defaults.set(id, forKey: Keys.lastSnapshotID)
                reloadLayouts()
                lastEvent = "Replaced snapshot \"\(updated.name)\": \(updated.windows.count) windows"
                    + (unreachable.isEmpty ? "" : ", kept the old windows of \(unreachable.count) apps that didn't answer")
            } else {
                let (snapshot, unreachable) = await Snapshots.capture(name: name)
                snapshotStore.save(snapshot)
                defaults.set(snapshot.id, forKey: Keys.lastSnapshotID)
                reloadLayouts()
                lastEvent = "Saved snapshot \"\(name)\": \(snapshot.windows.count) windows"
                    + (unreachable.isEmpty ? "" : " (\(unreachable.count) apps didn't answer and aren't in it)")
            }
            EventLog.write(lastEvent)
        }
    }

    /// Puts windows back as the snapshot has them, including desktops. Runs for a few seconds
    /// (the screen flips through desktops), so it's async and ignores a second request meanwhile.
    /// A snapshot saved with other monitors is fitted onto the ones connected now.
    func restoreSnapshot(_ snapshot: Layout) { runSnapshotRestore(snapshot, undoing: false) }

    /// `undoing`: `snapshot` is the state kept before the last restore, being put back.
    private func runSnapshotRestore(_ snapshot: Layout, undoing: Bool) {
        guard isTrusted else { return requestAccess() }
        guard !isRestoring else { return }
        refreshDisplays()
        isRestoring = true
        lastEvent = undoing ? "Undoing the restore…" : "Restoring \"\(snapshot.name)\"…"
        autosaveSuppressedUntil = .distantFuture
        let openMissing = launchMissingApps && !undoing
        if !undoing, let id = snapshot.id { defaults.set(id, forKey: Keys.lastSnapshotID) }
        Task { @MainActor in
            // Where everything is now, desktops included, so the restore can be undone.
            let before = undoing ? nil : await Snapshots.capture(name: "Before restore", id: Self.undoSnapshotID).layout
            let report = await Snapshots.restore(snapshot, openMissing: openMissing)
            isRestoring = false
            autosaveSuppressedUntil = Date().addingTimeInterval(5)
            undoState = before
            lastEvent = undoing ? "Undone: \(report.summary)" : "Restored \"\(snapshot.name)\": \(report.summary)"
            EventLog.write(lastEvent)
        }
    }

    /// Replaces a snapshot's windows with the ones open now, keeping its name. Asks first.
    /// A snapshot saved with other monitors becomes one for these.
    func updateSnapshot(_ snapshot: Layout) {
        guard isTrusted else { return requestAccess() }
        refreshDisplays()
        guard let id = snapshot.id, let stored = snapshotStore.layout(for: id) else { return }
        let alert = NSAlert()
        alert.messageText = "Replace \"\(stored.name)\" with the windows as they are now?"
        alert.informativeText = "The snapshot's saved windows, positions and desktops are replaced. This can't be undone."
            + (stored.signature == currentSignature ? "" : "\n\nIt was saved with other monitors (\(Layout.defaultName(for: stored.displays))); from now on it's for these.")
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            let (fresh, unreachable) = await Snapshots.capture(name: stored.name, id: id)
            guard !fresh.windows.isEmpty else {
                lastEvent = "\"\(stored.name)\" not updated: no windows found"
                return
            }
            let updated = stored.replaced(by: fresh, unreachable: unreachable)
            snapshotStore.save(updated)
            defaults.set(id, forKey: Keys.lastSnapshotID)
            reloadLayouts()
            lastEvent = "Updated snapshot \"\(stored.name)\": \(updated.windows.count) windows"
        }
    }

    /// The Save Snapshot prompt: a name field that also lists the snapshots there are. Below it, a line says
    /// whether Save makes a new snapshot or replaces one, updated as you type or pick.
    private static func promptForSnapshotName(existing: [Layout], currentSignature: String, initial: String, warning: String?) -> String? {
        let alert = NSAlert()
        alert.messageText = "Save Snapshot"
        alert.informativeText = "Saves which windows are on which display and desktop, and where. Pick a name from the list to replace that snapshot."
            + (warning.map { "\n\n" + $0 } ?? "")
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let combo = NSComboBox(frame: NSRect(x: 0, y: 26, width: 300, height: 26))
        combo.addItems(withObjectValues: existing.map(\.name))
        combo.numberOfVisibleItems = 12
        combo.completes = false // completing "Home" to "Home 2023" would replace that one by accident
        combo.stringValue = initial
        let note = NSTextField(wrappingLabelWithString: "")
        note.frame = NSRect(x: 0, y: 0, width: 300, height: 22)
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 54))
        box.addSubview(combo)
        box.addSubview(note)
        func describe() {
            let typed = combo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let match = Layout.named(typed.isEmpty ? initial : typed, in: existing) else {
                note.stringValue = "Saves a new snapshot."
                return
            }
            note.stringValue = "Replaces \"\(match.name)\" (\(match.windows.count) windows, \(match.updatedAt.formatted(date: .abbreviated, time: .omitted)))"
                + (match.signature == currentSignature ? "." : ", saved with other monitors.")
        }
        describe()
        let center = NotificationCenter.default
        let observers = [NSControl.textDidChangeNotification, NSComboBox.selectionDidChangeNotification].map { name in
            center.addObserver(forName: name, object: combo, queue: .main) { _ in
                // Selection changes before the field's text does.
                DispatchQueue.main.async { MainActor.assumeIsolated { describe() } }
            }
        }
        defer { observers.forEach(center.removeObserver) }
        alert.accessoryView = box
        alert.window.initialFirstResponder = combo
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = combo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? initial : name
    }

    // MARK: - Ignored apps

    /// An ignored app is never recorded or moved. Ignoring one also drops it from the automatic layouts;
    /// snapshots keep their record of it, and skip it while it's ignored.
    func setIgnored(_ bundleID: String, _ ignored: Bool) {
        let name = appChoices.first { $0.id == bundleID }?.name ?? bundleID
        if ignored {
            ignoredApps.insert(bundleID)
            for layout in Array(store.layouts.values) where layout.windows.contains(where: { $0.bundleID == bundleID }) {
                store.save(layout.removing(bundleIDs: [bundleID]))
            }
            reloadLayouts()
            lastEvent = "Ignoring \(name): its windows are left alone"
        } else {
            ignoredApps.remove(bundleID)
            lastEvent = "No longer ignoring \(name)"
        }
        refreshAppChoices()
    }

    private func refreshAppChoices() {
        refreshOtherWindowApps()
        var names: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
            guard let id = app.bundleIdentifier, !WindowManager.ignoredBundleIDs.contains(id) else { continue }
            names[id] = app.localizedName ?? id
        }
        for id in ignoredApps where names[id] == nil {
            names[id] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                .map { ($0.lastPathComponent as NSString).deletingPathExtension } ?? id
        }
        appChoices = names.map { AppChoice(id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func snap(_ action: SnapAction) { Snapper.perform(action) }

    /// Quits the other window apps. They may ask first; the list updates when they're gone.
    func quitOtherWindowApps() {
        Snapper.runningOtherWindowApps().forEach { $0.terminate() }
    }

    /// Called when apps start or quit. When one quits, shortcuts it held become free, so they're taken again.
    func refreshOtherWindowApps() {
        let running = Snapper.runningOtherWindowApps()
        otherWindowApps = Array(Set(running.compactMap { $0.bundleIdentifier.flatMap { Snapper.otherWindowApps[$0] } })).sorted()
        if snapShortcuts, !Snapper.takenShortcuts.isEmpty { Snapper.setShortcutsEnabled(true) }
    }

    func openLoginItems() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
    }

    func showGuide() {
        defaults.set(true, forKey: Keys.seenGuide)
        GuideWindow.show(model: self)
    }

    func openKeyboardSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
    }

    func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    /// Snapshot taken shortly after AutoWindow starts, replacing the previous startup snapshot.
    private func saveStartupSnapshot() {
        guard isTrusted, !isRestoring else { return }
        let stamp = Date().formatted(date: .abbreviated, time: .shortened)
        Task {
            let snapshot = await Snapshots.capture(name: "At startup (\(stamp))", id: Self.startupSnapshotID).layout
            guard !snapshot.windows.isEmpty else { return }
            snapshotStore.save(snapshot)
            reloadLayouts()
            lastEvent = "Startup snapshot: \(snapshot.windows.count) windows"
        }
    }

    /// autowindow://snapshot/save?name=Desk  ·  autowindow://snapshot/restore?name=Desk
    /// (no name: restore takes the newest snapshot for these displays). For Shortcuts, Raycast, scripts.
    /// Ignored unless the user turned on "Allow Control by Links": any app or web page can open a link.
    /// A link never replaces or deletes a snapshot.
    func handleURL(_ url: URL) {
        guard url.scheme == "autowindow" else { return }
        EventLog.write("link \(url.host ?? "")\(url.path)" + (allowLinks ? "" : " ignored: links are off"))
        guard allowLinks else {
            lastEvent = "Ignored an autowindow:// link (turn on Allow Control by Links to use them)"
            return
        }
        if url.host == "debug", url.path == "/catalog" {
            let apps = WindowManager.regularApps()
            Task.detached {
                let file = LayoutStore.directory.appendingPathComponent("debug-catalog.txt")
                try? WindowCatalog.diagnostics(apps: apps).write(to: file, atomically: true, encoding: .utf8)
            }
            return
        }
        if url.host == "snap" {
            if let action = SnapAction(rawValue: String(url.path.dropFirst())) { snap(action) }
            return
        }
        guard url.host == "snapshot" else { return }
        // At most one link every two seconds: a page or script looping a link can't flood the snapshot list.
        guard Date().timeIntervalSince(lastLinkAt) >= 2 else { return }
        lastLinkAt = Date()
        // Names come from outside: printable characters only, 100 at most; empty means no name.
        let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "name" }?.value
            .map { String(String($0.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) })
                .trimmingCharacters(in: .whitespaces).prefix(100)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        switch url.path {
        case "/save":
            guard isTrusted else { return requestAccess() }
            refreshDisplays()
            let label = name ?? "\(currentName) – \(Date().formatted(date: .abbreviated, time: .shortened))"
            Task {
                let snapshot = await Snapshots.capture(name: label).layout
                snapshotStore.save(snapshot)
                reloadLayouts()
                lastEvent = "Saved snapshot \"\(label)\": \(snapshot.windows.count) windows"
            }
        case "/restore":
            refreshDisplays()
            // With a name: that snapshot, for these monitors if there's one, else fitted onto them; the newest if
            // several share the name. Without: the newest for these monitors, not counting the automatic startup
            // snapshot (that would just be roughly what's on screen now).
            let here = snapshots.filter { $0.signature == currentSignature }
            let found = name.map { n in Layout.named(n, in: here) ?? Layout.named(n, in: snapshots) }
                ?? here.first { $0.id != Self.startupSnapshotID }
            if let snapshot = found {
                restoreSnapshot(snapshot)
            } else {
                lastEvent = "No snapshot \(name.map { "\"\($0)\" " } ?? "")for these displays"
            }
        default:
            break
        }
    }

    private func storeFor(_ layout: Layout) -> LayoutStore { layout.isSnapshot ? snapshotStore : store }

    func requestAccess() {
        AXWindow.requestTrust()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func revealLayoutsFile() {
        let url = store.fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    // MARK: - Events

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.displaysChanged() }
        })

        runningAppsObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            Task { @MainActor in self?.refreshOtherWindowApps() }
        }

        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor in
                self?.refreshAppChoices()
                self?.appLaunched(bundleID)
            }
        })
        observers.append(ws.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAppChoices() }
        })
        observers.append(ws.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.displaysChanged() }
        })
    }

    /// Display changes arrive in bursts; wait for them to settle, then restore.
    private func displaysChanged() {
        autosaveSuppressedUntil = Date().addingTimeInterval(Self.displaySettleDelay + 10)
        pendingDisplayChange?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.handleSettledDisplays() }
        }
        pendingDisplayChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.displaySettleDelay, execute: work)
    }

    private func handleSettledDisplays() {
        refreshDisplays()
        if currentSignature != settledSignature, !settledSignature.isEmpty { offerSnapshot() }
        settledSignature = currentSignature
        guard autoRestore, isTrusted, !isRestoring, let layout = currentLayout else {
            if !autoRestore, currentLayout != nil {
                autosavePausedFor = currentSignature
                lastEvent = "Monitors changed. Positions aren't remembered again until you put windows back or remember them."
            } else {
                lastEvent = "Displays changed: \(currentName)"
            }
            return
        }
        Task {
            let moved = await WindowManager.restore(layout)
            lastEvent = "Monitors changed, put \(moved) windows back"
            // Some apps re-layout a moment later; a second pass catches stragglers.
            try? await Task.sleep(for: .seconds(3))
            if !isRestoring, let layout = currentLayout { await WindowManager.restore(layout) }
        }
    }

    /// Offers the snapshot for these monitors: the one last saved or restored, else the newest.
    private func offerSnapshot() {
        guard offerSnapshots, isTrusted, !isRestoring else { return }
        let here = snapshots.filter { $0.signature == currentSignature && $0.id != Self.startupSnapshotID }
        let last = defaults.string(forKey: Keys.lastSnapshotID)
        guard let pick = here.first(where: { $0.id == last }) ?? here.first else { SetupOffer.hide(); return }
        let id = pick.id
        SetupOffer.show(name: pick.name) { [weak self] in
            // The stored copy: it may have been updated while the offer was up.
            guard let self, let current = self.snapshots.first(where: { $0.id == id }) else { return }
            self.restoreSnapshot(current)
        }
    }

    private func appLaunched(_ bundleID: String?) {
        guard restoreOnAppLaunch, isTrusted, !isRestoring, let bundleID, let layout = currentLayout,
              layout.windows.contains(where: { $0.bundleID == bundleID }) else { return }
        autosaveSuppressedUntil = Date().addingTimeInterval(8)
        // Windows appear after launch; try a few times.
        for delay in [1.0, 3.0, 6.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                Task { @MainActor in
                    guard let self, !self.isRestoring, let layout = self.currentLayout else { return }
                    await WindowManager.restore(layout, onlyBundleID: bundleID)
                }
            }
        }
    }

    private func autosaveTick() {
        checkTrust()
        let before = currentSignature
        refreshDisplays()
        // The monitors changed and the notification hasn't come yet: what's on screen now is the pile-up, not a layout.
        if before != currentSignature { return displaysChanged() }
        if autosavePausedFor != currentSignature { autosavePausedFor = nil }
        guard autoSave, isTrusted, !isRestoring, !isAutosaving, autosavePausedFor == nil,
              Date() >= autosaveSuppressedUntil else { return }
        isAutosaving = true
        Task {
            defer { isAutosaving = false }
            let (fresh, unreachable) = await WindowManager.capture()
            // The capture took a moment: skip it if displays changed or a restore started meanwhile.
            guard !fresh.windows.isEmpty, fresh.signature == currentSignature, !isRestoring,
                  autosavePausedFor == nil, Date() >= autosaveSuppressedUntil else { return }
            // An app that didn't answer keeps its saved windows, like one that isn't running.
            let running = Set(WindowManager.regularApps().compactMap(\.bundleIdentifier)).subtracting(unreachable)
            let merged = currentLayout.map { $0.merging(fresh, runningBundleIDs: running) } ?? fresh
            guard merged.windows != currentLayout?.windows else { return }
            store.save(merged)
            reloadLayouts()
        }
    }

    /// Polls until the user grants Accessibility; there's no notification for it.
    private func startTrustPolling() {
        trustTimer?.invalidate()
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkTrust() }
        }
    }

    /// Also run with every autosave tick, so access taken away later shows up in the menu.
    private func checkTrust() {
        let trusted = AXWindow.isTrusted
        guard trusted != isTrusted else { return }
        isTrusted = trusted
        if trusted {
            trustTimer?.invalidate()
            trustTimer = nil
            lastEvent = "Accessibility access granted"
        } else {
            lastEvent = "Accessibility access was turned off"
            startTrustPolling()
        }
    }

    // MARK: - Helpers

    private func refreshDisplays() {
        let displays = Displays.current()
        let signature = Layout.signature(for: displays)
        if signature != currentSignature { undoState = nil }
        currentSignature = signature
        currentName = Layout.defaultName(for: displays)
        desktopsReorder = Spaces.reordersAutomatically && Spaces.displays().contains { $0.desktops.count > 1 }
    }

    private func reloadLayouts() {
        snapshots = snapshotStore.layouts.values.sorted { $0.updatedAt > $1.updatedAt }
        MenuTips.snapshotNames = Set(snapshots.map(\.name))
        layouts = store.layouts.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastEvent = "Launch at login failed: \(error.localizedDescription)"
        }
    }

    /// Modal name prompt. Returns nil on Cancel; an empty entry falls back to `initial`.
    private static func promptForName(title: String, message: String, initial: String, confirm: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        field.placeholderString = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        // Menu bar apps aren't frontmost; without this the alert opens behind other windows.
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? initial : name
    }

    private static func time() -> String {
        Date().formatted(date: .omitted, time: .shortened)
    }
}

/// Receives autowindow:// URLs. SwiftUI takes over the "open URL" Apple Event once the app has launched, so a
/// handler of our own set earlier never hears of links; the app delegate is where SwiftUI hands them on.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by `AppModel`; links that arrive before that (one opened AutoWindow) wait in `pending`.
    @MainActor static var onURL: ((URL) -> Void)? {
        didSet { if let onURL { pending.forEach(onURL); pending = [] } }
    }
    @MainActor private static var pending: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls {
                if let handler = Self.onURL { handler(url) } else { Self.pending.append(url) }
            }
        }
    }
}
