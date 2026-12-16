import AppKit
import MarinaCore
import SwiftUI

struct MainView: View {
    enum Selection: Hashable {
        case resources
        case ports
        case project(String)
        case server(String)
    }

    @EnvironmentObject private var supervisor: Supervisor
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var appSelection = AppSelection.shared
    @StateObject private var agentSetup = AgentSetup()
    @AppStorage("agentOnboardingDismissed") private var agentOnboardingDismissed = false
    @AppStorage(SidebarFold.storageKey) private var foldedProjects = ""
    @State private var selection: Selection?
    @State private var editingProject: Project?
    @State private var editingServer: EditingServer?
    @State private var addingProject = false
    @State private var runningTemporary = false
    @State private var search = ""
    @State private var pendingRemoval: PendingRemoval?
    @FocusState private var searchFocused: Bool

    /// A removal waiting to be confirmed.
    ///
    /// `config.json` is the only record of what a server is, removing one also
    /// deletes its logs, and neither step is undoable — so the two destructive
    /// menu items ask first. Temporary rows are deliberately exempt: they are
    /// disposable by construction, and they are what a user clears in bulk.
    enum PendingRemoval: Identifiable {
        case project(id: String, name: String, servers: Int)
        case server(id: String, name: String, project: String)

        var id: String {
            switch self {
            case .project(let id, _, _): "project:\(id)"
            case .server(let id, _, _): "server:\(id)"
            }
        }

        var title: String {
            switch self {
            case .project(_, let name, _): "Remove \u{201C}\(name)\u{201D} and its servers?"
            case .server(_, let name, let project): "Remove \u{201C}\(name)\u{201D} from \(project)?"
            }
        }

        var message: String {
            let kept = "The previous config is kept in ~/.config/marina/backups."
            switch self {
            case .project(_, _, let servers):
                let counted = servers == 1 ? "1 server" : "\(servers) servers"
                return "\(counted) and their logs are deleted. This cannot be undone. \(kept)"
            case .server:
                return "The server and its logs are deleted. This cannot be undone. \(kept)"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            detail
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        ControlAPIProblemBanner()
                        if !agentOnboardingDismissed {
                            AgentOnboardingCard(setup: agentSetup) {
                                agentOnboardingDismissed = true
                            }
                        }
                    }
                }
        }
        .onAppear {
            WindowOpener.opener = { openWindow(id: WindowOpener.mainWindowID) }
            agentSetup.refresh()
            applyPendingSelection()
        }
        .onChange(of: appSelection.pending) { applyPendingSelection() }
        .onChange(of: supervisor.revision) { clearFinishedTemporarySelection() }
        .sheet(isPresented: $addingProject) {
            ProjectForm(
                project: nil,
                takenColors: supervisor.projects.map(\.color)
            ) { name, root, icon, color in
                let project = supervisor.addProject(
                    name: name,
                    root: root,
                    icon: icon,
                    color: color
                )
                selection = .project(project.id)
            }
        }
        .sheet(isPresented: $runningTemporary) {
            TemporaryProcessForm { name, command, directory, port, healthURL, timeoutSeconds in
                let runtime = supervisor.runTemporary(
                    name: name,
                    command: command,
                    directory: directory,
                    port: port,
                    healthURL: healthURL,
                    timeoutSeconds: timeoutSeconds
                )
                selection = .server(runtime.id)
            }
        }
        .sheet(item: $editingProject) { project in
            ProjectForm(
                project: project,
                takenColors: supervisor.projects.filter { $0.id != project.id }.map(\.color)
            ) { name, root, icon, color in
                var updated = project
                updated.name = name
                updated.root = root
                updated.icon = icon
                updated.color = color
                supervisor.updateProject(updated)
            }
        }
        .sheet(item: $editingServer) { editing in
            ServerForm(
                server: editing.server,
                projectID: editing.projectID,
                projectName: editing.projectName,
                projectRoot: editing.projectRoot
            ) { result, memoryLimitMode, memoryLimitBytes in
                supervisor.updateProjectMemoryLimit(
                    projectID: editing.projectID,
                    mode: memoryLimitMode,
                    bytes: memoryLimitBytes
                )
                if let existing = editing.server, existing.id == result.id {
                    supervisor.updateServer(result)
                } else {
                    supervisor.addServer(projectID: editing.projectID, server: result)
                    selection = .server(result.id)
                }
            }
        }
        .confirmationDialog(
            pendingRemoval?.title ?? "",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { removal in
            Button("Remove", role: .destructive) { confirm(removal) }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { removal in
            Text(removal.message)
        }
        .font(MarinaTypography.body)
    }

    private func confirm(_ removal: PendingRemoval) {
        switch removal {
        case .project(let id, _, _): supervisor.removeProject(id: id)
        case .server(let id, _, _): supervisor.removeServer(id: id)
        }
        pendingRemoval = nil
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            Section {
                SidebarDestinationRow(title: "Resources", systemImage: "chart.xyaxis.line")
                    .tag(Selection.resources)
                    .accessibilityHint("Shows live memory, smart diagnostics, safe fixes, and heavy processes inside or outside Marina")
                SidebarDestinationRow(title: "Ports", systemImage: "network")
                    .tag(Selection.ports)
                    .accessibilityHint("Shows every listening TCP port on this Mac")
            }

            if !filteredTemporaryRuntimes.isEmpty {
                Section {
                    ForEach(filteredTemporaryRuntimes, id: \.id) { runtime in
                        ServerRow(runtime: runtime)
                            .tag(Selection.server(runtime.id))
                            .contextMenu { temporaryServerMenu(runtime) }
                    }
                } header: {
                    Label("Temporary", systemImage: "clock.badge")
                        .help("Supervised background jobs currently running with a timeout")
                }
            }

            if !filteredSidebarProjects.isEmpty {
                // One section for every project: a section each would put a gap
                // after every row and push half the projects out of sight.
                Section("Projects") {
                    ForEach(filteredSidebarProjects) { project in
                        projectRows(project)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if showEmptySearch {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
            }
        }
        // Rows change place when the user drags one, and disappear when a fold
        // closes. Letting them travel keeps the list readable instead of
        // teleporting.
        .animation(Motion.reorder, value: layoutSignature)
        .sidebarBar(edge: .top) { sidebarSearch }
        .sidebarBar(edge: .bottom) { sidebarActions }
        .onExitCommand {
            if SidebarSearch.isActive(search) { search = "" }
        }
    }

    @ViewBuilder
    private func projectRows(_ project: Project) -> some View {
        SidebarDropTarget(enabled: reorderEnabled) { drop in
            handleDrop(drop, ontoProject: project.id)
        } content: {
            ProjectHeader(project: project, fold: fold(of: project)) {
                if let project = storedProject(project.id) { openProject(project) }
            }
        }
        .tag(Selection.project(project.id))
        .sidebarDraggable(.project(project.id), enabled: reorderEnabled)
        .contextMenu {
            if let project = storedProject(project.id) { projectMenu(project) }
        }

        ForEach(visibleServers(of: project)) { server in
            if let runtime = supervisor.runtime(for: server.id) {
                SidebarDropTarget(enabled: reorderEnabled) { drop in
                    handleDrop(drop, ontoServer: server.id)
                } content: {
                    // Lines the server name up with the project name above it.
                    ServerRow(runtime: runtime)
                        .padding(.leading, 12)
                }
                .tag(Selection.server(server.id))
                .sidebarDraggable(.server(server.id), enabled: reorderEnabled)
                .contextMenu {
                    if let project = storedProject(project.id) {
                        serverMenu(runtime, project: project)
                    }
                }
            }
        }
    }

    /// Changes exactly when a row moves, appears or disappears — the order the
    /// user arranged, the folds, and the running/stopped split a fold reads.
    /// Not on every uptime tick.
    private var layoutSignature: String {
        let rows = supervisor.projects.map { project in
            project.id + ":" + project.servers.map { server in
                server.id + (supervisor.runtime(for: server.id)?.state == .stopped ? "-" : "+")
            }.joined(separator: ",")
        }
        return rows.joined(separator: "|") + "#" + foldedProjects
    }

    /// The stored order, shown as it is: the sidebar is what the user arranges
    /// by dragging, so nothing re-sorts it behind their back.
    private var filteredSidebarProjects: [Project] {
        SidebarSearch.filterProjects(supervisor.projects, query: search)
    }

    private var filteredTemporaryRuntimes: [ServerRuntime] {
        supervisor.visibleTemporaryRuntimes.filter {
            SidebarSearch.matchesServer($0.config, query: search)
        }
    }

    private var showEmptySearch: Bool {
        SidebarSearch.isActive(search)
            && filteredTemporaryRuntimes.isEmpty
            && filteredSidebarProjects.isEmpty
    }

    /// Search returns truncated `Project` copies. Mutations and "open" must use
    /// the store value so a filter cannot delete sibling servers on save.
    private func storedProject(_ id: String) -> Project? {
        supervisor.projects.first { $0.id == id }
    }

    private func activateFirstMatch() {
        switch SidebarSearch.firstMatch(
            temporaryServers: supervisor.visibleTemporaryRuntimes.map(\.config),
            projects: supervisor.projects,
            query: search
        ) {
        case .server(let id):
            selection = .server(id)
        case .project(let id):
            selection = .project(id)
        case nil:
            break
        }
    }

    private func openProject(_ project: Project) {
        guard let url = project.servers
            .compactMap({ supervisor.runtime(for: $0.id)?.url })
            .first,
            let link = URL(string: url)
        else { return }

        NSWorkspace.shared.open(link)
    }

    // MARK: - Folding stopped servers

    private var selectedServerID: String? {
        if case .server(let id) = selection { return id }
        return nil
    }

    private func isFolded(_ projectID: String) -> Bool {
        // A search must never be answered with rows a fold is hiding.
        !SidebarSearch.isActive(search) && SidebarFold.isFolded(projectID, in: foldedProjects)
    }

    private func visibleServers(of project: Project) -> [ServerConfig] {
        SidebarFold.visibleServers(
            project.servers,
            folded: isFolded(project.id),
            state: { supervisor.runtime(for: $0)?.state },
            selectedServerID: selectedServerID
        )
    }

    private func stoppedCount(_ project: Project) -> Int {
        SidebarFold.foldableCount(project.servers, state: { supervisor.runtime(for: $0)?.state })
    }

    private func toggleFold(_ projectID: String) {
        foldedProjects = SidebarFold.toggling(
            projectID,
            in: foldedProjects,
            existing: supervisor.projects.map(\.id)
        )
    }

    /// Nothing to fold when nothing is stopped, and a search shows every match.
    private func fold(of project: Project) -> ProjectHeader.Fold? {
        let stopped = stoppedCount(project)
        guard stopped > 0, !SidebarSearch.isActive(search) else { return nil }
        return ProjectHeader.Fold(stopped: stopped, folded: isFolded(project.id)) {
            toggleFold(project.id)
        }
    }

    // MARK: - Drag and drop

    /// Dragging rearranges the stored order, so it stays off while a search is
    /// showing a partial list: a drop there would land relative to rows the user
    /// cannot see.
    private var reorderEnabled: Bool {
        !SidebarSearch.isActive(search)
    }

    private func handleDrop(_ drop: SidebarDrag, ontoProject projectID: String) -> Bool {
        switch drop.kind {
        case .project:
            guard drop.id != projectID else { return false }
            supervisor.moveProject(id: drop.id, onto: projectID)
        case .server:
            // Temporary jobs are not in the config, so they have no slot to move.
            guard !supervisor.temporaryRuntimeIDs.contains(drop.id) else { return false }
            supervisor.moveServer(id: drop.id, toTopOf: projectID)
        }
        return true
    }

    private func handleDrop(_ drop: SidebarDrag, ontoServer serverID: String) -> Bool {
        guard drop.kind == .server,
              drop.id != serverID,
              !supervisor.temporaryRuntimeIDs.contains(drop.id),
              !supervisor.temporaryRuntimeIDs.contains(serverID)
        else { return false }

        supervisor.moveServer(id: drop.id, ontoServer: serverID)
        return true
    }

    private var sidebarSearch: some View {
        SidebarSearchField(
            text: $search,
            focused: $searchFocused,
            onSubmit: activateFirstMatch
        )
    }

    private var sidebarActions: some View {
        HStack(spacing: 0) {
            Button {
                addingProject = true
            } label: {
                Label("Add Project", systemImage: "plus")
                    .padding(.horizontal, 6)
                    .frame(height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Add project")

            Spacer()

            Button {
                runningTemporary = true
            } label: {
                Image(systemName: "clock.badge")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .help("Run a temporary process: a preview or one-off job that does not need a project")
            .accessibilityLabel("Run temporary process")
            .accessibilityHint("For small previews and one-off work that should not create a permanent project")
        }
        .buttonStyle(SidebarButtonStyle())
        .font(MarinaTypography.bodyMedium)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func projectMenu(_ project: Project) -> some View {
        Button("Start All") { supervisor.startProject(project.id) }
        Button("Stop All") { supervisor.stopProject(project.id) }
        if stoppedCount(project) > 0 {
            Button(isFolded(project.id) ? "Show Stopped Servers" : "Hide Stopped Servers") {
                toggleFold(project.id)
            }
        }
        Divider()
        Button("Add Server…") {
            editingServer = EditingServer(projectID: project.id, projectName: project.name, projectRoot: project.root, server: nil)
        }
        Button("Edit Project…") { editingProject = project }
        Button("Reveal in Finder") {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: NSString(string: project.root).expandingTildeInPath)
        }
        Divider()
        Button("Remove Project", role: .destructive) {
            pendingRemoval = .project(
                id: project.id,
                name: project.name,
                servers: project.servers.count
            )
        }
    }

    @ViewBuilder
    private func serverMenu(_ runtime: ServerRuntime, project: Project) -> some View {
        if runtime.isRunning {
            Button("Stop") { runtime.stop() }
            Button("Restart") { runtime.restart() }
        } else {
            Button("Start") { runtime.start() }
        }
        Divider()
        if let url = runtime.url {
            Button("Open \(url)") {
                if let link = URL(string: url) { NSWorkspace.shared.open(link) }
            }
        }
        Button("Edit…") {
            editingServer = EditingServer(projectID: project.id, projectName: project.name, projectRoot: project.root, server: runtime.config)
        }
        Divider()
        Button("Remove Server", role: .destructive) {
            pendingRemoval = .server(
                id: runtime.id,
                name: runtime.config.name,
                project: project.name
            )
        }
    }

    @ViewBuilder
    private func temporaryServerMenu(_ runtime: ServerRuntime) -> some View {
        if runtime.isRunning {
            Button("Stop and Remove") { supervisor.removeServer(id: runtime.id) }
            Button("Restart") { runtime.restart() }
        } else if runtime.state == .failed {
            Button("Retry") { runtime.start() }
            Divider()
            Button("Remove") { supervisor.removeServer(id: runtime.id) }
        } else {
            Button("Run Again") { runtime.start() }
            Divider()
            Button("Remove") { supervisor.removeServer(id: runtime.id) }
        }
        if let url = runtime.url {
            Divider()
            Button("Open \(url)") {
                if let link = URL(string: url) { NSWorkspace.shared.open(link) }
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .resources:
            ResourceDashboard()
        case .ports:
            PortsView()
        case .server(let id):
            if let runtime = supervisor.runtime(for: id) {
                ServerDetail(
                    runtime: runtime,
                    onEdit: supervisor.temporaryRuntimeIDs.contains(id) ? nil : {
                        if let project = supervisor.project(containing: id) {
                            editingServer = EditingServer(
                                projectID: project.id,
                                projectName: project.name,
                                projectRoot: project.root,
                                server: runtime.config
                            )
                        }
                    }
                )
            } else {
                emptyDetail("This server no longer exists.")
            }
        case .project(let id):
            if let project = supervisor.projects.first(where: { $0.id == id }) {
                ProjectDetail(project: project) {
                    editingServer = EditingServer(projectID: project.id, projectName: project.name, projectRoot: project.root, server: nil)
                } onEdit: {
                    editingProject = project
                } onSelectServer: { serverID in
                    selection = .server(serverID)
                }
            } else {
                emptyDetail("This project no longer exists.")
            }
        case nil:
            emptyDetail(supervisor.projects.isEmpty && supervisor.visibleTemporaryRuntimes.isEmpty
                ? "Run a temporary process or add a project to get started."
                : "Select a server to see its terminal.")
        }
    }

    private func emptyDetail(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text(message)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func clearFinishedTemporarySelection() {
        guard case .server(let id) = selection,
              supervisor.temporaryRuntimeIDs.contains(id),
              supervisor.runtime(for: id)?.isRunning == false else { return }
        selection = nil
    }

    private func applyPendingSelection() {
        guard let pending = appSelection.pending else { return }
        selection = pending
        appSelection.pending = nil
    }

    struct EditingServer: Identifiable {
        let projectID: String
        let projectName: String
        let projectRoot: String
        let server: ServerConfig?
        var id: String { (server?.id ?? "new") + projectID }
    }
}

// MARK: - Sidebar rows

/// Wraps one row so it can accept a dropped row and light up while a drag hovers
/// it. A view of its own because the highlight is per-row state: the whole
/// sidebar sharing one flag would flash every row at once.
private struct SidebarDropTarget<Content: View>: View {
    let enabled: Bool
    let perform: (SidebarDrag) -> Bool
    let content: Content

    @State private var targeted = false

    init(
        enabled: Bool,
        perform: @escaping (SidebarDrag) -> Bool,
        @ViewBuilder content: () -> Content
    ) {
        self.enabled = enabled
        self.perform = perform
        self.content = content()
    }

    var body: some View {
        if enabled {
            content
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor.opacity(targeted ? 0.18 : 0))
                }
                .animation(Motion.hover, value: targeted)
                .dropDestination(for: SidebarDrag.self) { items, _ in
                    guard let item = items.first else { return false }
                    return perform(item)
                } isTargeted: { targeted = $0 }
        } else {
            content
        }
    }
}

private extension View {
    @ViewBuilder
    func sidebarDraggable(_ payload: SidebarDrag, enabled: Bool) -> some View {
        if enabled {
            draggable(payload)
        } else {
            self
        }
    }
}

/// Dims on press: feedback lands on mouse-down, not when the action runs.
private struct SidebarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.secondary)
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

private extension View {
    /// Pins a bar to the sidebar. macOS 26 fades the rows out as they pass under
    /// it; earlier systems get the opaque bar material.
    @ViewBuilder
    func sidebarBar<Bar: View>(edge: VerticalEdge, @ViewBuilder content: () -> Bar) -> some View {
        // CI builds with an SDK that predates `safeAreaBar`.
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            safeAreaBar(edge: edge, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: edge, spacing: 0) { content().background(.bar) }
        }
        #else
        safeAreaInset(edge: edge, spacing: 0) { content().background(.bar) }
        #endif
    }
}

/// Shares the project rows' icon column so every name starts at the same x.
private struct SidebarDestinationRow: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            Text(title)
                .font(MarinaTypography.bodyMedium)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ProjectHeader: View {
    struct Fold {
        let stopped: Int
        let folded: Bool
        let toggle: () -> Void
    }

    let project: Project
    let fold: Fold?
    let onOpen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: project.icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(hex: project.color))
                    .frame(width: 20, height: 20)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(hex: project.color).opacity(0.12))
                    }
                Text(project.name)
                    .font(MarinaTypography.project)
                    .lineLimit(1)
            }
            // Kept off the fold button, where two quick clicks mean open and
            // close, not "open in the browser".
            .onTapGesture(count: 2, perform: onOpen)
            Spacer(minLength: 4)
            if let fold { foldButton(fold) }
        }
    }

    private func foldButton(_ fold: Fold) -> some View {
        let counted = fold.stopped == 1 ? "1 stopped server" : "\(fold.stopped) stopped servers"

        return Button(action: fold.toggle) {
            HStack(spacing: 5) {
                Text("\(fold.stopped)")
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(fold.folded ? 0 : 90))
                    .animation(reduceMotion ? nil : Motion.reorder, value: fold.folded)
                    .frame(width: 10)
            }
            .font(MarinaTypography.metadata)
            .frame(minWidth: 36, minHeight: 22, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarButtonStyle())
        .fixedSize()
        .help(fold.folded ? "Show \(counted)" : "Hide \(counted)")
        .accessibilityLabel(fold.folded ? "Show \(counted)" : "Hide \(counted)")
    }
}

private struct ServerRow: View {
    @ObservedObject var runtime: ServerRuntime

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(state: runtime.state)
            VStack(alignment: .leading, spacing: 1) {
                Text(runtime.config.name)
                    .font(MarinaTypography.bodyMedium)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if let port = runtime.config.port {
                        Text("localhost:\(String(port))")
                    }
                    if let job = runtime.temporaryJobStatus {
                        Text(jobLabel(job))
                    }
                    if let metrics = runtime.processMetrics {
                        Spacer(minLength: 4)
                        Image(systemName: "memorychip")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(metrics.memoryPressure.color)
                            .help(
                                "Footprint: \(memoryText(metrics)) — \(metrics.memoryPressure.label). "
                                    + "Open the server for full resource details."
                            )
                            .accessibilityLabel(
                                "Memory footprint \(memoryText(metrics)), \(metrics.memoryPressure.label) use"
                            )
                    }
                }
                .font(MarinaTypography.metadata)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if let startedAt = runtime.startedAt, runtime.isRunning {
                Text(startedAt.compactUptime)
                    .font(MarinaTypography.metadata)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 1)
    }

    private func memoryText(_ metrics: ProcessMetrics) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(metrics.memoryBytes), countStyle: .memory)
    }

    private func jobLabel(_ job: TemporaryJobStatus) -> String {
        switch job.state {
        case .running: return "timeout \(TemporaryTimeout.display(job.timeoutSeconds))"
        case .succeeded: return "succeeded"
        case .failed: return job.exitCode.map { "failed (exit \($0))" } ?? "failed"
        case .timedOut: return "timed out"
        case .stopped: return "stopped"
        }
    }
}

// MARK: - Project detail

private struct ProjectDetail: View {
    let project: Project
    let onAddServer: () -> Void
    let onEdit: () -> Void
    let onSelectServer: (String) -> Void

    @EnvironmentObject private var supervisor: Supervisor

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: project.icon)
                    .font(.system(size: 24))
                    .foregroundStyle(Color(hex: project.color))
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name)
                        .font(MarinaTypography.title)
                    Text(NSString(string: project.root).abbreviatingWithTildeInPath)
                        .font(MarinaTypography.metadata)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
            }
            .padding(16)

            Divider()

            if project.servers.isEmpty {
                VStack(spacing: 10) {
                    Text("No servers in this project yet.")
                        .foregroundStyle(.secondary)
                    Button("Add Server…", action: onAddServer)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(project.servers) { server in
                        if let runtime = supervisor.runtime(for: server.id) {
                            // Same gesture as the sidebar, so the order can be
                            // arranged from whichever list is already on screen.
                            SidebarDropTarget(enabled: true) { drop in
                                guard drop.kind == .server, drop.id != server.id else { return false }
                                supervisor.moveServer(id: drop.id, ontoServer: server.id)
                                return true
                            } content: {
                                ProjectServerRow(runtime: runtime) { onSelectServer(server.id) }
                            }
                            .draggable(SidebarDrag.server(server.id))
                        }
                    }
                }
                .listStyle(.inset)
                .animation(Motion.reorder, value: project.servers.map(\.id))
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    supervisor.startProject(project.id)
                } label: {
                    Label("Start All", systemImage: "play.fill")
                }
                .help("Start every server in this project")

                Button {
                    supervisor.stopProject(project.id)
                } label: {
                    Label("Stop All", systemImage: "stop.fill")
                }
                .help("Stop every server in this project")

                Button(action: onAddServer) {
                    Label("Add Server", systemImage: "plus")
                }

                Button(action: onEdit) {
                    Label("Edit Project", systemImage: "slider.horizontal.3")
                }
            }
        }
        .navigationTitle(project.name)
    }
}

private struct ProjectServerRow: View {
    @ObservedObject var runtime: ServerRuntime
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(state: runtime.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(runtime.config.name)
                    .font(MarinaTypography.bodyMedium)
                Text(runtime.config.command)
                    .font(MarinaTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(runtime.state.label)
                .font(MarinaTypography.label)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
                .animation(Motion.state, value: runtime.state)
            StartStopButton(runtime: runtime)
                .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onSelect)
    }
}
