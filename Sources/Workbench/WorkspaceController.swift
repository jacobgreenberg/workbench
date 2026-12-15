import AppKit
@preconcurrency import GhosttyKit
import UserNotifications

/// Folds an agent scan into the layout's saved launches. A pane the scan found an agent in takes its resume command (an
/// unknown id keeps the saved one). A pane without one drops its launch and restores as a plain shell only if an agent was
/// seen there before (`seen`): a scan is a snapshot, so a pane absent from it may not have started its agent yet.
/// So a saved command is kept until the pane runs an agent or its own command ends: a non-agent command (`pane split
/// --command 'npm run dev'`) still running at quit is saved and retyped at the next launch.
func recordAgents(_ running: [PaneID: String?], in layout: inout Layout, seen: inout Set<PaneID>) {
    for p in layout.projects.indices {
        for t in layout.projects[p].tabs.indices {
            layout.projects[p].tabs[t].root = layout.projects[p].tabs[t].root.mapLeaves { spec in
                guard case let .terminal(cwd, launch) = spec.kind else { return }
                guard let entry = running[spec.id] else {
                    if seen.remove(spec.id) != nil { spec.kind = .terminal(cwd: cwd, launch: nil) }
                    return
                }
                seen.insert(spec.id)
                if let command = entry { spec.kind = .terminal(cwd: cwd, launch: Launch(command: command, scrollbackLimit: launch?.scrollbackLimit)) }
            }
        }
    }
}

/// A saved command that resumes an agent session (Agents builds them: "<launcher> --resume <id>", "<launcher> resume <id>").
func isAgentResume(_ command: String) -> Bool { command.contains(" --resume ") || command.contains(" resume ") }

/// The line that brings back a pane's saved command after it died by a signal no user sends to stop it: KILL (an
/// endpoint-security kill, a broad pkill) or a crash (ABRT, BUS, SEGV). nil for a normal exit, ^C (INT), TERM or HUP.
/// An agent resume also gets a note as its prompt: its background work died with it.
func killedCommandRerun(command: String, exitCode: Int) -> String? {
    guard [134, 137, 138, 139].contains(exitCode) else { return nil }
    guard isAgentResume(command) else { return command + "\n" }
    let note = "Interruption notice: your process was killed abruptly (exit \(exitCode)) and Workbench resumed you. "
        + "Any shells, subagents and Monitors you had running died with you: re-check their state (logs, queue entries, "
        + "worktrees, half-written files) before trusting them, re-launch what is needed, then continue where you left off."
    return command + " '" + note + "'\n"
}

/// Terminal modes an agent TUI turns on and a killed one never turns off: mouse reporting (mouse moves would type
/// `35;67;14M` into the shell), focus events, the kitty keyboard protocol, the alternate screen, a hidden cursor.
let agentModesReset = "\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?1015l\u{1b}[?1004l\u{1b}[<u\u{1b}[?1049l\u{1b}[?25h"

@MainActor
final class WorkspaceController: NSWindowController, NSWindowDelegate, RuntimeDelegate {
    /// Idle cost: blink's 600 ms timer, and vsync's CVDisplayLink, which ticks at the display rate per visible
    /// surface even with nothing to draw (~300 → ~40 wakeups/s idle with it off; same CPU under heavy output).
    static func overrides(_ theme: Theme, jira: JiraLinks?) -> String {
        let link = jira?.pattern.map { "link = regex:\($0),action:open,highlight:hover_mods\n" } ?? ""
        return """
        cursor-style-blink = false
        window-vsync = false
        scrollback-limit = 10000000
        unfocused-split-opacity = 1
        window-padding-x = 8
        window-padding-y = 4
        window-padding-balance = true
        \(link)
        """ + theme.ghosttyConfig
    }

    let store: Store
    let services = Services()
    let runtime: Runtime
    private(set) var theme: Theme

    private var views: [PaneID: NSView] = [:]
    private var status: [PaneID: PaneStatus] = [:]
    private var titles: [PaneID: String] = [:]
    private var progressing: Set<PaneID> = []   // panes with an OSC 9;4 progress report up
    private var background: Set<PaneID> = []   // turn ended, background subagents/shells still running: stays busy
    private var replaying: Set<PaneID> = []   // just reattached: status events come from the host's replay of old output
    private var backgroundPoll = false
    private var searchCounts: (total: Int, selected: Int) = (-1, -1)
    private var findPane: PaneID?
    /// Find on an agent pane: the agent (Claude fullscreen, Codex) draws its history on the alternate screen and scrolls it
    /// itself, so there is no scrollback to search. Find pages the agent's own view (PageUp/PageDown) until the query is on
    /// screen, then highlights it there. `transcript` (the session file) counts matches, so a query with none never scrolls.
    /// `transcript` is set while that mode is on; `findResolving` while we look for it.
    private var transcript: URL?
    private var transcriptDebounce: DispatchWorkItem?
    private var transcriptTotal = -1
    private var seekWork: DispatchWorkItem?
    private var findResolving = false
    private var activity: NSObjectProtocol?

    private let sidebar = SidebarView(frame: .zero)
    private let tabBar = TabBarView(frame: .zero)
    private let parkedBar = TabBarView(parked: true)   // tabs set aside, right side of the toolbar
    private weak var parkedItem: NSToolbarItem?
    private var tabsMerged = false   // the window is too narrow for the side group: its tabs show in the main bar (fitTabBar)
    private let content = NSView()
    private let findBar = FindBar(frame: .zero)
    private let emptyLabel = NSTextField(labelWithString: "")
    private lazy var tree = SplitTreeView { [unowned self] spec in self.view(for: spec) }
    /// Native split: glass sidebar (projects) | terminals. AppKit owns the
    /// materials, divider dragging and the collapse animations.
    private let split = NSSplitViewController()
    private var sidebarItem: NSSplitViewItem!
    private var collapseObservation: NSKeyValueObservation?
    private let mainPane = NSView()   // the terminals' split item, toolbar strip included
    private weak var scratchItem: NSToolbarItem?   // badged with the open scratch tabs
    private var speakingPane: PaneID?   // whose header shows Read Aloud's progress / stop
    private static let readAloudSpeeds: [Double] = [1, 1.25, 1.5, 1.75, 2]
    private var speechLookup = 0   // bumped per Read Aloud press: a transcript read that a later press overtook is dropped

    init(store: Store, runtime: Runtime) {
        self.store = store
        self.runtime = runtime
        self.theme = Theme.named(store.layout.theme)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.appearance = theme.appearance
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        runtime.delegate = self
        buildLayout()
        let toolbar = NSToolbar(identifier: "main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true   // the theme background shows under the toolbar, not the toolbar's grey
        window.center()
        window.setFrameAutosaveName("Main")
        wireCallbacks()
        paintTheme()
        restore()
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp, .rightMouseDown]) { [weak self] event in
            nonisolated(unsafe) let event = event
            let swallow = MainActor.assumeIsolated {
                // A tab's menu: the toolbar takes a right-click before its views do (and shows its own Icon/Text menu).
                if event.type == .rightMouseDown { return self?.tabMenu(event) ?? false }
                guard event.buttonNumber == 3 || event.buttonNumber == 4, event.window === self?.window else { return false }
                if event.type == .otherMouseDown { if event.buttonNumber == 3 { self?.goBack(nil) } else { self?.goForward(nil) } }
                return true
            }
            return swallow ? nil : event
        }
        Speaker.shared.onChange = { [weak self] in self?.speechChanged($0) }
        Speaker.shared.rate = Float(store.layout.readAloudSpeed ?? 1)
        Speaker.shared.pitch = Float(store.layout.readAloudPitch ?? 1)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Layout

    private func buildLayout() {
        func controller(_ v: NSView) -> NSViewController { let c = NSViewController(); c.view = v; return c }

        let main = mainPane
        main.wantsLayer = true
        main.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: main, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitTabBar() }
        }
        for v in [content, findBar, emptyLabel] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        main.addSubview(content)
        content.wantsLayer = true
        tree.frame = content.bounds
        tree.autoresizingMask = [.width, .height]
        content.addSubview(tree)
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        content.addSubview(emptyLabel)
        findBar.isHidden = true
        content.addSubview(findBar)


        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: main.safeAreaLayoutGuide.topAnchor),   // below the toolbar
            content.leadingAnchor.constraint(equalTo: main.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: main.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            findBar.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            findBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
        ])

        sidebarItem = NSSplitViewItem(sidebarWithViewController: controller(sidebar))
        sidebarItem.minimumThickness = 240 + WorkspaceRail.width
        sidebarItem.maximumThickness = 360 + WorkspaceRail.width
        sidebarItem.isCollapsed = !store.layout.sidebarVisible
        let mainItem = NSSplitViewItem(viewController: controller(main))
        mainItem.minimumThickness = 300
        for item in [sidebarItem!, mainItem] { split.addSplitViewItem(item) }
        split.splitView.autosaveName = "Workbench.split"   // divider positions survive relaunch
        window?.contentViewController = split
        // Collapsing from the toolbar button bypasses our actions; persist whatever AppKit did.
        collapseObservation = sidebarItem.observe(\.isCollapsed) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.updateWindowTitle()
                guard let self, self.store.layout.sidebarVisible == self.sidebarItem.isCollapsed else { return }
                self.store.layout.sidebarVisible = !self.sidebarItem.isCollapsed
                self.store.changed()
            }
        }
    }

    private func wireCallbacks() {
        sidebar.onSelect = { [unowned self] i in project(atRow: i).map(selectProject) }
        sidebar.onRemove = { [unowned self] i in project(atRow: i).map(removeProject) }
        sidebar.onShowHidden = { [unowned self] on in setShowHidden(on) }
        sidebar.onToggleHidden = { [unowned self] i in toggleHidden(row: i) }
        sidebar.onDashboard = { [unowned self] i in project(atRow: i).map(askDashboard) }
        for bar in [tabBar, parkedBar] {
            // A bar's position → the tab's index in the project (each bar shows only its own group).
            let at = { [unowned self, unowned bar] (i: Int) -> Int in let g = tabGroup(parked: bar.parked); return g.indices.contains(i) ? g[i] : -1 }
            bar.onSelect = { [unowned self] in selectTab(at($0)) }
            bar.onClose = { [unowned self] in closeTab(at: at($0)) }
            bar.onRename = { [unowned self] in renameTab(at($0), $1) }
            bar.onMove = { [unowned self] in moveTab(at($0), at($1)) }
            bar.onWindowChange = { [weak self] in self?.fitTabBar() }
        }
        tabBar.onNew = { [unowned self] in newTab(nil) }
        sidebar.onRename = { [unowned self] i, name in renameProject(project(atRow: i) ?? -1, name) }
        sidebar.onMove = { [unowned self] from, to in moveProject(from, to) }
        sidebar.onMoveToWorkspace = { [unowned self] row, w in project(atRow: row).map { moveProject($0, toWorkspace: w) } }
        sidebar.rail.onSelect = { [unowned self] i in selectWorkspace(i) }
        sidebar.rail.onNew = { [unowned self] in newWorkspace() }
        sidebar.rail.onRename = { [unowned self] i in renameWorkspace(i) }
        sidebar.rail.onChooseEmoji = { [unowned self] i in chooseWorkspaceEmoji(i) }
        sidebar.rail.onChooseImage = { [unowned self] i in chooseWorkspaceImage(i) }
        sidebar.rail.onChooseColor = { [unowned self] i, c in
            guard store.layout.workspaces?.indices.contains(i) == true else { return }
            store.layout.workspaces?[i].color = c
            store.changed()
            render()
        }
        sidebar.rail.onClearIcon = { [unowned self] i in setWorkspaceIcon(i, image: nil, emoji: nil) }
        sidebar.rail.onDelete = { [unowned self] i in deleteWorkspace(i) }
        tree.onRatiosChanged = { [unowned self] newRoot in
            mutateActiveTab { $0.root = $0.root.withRatios(from: newRoot) }
        }
        tree.onMove = { [unowned self] id, target, edge in
            mutateActiveTab { $0.root = $0.root.moving(id, to: target, edge); $0.focused = id }
            render()
        }
        tree.onHeaderClick = { [unowned self] id in focus(id) }
        tree.onSpeak = { [unowned self] id in
            if Speaker.shared.state != .idle && speakingPane == id { stopReading() } else { readAloud(pane: id) }
        }
        tree.onSpeed = { [unowned self] in
            let all = Self.readAloudSpeeds, i = all.firstIndex(of: store.layout.readAloudSpeed ?? 1) ?? 0
            applyReadAloudSpeed(all[(i + 1) % all.count])
        }
        findBar.onChange = { [unowned self] text in
            if transcript != nil { scheduleTranscriptSearch() } else { findSurface?.perform("search:\(text)") }
        }
        findBar.onNext = { [unowned self] in findNext(nil) }
        findBar.onPrevious = { [unowned self] in findPrevious(nil) }
        findBar.onClose = { [unowned self] in closeFind() }
    }

    // MARK: - Model access

    /// The sidebar lists either the active or the hidden projects; its rows map to project indices through this.
    private var showingHidden: Bool { store.layout.showHidden ?? false }
    private var visibleProjects: [Int] {
        visibleProjectIndices(store.layout.projects, hidden: showingHidden, workspace: store.layout.activeWorkspace)
    }
    private var workspaces: [Workspace] { store.layout.workspaces ?? [] }
    private func project(atRow r: Int) -> Int? { let v = visibleProjects; return v.indices.contains(r) ? v[r] : nil }

    private var activeProjectIndex: Int? {
        store.layout.projects.indices.contains(store.layout.activeProject) ? store.layout.activeProject : nil
    }

    private var activeTab: Tab? {
        guard let p = activeProjectIndex else { return nil }
        let project = store.layout.projects[p]
        return project.tabs.indices.contains(project.activeTab) ? project.tabs[project.activeTab] : nil
    }

    private var focusedPane: PaneID? { activeTab.flatMap { $0.focused ?? $0.root.leaves.first?.id } }

    private func mutateActiveTab(_ f: (inout Tab) -> Void) {
        guard let p = activeProjectIndex else { return }
        let t = store.layout.projects[p].activeTab
        guard store.layout.projects[p].tabs.indices.contains(t) else { return }
        f(&store.layout.projects[p].tabs[t])
        store.changed()
    }

    private func locate(_ id: PaneID) -> (project: Int, tab: Int)? {
        for (p, project) in store.layout.projects.enumerated() {
            if let t = project.tabs.firstIndex(where: { $0.root.contains(id) }) { return (p, t) }
        }
        return nil
    }

    private func spec(_ id: PaneID) -> PaneSpec? {
        guard let (p, t) = locate(id) else { return nil }
        return store.layout.projects[p].tabs[t].root.leaves.first { $0.id == id }
    }

    private func mutatePane(_ id: PaneID, _ f: (inout PaneSpec) -> Void) {
        guard let (p, t) = locate(id) else { return }
        let root = store.layout.projects[p].tabs[t].root.updating(id, f)
        guard root != store.layout.projects[p].tabs[t].root else { return }
        store.layout.projects[p].tabs[t].root = root
        store.changed()
    }

    // MARK: - Views

    func surfaceView(for id: PaneID) -> SurfaceView? { views[id] as? SurfaceView }

    private func view(for spec: PaneSpec) -> NSView {
        if let v = views[spec.id] { return v }
        let v: NSView
        switch spec.kind {
        case let .terminal(cwd, launch):
            if !FileManager.default.fileExists(atPath: Session.path(spec.id)) { store.flush() }   // layout.json lists a host before it exists: a crash must not orphan it
            let s = SurfaceView(app: runtime.app, id: spec.id, cwd: cwd,
                                initialInput: launch.map { $0.command + "\n" },
                                env: env(for: spec.id), scrollbackLimit: launch?.scrollbackLimit,
                                initialSize: paneSize(spec.id))
            s.onFocus = { [unowned self] id in paneFocused(id) }
            s.onKey = { [unowned self] id in paneKeyDown(id) }
            s.contextMenu = { [unowned self] id in paneMenu(id) }
            s.onPathClick = { [unowned self] id in clickedPath(nil, from: id).map { open(URL(fileURLWithPath: $0)) } }
            if s.reattached {
                // shortcut: a fixed window, not the replay's end (its events reach us via an app tick and another hop); the replay is ≤ 1 MB
                replaying.insert(spec.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, id = spec.id] in MainActor.assumeIsolated { _ = self?.replaying.remove(id) } }
            }
            v = s
        case let .file(path):
            let m = FilePaneView(id: spec.id, path: path, theme: theme)
            m.onReadAloud = { [unowned self, id = spec.id] text in speakSelection(text, pane: id) }
            m.onOpenLink = { [unowned self] url in open(url) }
            m.onFocus = { [unowned self] id in paneFocused(id) }
            v = m
        case let .web(url):
            let w = WebPaneView(id: spec.id, url: url, background: theme.color("background"))
            w.onFocus = { [unowned self] id in paneFocused(id) }
            w.onTitle = { [unowned self] in setNeedsChrome() }
            w.serverLog = { [unowned self, id = spec.id] in
                locate(id).flatMap { store.layout.projects[$0.project] }.flatMap { $0.dashboard == url ? services.retry($0.id) : nil }
            }
            v = w
        }
        views[spec.id] = v
        return v
    }

    /// The size the pane will have once its tab is shown, for a new surface to start at; nil before the window has a layout.
    private func paneSize(_ id: PaneID) -> CGSize? {
        guard let (p, t) = locate(id), content.bounds.width > 0, content.bounds.height > 0 else { return nil }
        return store.layout.projects[p].tabs[t].root.paneSizes(in: content.bounds.size)[id]
    }

    private func env(for id: PaneID) -> [String: String] {
        let bin = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/pane").path
        return [
            "PANE_ID": id.uuidString,
            "PANE_SOCK": Store.directory.appendingPathComponent("pane.sock").path,
            "PANE_BIN": bin,
            "PANE_CLAUDE_SETTINGS": Bundle.main.resourceURL?.appendingPathComponent("claude-hooks.json").path ?? "",
        ]
    }

    /// Only panes with an agent to resume, or a session still running (it survived a crash or Restart), start at
    /// launch (unrealized, 2 per runloop turn: each forks a login shell or reattaches). Plain shells and markdown panes
    /// are created when first shown, by render(). Every running session thus has a view, so closing or quitting ends it.
    private func restore() {
        render()
        let active = Set(activeTab?.root.leaves.map(\.id) ?? [])
        var pending = store.layout.projects.flatMap { $0.tabs.flatMap { $0.root.leaves } }.filter {
            guard case .terminal(_, let launch) = $0.kind, !active.contains($0.id) else { return false }
            return launch != nil || FileManager.default.fileExists(atPath: Session.path($0.id))
        }.map(\.id)
        func step() {
            // Re-resolve each batch: a pane may have been closed, or shown and created by render(), since launch.
            for id in pending.prefix(2) { createHidden(id) }
            pending.removeFirst(min(2, pending.count))
            if !pending.isEmpty { DispatchQueue.main.async { MainActor.assumeIsolated { step() } } }
        }
        if !pending.isEmpty { DispatchQueue.main.async { MainActor.assumeIsolated { step() } } }
    }

    /// The pane's host was killed: a new session in the same pane reruns its saved command (an agent resumes), so the
    /// tab survives. Killed again within 30 s: the pane stays as it was, with a note, instead of restarting in a loop.
    private func restartLost(_ id: PaneID) {
        guard let old = views[id] as? SurfaceView, spec(id) != nil else { return }
        let focus = keyboardInPanes || findPane == id   // the find bar of this pane counts as in it: destroy() closes it
        if let last = lostAt[id], Date().timeIntervalSince(last) < 30 {
            return old.show("\r\n[Workbench: this terminal's session was killed]\r\n")
        }
        lostAt[id] = Date()
        NSLog("Workbench: session for pane \(id) was killed; restarting it")
        destroy(id)
        createHidden(id)
        if activeTab?.root.contains(id) == true { tree.clear() }   // re-place the new view
        render(focus: focus)
    }
    private var lostAt: [PaneID: Date] = [:]

    /// The pane's saved command was killed (its shell lives on): reset the modes it left on and type it again (an agent
    /// resume with a note). Killed again within 30 s: a note instead, so a kill loop does not respawn forever.
    private func rerunKilled(_ id: PaneID, exitCode: Int) -> Bool {
        guard case let .terminal(_, launch?)? = spec(id)?.kind, let view = views[id] as? SurfaceView,
              let line = killedCommandRerun(command: launch.command, exitCode: exitCode) else { return false }
        if let last = killedAt[id], Date().timeIntervalSince(last) < 30 {
            view.show(agentModesReset + "\r\n[Workbench: killed again; not restarting. Command: \(launch.command)]\r\n")
            return false
        }
        killedAt[id] = Date()
        NSLog("Workbench: command in pane \(id) died (exit \(exitCode)); running it again")
        view.show(agentModesReset + "\r\n[Workbench: this pane's command was killed; running it again]\r\n")
        view.type(line)
        return true
    }
    private var killedAt: [PaneID: Date] = [:]


    /// A pane outside the visible tab, started without a renderer; no-op if it already exists or is gone.
    private func createHidden(_ id: PaneID) {
        guard views[id] == nil, let spec = spec(id) else { return }
        (view(for: spec) as? SurfaceView)?.setVisible(false)
    }

    private struct Location: Equatable { var workspace: UUID?; var project: UUID?; var tab: UUID? }
    private var history: [Location] = []
    private var historyIndex = -1
    private var navigating = false
    private var mouseMonitor: Any?

    private var currentLocation: Location {
        var tabID: UUID?
        if let p = activeProjectIndex {
            let pr = store.layout.projects[p]
            if pr.tabs.indices.contains(pr.activeTab) { tabID = pr.tabs[pr.activeTab].id }
        }
        return Location(workspace: store.layout.activeWorkspace, project: activeProjectIndex.map { store.layout.projects[$0].id }, tab: tabID)
    }

    private func recordLocation() {
        guard !navigating else { return }
        let loc = currentLocation
        if history.indices.contains(historyIndex) && history[historyIndex] == loc { return }
        if historyIndex + 1 < history.count { history.removeSubrange((historyIndex + 1)...) }
        history.append(loc)
        if history.count > 100 { history.removeFirst() }
        historyIndex = history.count - 1
    }

    private func resolve(_ l: Location) -> Location? {
        if let id = l.project, let pr = store.layout.projects.first(where: { $0.id == id }) {
            return Location(workspace: pr.workspace, project: id, tab: pr.tabs.contains { $0.id == l.tab } ? l.tab : nil)
        }
        if let w = l.workspace, workspaces.contains(where: { $0.id == w }) { return Location(workspace: w, project: nil, tab: nil) }
        return nil
    }

    private func go(_ l: Location) {
        if let id = l.project, let p = store.layout.projects.firstIndex(where: { $0.id == id }) {
            activate(p)
            if let t = store.layout.projects[p].tabs.firstIndex(where: { $0.id == l.tab }) { store.layout.projects[p].activeTab = t }
        } else {
            store.layout.activeWorkspace = l.workspace
            store.layout.showHidden = nil
            selectVisible(near: 0)
        }
        store.changed()
        navigating = true; render(); navigating = false
    }

    private func step(_ d: Int) {
        var i = historyIndex + d
        while history.indices.contains(i) {
            if let r = resolve(history[i]), r != currentLocation { historyIndex = i; go(r); return }
            i += d
        }
        NSSound.beep()
    }

    @objc func goBack(_ sender: Any?) { step(-1) }
    @objc func goForward(_ sender: Any?) { step(1) }

    /// Keyboard focus is in a pane, or nowhere. Renders that no keypress asked for (a shell exiting elsewhere, a killed host,
    /// an agent's `pane open`) refocus a terminal only then, not out of a TODO row, the find bar or the file tree.
    private var keyboardInPanes: Bool {
        guard let v = window?.firstResponder as? NSView else { return true }
        return v.isDescendant(of: tree)
    }

    /// `focus` false: the keyboard stays where it is (a pane opened beside the one you are typing in).
    private func render(focus: Bool = true) {
        services.sync(Services.wanted(store.layout))   // a dashboard opened or closed: its server follows
        if let f = findPane, !(activeTab?.root.contains(f) ?? false) { closeFind(refocus: false) }
        var rebuilt = false
        if let tab = activeTab {
            tree.isHidden = false
            emptyLabel.isHidden = true
            rebuilt = tree.render(tab.root, dividerColor: theme.color("border"))
        } else {
            tree.isHidden = true
            tree.clear()
            emptyLabel.isHidden = false
            emptyLabel.stringValue = activeProjectIndex == nil ? "⇧⌘O  Add Project" : "⌘T  New Terminal"
        }
        syncVisibility(refresh: rebuilt)
        // First: the focus change queues a chrome pass (paneFocused), which this synchronous one then absorbs.
        if focus, !InlineRename.isEditing, let id = focusedPane, let v = views[id] { window?.makeFirstResponder(v) }
        updateChrome()
        recordLocation()
    }

    /// `refresh`: the split hierarchy was rebuilt, so re-parented surfaces must redraw (else they show blank).
    /// Surfaces that just became visible already refreshed in setVisible.
    private func syncVisibility(refresh: Bool = false) {
        let windowVisible = window?.occlusionState.contains(.visible) ?? false
        let shown = windowVisible ? Set(activeTab?.root.leaves.map(\.id) ?? []) : []
        for (id, v) in views {
            guard let s = v as? SurfaceView else { continue }
            if !s.setVisible(shown.contains(id)), refresh, shown.contains(id) { s.refresh() }
        }
    }

    /// nil = rename cancelled; empty = back to the folder name.
    private func renameProject(_ i: Int, _ name: String?) {
        if let name, store.layout.projects.indices.contains(i) {
            let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
            store.layout.projects[i].name = n.isEmpty ? URL(fileURLWithPath: store.layout.projects[i].path).lastPathComponent : n
            store.changed()
        }
        render()   // also hands keyboard focus back to the terminal
    }

    /// nil = rename cancelled; empty = back to the terminal's own title.
    private func renameTab(_ i: Int, _ name: String?) {
        if let name, let p = activeProjectIndex, store.layout.projects[p].tabs.indices.contains(i) {
            let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
            store.layout.projects[p].tabs[i].customTitle = n.isEmpty ? nil : n
            store.changed()
        }
        render()
    }

    private func updateWindowTitle() {
        guard let window else { return }
        let project = activeProjectIndex.map { store.layout.projects[$0] }
        window.title = project?.name ?? ""
        window.toolbar?.items.first { $0.itemIdentifier == .dashboard }?.isHidden = project?.dashboard == nil
        fitTabBar()
    }

    /// The tab bar may run from where the toolbar put it to the end of the terminals' column; past that its tabs scroll.
    private func fitTabBar() {
        guard tabBar.window === window else { tabBar.maxWidth = TabBarView.startWidth; return }   // overflowed: come back, then measure (onWindowChange)
        // The toolbar slot's leading edge, not the bar's: a bar wider than its stale slot is centered on it, left of it.
        guard let slot = tabBar.superview else { return }
        let start = slot.convert(NSPoint.zero, to: nil).x
        tabBar.leadingInset = max(0, mainPane.convert(NSPoint.zero, to: nil).x + SplitTreeView.headerPillInset - start)
        let end = mainPane.convert(NSPoint(x: mainPane.bounds.maxX, y: 0), to: nil).x
        // shortcut: the dashboard button has no view to measure; 56 = its glass circle plus toolbar spacing. Measure it if that changes.
        let dashboard = tabBar.window?.toolbar?.items.first { $0.itemIdentifier == .dashboard }?.isHidden == false ? 56.0 : 0
        // Too narrow for both groups side by side: the side tabs move into the main bar's All Tabs menu until there is room.
        let room = max(0, end - start - dashboard - 24)
        if let p = activeProjectIndex {
            let tabs = store.layout.projects[p].tabs
            let side = tabs.filter { $0.parked == true }.map(title(of:)), main = tabs.filter { $0.parked != true }.map(title(of:))
            let merged = !side.isEmpty && tabBar.naturalWidth(titles: main) + parkedBar.naturalWidth(titles: side) + 16 > room
            if merged != tabsMerged { tabsMerged = merged; setNeedsChrome() }
        }
        var parked: CGFloat = 0
        if parkedItem?.isHidden == false, !tabsMerged {
            parkedBar.maxWidth = max(0, (end - start - dashboard) * 0.4)
            parked = parkedBar.intrinsicContentSize.width + 16
        }
        tabBar.maxWidth = max(0, room - parked)
    }

    private var chromePending = false

    /// Coalesce event-driven chrome rebuilds: one per main run-loop turn. A synchronous updateChrome() absorbs a queued one.
    private func setNeedsChrome() {
        guard !chromePending else { return }
        chromePending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.chromePending else { return }
                self.updateChrome()
            }
        }
    }

    private func updateChrome() {
        chromePending = false
        updateWindowTitle()
        let projects = store.layout.projects
        let visible = visibleProjects
        sidebar.update(rows: visible.map { projects[$0] }.map { p in
            let items = tabItems(p)
            return SidebarRow(id: p.id, name: p.name, path: p.path, status: items.map(\.status).max() ?? .idle,
                              tabCount: items.count)
        }, selected: visible.firstIndex(of: store.layout.activeProject) ?? -1,
           hiddenCount: projects.count { $0.workspace == store.layout.activeWorkspace && $0.hidden == true },
           showingHidden: showingHidden, theme: theme)
        sidebar.updateWorkspaces(workspaces.map { w in
            WorkspaceItem(id: w.id, name: w.name, image: w.image.map { Store.workspaceImages.appendingPathComponent($0).path },
                          emoji: w.emoji, color: w.color,
                          status: projects.filter { $0.workspace == w.id }.flatMap { tabItems($0).map(\.status) }.max() ?? .idle)
        }, selected: workspaces.firstIndex { $0.id == store.layout.activeWorkspace } ?? -1, theme: theme)
        let scratchTabs = scratchProjectIndices(projects).reduce(0) { $0 + projects[$1].tabs.count }
        scratchItem?.badge = scratchTabs > 0 ? .count(scratchTabs) : nil
        if let p = activeProjectIndex {
            let project = projects[p]
            let items = tabItems(project)
            let main = tabGroup(parked: false), side = tabGroup(parked: true)
            let shown = main.filter { project.tabs[$0].parked != true }   // merged: the side tabs follow, in the All Tabs menu only
            tabBar.update(items: shown.map { items[$0] }, extra: main.dropFirst(shown.count).map { items[$0] },
                          selected: main.firstIndex(of: project.activeTab) ?? -1, theme: theme)
            parkedBar.update(items: side.map { items[$0] }, selected: side.firstIndex(of: project.activeTab) ?? -1, theme: theme)
            parkedItem?.isHidden = side.isEmpty
            fitTabBar()
            let speechState = Speaker.shared.state, speaking = speakingPane
            tree.updateHeaders(focused: focusedPane, theme: theme, status: { [status] in status[$0] ?? .idle }, speech: { id in
                guard case .terminal? = spec(id)?.kind else { return nil }
                guard id == speaking, speechState != .idle else { return "speaker.wave.2" }
                return speechState == .loading ? "ellipsis" : "stop.fill"
            }, speed: String(format: "%g×", store.layout.readAloudSpeed ?? 1)) { [titles] id in
                if let t = titles[id] { return t }
                switch spec(id)?.kind {
                case let .file(path)?: return (path as NSString).lastPathComponent
                case .web?: return (views[id] as? WebPaneView)?.title ?? ""
                case let .terminal(cwd, _)?: return Self.folderTitle(cwd)
                case nil: return ""
                }
            }
        } else {
            tabBar.update(items: [], selected: 0, theme: theme)
            parkedItem?.isHidden = true
        }
        let badge = status.values.filter { $0 == .done || $0 == .attention }.count
        let label = badge > 0 ? "\(badge)" : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
        if status.values.contains(.busy) {
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep, reason: "Agents running")
            }
        } else if let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    /// A project's tabs as the tab bar and the sidebar show them: title, and the busiest status among their panes.
    private func tabItems(_ p: Project) -> [TabItem] {
        p.tabs.map { TabItem(title: title(of: $0), status: $0.root.leaves.map { status[$0.id] ?? .idle }.max() ?? .idle, id: $0.id) }
    }

    /// The active project's tab indices in the main bar or the parked one, in order. Merged (too narrow for the side
    /// group): the main bar's group is its own tabs, then the side tabs, which it lists only in its All Tabs menu.
    private func tabGroup(parked: Bool) -> [Int] {
        guard let p = activeProjectIndex else { return [] }
        let tabs = store.layout.projects[p].tabs
        let main = tabs.indices.filter { tabs[$0].parked != true }, side = tabs.indices.filter { tabs[$0].parked == true }
        return tabsMerged ? (parked ? [] : main + side) : parked ? side : main
    }

    private func tabMenu(_ event: NSEvent) -> Bool {
        guard event.window === window else { return false }
        for bar in [tabBar, parkedBar] {
            guard let (i, view) = bar.tab(at: event.locationInWindow) else { continue }
            let g = tabGroup(parked: bar.parked)
            guard g.indices.contains(i), let menu = tabMenu(g[i]) else { return false }
            NSMenu.popUpContextMenu(menu, with: event, for: view)
            return true
        }
        return false
    }

    private func tabMenu(_ t: Int) -> NSMenu? {
        guard let p = activeProjectIndex, store.layout.projects[p].tabs.indices.contains(t) else { return nil }
        let tab = store.layout.projects[p].tabs[t]
        let menu = NSMenu()
        let item = NSMenuItem(title: tab.parked == true ? "Move to Main Tabs" : "Move to Side Tabs", action: #selector(toggleParked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = tab.id
        menu.addItem(item)
        return menu
    }

    @objc private func toggleParked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let p = activeProjectIndex,
              let t = store.layout.projects[p].tabs.firstIndex(where: { $0.id == id }) else { return }
        store.layout.projects[p].tabs[t].parked = store.layout.projects[p].tabs[t].parked == true ? nil : true
        store.changed()
        render()
    }

    private func title(of tab: Tab) -> String {
        tab.customTitle ?? (tab.focused ?? tab.root.leaves.first?.id).flatMap { titles[$0] } ?? tab.title
    }

    func applyJira(_ j: JiraLinks) { store.layout.jira = j; store.changed(); runtime.reload(overrides: Self.overrides(theme, jira: j)) }

    func applyTheme(_ id: String) {
        store.layout.theme = id
        store.changed()
        theme = Theme.named(id)
        runtime.reload(overrides: Self.overrides(theme, jira: store.layout.jira))
        paintTheme()
        render()
        NotificationCenter.default.post(name: .themeChanged, object: nil)
    }

    private func paintTheme() {
        window?.appearance = theme.appearance
        window?.backgroundColor = theme.color("background")
        content.layer?.backgroundColor = theme.color("background").cgColor
        mainPane.layer?.backgroundColor = theme.color("background").cgColor   // under the toolbar too, or it shows the toolbar's own grey
        for v in views.values { (v as? FilePaneView)?.apply(theme: theme) }
        findBar.apply(theme: theme)
    }

    // MARK: - Focus & status

    private func paneFocused(_ id: PaneID) {
        if let f = findPane, f != id, transcript != nil || findResolving { closeFind(refocus: false) }   // agent find pages one pane
        if let (p, t) = locate(id), store.layout.projects[p].tabs[t].focused != id {
            store.layout.projects[p].tabs[t].focused = id
            store.changed()
        }
        if let s = status[id], s == .done || s == .attention { status[id] = .idle }
        setNeedsChrome()
    }

    func focusPane(_ id: PaneID) {
        guard let (p, t) = locate(id) else { return }
        activate(p)
        store.layout.projects[p].activeTab = t
        store.layout.projects[p].tabs[t].focused = id
        store.changed()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        render()
    }

    /// Claude keeps its progress report up while it waits on a question or plan approval (the bell marked it
    /// attention); a key typed into it then is the answer, and the turn carries on.
    private func paneKeyDown(_ id: PaneID) {
        if progressing.contains(id), status[id] != .busy { setStatus(id, .busy) }
    }

    private func isWatched(_ id: PaneID) -> Bool {
        NSApp.isActive && (window?.occlusionState.contains(.visible) ?? false)
            && (activeTab?.root.contains(id) ?? false) && focusedPane == id
    }

    private func setStatus(_ id: PaneID, _ new: PaneStatus, title: String? = nil, body: String? = nil, settled: Bool = false) {
        guard locate(id) != nil else { return }   // late event from a closed pane
        // A replayed turn already ended (or the pane was seen) before the restart: only "still busy" carries over.
        if replaying.contains(id) {
            background.remove(id)
            let restored: PaneStatus = new == .busy ? .busy : .idle
            if status[id] != restored { status[id] = restored; setNeedsChrome() }
            return
        }
        let old = status[id] ?? .idle
        // A turn that ends with background subagents or shells still running is not done: hold busy until they finish.
        if new == .done, old == .busy, !settled {
            if background.insert(id).inserted { pollBackground(now: true) }
            return
        }
        if new != .done { background.remove(id) }
        if new == .busy, old != .busy { scheduleCapture() }   // a turn started: record its resume command now, not only at quit
        let watched = isWatched(id)
        status[id] = (watched && (new == .done || new == .attention)) ? .idle : new
        if !watched, new != old, new == .done || new == .attention {
            notify(id, title: title, body: body ?? (new == .done ? "Finished" : "Needs your input"))
        }
        setNeedsChrome()
    }

    /// Check the held panes off main (now, then every 5 s while any are held); release each whose background work finished.
    private func pollBackground(now: Bool = false) {
        guard !backgroundPoll else { return }
        backgroundPoll = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (now ? 0 : 5)) { [ids = background] in
            let running = Agents.backgroundWork(for: ids)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.backgroundPoll = false
                    for id in self.background.subtracting(running) where ids.contains(id) {
                        self.background.remove(id)
                        if self.status[id] == .busy { self.setStatus(id, .done, settled: true) }
                    }
                    if !self.background.isEmpty { self.pollBackground() }
                }
            }
        }
    }

    private func notify(_ id: PaneID, title: String?, body: String) {
        guard let (p, _) = locate(id) else { return }
        let c = UNMutableNotificationContent()
        c.title = title ?? store.layout.projects[p].name
        c.subtitle = titles[id] ?? ""
        c.body = body
        c.sound = .default
        c.userInfo = ["pane": id.uuidString]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id.uuidString, content: c, trigger: nil))
    }

    // MARK: - RuntimeDelegate

    func runtime(_ runtime: Runtime, pane id: PaneID, event: PaneEvent) {
        guard views[id] != nil else { return }   // queued before the pane closed
        switch event {
        case let .title(raw):
            // Agents animate a spinner glyph at the front of their title (Claude Code: ⠋⠙⠹…, ✳ when idle).
            // The status dot already shows busy/idle, so drop it; that also stops a chrome redraw per frame.
            // A spinner means the agent is mid-turn: that drives the status dot for agents started any way,
            // not only through hooked launchers. Spinner gone means the turn ended.
            let spinning = Self.isSpinning(raw)
            let t = Self.displayTitle(raw)
            let titleChanged = titles[id] != t
            titles[id] = t
            // One chrome update per event: setStatus does it when the state flips.
            if spinning, status[id] != .busy || background.contains(id) { setStatus(id, .busy) }
            else if !spinning, status[id] == .busy, !progressing.contains(id) { setStatus(id, .done) }
            else if titleChanged { setNeedsChrome() }
        case let .pwd(path):
            mutatePane(id) { spec in
                if case let .terminal(_, launch) = spec.kind { spec.kind = .terminal(cwd: path, launch: launch) }
            }
        case .bell:
            setStatus(id, .attention, body: "Bell")
        case let .notification(title, body):
            setStatus(id, .attention, title: title.isEmpty ? nil : title, body: body)
        case let .progress(active):
            if active { progressing.insert(id) } else { progressing.remove(id) }
            if active, status[id] != .busy || background.contains(id) { setStatus(id, .busy) }   // a turn started: it, not the hold, decides when it ends
            else if !active, status[id] == .busy { setStatus(id, .done) }
        case let .commandFinished(code, ns):
            progressing.remove(id)
            if replaying.contains(id) { break }   // replayed history, handled when it happened: acting again reruns a killed command or drops the saved launch of one still running
            if rerunKilled(id, exitCode: code) { break }   // its saved launch stays: the command is back in a moment
            if ns > 5_000_000_000 {
                setStatus(id, .done, body: "Command finished")
            } else if status[id] == .busy {
                setStatus(id, .idle)   // agent exited without a Stop hook
            }
            agentSeen.insert(id)   // its command ended, so an agent started in it is gone
            scheduleCapture()   // a command ended: maybe an agent exited (its count leaves the sidebar)
        case let .openURL(url):
            openURL(url, from: id)
        case let .closeRequested(alive):
            closePane(id, confirm: alive, focus: keyboardInPanes || findPane == id)   // find bar of this pane: destroy() closes it
        case .sessionLost:
            restartLost(id)
        case .startSearch, .endSearch, .searchTotal, .searchSelected:
            if transcript == nil { terminalSearchEvent(id, event) }
        }
    }

    private func terminalSearchEvent(_ id: PaneID, _ event: PaneEvent) {
        switch event {
        case let .startSearch(needle):
            if let old = findPane, old != id { surfaceView(for: old)?.perform("end_search") }
            findPane = id
            searchCounts = (-1, -1)
            findBar.isHidden = false
            findBar.setCounts(total: -1, selected: -1)
            findBar.show(needle: needle)
        case .endSearch:
            if findPane == id { hideFind() }
        case let .searchTotal(n):
            searchCounts.total = n
            findBar.setCounts(total: searchCounts.total, selected: searchCounts.selected)
        case let .searchSelected(n):
            searchCounts.selected = n
            findBar.setCounts(total: searchCounts.total, selected: searchCounts.selected)
        default:
            break
        }
    }

    private var findSurface: SurfaceView? { findPane.flatMap { surfaceView(for: $0) } }

    /// Closes the find bar (and the transcript list, restoring the sidebar); focus goes back to the terminal (`refocus`).
    private func hideFind(refocus: Bool = true) {
        let v = findSurface
        endTranscript()
        findBar.isHidden = true
        findPane = nil
        findResolving = false
        if refocus, let v { window?.makeFirstResponder(v) }
    }

    /// The user ended the search: also ends libghostty's.
    private func closeFind(refocus: Bool = true) {
        if transcript == nil { findSurface?.perform("end_search") }
        hideFind(refocus: refocus)
    }

    /// Find is on an agent pane: page its own view to matches until the search ends.
    private func beginTranscriptFind(_ id: PaneID, _ url: URL) {
        transcript = url
        transcriptTotal = -1
        findBar.isHidden = false
        findBar.setCounts(total: -1, selected: -1)
        findBar.show(needle: "")
    }

    private func endTranscript() {
        guard transcript != nil else { return }
        transcript = nil
        transcriptDebounce?.cancel()
        transcriptDebounce = nil
        seekWork?.cancel()
        seekWork = nil
        TranscriptSearch.cancel()
        TranscriptSearch.release()
        findSurface?.perform("end_search")
    }

    private func scheduleTranscriptSearch() {
        transcriptDebounce?.cancel()
        seekWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.runTranscriptSearch() } }
        transcriptDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// New query: count it in the transcript, then look for it from the screen shown now, upward (older).
    private func runTranscriptSearch() {
        guard let url = transcript else { return }
        transcriptDebounce?.cancel()
        transcriptDebounce = nil
        let query = findBar.text
        guard !query.isEmpty else { findSurface?.perform("end_search"); findBar.setCounts(total: -1, selected: -1); return }
        TranscriptSearch.search(url, query) { [weak self] total in
            guard let self, transcript == url, findBar.text == query else { return }
            transcriptTotal = total
            findBar.setCounts(total: transcriptTotal, selected: -1)
            if transcriptTotal > 0 { seek(up: true, skipScreen: false) } else { findSurface?.perform("end_search") }
        }
    }

    /// Case-folded with all whitespace gone: the agent hard-wraps and indents text (even mid-word in a narrow pane) that
    /// the transcript holds on one line. Looser than the query; the transcript count already confirmed it exists.
    private static func folded(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }

    /// Pages the agent's view until the query is on screen, then highlights it. `skipScreen`: the match shown now was
    /// already visited (Next / Previous), so page at least once. After a page only the lines it brought in count (a page
    /// overlaps the last screen). Stops when a page no longer changes the screen (the end) and pages back to the start.
    private func seek(up: Bool, skipScreen: Bool, last: String? = nil, pages: Int = 0) {
        seekWork?.cancel()
        guard transcript != nil, let v = findSurface, let screen = v.viewportText() else { return }
        let q = Self.folded(findBar.text)
        guard !q.isEmpty else { return }
        let seen = Set((last ?? "").split(separator: "\n", omittingEmptySubsequences: false))
        let fresh = pages == 0 ? screen : screen.split(separator: "\n", omittingEmptySubsequences: false).filter { !seen.contains($0) }.joined(separator: "\n")
        if !(skipScreen && pages == 0), Self.folded(fresh).contains(q) {
            v.perform("search:\(findBar.text)")
            return
        }
        let pageUp = "text:\\x1b[5~", pageDown = "text:\\x1b[6~"   // both agents scroll their history on these
        if screen == last || pages >= 400 {   // ponytail: 400 pages caps a runaway on a huge session
            NSSound.beep()
            // No further match: back to the last one, or (a new query only the transcript has, e.g. in a collapsed tool
            // result) to about where the search began; usually the bottom, where extra pages are harmless.
            if skipScreen { restore(up ? pageDown : pageUp, tries: pages + 3) } else { for _ in 0..<pages { v.perform(up ? pageDown : pageUp) } }
            return
        }
        v.perform(up ? pageUp : pageDown)
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.seek(up: up, skipScreen: skipScreen, last: screen, pages: pages + 1) }
        }
        seekWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)   // let the agent redraw
    }

    /// Pages back to the match the search started from: nothing matched beyond it, so the first screen showing the query
    /// again is that one (pages aren't symmetric near an end, so counting them back would overshoot).
    private func restore(_ key: String, tries: Int) {
        guard tries > 0, transcript != nil, let v = findSurface, let screen = v.viewportText() else { return }
        if Self.folded(screen).contains(Self.folded(findBar.text)) { v.perform("search:\(findBar.text)"); return }
        v.perform(key)
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.restore(key, tries: tries - 1) } }
        seekWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func stepTranscript(_ d: Int) {
        if transcriptDebounce != nil { runTranscriptSearch(); return }   // typed just now: search first
        guard transcriptTotal > 0 else { return }
        seek(up: d > 0, skipScreen: true)
    }

    private func openURL(_ url: String, from id: PaneID) {
        if let u = store.layout.jira?.url(url) { open(u); return }
        if let u = URL(string: url), u.scheme != nil { open(u); return }
        open(URL(fileURLWithPath: clickedPath(url, from: id)!))
    }

    /// The file a ⌘-click opens: Ghostty's link `text` (nil: it saw none) resolved against the pane's folder. Agents
    /// hard-wrap a long path over rows, so Ghostty may match one row's part (which can itself exist: the folder before
    /// a break after `/`) or nothing. So the word under the click is joined with the text touching it on the rows
    /// around it, and the longest join that exists wins over Ghostty's match. With no link and no such join, nothing.
    private func clickedPath(_ text: String?, from id: PaneID) -> String? {
        func resolve(_ t: String) -> String {
            let path = (t as NSString).expandingTildeInPath
            guard !path.hasPrefix("/"), let spec = spec(id), case let .terminal(cwd, _) = spec.kind else { return path }
            return URL(fileURLWithPath: cwd).appendingPathComponent(path).standardizedFileURL.path
        }
        let path = text.map(resolve)
        let joins = (views[id] as? SurfaceView)?.wordAtMouse().map { Self.rejoined($0.word, rows: $0.rows, at: $0.row) } ?? []
        return joins.lazy.map(resolve).first { FileManager.default.fileExists(atPath: $0) } ?? path
    }

    /// `word` (on row `i` of `rows`) joined over the hard line breaks around it: with the text touching it on up to 3
    /// rows above when it starts its row, and below when it ends its row; longest first, never `word` alone.
    nonisolated static func rejoined(_ word: String, rows: [String], at i: Int) -> [String] {
        guard rows.indices.contains(i), let r = rows[i].range(of: word) else { return [] }
        let edge = CharacterSet(charactersIn: "`'\"()[]{}<>,;")
        /// Each row's token at the break, nearest row first, going on only while a whole row is one token.
        func touching(_ indices: [Int], last: Bool) -> [String] {
            var out: [String] = []
            for j in indices.prefix(3) {
                let words = rows[j].split(whereSeparator: \.isWhitespace)
                guard let token = last ? words.last : words.first else { break }
                out.append(String(token))
                if words.count > 1 { break }
            }
            return out
        }
        var heads = [""], tails = [""]
        if rows[i][..<r.lowerBound].allSatisfy(\.isWhitespace) {
            for t in touching((0..<i).reversed(), last: true) { heads.append(t + heads.last!) }
        }
        if rows[i][r.upperBound...].allSatisfy(\.isWhitespace) {
            for t in touching(Array(rows.indices.dropFirst(i + 1)), last: false) { tails.append(tails.last! + t) }
        }
        var out: [String] = []
        for h in heads {
            for t in tails where !(h.isEmpty && t.isEmpty) {
                let joined = (h + word + t).trimmingCharacters(in: edge)
                out.append(joined)
                let bare = String(joined.reversed().drop { ".:".contains($0) }.reversed())   // a sentence's full stop
                if bare != joined { out.append(bare) }
            }
        }
        return out.sorted { $0.count > $1.count }
    }

    /// The one link policy for terminal ⌘-clicks and markdown links. Terminal output and documents are untrusted, so
    /// a click only opens passive files (text/source, images, PDF) and plain folders, and only follows http/https/mailto.
    /// Everything else, including scripts, .command/.terminal/.webloc files and bundles, is revealed in Finder, never run.
    /// A file the preview shows: markdown, a highlighted language, or any text type (symlinks already resolved).
    private func previewable(_ file: URL) -> Bool {
        let v = try? file.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey])
        return v?.isDirectory != true && (["md", "markdown"].contains(file.pathExtension.lowercased()) || Syntax.key(for: file.path) != nil
            || v?.contentType.map({ $0.conforms(to: .text) }) == true
            || ((v?.contentType ?? .data) == .data && Self.looksLikeText(file)))
    }

    /// Untyped files (.env, Dockerfile, LICENSE) are text when their first 4 KB hold no NUL byte. Regular files only:
    /// opening a FIFO or device would block.
    nonisolated static func looksLikeText(_ file: URL) -> Bool {
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let h = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 4096)) ?? nil
        return !(head ?? Data()).contains(0)
    }

    private func open(_ url: URL) {
        if url.isFileURL {
            let file = url.resolvingSymlinksInPath()
            if previewable(file) { return openFile(file.path) }
            let v = try? file.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isPackageKey])
            let passive = v?.contentType.map {
                ($0.conforms(to: .text) || $0.conforms(to: .image) || $0.conforms(to: .pdf))
                    && !$0.conforms(to: .script) && !$0.conforms(to: .propertyList)
            } ?? false
            if (v?.isDirectory == true && v?.isPackage != true) || (v?.isDirectory != true && passive) {
                NSWorkspace.shared.open(file)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
        } else if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        } else {
            NSSound.beep()
        }
    }

    // MARK: - Structure changes

    private func split(_ axis: Axis, kind: PaneKind, from source: PaneID? = nil, focus: Bool = true) {
        guard let base = source ?? focusedPane, let (p, t) = locate(base), let old = spec(base) else {
            newTab(kind: kind)
            return
        }
        let new = PaneSpec(id: UUID(), kind: kind)
        activate(p)
        store.layout.projects[p].activeTab = t
        var tab = store.layout.projects[p].tabs[t]
        tab.root = tab.root.replacing(base, with: .split(axis: axis, ratio: 0.5, a: .leaf(old), b: .leaf(new)))
        if focus { tab.focused = new.id }
        store.layout.projects[p].tabs[t] = tab
        store.changed()
        render(focus: focus)
    }

    private func paneMenu(_ id: PaneID) -> NSMenu? {
        guard let (p, t) = locate(id) else { return nil }
        let tabs = store.layout.projects[p].tabs
        let move = NSMenu()
        move.autoenablesItems = false   // "New Tab" is disabled by having no action
        move.addItem(.sectionHeader(title: "Move to Tab"))   // the menu is just the targets: copy/paste are ⌘C/⌘V
        for (i, tab) in tabs.enumerated() where i != t {
            let item = NSMenuItem(title: title(of: tab), action: #selector(movePaneToTab(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [id, tab.id]
            move.addItem(item)
        }
        if tabs.count > 1 { move.addItem(.separator()) }
        let new = NSMenuItem(title: "New Tab", action: tabs[t].root.leaves.count > 1 ? #selector(movePaneToTab(_:)) : nil,
                             keyEquivalent: "")
        new.target = self
        new.representedObject = [id]
        move.addItem(new)
        if let text = surfaceView(for: id)?.selectedText {
            let read = NSMenuItem(title: "Read Aloud Selection", action: #selector(readSelection(_:)), keyEquivalent: "")
            read.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: nil)
            read.target = self
            read.representedObject = [id.uuidString, text]
            move.insertItem(read, at: 0)
            move.insertItem(.separator(), at: 1)
        }
        return move
    }

    /// Moves a pane into another tab of its project (`target` nil: a new tab), split to the right of what is there.
    /// Its view and process live on in `views`; only the layout changes.
    private func movePane(_ id: PaneID, to target: UUID?) {
        guard let (p, t) = locate(id), let moved = spec(id) else { return }
        guard let rest = store.layout.projects[p].tabs[t].root.removing(id) else {
            // Sole pane: moving it to a new tab changes nothing; into another tab, its own tab goes away.
            guard target != nil else { return }
            removeTab(project: p, at: t)
            return place(moved, in: p, target)
        }
        store.layout.projects[p].tabs[t].root = rest
        if store.layout.projects[p].tabs[t].focused == id { store.layout.projects[p].tabs[t].focused = rest.leaves.first?.id }
        place(moved, in: p, target)
    }

    private func place(_ spec: PaneSpec, in p: Int, _ target: UUID?) {
        if let target, let i = store.layout.projects[p].tabs.firstIndex(where: { $0.id == target }) {
            let root = store.layout.projects[p].tabs[i].root
            store.layout.projects[p].tabs[i].root = .split(axis: .horizontal, ratio: 0.5, a: root, b: .leaf(spec))
            store.layout.projects[p].tabs[i].focused = spec.id
            store.layout.projects[p].activeTab = i
        } else {
            store.layout.projects[p].tabs.append(Tab(id: UUID(), title: Self.title(of: spec), root: .leaf(spec), focused: spec.id))
            store.layout.projects[p].activeTab = store.layout.projects[p].tabs.count - 1
        }
        activate(p)
        store.changed()
        render()
    }

    private func cwdForNewPane() -> String {
        if let id = focusedPane, let spec = spec(id), case let .terminal(cwd, _) = spec.kind { return cwd }
        guard let p = activeProjectIndex else { return NSHomeDirectory() }
        return store.layout.projects[p].path
    }

    private func newTab(kind: PaneKind? = nil) {
        guard let p = activeProjectIndex else { addProject(nil); return }
        let spec = PaneSpec(id: UUID(), kind: kind ?? .terminal(cwd: store.layout.projects[p].path, launch: nil))
        store.layout.projects[p].tabs.append(Tab(id: UUID(), title: Self.title(of: spec), root: .leaf(spec), focused: spec.id))
        store.layout.projects[p].activeTab = store.layout.projects[p].tabs.count - 1
        store.changed()
        render()
    }

    private func confirm(_ message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "Running processes will be terminated."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func needsConfirm(_ ids: [PaneID]) -> Bool {
        ids.contains { surfaceView(for: $0)?.needsConfirmQuit ?? false }
    }

    private func destroy(_ id: PaneID) {
        if let s = views[id] as? SurfaceView { s.close() }
        if let m = views[id] as? FilePaneView { m.close() }
        (views[id] as? WebPaneView)?.close()
        views[id]?.removeFromSuperview()
        views[id] = nil
        status[id] = nil
        titles[id] = nil
        progressing.remove(id)
        background.remove(id)
        agentSeen.remove(id)
        if findPane == id { hideFind(refocus: false) }
    }

    // Close paths resolve their target by id only after any confirm dialog: the modal run loop keeps
    // processing shell exits and socket commands, so indices captured before it may be stale.
    func closePane(_ id: PaneID, confirm ask: Bool = true, focus: Bool = true) {
        if ask, needsConfirm([id]), !confirm("Close this pane?") { return }
        guard let (p, t) = locate(id) else { destroy(id); return }
        destroy(id)
        if let root = store.layout.projects[p].tabs[t].root.removing(id) {
            store.layout.projects[p].tabs[t].root = root
            if store.layout.projects[p].tabs[t].focused == id {
                store.layout.projects[p].tabs[t].focused = root.leaves.first?.id
            }
        } else {
            removeTab(project: p, at: t)
        }
        store.changed()
        render(focus: focus)
    }

    private func closeTab(at index: Int) {
        guard let p = activeProjectIndex, store.layout.projects[p].tabs.indices.contains(index) else { return }
        let tabID = store.layout.projects[p].tabs[index].id
        if needsConfirm(store.layout.projects[p].tabs[index].root.leaves.map(\.id)), !confirm("Close this tab?") { return }
        guard let (p, t) = store.layout.projects.enumerated().lazy
            .compactMap({ p, project in project.tabs.firstIndex { $0.id == tabID }.map { (p, $0) } }).first else { return }
        store.layout.projects[p].tabs[t].root.leaves.map(\.id).forEach(destroy)
        removeTab(project: p, at: t)
        store.changed()
        render()
    }

    /// Removes a tab and keeps the active tab pointing at the same tab.
    private func removeTab(project p: Int, at t: Int) {
        store.layout.projects[p].tabs.remove(at: t)
        if store.layout.projects[p].scratch == true, store.layout.projects[p].tabs.isEmpty { dropProject(p); return }
        let count = store.layout.projects[p].tabs.count
        var active = store.layout.projects[p].activeTab
        if t < active { active -= 1 }
        store.layout.projects[p].activeTab = max(0, min(active, count - 1))
    }

    private func moveTab(_ from: Int, _ to: Int) {
        guard let p = activeProjectIndex else { return }
        var project = store.layout.projects[p]
        guard project.tabs.indices.contains(from), project.tabs.indices.contains(to) else { return }
        let active = project.tabs[project.activeTab].id
        project.tabs.insert(project.tabs.remove(at: from), at: to)
        project.activeTab = project.tabs.firstIndex { $0.id == active } ?? 0
        store.layout.projects[p] = project
        store.changed()
        render()
    }

    /// `from`/`to` are rows of the list being shown.
    private func moveProject(_ from: Int, _ to: Int) {
        guard let projects = reorderedProjects(store.layout.projects, map: visibleProjects, from: from, to: to) else { return }
        let active = activeProjectIndex.map { store.layout.projects[$0].id }
        store.layout.projects = projects
        store.layout.activeProject = projects.firstIndex { $0.id == active } ?? store.layout.activeProject
        store.changed()
        render()
    }

    private func selectTab(_ index: Int) {
        guard let p = activeProjectIndex, store.layout.projects[p].tabs.indices.contains(index) else { return }
        store.layout.projects[p].activeTab = index
        store.changed()
        render()
    }

    private func selectProject(_ index: Int) {
        guard store.layout.projects.indices.contains(index) else { return }
        activate(index)
        store.changed()
        render()
    }

    /// Makes `p` the active project and switches the sidebar to the workspace and list it is in.
    private func activate(_ p: Int) {
        store.layout.activeProject = p
        guard store.layout.projects[p].scratch != true else { return }   // not in either list: leave the list as is
        let home = store.layout.projects[p].workspace, id = store.layout.projects[p].id
        store.layout.activeWorkspace = home
        // `workspaces?[w]` holds write access to store.layout while its RHS runs, so the RHS must not read store.layout.
        if let w = workspaces.firstIndex(where: { $0.id == home }) { store.layout.workspaces?[w].lastProject = id }
        let hidden = store.layout.projects[p].hidden == true
        if hidden != showingHidden { store.layout.showHidden = hidden ? true : nil }
    }

    /// The Hidden/Active switch only changes the list; the active project stays until the user clicks another.
    private func setShowHidden(_ on: Bool) {
        store.layout.showHidden = on ? true : nil
        store.changed()
        render()
    }

    /// Hide Project (Active view) / Show Project (Hidden view). Terminals and agents of a hidden project keep running.
    private func toggleHidden(row: Int) {
        guard let i = project(atRow: row) else { return }
        let pos = visibleProjects.firstIndex(of: i) ?? 0
        let hiding = !showingHidden
        store.layout.projects[i].hidden = hiding ? true : nil
        if hiding, i == store.layout.activeProject { selectVisible(near: pos) }
        store.changed()
        render()
    }

    /// Selects the project now at row `pos` of the list shown (the last one if the list got shorter), or none if empty.
    private func selectVisible(near pos: Int) {
        let v = visibleProjects
        store.layout.activeProject = v.isEmpty ? -1 : v[min(pos, v.count - 1)]
    }

    private func removeProject(_ index: Int) {
        guard store.layout.projects.indices.contains(index), let window else { return }
        let project = store.layout.projects[index]
        let alert = NSAlert()
        alert.messageText = "Remove “\(project.name)”?"
        alert.informativeText = "Its tabs and terminals will be closed. The folder on disk is not touched."
            + (needsConfirm(project.tabs.flatMap { $0.root.leaves.map(\.id) }) ? " Running processes will be terminated." : "")
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self,
                  let i = store.layout.projects.firstIndex(where: { $0.id == project.id }) else { return }
            store.layout.projects[i].tabs.flatMap { $0.root.leaves.map(\.id) }.forEach(destroy)
            dropProject(i)
            store.changed()
            render()
        }
    }

    // MARK: - Workspaces

    @objc func selectWorkspaceByTag(_ sender: NSMenuItem) { selectWorkspace(sender.tag - 1) }
    @objc func nextWorkspace(_ sender: Any?) { cycleWorkspace(1) }
    @objc func previousWorkspace(_ sender: Any?) { cycleWorkspace(-1) }
    private func cycleWorkspace(_ d: Int) {
        let n = workspaces.count
        guard n > 1 else { return }
        let cur = workspaces.firstIndex { $0.id == store.layout.activeWorkspace } ?? (d > 0 ? -1 : 0)
        selectWorkspace((cur + d + n) % n)
    }

    /// Shows workspace `i`'s projects and reselects the one last used there (or its first, or none).
    private func selectWorkspace(_ i: Int) {
        guard workspaces.indices.contains(i) else { return }
        let w = workspaces[i]
        guard w.id != store.layout.activeWorkspace else { return }
        store.layout.activeWorkspace = w.id
        let projects = store.layout.projects
        if let p = projects.firstIndex(where: { $0.id == w.lastProject && $0.workspace == w.id }) {
            activate(p)
        } else {
            store.layout.showHidden = nil
            selectVisible(near: 0)
        }
        store.changed()
        render()
    }

    private func newWorkspace() {
        askText("New Workspace", "Name", initial: "") { [weak self] name in
            guard let self else { return }
            store.layout.workspaces = workspaces + [Workspace(id: UUID(), name: name)]
            selectWorkspace(workspaces.count - 1)
        }
    }

    private func renameWorkspace(_ i: Int) {
        guard workspaces.indices.contains(i) else { return }
        let id = workspaces[i].id
        askText("Rename Workspace", "Name", initial: workspaces[i].name) { [weak self] name in
            guard let self, let j = workspaces.firstIndex(where: { $0.id == id }) else { return }
            store.layout.workspaces?[j].name = name
            store.changed()
            render()
        }
    }

    /// Any single character works; the character palette opens with the field so emoji are one click away.
    private func chooseWorkspaceEmoji(_ i: Int) {
        guard workspaces.indices.contains(i) else { return }
        let w = workspaces[i]
        askText("Workspace Emoji", "Pick an emoji for “\(w.name)”.", initial: w.emoji ?? "", palette: true) { [weak self] text in
            guard let self, let j = workspaces.firstIndex(where: { $0.id == w.id }), let c = text.first else { return }
            setWorkspaceIcon(j, image: nil, emoji: String(c))
        }
    }

    private func chooseWorkspaceImage(_ i: Int) {
        guard workspaces.indices.contains(i), let window else { return }
        let id = workspaces[i].id
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Use Image"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self,
                  let j = workspaces.firstIndex(where: { $0.id == id }) else { return }
            guard let png = workspaceIconPNG(url) else { NSSound.beep(); return }
            // A new name per image, so the rail sees the change and reloads it.
            let name = "\(id.uuidString)-\(UUID().uuidString.prefix(8)).png"
            try? FileManager.default.createDirectory(at: Store.workspaceImages, withIntermediateDirectories: true)
            guard (try? png.write(to: Store.workspaceImages.appendingPathComponent(name), options: .atomic)) != nil else { NSSound.beep(); return }
            setWorkspaceIcon(j, image: name, emoji: nil)
        }
    }

    /// Sets the icon (nil and nil = the monogram), deleting the image file it replaces.
    private func setWorkspaceIcon(_ i: Int, image: String?, emoji: String?) {
        guard workspaces.indices.contains(i) else { return }
        if let old = workspaces[i].image, old != image {
            try? FileManager.default.removeItem(at: Store.workspaceImages.appendingPathComponent(old))
        }
        store.layout.workspaces?[i].image = image
        store.layout.workspaces?[i].emoji = emoji
        store.changed()
        render()
    }

    /// Its projects move to the workspace before it (after it, for the first); nothing is closed.
    private func deleteWorkspace(_ i: Int) {
        guard workspaces.count > 1, workspaces.indices.contains(i), let window else { return }
        let w = workspaces[i], heir = workspaces[i == 0 ? 1 : i - 1]
        let n = store.layout.projects.count { $0.workspace == w.id }
        let alert = NSAlert()
        alert.messageText = "Delete “\(w.name)”?"
        alert.informativeText = n == 0 ? "It has no projects." : "Its \(n == 1 ? "project moves" : "\(n) projects move") to “\(heir.name)”. Nothing is closed."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self, let j = workspaces.firstIndex(where: { $0.id == w.id }) else { return }
            setWorkspaceIcon(j, image: nil, emoji: nil)   // drops the image file
            for p in store.layout.projects.indices where store.layout.projects[p].workspace == w.id {
                store.layout.projects[p].workspace = heir.id
            }
            store.layout.workspaces?.remove(at: j)
            if store.layout.activeWorkspace == w.id { store.layout.activeWorkspace = heir.id }
            store.changed()
            render()
        }
    }

    private func moveProject(_ p: Int, toWorkspace w: Int) {
        guard store.layout.projects.indices.contains(p), workspaces.indices.contains(w) else { return }
        let pos = visibleProjects.firstIndex(of: p) ?? 0
        store.layout.projects[p].workspace = workspaces[w].id
        if p == store.layout.activeProject { selectVisible(near: pos) }   // it left the list shown
        store.changed()
        render()
    }

    /// One sheet: the page's web address, and optionally the command that serves it, which Services runs behind the
    /// scenes while the dashboard is open. An empty address removes the dashboard (and its server).
    private func askDashboard(_ p: Int) {
        guard let window else { return }
        let project = store.layout.projects[p]
        let alert = NSAlert()
        alert.messageText = "Dashboard for “\(project.name)”"
        alert.informativeText = "The toolbar's chart button shows this page beside your terminals. Leave the address empty to remove the button."
        let url = NSTextField(string: project.dashboard ?? "")
        url.placeholderString = "http://127.0.0.1:8080/"
        let command = NSTextField(string: project.dashboardCommand ?? "")
        command.placeholderString = "Optional, e.g. npm run dev"
        let note = NSTextField(wrappingLabelWithString: "Optional. Runs in the project's folder in the background while the dashboard is open, and restarts if it stops. Leave it empty if the page is served elsewhere.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        let grid = NSGridView(views: [[NSTextField(labelWithString: "Web address:"), url],
                                      [NSTextField(labelWithString: "Server command:"), command],
                                      [NSGridCell.emptyContentView, note]])
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false
        url.widthAnchor.constraint(equalToConstant: 260).isActive = true
        note.preferredMaxLayoutWidth = 260
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = url
        alert.beginSheetModal(for: window) { [unowned self] response in
            guard response == .alertFirstButtonReturn, let i = store.layout.projects.firstIndex(where: { $0.id == project.id }) else { return }
            let address = url.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let server = command.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !address.isEmpty, !Self.isWebURL(address) { return NSSound.beep() }
            store.layout.projects[i].dashboard = address.isEmpty ? nil : address
            store.layout.projects[i].dashboardCommand = address.isEmpty || server.isEmpty ? nil : server
            store.changed()
            updateWindowTitle()
            services.sync(Services.wanted(store.layout))
        }
    }

    nonisolated static func isWebURL(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), u.host?.isEmpty == false else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// The toolbar's chart button: shows the active project's dashboard beside the terminals, or closes it when the tab already has it.
    @objc func toggleDashboard(_ sender: Any?) {
        guard let p = activeProjectIndex, let url = store.layout.projects[p].dashboard else { return }
        if let leaf = activeTab?.root.leaves.first(where: { $0.kind == .web(url: url) }) { return closePane(leaf.id, confirm: false) }
        openWeb(url)
    }

    /// A sheet with one text field; `done` gets the trimmed text, never empty unless `allowEmpty`. `palette` opens the emoji picker too.
    private func askText(_ title: String, _ message: String, initial: String, palette: Bool = false, allowEmpty: Bool = false, done: @escaping (String) -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if response == .alertFirstButtonReturn, allowEmpty || !text.isEmpty { done(text) }
        }
        if palette { DispatchQueue.main.async { alert.window.makeFirstResponder(field); NSApp.orderFrontCharacterPalette(field) } }
    }

    /// Removes a project; if it was the active one, the next project in the list shown takes over.
    private func dropProject(_ i: Int) {
        // A closed scratch (never in the list) hands over to the first project shown.
        let pos = i == store.layout.activeProject ? visibleProjects.firstIndex(of: i) ?? (store.layout.projects[i].scratch == true ? 0 : nil) : nil
        store.layout.projects.remove(at: i)
        if let pos { selectVisible(near: pos); return }
        var active = store.layout.activeProject
        if i < active { active -= 1 }
        store.layout.activeProject = active < 0 ? active : max(0, min(active, store.layout.projects.count - 1))
    }

    /// Shows `url` in a web pane: the active tab's pane already on it is focused, else one splits in right of the focused pane.
    func openWeb(_ url: String, focus: Bool = true) {
        if let leaf = activeTab?.root.leaves.first(where: { $0.kind == .web(url: url) }) { return focus ? self.focus(leaf.id) : () }
        split(.horizontal, kind: .web(url: url), focus: focus)
    }

    /// Previews `path` as a file pane: the active tab's existing one is retargeted, else it splits in right of the focused
    /// pane. `focus` false leaves the focused pane and the keyboard alone.
    func openFile(_ path: String, focus: Bool = true) {
        guard let leaf = activeTab?.root.leaves.first(where: { if case .file = $0.kind { true } else { false } }) else {
            return split(.horizontal, kind: .file(path: path), focus: focus)
        }
        if case .file(path) = leaf.kind { return focus ? self.focus(leaf.id) : () }
        mutatePane(leaf.id) { $0.kind = .file(path: path) }
        (views[leaf.id] as? FilePaneView)?.retarget(path: path)   // same view, so the tree skips its rebuild
        if focus { mutateActiveTab { $0.focused = leaf.id } }
        render(focus: focus)
    }

    /// Something would be lost by quitting: a process other than an idle shell, or an agent mid-turn.
    var needsConfirmQuit: Bool { status.values.contains(.busy) || views.keys.contains { needsConfirm([$0]) } }

    /// `keeping`: panes a restore brings back; their sessions detach and reconnect after the relaunch, the rest end.
    func terminateAll(keeping kept: Set<PaneID> = []) {
        captureAgents()
        if !store.flush() { Session.keepOnClose = true }   // layout not saved: detach the sessions (as Restart does) rather than end them
        for id in Array(views.keys) where !kept.contains(id) { destroy(id) }
        if !kept.isEmpty { Session.keepOnClose = true }
        for id in Array(views.keys) { destroy(id) }
        services.closeAll()
    }

    private var captureScheduled = false
    private var captureAgain = false   // asked for while a scan was in flight: that scan may predate the change, so scan once more
    /// Panes whose agent a scan has found, or whose own command has ended: only these can have lost one. A pane not in it
    /// may just not have started yet (a resume typed into a login shell, a fresh `pane split --command`).
    private var agentSeen: Set<PaneID> = []

    /// Coalesced background scan (~5 ms for ~1300 processes), applied on main. Keeps resume commands current
    /// if the app crashes instead of quitting.
    private func scheduleCapture() {
        guard !captureScheduled else { captureAgain = true; return }
        captureScheduled = true
        DispatchQueue.global(qos: .utility).async {
            let running = Agents.running()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.captureScheduled = false
                    self.apply(running)
                    if self.captureAgain { self.captureAgain = false; self.scheduleCapture() }
                }
            }
        }
    }

    /// Record, per terminal pane, the command that resumes the agent running in it (through the launcher it was
    /// started with); a pane whose agent has ended forgets it. Also run right before a backup snapshot.
    func captureAgents() { apply(Agents.running()) }

    private func apply(_ running: [PaneID: String?]) {
        var layout = store.layout
        recordAgents(running, in: &layout, seen: &agentSeen)
        guard layout != store.layout else { return }
        store.layout = layout
        store.changed()
        updateChrome()   // the sidebar's agent counts
    }

    // MARK: - Control socket

    func handleControl(_ msg: [String: String]) -> String {
        let pane = msg["pane"].flatMap(UUID.init(uuidString:))
        switch msg["cmd"] {
        case "hook":
            guard let id = pane else { return #"{"error":"no pane"}"# }
            switch msg["event"] {
            case "busy": setStatus(id, .busy)
            case "done": setStatus(id, .done)
            case "attention": setStatus(id, .attention)
            default: break
            }
            return "{}"
        case "list":
            var rows: [[String: String]] = []
            for project in store.layout.projects {
                for tab in project.tabs {
                    for leaf in tab.root.leaves {
                        var kind = "terminal"
                        if case .file = leaf.kind { kind = "file" }
                        if case .web = leaf.kind { kind = "web" }
                        rows.append(["pane": leaf.id.uuidString, "project": project.name, "kind": kind,
                                     "title": tab.customTitle ?? titles[leaf.id] ?? tab.title,
                                     "status": "\(status[leaf.id] ?? .idle)"])
                    }
                }
            }
            let data = (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        case "focus":
            guard let id = pane, locate(id) != nil else { return #"{"error":"unknown pane"}"# }
            focusPane(id)
            return "{}"
        case "split":
            let axis: Axis = msg["axis"] == "vertical" ? .vertical : .horizontal
            let launch = msg["command"].map { Launch(command: $0, scrollbackLimit: nil) }
            split(axis, kind: .terminal(cwd: cwdFor(pane), launch: launch), from: pane.flatMap { locate($0) != nil ? $0 : nil })
            return #"{"pane":"\#(focusedPane?.uuidString ?? "")"}"#
        case "send":
            if let id = pane { createHidden(id) }   // a restored plain shell not shown yet
            guard let id = pane, let s = surfaceView(for: id)?.surface else { return #"{"error":"unknown pane"}"# }
            let text = (msg["text"] ?? "") + "\r"
            text.withCString { ghostty_surface_text(s, $0, UInt(text.utf8.count)) }
            return "{}"
        case "add":
            guard let path = msg["path"] else { return #"{"error":"no path"}"# }
            addProject(at: URL(fileURLWithPath: path))
            return "{}"
        case "open":
            if let url = msg["url"] {
                guard let scheme = URL(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return #"{"error":"not an http(s) url"}"# }
                openWeb(url, focus: keyboardInPanes)
                return "{}"
            }
            guard let path = msg["path"] else { return #"{"error":"no path"}"# }
            openFile(path, focus: keyboardInPanes)
            return "{}"
        #if DEBUG
        case "restore":  // test harness: restore the backup file at `path`, skipping the Settings dialogs
            guard let path = msg["path"], let data = readFile(URL(fileURLWithPath: path), cap: Backup.maxSize),
                  let b = try? Backup.decode(data), let rollback = try? Backup.saveCurrent(store.layout) else { return #"{"error":"bad backup"}"# }
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.restore(b, rollback: rollback) }
            return "{}"
        case "speak":    // test harness: read the transcript at `path` aloud; replies with what is said
            guard let path = msg["path"], let text = SpeechText.latest(URL(fileURLWithPath: path)) else { return #"{"error":"nothing to read"}"# }
            Speaker.shared.speak(SpeechText.chunks(text))
            return String(decoding: try! JSONSerialization.data(withJSONObject: ["text": text]), as: UTF8.self)
        case "speak-stop":
            stopReading()
            return "{}"
        case "speak-state":
            return #"{"state":"\#(Speaker.shared.state)","speed":"\#(store.layout.readAloudSpeed ?? 1)","pitch":"\#(store.layout.readAloudPitch ?? 1)","cents":"\#(Int((Speaker.shared.playbackCents ?? 0).rounded()))"}"#
        case "settings":   // test harness: open Settings at `tab`; replies with its window number
            return #"{"window":\#((NSApp.delegate as? AppDelegate)?.openSettings(tab: msg["tab"] ?? "") ?? 0)}"#
        case "ask-dashboard":   // test harness: the active project's Dashboard… sheet; replies with the window number
            if let p = activeProjectIndex { askDashboard(p) }
            return #"{"window":\#(window?.windowNumber ?? 0)}"#
        case "speak-tone":   // test harness: what Settings > Read Aloud > Tone does
            applyReadAloudTone(Double(msg["pitch"] ?? "") ?? 1)
            return "{}"
        case "header-click":   // test harness: a real left click on a pane header's `button` (speak / speed), through window.sendEvent
            guard let id = pane, let w = window, let at = tree.headerButtonCenter(id, speed: msg["button"] == "speed") else { return #"{"error":"no header button"}"# }
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            w.postEvent(event(.leftMouseUp), atStart: false)   // queued first: the button's tracking loop waits for it
            w.sendEvent(event(.leftMouseDown))
            return "{}"   // the button acts after this reply: read the result with speak-state
        case "action":   // test harness: run a menu action, e.g. "newTab:", without needing keyboard focus
            let sel = NSSelectorFromString(msg["name"] ?? "")
            guard responds(to: sel) else { return #"{"error":"unknown action"}"# }
            perform(sel, with: nil)
            return "{}"
        case "tabbar":   // test harness: the tab bar's geometry; `width` resizes the window first
            if let w = msg["width"].flatMap(Double.init), let window { var f = window.frame; f.size.width = w; window.setFrame(f, display: true) }
            return #"{"inWindow":"\#(tabBar.window === window)","max":"\#(tabBar.maxWidth)","frame":"\#(tabBar.frame.width)","main":"\#(mainPane.frame.width)","win":"\#(window?.frame.width ?? 0)","num":"\#(window?.windowNumber ?? 0)","geo":"\#(tabBar.geometry)"}"#
        case "responder":   // test harness: the window's first responder class, and whether it is in the split tree
            return #"{"responder":"\#(window?.firstResponder.map { String(describing: type(of: $0)) } ?? "")","inPanes":"\#(keyboardInPanes)"}"#
        case "rclick":   // test harness: a real right-click event at the centre of a pane, through window.sendEvent
            guard let id = pane, let v = views[id], let w = v.window else { return #"{"error":"pane not shown"}"# }
            let at = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
            DispatchQueue.main.async {
                for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
                    w.sendEvent(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: 0,
                                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                                   clickCount: 1, pressure: 1)!)
                }
            }
            return "{}"
        case "key":      // test harness: a real key press (`code` virtual key code, `chars`, `mods` of "cmd,shift,opt,ctrl") through window.sendEvent
            guard let id = pane, let v = views[id], let w = v.window, let code = msg["code"].flatMap(UInt16.init) else { return #"{"error":"pane not shown"}"# }
            let names: [String: NSEvent.ModifierFlags] = ["cmd": .command, "shift": .shift, "opt": .option, "ctrl": .control]
            let mods = (msg["mods"] ?? "").split(separator: ",").reduce(into: NSEvent.ModifierFlags()) { $0.insert(names[String($1)] ?? []) }
            let chars = msg["chars"] ?? ""
            DispatchQueue.main.async {
                w.makeFirstResponder(v)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    w.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: w.windowNumber, context: nil, characters: chars,
                                                 charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!)
                }
            }
            return "{}"
        case "link":     // test harness: the link a right-click at cell `col`,`row` of `pane` copies, and the path a ⌘-click opens
            guard let id = pane, let v = views[id] as? SurfaceView, let surface = v.surface,
                  let col = msg["col"].flatMap(Double.init), let row = msg["row"].flatMap(Double.init) else { return #"{"error":"pane not shown"}"# }
            let size = ghostty_surface_size(surface), scale = v.window?.backingScaleFactor ?? 2
            let pos = NSPoint(x: (col + 0.5) * Double(size.cell_width_px) / scale,
                              y: v.frame.height - (row + 0.5) * Double(size.cell_height_px) / scale)
            let link = v.link(at: pos)
            v.endLinkHover(at: pos)
            let path = clickedPath(link, from: id) ?? ""
            return String(data: try! JSONSerialization.data(withJSONObject: ["link": link ?? "", "path": path]), encoding: .utf8)!
        case "drag":     // test harness: drag `pane` by its header to the `edge` (left/right/up/down) side of `target`
            guard let id = pane, let src = views[id]?.superview, let w = src.window,
                  let dst = msg["target"].flatMap(UUID.init(uuidString:)).flatMap({ views[$0] }) else { return #"{"error":"pane not shown"}"# }
            let from = src.convert(NSPoint(x: src.bounds.midX, y: src.bounds.maxY - 5), to: nil)
            let r = dst.convert(dst.bounds, to: nil)
            let to: NSPoint = switch msg["edge"] {
            case "left": NSPoint(x: r.minX + 10, y: r.midY)
            case "right": NSPoint(x: r.maxX - 10, y: r.midY)
            case "up": NSPoint(x: r.midX, y: r.maxY - 10)
            default: NSPoint(x: r.midX, y: r.minY + 10)
            }
            func ev(_ t: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            DispatchQueue.main.async {
                NSApp.postEvent(ev(.leftMouseDragged, NSPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)), atStart: false)
                NSApp.postEvent(ev(.leftMouseDragged, to), atStart: false)
                NSApp.postEvent(ev(.leftMouseUp, to), atStart: false)
                w.sendEvent(ev(.leftMouseDown, from))
            }
            return "{}"
        case "tabdrag":  // test harness: drag tab `from` onto tab `to`'s position
            guard let a = msg["from"].flatMap(Int.init).flatMap(tabBar.tabCenter), let b = msg["to"].flatMap(Int.init).flatMap(tabBar.tabCenter),
                  let w = tabBar.window else { return #"{"error":"no tab"}"# }
            func ev(_ t: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            let to = NSPoint(x: b.x + (b.x > a.x ? 10 : -10), y: b.y)
            DispatchQueue.main.async {
                NSApp.postEvent(ev(.leftMouseDragged, NSPoint(x: (a.x + to.x) / 2, y: a.y)), atStart: false)
                NSApp.postEvent(ev(.leftMouseDragged, to), atStart: false)
                // hold: stay mid-drag for that many seconds (for screenshots); control commands can't run until release
                nonisolated(unsafe) let up = ev(.leftMouseUp, to)
                if let hold = msg["hold"].flatMap(Double.init) {
                    DispatchQueue.global().asyncAfter(deadline: .now() + hold) { NSApp.postEvent(up, atStart: false) }
                } else {
                    NSApp.postEvent(up, atStart: false)
                }
                w.sendEvent(ev(.leftMouseDown, a))
            }
            return "{}"
        case "select-all":   // test harness: select everything in a terminal pane
            guard let id = pane, let v = surfaceView(for: id) else { return #"{"error":"unknown pane"}"# }
            v.perform("select_all")
            return #"{"selected":\#(v.selectedText != nil)}"#
        case "menu":     // test harness: pick a pane's context menu entry (Move to Tab targets, Read Aloud Selection) by title
            guard let id = pane, let move = paneMenu(id),
                  let item = move.item(withTitle: msg["item"] ?? ""), let action = item.action else { return #"{"error":"no item"}"# }
            NSApp.sendAction(action, to: item.target, from: item)
            return "{}"
        #endif
        default:
            return #"{"error":"unknown command"}"#
        }
    }

    private func cwdFor(_ pane: PaneID?) -> String {
        if let id = pane, let spec = spec(id), case let .terminal(cwd, _) = spec.kind { return cwd }
        return cwdForNewPane()
    }

    // MARK: - NSWindowDelegate

    func windowDidChangeOcclusionState(_ notification: Notification) { syncVisibility() }
    func windowDidBecomeKey(_ notification: Notification) { (window?.firstResponder as? SurfaceView)?.syncFocus() }
    func windowDidResignKey(_ notification: Notification) { (window?.firstResponder as? SurfaceView)?.syncFocus() }

    /// Single-window app: closing the window is quitting, so it goes through the quit confirmation
    /// instead of leaving a running app with no window.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    // MARK: - Menu actions

    @objc func newTab(_ sender: Any?) { newTab(kind: .terminal(cwd: cwdForNewPane(), launch: nil)) }
    /// The toolbar's terminal button: goes to the open scratch terminal, or adds a tab when it is already shown (or none is open).
    @objc func showScratchTerminal(_ sender: Any?) {
        let i = store.layout.projects.firstIndex { $0.scratch == true }
        guard let i, i != store.layout.activeProject else { return newScratchTerminal(sender) }
        selectProject(i)
    }
    @objc func newScratchTerminal(_ sender: Any?) {
        if let i = store.layout.projects.firstIndex(where: { $0.scratch == true }) {
            activate(i)
        } else {
            store.layout.projects.append(Project(id: UUID(), path: NSHomeDirectory(), name: "Scratch", tabs: [],
                                                 activeTab: 0, scratch: true))
            activate(store.layout.projects.count - 1)
        }
        newTab(kind: .terminal(cwd: NSHomeDirectory(), launch: nil))
    }
    @objc func movePaneToTab(_ sender: NSMenuItem) {
        guard let ids = sender.representedObject as? [UUID], let pane = ids.first else { return }
        movePane(pane, to: ids.dropFirst().first)
    }
    @objc func splitRight(_ sender: Any?) { split(.horizontal, kind: .terminal(cwd: cwdForNewPane(), launch: nil)) }
    @objc func splitDown(_ sender: Any?) { split(.vertical, kind: .terminal(cwd: cwdForNewPane(), launch: nil)) }
    @objc func closePane(_ sender: Any?) {
        if let id = focusedPane { closePane(id) }
    }

    @objc func closeTab(_ sender: Any?) {
        if let p = activeProjectIndex { closeTab(at: store.layout.projects[p].activeTab) }
    }
    @objc func equalizeSplits(_ sender: Any?) {
        mutateActiveTab { $0.root = $0.root.equalized() }
        render()
    }
    @objc func nextTab(_ sender: Any?) { cycleTab(1) }
    @objc func previousTab(_ sender: Any?) { cycleTab(-1) }
    /// Main-bar tabs only, in bar order; side (parked) tabs are skipped. From a side tab it starts at an end.
    private func cycleTab(_ d: Int) {
        guard let p = activeProjectIndex else { return }
        let tabs = store.layout.projects[p].tabs
        let main = tabs.indices.filter { tabs[$0].parked != true }
        guard !main.isEmpty else { return }
        let cur = main.firstIndex(of: store.layout.projects[p].activeTab) ?? (d > 0 ? -1 : 0)
        selectTab(main[(cur + d + main.count) % main.count])
    }
    @objc func selectProjectByTag(_ sender: NSMenuItem) { project(atRow: sender.tag - 1).map(selectProject) }
    @objc func nextProject(_ sender: Any?) { cycleProject(1) }
    @objc func previousProject(_ sender: Any?) { cycleProject(-1) }
    private func cycleProject(_ d: Int) {
        let v = visibleProjects
        guard !v.isEmpty else { return }
        let cur = v.firstIndex(of: store.layout.activeProject) ?? (d > 0 ? -1 : 0)   // none selected: start at an end
        selectProject(v[(cur + d + v.count) % v.count])
    }
    @objc func addProject(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true   // "New Folder" button: a new project starts as a new folder
        panel.message = "Choose a project folder, or make a new one with New Folder."
        panel.prompt = "Add Project"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addProject(at: url)
    }
    private func addProject(at url: URL) {
        if let i = store.layout.projects.firstIndex(where: { $0.path == url.path && $0.scratch != true }) { selectProject(i); return }
        let spec = PaneSpec(id: UUID(), kind: .terminal(cwd: url.path, launch: nil))
        store.layout.projects.append(Project(id: UUID(), path: url.path, name: url.lastPathComponent,
                                             tabs: [Tab(id: UUID(), title: Self.title(of: spec), root: .leaf(spec), focused: spec.id)],
                                             activeTab: 0, workspace: store.layout.activeWorkspace))
        activate(store.layout.projects.count - 1)   // also leaves the Hidden list
        store.changed()
        render()
    }
    // Not `toggleSidebar(_:)` in the menu: NSWindow implements that action itself and, earlier in the responder chain,
    // swallows it. The split view animates it; collapseObservation persists it.
    @objc func toggleProjectSidebar(_ sender: Any?) { split.toggleSidebar(sender) }
    @objc func focusLeft(_ sender: Any?) { moveFocus(.left) }
    @objc func focusRight(_ sender: Any?) { moveFocus(.right) }
    @objc func focusUp(_ sender: Any?) { moveFocus(.up) }
    @objc func focusDown(_ sender: Any?) { moveFocus(.down) }
    private func moveFocus(_ d: FocusDirection) {
        guard let id = focusedPane, let n = tree.neighbor(of: id, d) else { return }
        focus(n)
    }
    /// Focus a pane in the active tab. The model is updated directly too, since the pane may already be first responder.
    private func focus(_ id: PaneID) {
        guard let v = views[id] else { return }
        window?.makeFirstResponder(v)
        paneFocused(id)
    }
    @objc func focusNextPane(_ sender: Any?) { cyclePane(1) }
    @objc func focusPreviousPane(_ sender: Any?) { cyclePane(-1) }
    private func cyclePane(_ d: Int) {
        guard let tab = activeTab, let id = focusedPane else { return }
        let leaves = tab.root.leaves.map(\.id)
        guard let i = leaves.firstIndex(of: id) else { return }
        focus(leaves[(i + d + leaves.count) % leaves.count])
    }
    @objc func clearScreen(_ sender: Any?) { focusedPane.flatMap { surfaceView(for: $0) }?.perform("clear_screen") }
    /// Every Stop (menu, pane header, test harness): stops playback and any reply still being looked up.
    func stopReading() { speechLookup += 1; Speaker.shared.stop() }
    /// Speaks the focused agent pane's latest reply, or the question it is waiting on; pressed while speaking, stops.
    @objc func readAloud(_ sender: Any?) {
        if Speaker.shared.state != .idle { return stopReading() }
        guard let id = focusedPane else { return NSSound.beep() }
        readAloud(pane: id)
    }
    /// Speaks `id`'s latest reply (or the question it waits on), replacing whatever is playing.
    private func readAloud(pane id: PaneID) {
        speechLookup += 1
        guard surfaceView(for: id) != nil else { return NSSound.beep() }
        Speaker.shared.prewarm()
        let mine = speechLookup
        let done: @Sendable @MainActor ([String]) -> Void = { [weak self] chunks in
            guard let self, mine == speechLookup else { return }
            guard !chunks.isEmpty else { return NSSound.beep() }
            speakingPane = id
            Speaker.shared.speak(chunks)
        }
        // Finding the transcript scans processes and disk: off main.
        DispatchQueue.global(qos: .userInitiated).async {
            let chunks = Agents.transcript(for: id).flatMap(SpeechText.latest).map { SpeechText.chunks($0) } ?? []
            DispatchQueue.main.async { MainActor.assumeIsolated { done(chunks) } }
        }
    }
    /// Right-click > Read Aloud Selection (terminal and file panes): the selected text, replacing whatever is playing.
    @objc func readSelection(_ sender: NSMenuItem) {
        guard let o = sender.representedObject as? [String], o.count == 2 else { return }
        speakSelection(o[1], pane: UUID(uuidString: o[0]))
    }
    func speakSelection(_ text: String, pane: PaneID?) {
        speechLookup += 1   // a reply still being looked up must not replace it
        let mine = speechLookup
        Speaker.shared.prewarm()
        // Cleaning and chunking a large selection is off main.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let chunks = SpeechText.chunks(SpeechText.selection(text))
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, mine == self.speechLookup else { return }
                guard !chunks.isEmpty else { return NSSound.beep() }
                self.speakingPane = pane
                Speaker.shared.speak(chunks)
            } }
        }
    }
    /// Edit > Read Aloud Speed: the item's tag is the speed in percent; takes effect mid-reply and is remembered.
    @objc func setReadAloudSpeed(_ sender: NSMenuItem) { applyReadAloudSpeed(Double(sender.tag) / 100) }
    func applyReadAloudSpeed(_ speed: Double) {
        store.layout.readAloudSpeed = speed == 1 ? nil : speed
        store.changed()
        Speaker.shared.rate = Float(speed)
        updateChrome()   // every header's speed button
    }
    /// Settings > Read Aloud > Tone: live, and remembered.
    func applyReadAloudTone(_ pitch: Double) {
        store.layout.readAloudPitch = pitch == 1 ? nil : pitch
        store.changed()
        Speaker.shared.pitch = Float(pitch)
    }
    /// Settings > Read Aloud > Preview: a short line in the current voice, tone and pace.
    func previewReadAloud() {
        speechLookup += 1   // a read still looking up its transcript must not replace the preview
        speakingPane = nil
        Speaker.shared.speak(["Hey. Okay, I found it: the crash was in the tab bar. I fixed it, and all the checks pass. Want me to commit?"])
    }
    private func speechChanged(_ state: Speaker.State) {
        if state == .idle { speakingPane = nil }
        updateChrome()   // the speaking pane's header button
    }
    @objc func find(_ sender: Any?) {
        guard let id = focusedPane, let v = surfaceView(for: id) else { return }
        if findPane == id {
            if transcript != nil { findBar.show(needle: findBar.text) } else if !findResolving { v.perform("start_search") }
            return
        }
        if findPane != nil { closeFind(refocus: false) }
        // An agent pane searches its transcript; finding it scans processes and disk, so off the main thread.
        findPane = id
        findResolving = true
        TranscriptSearch.locate(id) { [weak self] url in
            // locate has taken the index (and is parsing it) by now: if Find is not going to use it, let it go.
            guard let self, findResolving, findPane == id else { return TranscriptSearch.release() }
            findResolving = false
            if let url { beginTranscriptFind(id, url) } else { TranscriptSearch.release(); surfaceView(for: id)?.perform("start_search") }
        }
    }
    @objc func findNext(_ sender: Any?) { if transcript != nil { stepTranscript(1) } else { findSurface?.perform("navigate_search:next") } }
    @objc func findPrevious(_ sender: Any?) { if transcript != nil { stepTranscript(-1) } else { findSurface?.perform("navigate_search:previous") } }
    // A focused file preview zooms itself instead.
    private var focusedFile: FilePaneView? { focusedPane.flatMap { views[$0] as? FilePaneView } }
    @objc func increaseFontSize(_ sender: Any?) {
        if let f = focusedFile { return f.setZoom(f.zoom + 0.1) }
        focusedPane.flatMap { surfaceView(for: $0) }?.perform("increase_font_size:1")
    }
    @objc func decreaseFontSize(_ sender: Any?) {
        if let f = focusedFile { return f.setZoom(f.zoom - 0.1) }
        focusedPane.flatMap { surfaceView(for: $0) }?.perform("decrease_font_size:1")
    }
    @objc func resetFontSize(_ sender: Any?) {
        if let f = focusedFile { return f.setZoom(1) }
        focusedPane.flatMap { surfaceView(for: $0) }?.perform("reset_font_size")
    }
    @objc func openFileDialog(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.text]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openFile(url.path)
    }
    @objc func selectTheme(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { applyTheme(id) }
    }
}

extension SplitNode {
    func withRatios(from other: SplitNode) -> SplitNode {
        switch (self, other) {
        case let (.split(axis, _, a, b), .split(oAxis, ratio, oa, ob)) where axis == oAxis:
            return .split(axis: axis, ratio: ratio, a: a.withRatios(from: oa), b: b.withRatios(from: ob))
        default:
            return self
        }
    }
}

extension WorkspaceController {
    /// A terminal title as tabs and headers show it. Agent spinner/status glyphs are dropped (the status dot shows
    /// them), and a shell prompt's title (`user@host:~/dir`, or a bare path) becomes the folder name: the same text a
    /// new tab starts with, so a tab doesn't change width when its shell comes up.
    /// A title that starts with a turn spinner: braille (Codex, older Claude Code) or a quarter-filled circle
    /// ◐◓◑◒ (Claude Code 2.1.3xx; its idle title starts with ✳).
    nonisolated static func isSpinning(_ raw: String) -> Bool {
        raw.unicodeScalars.first.map { (0x2800...0x28FF).contains($0.value) || (0x25D0...0x25D3).contains($0.value) } ?? false
    }

    nonisolated static func displayTitle(_ raw: String) -> String {
        let t = String(String.UnicodeScalarView(raw.unicodeScalars.drop {
            $0.properties.generalCategory == .otherSymbol || $0 == "·" || $0.properties.isWhitespace
        }))
        var path = Substring(t)
        if let colon = t.firstIndex(of: ":"), let at = t.firstIndex(of: "@"), at < colon, !t[..<colon].contains(" ") {
            path = t[t.index(after: colon)...]
        }
        guard path.hasPrefix("/") || path.hasPrefix("~"), !path.contains(" ") else { return t }
        return folderTitle(String(path))
    }

    /// What a new tab is called before its pane reports a title.
    nonisolated static func title(of spec: PaneSpec) -> String {
        switch spec.kind {
        case let .terminal(cwd, _): folderTitle(cwd)
        case let .file(path): (path as NSString).lastPathComponent
        case let .web(url): URL(string: url)?.host ?? url
        }
    }

    nonisolated static func folderTitle(_ path: String) -> String {
        let p = (path as NSString).expandingTildeInPath
        return p == NSHomeDirectory() ? "~" : (p as NSString).lastPathComponent
    }
}

extension WorkspaceController: NSMenuItemValidation {
    /// Only checks the current Read Aloud speed (it also changes from the pane headers); every item stays enabled.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(setReadAloudSpeed(_:)) {
            item.state = Double(item.tag) / 100 == (store.layout.readAloudSpeed ?? 1) ? .on : .off
        }
        return true
    }
}

extension NSToolbarItem.Identifier {
    static let tabs = NSToolbarItem.Identifier("tabs")
    static let parkedTabs = NSToolbarItem.Identifier("parkedTabs")
    static let addProject = NSToolbarItem.Identifier("addProject")
    static let newScratch = NSToolbarItem.Identifier("newScratch")
    static let dashboard = NSToolbarItem.Identifier("dashboard")
}

/// Unified toolbar: sidebar toggle over the sidebar, the tab capsule over the terminals.
extension WorkspaceController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .addProject, .newScratch, .sidebarTrackingSeparator, .tabs, .flexibleSpace, .parkedTabs, .dashboard]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        if id == .addProject {
            item.label = "Add Project"
            item.toolTip = "Add Project"
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add Project")
            item.target = self
            item.action = #selector(addProject(_:))
            return item
        }
        if id == .newScratch {
            item.label = "Scratch Terminal"
            item.toolTip = "Scratch Terminal (⇧⌘N for a new one)"
            item.image = NSImage(systemSymbolName: "apple.terminal", accessibilityDescription: "Scratch Terminal")
            item.target = self
            item.action = #selector(showScratchTerminal(_:))
            scratchItem = item
            return item
        }
        if id == .dashboard {
            item.label = "Dashboard"
            item.toolTip = "Show or hide this project's dashboard"
            item.image = NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: "Dashboard")
            item.target = self
            item.action = #selector(toggleDashboard(_:))
            item.isHidden = true   // shown by updateWindowTitle for a project that has one
            return item
        }
        if id == .parkedTabs {
            item.view = parkedBar
            item.isBordered = false
            item.isHidden = true   // shown by updateChrome while a tab is parked
            parkedItem = item
            return item
        }
        guard id == .tabs else { return nil }
        item.view = tabBar
        item.isBordered = false   // the tab bar draws its own glass capsule
        item.visibilityPriority = .high
        return item
    }
}

func controllerSelfCheck() {
    // recordAgents: a pane absent from a scan loses its launch only after an agent was seen there.
    let (a, b, c) = (PaneID(), PaneID(), PaneID())
    func leaf(_ id: PaneID, _ command: String?) -> SplitNode {
        .leaf(PaneSpec(id: id, kind: .terminal(cwd: "/", launch: command.map { Launch(command: $0, scrollbackLimit: 7) })))
    }
    let tab = Tab(id: UUID(), title: "t", root: .split(axis: .horizontal, ratio: 0.5, a: leaf(a, "cc2 --resume A"),
                                                       b: .split(axis: .vertical, ratio: 0.5, a: leaf(b, "cc2 --resume B"), b: leaf(c, "npm run dev"))), focused: a)
    var layout = Layout.default
    layout.projects = [Project(id: UUID(), path: "/", name: "p", tabs: [tab], activeTab: 0)]
    func launch(_ id: PaneID) -> String? {
        guard case let .terminal(_, l)? = layout.projects[0].tabs[0].root.leaves.first(where: { $0.id == id })?.kind else { return nil }
        return l?.command
    }
    var seen: Set<PaneID> = []
    recordAgents([a: "cc2 --resume A2"], in: &layout, seen: &seen)   // b's agent has not started yet
    assert(launch(a) == "cc2 --resume A2" && launch(b) == "cc2 --resume B" && seen == [a])
    if case let .terminal(_, l)? = layout.projects[0].tabs[0].root.leaves.first?.kind { assert(l?.scrollbackLimit == 7) }
    recordAgents([a: nil], in: &layout, seen: &seen)   // running, id unknown: keep
    assert(launch(a) == "cc2 --resume A2")
    recordAgents([b: "cc2 --resume B2"], in: &layout, seen: &seen)   // a's agent is gone, b's is found
    assert(launch(a) == nil && launch(b) == "cc2 --resume B2" && seen == [b])
    recordAgents([:], in: &layout, seen: &seen)   // c never ran an agent and its command has not ended: kept
    assert(launch(c) == "npm run dev" && seen.isEmpty)
    seen.insert(c)   // c's own command ended without an agent: it loses its launch
    recordAgents([:], in: &layout, seen: &seen)
    assert(launch(b) == nil && launch(c) == nil && seen.isEmpty)

    // killedCommandRerun: only a killed or crashed command comes back; an agent resume gets the note, quoted for the shell.
    let line = killedCommandRerun(command: "claude --resume A", exitCode: 137)
    assert(line?.hasPrefix("claude --resume A 'Interruption notice:") == true && line?.hasSuffix("'\n") == true)
    assert(line?.dropFirst("claude --resume A '".count).dropLast(2).contains("'") == false)
    assert(killedCommandRerun(command: "codex resume T", exitCode: 139) != nil)
    for code in [0, 1, 130, 143, 129] { assert(killedCommandRerun(command: "claude --resume A", exitCode: code) == nil) }
    assert(killedCommandRerun(command: "npm run dev", exitCode: 137) == "npm run dev\n")


}
