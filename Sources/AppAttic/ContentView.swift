import AppAtticScan
import AppKit
import Foundation
import SwiftUI

/// Width of the detail inspector beside each list page.
private let inspectorWidth: CGFloat = 320

func formatDate(_ iso: String?) -> String {
    guard let iso = iso, !iso.isEmpty else { return "-" }
    guard let d = parseISODate(iso) else { return String(iso.prefix(10)) }
    return TimestampFormat.string(from: d)
}

/// One decimal, with the locale's decimal separator and grouping.
///
/// `duration_s` comes back out of `last-scan.json`, where a `1e999` decodes to
/// an infinity, so a value the formatter would print as "∞" is clamped to the
/// 0.0 a scan that measured no time reports. The report JSON gets the same
/// treatment in `ScanResult.reportDuration()`.
func formatSeconds(_ seconds: Double) -> String {
    let s = seconds.isFinite && seconds > 0 ? seconds : 0
    return s.formatted(.number.precision(.fractionLength(1)))
}

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case overview = "Overview"
    case leftovers = "Leftovers"
    case stale = "Stale Apps"
    case outdated = "Outdated"
    case packages = "Packages"
    case diskUsage = "Disk Usage"
    case settings = "Settings"
    var id: Self { self }

    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .leftovers: return "trash"
        case .stale: return "hourglass"
        case .outdated: return "arrow.up.circle"
        case .packages: return "shippingbox"
        case .diskUsage: return "internaldrive"
        case .settings: return "gearshape"
        }
    }

    var hasSearch: Bool {
        self == .leftovers || self == .stale || self == .outdated || self == .packages
    }
}

/// The three destructive actions the action bar can start. One type instead of
/// a mode string, so the button label, the alert title, and the run that
/// follows are each a switch with no third copy of the list to keep in step.
private enum ConfirmMode {
    case update
    case markManual
    case delete

    var actionLabel: String {
        switch self {
        case .update: return "Update"
        case .markManual: return "Mark Manual"
        case .delete: return "Delete"
        }
    }
}

/// Native empty state: symbol, title, one line of detail, optional action.
/// `ContentUnavailableView` is macOS 14; the package floor is 13.
struct EmptyStateView: View {
    let symbol: String
    let title: String
    let detail: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(detail)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ContentView: View {
    @StateObject var vm = ScannerViewModel()
    @ViewState private var selected: SidebarItem = ContentView.initialSidebarItem
    @ViewState private var leftoverSel: String? = nil
    @ViewState private var staleSel: String? = nil
    @ViewState private var outdatedSel: String? = nil
    @ViewState private var packageSel: String? = nil
    @ViewState private var packageFilter: PackageListFilter = .all
    @ViewState private var showScript = false
    @ViewState private var showConfirm = false
    @ViewState private var confirmMode = ConfirmMode.delete
    @ViewState private var includeSystem = false
    @ViewState private var confirmDelete = true
    @ViewState private var settingsLoadFailed = false
    @ViewState private var settingsLoadError = ""
    /// Whether a backup is there to restore. Asked for once at launch and
    /// re-asked after a restore, so the button is disabled rather than
    /// failing on click when there is nothing to put back.
    @ViewState private var settingsBackupIsThere = false
    @ViewState private var scriptCopied = false

    /// Read once: the page cannot change while the window is open, and a
    /// misconfigured `APPATTIC_PAGE` is reported once, not on every rebuild.
    private static let initialSidebarItem: SidebarItem = {
        let resolved = resolveStartPage()
        if let warning = resolved.warning {
            FileHandle.standardError.write(Data((warning + "\n").utf8))
        }
        switch resolved.page {
        case .overview: return .overview
        case .leftovers: return .leftovers
        case .stale: return .stale
        case .outdated: return .outdated
        case .packages: return .packages
        case .disk: return .diskUsage
        case .settings: return .settings
        }
    }()

    private var packageRows: [PackageEntry] { vm.packageRows(filter: packageFilter) }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .onAppear {
            settingsBackupIsThere = FileManager.default.fileExists(
                atPath: settingsBackupURL().path)
            do {
                let settings = try loadSettings()
                includeSystem = settings.includeSystem
                confirmDelete = settings.confirmDelete
                vm.ignoredLeftovers = Set(settings.ignoredLeftoverPaths)
                vm.start(includeSystem: includeSystem)
            } catch {
                settingsLoadFailed = true
                // The wording the user reads, kept for `persistSettings` to
                // re-show: the raw description names the account's home path
                // and says nothing about what AppAttic will not overwrite.
                settingsLoadError = settingsErrorUserMessage(error)
                vm.errorMessage = settingsErrorUserMessage(error)
                vm.holdsSettingsError = true
            }
        }
        .alert(confirmTitle, isPresented: $showConfirm) {
            Button("Cancel", role: .cancel) { showConfirm = false }
            Button(confirmMode.actionLabel, role: confirmMode == .delete ? .destructive : nil) {
                runAction(confirmMode)
            }
        }
        .sheet(isPresented: $showScript) {
            scriptSheet
        }
    }

    @ViewBuilder
    private var detail: some View {
        let page = Group {
            if let error = vm.errorMessage, vm.scanData == nil, !vm.isScanning {
                errorState(error)
            } else {
                detailBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .safeAreaInset(edge: .top, spacing: 0) { errorBanner }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if vm.selectionCount > 0 { actionBar }
        }
        .navigationTitle(selected.rawValue)
        .navigationSubtitle(windowSubtitle)
        .toolbar { toolbarContent }
        if selected.hasSearch && vm.scanData != nil {
            page.searchable(text: $vm.searchText, placement: .toolbar, prompt: "Search \(selected.rawValue)")
        } else {
            page
        }
    }

    /// Every action bar button and the confirm alert end here, so the three
    /// actions differ only by which `execute` they call. The script sheet
    /// stays up while the run works and closes when it reports back.
    private func runAction(_ mode: ConfirmMode) {
        let after: (Bool) -> Void = { ok in
            showScript = false
            if ok { vm.scan(includeSystem: includeSystem) }
        }
        switch mode {
        case .update: vm.executeUpdate(then: after)
        case .markManual: vm.executeMarkManual(then: after)
        case .delete: vm.executeCleanup(then: after)
        }
    }

    /// `confirmDelete` off means the button acts at once; on, the alert asks
    /// first and the alert calls `runAction` itself.
    private func requestAction(_ mode: ConfirmMode) {
        confirmMode = mode
        if confirmDelete {
            showConfirm = true
        } else {
            runAction(mode)
        }
    }

    private var confirmTitle: String {
        switch confirmMode {
        case .update:
            let managers = vm.outdatedRows
                .filter { vm.selectedOutdated.contains($0.id) }
                .map(\.manager)
            return updateConfirmTitle(count: vm.selectedOutdated.count, managers: managers)
        case .markManual:
            return "Mark \(vm.selectedMarkManual.count) packages as manually installed?"
        case .delete:
            return "Delete \(vm.cleanupSelectionCount) selected items? This runs the cleanup script now. Steam may still ask you to confirm."
        }
    }

    // MARK: - Sidebar and window chrome

    private var sidebarSelection: Binding<SidebarItem?> {
        Binding(
            get: { selected },
            set: { item in
                if let item, item != selected { selected = item }
            }
        )
    }

    var sidebar: some View {
        List(selection: sidebarSelection) {
            Section {
                sidebarRow(.overview)
            }
            Section("Review") {
                sidebarRow(.leftovers)
                sidebarRow(.stale)
                sidebarRow(.outdated)
                sidebarRow(.packages)
            }
            Section("Tools") {
                sidebarRow(.diskUsage)
                sidebarRow(.settings)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
    }

    private func sidebarRow(_ item: SidebarItem) -> some View {
        Label(item.rawValue, systemImage: item.symbol)
            .badge(sidebarCount(item) ?? 0)
            .tag(item)
    }

    func sidebarCount(_ item: SidebarItem) -> Int? {
        guard let totals = vm.scanData?.totals else { return nil }
        let count: Int
        switch item {
        case .leftovers:
            count = visibleOrphanCount
        case .stale:
            count = vm.listedStaleCount
        case .outdated:
            count = totals.outdated_apps ?? 0
        case .packages:
            count = vm.allPackages.count
        default:
            return nil
        }
        return count == 0 ? nil : count
    }

    /// The scan line while a scan runs; otherwise the page's row count and the
    /// last scan's status, which the toolbar used to carry as loose text.
    private var windowSubtitle: String {
        if vm.isScanning { return vm.progressMessage }
        return [toolbarCount, vm.statusText.isEmpty ? nil : vm.statusText]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if vm.isScanning {
                if let fraction = scanProgressFraction(line: vm.progressMessage) {
                    ProgressView(value: fraction)
                        .frame(width: 96)
                        .accessibilityLabel(vm.progressMessage)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(vm.progressMessage)
                }
            }
            if selected == .packages {
                Picker("Show", selection: $packageFilter) {
                    Text("All").tag(PackageListFilter.all)
                    Text("Leaves").tag(PackageListFilter.leaves)
                    Text("Globals").tag(PackageListFilter.globals)
                }
                .pickerStyle(.segmented)
                .help("Which packages to list")
            }
            if canSelectAll {
                Button {
                    toggleSelectAll()
                } label: {
                    Label(
                        allVisibleSelected ? "Deselect All" : "Select All",
                        systemImage: allVisibleSelected ? "checklist.unchecked" : "checklist.checked"
                    )
                }
                .disabled(vm.isScanning)
                .help(allVisibleSelected ? "Remove every listed row from the selection" : "Include every listed row")
            }
            Button {
                rescan()
            } label: {
                Label("Rescan", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r")
            .disabled(vm.isScanning)
            .help("Scan again (⌘R)")
        }
    }

    private var toolbarCount: String? {
        switch selected {
        case .leftovers:
            return leftoverCountLabel
        case .stale:
            return staleCountLabel
        case .outdated:
            return outdatedCountLabel
        case .packages:
            return packageCountLabel
        default:
            return nil
        }
    }

    @ViewBuilder
    private var errorBanner: some View {
        if let error = vm.errorMessage, vm.scanData != nil || vm.isScanning {
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.appRed)
                        .accessibilityHidden(true)
                    Text(error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    Button("Dismiss") {
                        vm.errorMessage = nil
                        vm.holdsSettingsError = false
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()
            }
            .background(.bar)
        }
    }

    func errorState(_ error: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Color.appRed)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(vm.holdsSettingsError ? "Settings could not be loaded" : "Scan failed")
                .font(.title3.weight(.semibold))
            Text(error)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .textSelection(.enabled)
            if vm.holdsSettingsError {
                Text(settingsLoadRecoveryHint())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                // The backup is the only copy of the ignore list once this
                // file is unreadable, and `restoreSettingsBackup` checks it
                // loads before it puts it back and keeps what was here as
                // `settings.json.bad`, so this button cannot be the step that
                // loses the state. A machine with no backup is told so rather
                // than offered a restore that cannot happen.
                Button("Restore from Backup") { restoreSettingsFromBackup() }
                    .padding(.top, 4)
                    .disabled(!settingsBackupIsThere)
                if !settingsBackupIsThere {
                    Text("There is no settings backup to restore.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
            } else {
                Button("Rescan") { rescan() }
                    .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    var detailBody: some View {
        switch selected {
        case .overview:
            overview
        case .leftovers:
            leftoverPage
        case .stale:
            stalePage
        case .outdated:
            outdatedPage
        case .packages:
            packagePage
        case .diskUsage:
            DiskUsageView()
        case .settings:
            settings
        }
    }

    // MARK: - Overview

    private var overview: some View {
        let firstScan = vm.isScanning && vm.scanData == nil
        let leftoverRows = vm.overviewLeftovers
        let staleRows = vm.overviewStale
        let outdatedRows = vm.overviewOutdated
        let nothingListed = leftoverRows.isEmpty && staleRows.isEmpty && outdatedRows.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            overviewStats(firstScan: firstScan, staleRows: staleRows)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            Divider()
            if firstScan {
                overviewWhileFirstScan
            } else if nothingListed {
                overviewNothingListed
            } else {
                List {
                    if !leftoverRows.isEmpty {
                        Section("Largest leftovers") {
                            ForEach(Array(leftoverRows.prefix(12)), id: \.path) { item in
                                overviewRow(leftoverName(item), leftoverWhat(item), leftoverSizeLabel(item)) {
                                    vm.searchText = ""
                                    leftoverSel = item.path
                                    selected = .leftovers
                                }
                            }
                        }
                    }
                    if !staleRows.isEmpty {
                        Section("Largest stale apps") {
                            ForEach(Array(staleRows.prefix(12)), id: \.path) { item in
                                overviewRow(item.name, staleOverviewDetail(item), staleSizeLabel(item)) {
                                    vm.searchText = ""
                                    staleSel = item.path
                                    selected = .stale
                                }
                            }
                        }
                    }
                    if !outdatedRows.isEmpty {
                        Section("Outdated packages") {
                            ForEach(Array(outdatedRows.prefix(12)), id: \.id) { item in
                                overviewRow(
                                    item.displayName,
                                    outdatedSummaryFallback(item),
                                    outdatedVersionText(
                                        current: item.current_version,
                                        latest: item.latest_version,
                                        untrusted: item.kind == "untrusted"
                                    )
                                ) {
                                    vm.searchText = ""
                                    outdatedSel = item.id
                                    selected = .outdated
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Instruments and the three lists stay on screen before the first result.
    /// Each section names what the scan is doing.
    private var overviewWhileFirstScan: some View {
        let progress = vm.progressMessage.isEmpty ? "Scanning…" : vm.progressMessage
        return List {
            ForEach(["Largest leftovers", "Largest stale apps", "Outdated packages"], id: \.self) { title in
                Section(title) {
                    Text(progress)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
    }

    @ViewBuilder
    private var overviewNothingListed: some View {
        if vm.scanData != nil {
            let packageCount = vm.allPackages.count
            if packageCount > 0 {
                EmptyStateView(
                    symbol: "shippingbox",
                    title: "Open Packages to review",
                    detail: packageCount == 1
                        ? "1 unused package is listed on the Packages page."
                        : "\(packageCount) unused packages are listed on the Packages page.",
                    actionTitle: "Open Packages"
                ) {
                    selected = .packages
                }
            } else if vm.scanData?.incomplete == true {
                let copy = dashboardIncompleteCopy()
                EmptyStateView(symbol: "exclamationmark.circle", title: copy.title, detail: copy.detail)
            } else {
                EmptyStateView(
                    symbol: "checkmark.circle",
                    title: "Nothing to review",
                    detail: "No leftover data, stale apps, outdated packages, or unused packages in this scan."
                )
            }
        }
    }

    private func overviewStats(firstScan: Bool, staleRows: [SoftwareItem]) -> some View {
        let mark = overviewInstrumentValue(scanningWithoutResults: true, finished: "")
        let totals = vm.scanData?.totals
        func value(_ finished: @autoclosure () -> String) -> String {
            firstScan || totals == nil ? mark : finished()
        }
        return HStack(alignment: .top, spacing: 28) {
            overviewStat("Installed", value("\(totals?.apps_installed ?? 0)"))
            overviewStat("Leftovers", value("\(visibleOrphanCount)"), Color.appRed)
            overviewStat("Leftover data", value(leftoverDataLabel), Color.appRed)
            overviewStat(
                "Stale",
                value(overviewStaleTotalLabel(
                    count: vm.listedStaleCount,
                    bytes: staleReclaimableBytes(staleRows),
                    unmeasured: staleUnmeasuredCount(staleRows)
                )),
                Color.appYellow
            )
            overviewStat("Outdated", value("\(totals?.outdated_apps ?? 0)"), Color.appYellow)
            overviewStat("Packages", value("\(vm.allPackages.count)"))
            overviewStat("Last scan", firstScan ? mark : lastScanLabel, .secondary)
            Spacer(minLength: 0)
        }
    }

    private var lastScanLabel: String {
        guard let data = vm.scanData else { return "Never" }
        let when = formatDate(data.scanned_at)
        if data.from_cache == true {
            return "\(when), cached"
        }
        return "\(when), \(formatSeconds(data.duration_s))s"
    }

    func overviewStat(_ label: String, _ value: String, _ color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }

    func overviewRow(_ name: String, _ detail: String, _ trailing: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .lineLimit(1)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(trailing)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(detail), \(trailing)")
    }

    private func emptyCopy(
        title: String,
        detail: String,
        packageCheck: Bool = false,
        producedCount: Int = 0
    ) -> (title: String, detail: String) {
        if let pending = dashboardPendingCopy(
            scanning: vm.isScanning,
            hasResults: vm.scanData != nil,
            progress: vm.progressMessage
        ) {
            return (pending.title, pending.detail)
        }
        // A search over rows that arrived is a miss. A search over a package
        // list that never arrived stays the incomplete copy.
        if packageCheck, vm.scanData?.incomplete == true,
           !emptySearchIsMiss(unfilteredCount: producedCount, search: vm.searchText) {
            let copy = dashboardIncompleteCopy()
            return (copy.title, copy.detail)
        }
        return (title, detail)
    }

    // MARK: - List pages

    private func includeCheckbox(_ isOn: Binding<Bool>, name: String) -> some View {
        Toggle("Include \(name)", isOn: isOn)
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(vm.isScanning)
    }

    var leftoverPage: some View {
        let rows = vm.leftoverRows
        let selectedPath = resolvedSelection(leftoverSel, visibleIds: rows.map(\.path))
        let empty = emptyCopy(title: "No leftover data", detail: leftoverEmptyDetail)
        return HStack(spacing: 0) {
            listPane(isEmpty: rows.isEmpty, symbol: "trash", emptyTitle: empty.title, emptyDetail: empty.detail) {
                Table(rows, selection: $leftoverSel) {
                    TableColumn("") { item in
                        includeCheckbox(leftoverToggle(item.path), name: leftoverName(item))
                    }
                    .width(20)
                    TableColumn("Name") { item in
                        Text(leftoverName(item))
                            .foregroundStyle(leftoverNameColor(item))
                    }
                    .width(min: 120, ideal: 200)
                    TableColumn("Location") { item in
                        Text(leftoverLocationLabel(rootLabel: item.root, extraCount: item.extra_paths?.count ?? 0))
                            .foregroundStyle(leftoverSecondaryColor(item))
                    }
                    .width(min: 80, ideal: 130, max: 200)
                    TableColumn("Modified") { item in
                        Text(formatDate(item.mtime))
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 72, ideal: 96, max: 130)
                    TableColumn("Size") { item in
                        sizeCell(leftoverSizeLabel(item))
                    }
                    .width(min: 64, ideal: 84, max: 120)
                }
            }
            if let item = rows.first(where: { $0.path == selectedPath }) {
                leftoverInspector(item)
            } else {
                inspectorPlaceholder("Select a leftover", "What it is, why it was flagged, plus path and size.")
            }
        }
    }

    private var leftoverCountLabel: String {
        visibleRowCount(
            scanning: vm.isScanning, hasResults: vm.scanData != nil,
            count: vm.leftoverRows.count, one: "leftover", many: "leftovers"
        )
    }

    var stalePage: some View {
        let rows = vm.staleRows
        let selectedPath = resolvedSelection(staleSel, visibleIds: rows.map(\.path))
        let finishedDetail = vm.searchText.isEmpty
            ? (vm.includeSystem
                ? "No remove, review, or system apps in this scan."
                : "No remove or review candidates.")
            : "No stale apps match this search."
        let empty = emptyCopy(title: "No stale apps", detail: finishedDetail)
        return HStack(spacing: 0) {
            listPane(isEmpty: rows.isEmpty, symbol: "hourglass", emptyTitle: empty.title, emptyDetail: empty.detail) {
                Table(rows, selection: $staleSel) {
                    TableColumn("") { item in
                        if StaleTier.isSelectable(item.tierKind) {
                            includeCheckbox(staleToggle(item.path), name: item.name)
                        }
                    }
                    .width(20)
                    TableColumn("Name") { item in
                        Text(item.name)
                    }
                    .width(min: 120, ideal: 200)
                    TableColumn("Status") { item in
                        Text(item.outdated == true ? "\(displayTier(item.tier)) · out" : displayTier(item.tier))
                            .foregroundStyle(tierColor(item.tier))
                    }
                    .width(min: 64, ideal: 88, max: 130)
                    TableColumn("Last Used") { item in
                        Text(formatDate(item.last_used))
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 72, ideal: 96, max: 130)
                    TableColumn("Size") { item in
                        sizeCell(staleSizeLabel(item))
                    }
                    .width(min: 64, ideal: 84, max: 120)
                }
            }
            if let item = rows.first(where: { $0.path == selectedPath }) {
                staleInspector(item)
            } else {
                inspectorPlaceholder("Select an app", "What it is, why it was flagged, plus path and size.")
            }
        }
    }

    private var staleCountLabel: String {
        visibleRowCount(
            scanning: vm.isScanning, hasResults: vm.scanData != nil,
            count: vm.staleRows.count, one: "stale app", many: "stale apps"
        )
    }

    var outdatedPage: some View {
        let rows = vm.outdatedRows
        let selectedId = resolvedSelection(outdatedSel, visibleIds: rows.map(\.id))
        let empty = emptyCopy(
            title: "No outdated packages",
            detail: vm.searchText.isEmpty
                ? "Brew, Flatpak, Snap, apt, pacman, AUR, dnf, yum, zypper, and the App Store reported nothing, or those tools are not installed."
                : "No outdated packages match this search.",
            packageCheck: true,
            producedCount: vm.scanData?.outdated?.count ?? 0
        )
        return HStack(spacing: 0) {
            listPane(isEmpty: rows.isEmpty, symbol: "arrow.up.circle", emptyTitle: empty.title, emptyDetail: empty.detail) {
                Table(rows, selection: $outdatedSel) {
                    TableColumn("") { item in
                        if item.updatable {
                            includeCheckbox(outdatedToggle(item.id), name: item.displayName)
                        }
                    }
                    .width(20)
                    TableColumn("Name") { item in
                        Text(item.displayName)
                    }
                    .width(min: 120, ideal: 200)
                    TableColumn("Manager") { item in
                        Text(item.manager.replacingOccurrences(of: "-", with: " "))
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 64, ideal: 96, max: 160)
                    TableColumn(outdatedVersionColumnTitle()) { item in
                        Text(outdatedVersionText(
                            current: item.current_version,
                            latest: item.latest_version,
                            untrusted: item.kind == "untrusted"
                        ))
                        .monospacedDigit()
                        .foregroundStyle(Color.appYellow)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 96, ideal: 140, max: 200)
                }
            }
            if let item = rows.first(where: { $0.id == selectedId }) {
                outdatedInspector(item)
            } else {
                inspectorPlaceholder("Select a package", "What it is, why it is listed, plus current and latest versions.")
            }
        }
    }

    private var outdatedCountLabel: String {
        visibleRowCount(
            scanning: vm.isScanning, hasResults: vm.scanData != nil,
            count: vm.outdatedRows.count, one: "outdated package", many: "outdated packages"
        )
    }

    var packagePage: some View {
        let rows = packageRows
        let selectedId = resolvedSelection(packageSel, visibleIds: rows.map(\.id))
        let produced = filterPackages(vm.allPackages, filter: packageFilter, search: "").count
        let empty = emptyCopy(
            title: "No unused packages",
            detail: packageEmptyDetail,
            packageCheck: true,
            producedCount: produced
        )
        return HStack(spacing: 0) {
            listPane(isEmpty: rows.isEmpty, symbol: "shippingbox", emptyTitle: empty.title, emptyDetail: empty.detail) {
                Table(rows, selection: $packageSel) {
                    TableColumn("") { item in
                        includeCheckbox(packageToggle(item.id), name: item.name)
                    }
                    .width(20)
                    TableColumn("Name") { item in
                        Text(item.name)
                    }
                    .width(min: 120, ideal: 200)
                    TableColumn("Manager") { item in
                        Text(item.manager.replacingOccurrences(of: "-", with: " "))
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 64, ideal: 96, max: 160)
                    TableColumn("Kind") { item in
                        Text(item.kind == "global" ? "Global" : "Orphan")
                            .foregroundStyle(item.kind == "global" ? Color.appYellow : Color.appRed)
                    }
                    .width(min: 56, ideal: 72, max: 110)
                    TableColumn("Size") { item in
                        sizeCell(packageSizeLabel(item))
                    }
                    .width(min: 64, ideal: 84, max: 120)
                }
            }
            if let item = rows.first(where: { $0.id == selectedId }) {
                packageInspector(item)
            } else {
                inspectorPlaceholder(
                    "Select a package",
                    "Orphan distro packages and user-global language tools. Remove or mark-manual after confirm."
                )
            }
        }
    }

    private var packageCountLabel: String {
        visibleRowCount(
            scanning: vm.isScanning, hasResults: vm.scanData != nil,
            count: packageRows.count, one: "package", many: "packages"
        )
    }

    private var packageEmptyDetail: String {
        if !vm.searchText.isEmpty {
            return "No packages match this search."
        }
        switch packageFilter {
        case .leaves:
            return "No distro orphans. apt/pacman/dnf/zypper reported nothing, or those tools are not installed."
        case .globals:
            return "No user-global npm, pnpm, bun, pipx, or uv tools."
        case .all:
            return "No distro orphans or language globals. Missing package managers simply have nothing to list."
        }
    }

    private func sizeCell(_ label: String) -> some View {
        Text(label)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    func listPane<Rows: View>(
        isEmpty: Bool,
        symbol: String,
        emptyTitle: String,
        emptyDetail: String,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        Group {
            if isEmpty {
                if !vm.searchText.isEmpty {
                    EmptyStateView(
                        symbol: "magnifyingglass",
                        title: emptyTitle,
                        detail: emptyDetail,
                        actionTitle: "Clear Search"
                    ) {
                        vm.searchText = ""
                    }
                } else {
                    EmptyStateView(symbol: symbol, title: emptyTitle, detail: emptyDetail)
                }
            } else {
                rows()
            }
        }
        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Row helpers

    func leftoverName(_ item: LeftoverItem) -> String {
        leftoverDisplayName(name: item.name, extraPaths: item.extra_paths ?? [])
    }

    func leftoverWhat(_ item: LeftoverItem) -> String {
        leftoverWhatText(
            rootLabel: item.root,
            kind: item.kind,
            name: item.name,
            extraPaths: item.extra_paths ?? [],
            storedSummary: item.summary,
            shadows: item.shadows
        )
    }

    func leftoverWhy(_ item: LeftoverItem) -> String {
        leftoverWhyText(
            rootLabel: item.root,
            kind: item.kind,
            extraPaths: item.extra_paths ?? [],
            storedReason: item.reason,
            shadows: item.shadows
        )
    }

    func leftoverNameColor(_ item: LeftoverItem) -> Color {
        item.leftoverStatus == .shadow ? Color.appYellow : .primary
    }

    func leftoverSecondaryColor(_ item: LeftoverItem) -> Color {
        item.leftoverStatus == .shadow ? Color.appYellow.opacity(shadowLocationOpacity()) : .secondary
    }

    func leftoverStatusColor(_ item: LeftoverItem) -> Color {
        if item.leftoverStatus == .orphaned { return Color.appRed }
        if item.leftoverStatus == .shadow { return Color.appYellow }
        return .primary
    }

    func staleOverviewDetail(_ item: SoftwareItem) -> String {
        let what = softwareDisplaySummary(item)
        let data = item.data_bytes ?? 0
        if data > 0 {
            return "\(what) · \(humanSize(data)) data"
        }
        return what
    }

    func staleWhy(_ item: SoftwareItem) -> String {
        if let reason = item.reason, !reason.isEmpty { return displayStaleReason(reason) }
        return "Flagged as unused or unconfirmed."
    }

    // MARK: - Inspectors

    func leftoverInspector(_ item: LeftoverItem) -> some View {
        inspectorPane(title: leftoverName(item), what: leftoverWhat(item), why: leftoverWhy(item)) {
            Section("Details") {
                infoRow("Kind", item.kind)
                infoRow("Status", displayTier(item.status), color: leftoverStatusColor(item))
                infoRow("Size", leftoverSizeLabel(item), mono: true)
                infoRow("Modified", formatDate(item.mtime))
                infoRow("Location", leftoverLocationLabel(rootLabel: item.root, extraCount: item.extra_paths?.count ?? 0))
                if let owner = item.owner, !owner.isEmpty {
                    infoRow("Owner", owner)
                }
                infoBlock("Path", item.path, mono: true)
                if let extra = item.extra_paths, !extra.isEmpty {
                    infoBlock("Also", extra.joined(separator: "\n"), mono: true)
                }
                if let shadows = item.shadows, !shadows.isEmpty {
                    infoBlock("Shadows", shadows, mono: true)
                }
            }
            Section {
                Toggle("Include in cleanup", isOn: leftoverToggle(item.path))
                HStack {
                    Button(revealLabel) { revealPath(item.path) }
                    Button("Ignore Leftover") {
                        vm.ignoreLeftover(item)
                        leftoverSel = nil
                        persistSettings()
                        // The row is gone and the setting is written, so say so:
                        // nothing on this page says it was hidden, not deleted.
                        if vm.errorMessage == nil {
                            vm.statusText = "Hidden \(leftoverName(item)) from the list. Restore it in Settings."
                        }
                    }
                }
            }
        }
    }

    func staleInspector(_ item: SoftwareItem) -> some View {
        inspectorPane(title: item.name, what: softwareDisplaySummary(item), why: staleWhy(item)) {
            Section("Details") {
                infoRow("Status", displayTier(item.tier), color: tierColor(item.tier))
                infoRow("Source", item.source)
                if let version = item.version, !version.isEmpty {
                    infoRow("Version", version, mono: true)
                }
                if item.outdated == true {
                    infoRow("Latest", item.latest_version ?? "newer available", color: Color.appYellow, mono: true)
                }
                infoRow("Size", staleSizeLabel(item), mono: true)
                infoRow("Last used", formatDate(item.last_used))
                infoRow("Installed", formatDate(item.installed_at))
                if item.running_service == true {
                    infoRow("Service", "Running")
                }
                infoBlock("Path", item.path, mono: true)
                if let paths = item.data_paths, !paths.isEmpty {
                    infoBlock("App data", paths.joined(separator: "\n"), mono: true)
                }
            }
            Section {
                if StaleTier.isSelectable(item.tierKind) {
                    Toggle("Include in cleanup", isOn: staleToggle(item.path))
                }
                Button(revealLabel) { revealPath(item.path) }
            }
        }
    }

    func outdatedInspector(_ item: OutdatedEntry) -> some View {
        let subtitle = (item.title.map { !$0.isEmpty && $0 != item.name } ?? false) ? item.name : nil
        return inspectorPane(
            title: item.displayName,
            subtitle: subtitle,
            what: outdatedSummaryFallback(item),
            why: outdatedReason(item, page: "this page")
        ) {
            Section("Details") {
                infoRow("Manager", item.manager.replacingOccurrences(of: "-", with: " "))
                if item.kind == "untrusted" {
                    infoRow("Status", "untrusted tap", color: Color.appYellow)
                } else {
                    infoRow("Current", versionSlotText(item.current_version), mono: true)
                    infoRow("Latest", versionSlotText(item.latest_version), color: Color.appYellow, mono: true)
                }
            }
            Section {
                if item.updatable {
                    Toggle("Include in update", isOn: outdatedToggle(item.id))
                } else if item.kind == "untrusted" {
                    Text("Listed so you can see it. AppAttic will not trust the tap.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    func packageInspector(_ item: PackageEntry) -> some View {
        inspectorPane(
            title: item.name,
            what: item.summary ?? packageWhatText(manager: item.manager, kind: item.kind),
            why: item.reason ?? packageWhyText(manager: item.manager, kind: item.kind)
        ) {
            Section("Details") {
                infoRow("Manager", item.manager.replacingOccurrences(of: "-", with: " "))
                infoRow(
                    "Kind",
                    item.kind == "global" ? "Global" : "Orphan",
                    color: item.kind == "global" ? Color.appYellow : Color.appRed
                )
                if let version = inspectorVersionText(packages: true, version: item.version) {
                    infoRow("Version", version, mono: true)
                }
                infoRow("Size", packageSizeLabel(item), mono: true)
                if let children = item.children, !children.isEmpty {
                    infoBlock("Depends", children.joined(separator: "\n"), mono: true)
                }
            }
            Section {
                Toggle("Include in remove", isOn: packageToggle(item.id))
                if item.canMarkManual {
                    Toggle("Mark as manually installed", isOn: markManualToggle(item.id))
                }
            }
        }
    }

    /// A grouped form: name and what it is, why it is listed, then the facts
    /// and the actions. A long path scrolls with the form instead of pushing
    /// the actions off the pane.
    func inspectorPane<Content: View>(
        title: String,
        subtitle: String? = nil,
        what: String,
        why: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .textSelection(.enabled)
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Text(what)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.top, 2)
                }
                .padding(.vertical, 2)
            }
            Section("Why") {
                Text(why)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            content()
        }
        .formStyle(.grouped)
        .frame(width: inspectorWidth)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .leading) { Divider() }
    }

    private func inspectorPlaceholder(_ title: String, _ detail: String) -> some View {
        EmptyStateView(symbol: "sidebar.right", title: title, detail: detail)
            .frame(width: inspectorWidth)
            .frame(maxHeight: .infinity)
        .overlay(alignment: .leading) { Divider() }
    }

    func infoRow(_ label: String, _ value: String, color: Color = .primary, mono: Bool = false) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(mono ? .body.monospaced() : .body)
                .foregroundStyle(color)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    /// A value too long for the trailing column of a form row: label above,
    /// value wrapped under it as the row's subtitle.
    func infoBlock(_ label: String, _ value: String, mono: Bool = false) -> some View {
        LabeledContent {
            EmptyView()
        } label: {
            Text(label)
            Text(value)
                .font(mono ? .callout.monospaced() : .callout)
                .textSelection(.enabled)
        }
    }

    // MARK: - Settings

    var settings: some View {
        Form {
            Section("Scan") {
                Toggle(isOn: includeSystemBinding) {
                    Text("Include system apps")
                    Text("Off by default. System apps are easy to misread as unused.")
                }
                .disabled(vm.isScanning)
            }
            Section("Deletion") {
                Toggle(isOn: confirmDeleteBinding) {
                    Text("Confirm before running")
                    Text("Shows an alert before rm, brew uninstall, package remove, or named package updates. Off runs the script immediately.")
                }
            }
            Section {
                if vm.ignoredLeftovers.isEmpty {
                    Text("None. Ignore a leftover from its inspector to hide it on later scans.")
                        .foregroundStyle(.secondary)
                } else {
                    // Collated, not byte order: the Qt window sorts this
                    // same list with a QCollator, and a path with a
                    // non-ASCII name ("Über", "日本語") lands after every
                    // ASCII one in byte order, which reads as unordered to
                    // a German or Japanese user.
                    ForEach(vm.ignoredLeftovers
                        .sorted {
                            collatedBefore(ignoredPathLabel($0), ignoredPathLabel($1),
                                           tieBreak: $0, $1)
                        }, id: \.self) { path in
                        LabeledContent {
                            Button("Show Again") {
                                vm.restoreIgnoredLeftover(path)
                                persistSettings()
                                vm.statusText = "Shown in the list again: "
                                    + ignoredPathLabel(path) + "."
                            }
                        } label: {
                            Text(ignoredPathLabel(path))
                                .font(.body.monospaced())
                                .help(path)
                        }
                    }
                    Button("Clear Ignored Leftovers", role: .destructive) {
                        vm.clearIgnoredLeftovers()
                        persistSettings()
                    }
                }
            } header: {
                Text("Ignored leftovers")
            } footer: {
                if !vm.ignoredLeftovers.isEmpty {
                    Text(ignoredCountLabel)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent("Version", value: appAtticVersion)
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Action bar and script sheet

    var actionBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Text("\(vm.selectionCount) selected")
                if vm.cleanupSelectionCount > 0 {
                    Text(vm.selectionByteLabel)
                        .monospacedDigit()
                        .foregroundStyle(Color.appRed)
                    if vm.selectionLeavesAppData {
                        Text("App data stays")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Clear") { vm.clearSelection() }
                    .disabled(vm.isScanning)
                Button("Preview Script…") {
                    scriptCopied = false
                    showScript = true
                }
                .disabled(vm.isScanning)
                if !vm.selectedOutdated.isEmpty {
                    Button("Update…") { requestAction(.update) }
                        .disabled(vm.isScanning)
                }
                if !vm.selectedMarkManual.isEmpty {
                    Button("Mark Manual…") { requestAction(.markManual) }
                        .disabled(vm.isScanning)
                }
                if vm.hasActionableCleanup {
                    Button("Delete…", role: .destructive) { requestAction(.delete) }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.appRed)
                        .disabled(vm.isScanning)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }

    var scriptSheet: some View {
        let script = vm.generateScript()
        return VStack(alignment: .leading, spacing: 12) {
            Text("Review Script")
                .font(.title3.weight(.semibold))
            Text("Review every line before running.")
                .foregroundStyle(.secondary)
            ScrollView {
                Text(script)
                    .font(.callout.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .separatorColor))
            )
            HStack {
                Button(scriptCopied ? "Copied" : "Copy") {
                    copyScriptToClipboard(script)
                }
                Spacer()
                Button("Done") { showScript = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 400)
    }

    // MARK: - Labels

    private var leftoverEmptyDetail: String {
        if !vm.searchText.isEmpty {
            return "No leftovers match this search."
        }
        let base = "No leftover data from uninstalled apps, and no PATH or desktop overlays hiding package-manager files."
        if vm.ignoredLeftovers.isEmpty { return base }
        return "\(base) \(ignoredCountLabel)"
    }

    private var ignoredCountLabel: String {
        let n = vm.ignoredLeftovers.count
        return n == 1 ? "1 leftover path hidden from the list." : "\(n) leftover paths hidden from the list."
    }

    private var visibleOrphanCount: Int {
        visibleOrphanedLeftovers(vm.scanData?.leftovers ?? [], ignoring: vm.ignoredLeftovers).count
    }

    func leftoverSizeLabel(_ item: LeftoverItem) -> String {
        leftoverSizeText(
            measured: item.size_measured,
            sizeBytes: item.size_bytes ?? 0,
            kind: item.kind,
            root: item.root
        )
    }

    func packageSizeLabel(_ item: PackageEntry) -> String {
        if item.size_measured { return humanSize(item.size_bytes ?? 0) }
        return "unknown"
    }

    func staleSizeLabel(_ item: SoftwareItem) -> String {
        staleSizeText(
            sizeBytes: item.size_bytes ?? 0,
            sizeMeasured: item.size_measured != false,
            dataBytes: item.data_bytes ?? 0,
            dataMeasured: item.data_measured ?? false
        )
    }

    private var leftoverDataLabel: String {
        let items = visibleOrphanedLeftovers(vm.scanData?.leftovers ?? [], ignoring: vm.ignoredLeftovers)
        var bytes = 0
        var sized = 0
        var unsized = 0
        for item in items {
            if item.size_measured, let n = item.size_bytes {
                bytes = addBytes(bytes, n)
                sized += 1
            } else {
                unsized += 1
            }
        }
        return measuredBytesLabel(bytes: bytes, sized: sized, unsized: unsized)
    }

    // MARK: - Settings persistence

    /// Reload a settings file that failed at launch, then scan. The error says
    /// Rescan is the way back, and saving stays refused while the load failed.
    func rescan() {
        if settingsLoadFailed {
            do {
                let settings = try loadSettings()
                includeSystem = settings.includeSystem
                confirmDelete = settings.confirmDelete
                vm.ignoredLeftovers = Set(settings.ignoredLeftoverPaths)
                settingsLoadFailed = false
                settingsLoadError = ""
                vm.holdsSettingsError = false
                vm.errorMessage = nil
            } catch {
                settingsLoadFailed = true
                settingsLoadError = settingsErrorUserMessage(error)
                vm.errorMessage = settingsLoadError
                vm.holdsSettingsError = true
                return
            }
        }
        vm.scan(includeSystem: includeSystem)
    }

    private var includeSystemBinding: Binding<Bool> {
        Binding(
            get: { includeSystem },
            set: { value in
                includeSystem = value
                persistSettings()
                vm.scan(includeSystem: value)
            }
        )
    }

    private var confirmDeleteBinding: Binding<Bool> {
        Binding(
            get: { confirmDelete },
            set: { value in
                confirmDelete = value
                persistSettings()
            }
        )
    }

    func persistSettings() {
        if settingsLoadFailed {
            vm.errorMessage = settingsLoadError
            return
        }
        do {
            try saveSettings(
                AppAtticSettings(
                    includeSystem: includeSystem,
                    confirmDelete: confirmDelete,
                    ignoredLeftoverPaths: vm.ignoredLeftovers.sorted()
                )
            )
            if vm.holdsSettingsError {
                vm.holdsSettingsError = false
                vm.errorMessage = nil
            }
        } catch {
            vm.errorMessage = settingsErrorUserMessage(error)
            vm.holdsSettingsError = true
        }
    }

    /// Put the settings backup back in place of a file that no longer loads,
    /// then carry on as a normal start. The restore is the library's, so it
    /// is the same checked, keep-what-was-there copy the runbook documents:
    /// a backup that does not load changes nothing and is named, and the file
    /// it replaced stays on disk as `settings.json.bad`.
    func restoreSettingsFromBackup() {
        do {
            let restored = try restoreSettingsBackup()
            includeSystem = restored.includeSystem
            confirmDelete = restored.confirmDelete
            vm.ignoredLeftovers = Set(restored.ignoredLeftoverPaths)
            settingsLoadFailed = false
            settingsLoadError = ""
            vm.holdsSettingsError = false
            vm.errorMessage = nil
            settingsBackupIsThere = FileManager.default.fileExists(
                atPath: settingsBackupURL().path)
            vm.start(includeSystem: includeSystem)
        } catch {
            settingsBackupIsThere = FileManager.default.fileExists(
                atPath: settingsBackupURL().path)
            vm.errorMessage = settingsErrorUserMessage(error)
            vm.holdsSettingsError = true
        }
    }

    func ignoredPathLabel(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        let parent = url.deletingLastPathComponent().lastPathComponent
        if parent.isEmpty || parent == "/" {
            return name.isEmpty ? path : name
        }
        return parent + "/" + name
    }

    func copyScriptToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        scriptCopied = pasteboard.setString(text, forType: .string)
        if !scriptCopied {
            vm.errorMessage = "Could not copy the script."
        }
    }

    // MARK: - Selection

    // The selection is read by the run: a cleanup or update script is built
    // from it, and a rescan prunes it. Nothing changes it while either runs.
    func leftoverToggle(_ path: String) -> Binding<Bool> {
        Binding(
            get: { vm.selectedLeftovers.contains(path) },
            set: { on in
                guard !vm.isScanning else { return }
                vm.setLeftoverSelected(path, on)
            }
        )
    }

    func staleToggle(_ path: String) -> Binding<Bool> {
        Binding(
            get: { vm.selectedApps.contains(path) },
            set: { on in
                guard !vm.isScanning else { return }
                vm.setAppSelected(path, on)
            }
        )
    }

    func outdatedToggle(_ id: String) -> Binding<Bool> {
        Binding(
            get: { vm.selectedOutdated.contains(id) },
            set: { on in
                guard !vm.isScanning else { return }
                vm.setOutdatedSelected(id, on)
            }
        )
    }

    func packageToggle(_ id: String) -> Binding<Bool> {
        Binding(
            get: { vm.selectedPackages.contains(id) },
            set: { on in
                guard !vm.isScanning else { return }
                vm.setPackageSelected(id, on)
            }
        )
    }

    func markManualToggle(_ id: String) -> Binding<Bool> {
        Binding(
            get: { vm.selectedMarkManual.contains(id) },
            set: { on in
                guard !vm.isScanning else { return }
                vm.setMarkManualSelected(id, on)
            }
        )
    }

    func selectAllLeftovers() {
        vm.selectedLeftovers = toggleListedSelection(
            selected: vm.selectedLeftovers,
            visible: vm.leftoverRows.map(\.path)
        )
    }

    func selectAllStale() {
        vm.selectedApps = toggleListedSelection(
            selected: vm.selectedApps,
            visible: vm.staleRows.filter { StaleTier.isSelectable($0.tierKind) }.map(\.path)
        )
    }

    func selectAllOutdated() {
        vm.selectedOutdated = toggleListedSelection(
            selected: vm.selectedOutdated,
            visible: vm.outdatedRows.filter(\.updatable).map(\.id)
        )
    }

    func selectAllPackages() {
        vm.selectedPackages = toggleListedSelection(
            selected: vm.selectedPackages,
            visible: packageRows.map(\.id)
        )
        if !packageRows.isEmpty {
            var keep = vm.selectedMarkManual
            for id in packageRows.map(\.id) {
                keep.remove(id)
            }
            vm.selectedMarkManual = keep
        }
    }

    private var canSelectAll: Bool {
        switch selected {
        case .leftovers:
            return !vm.leftoverRows.isEmpty
        case .stale:
            return vm.staleRows.contains { StaleTier.isSelectable($0.tierKind) }
        case .outdated:
            return vm.outdatedRows.contains(where: \.updatable)
        case .packages:
            return !packageRows.isEmpty
        default:
            return false
        }
    }

    private var allVisibleSelected: Bool {
        switch selected {
        case .leftovers:
            return vm.leftoverRows.allSatisfy { vm.selectedLeftovers.contains($0.path) }
        case .stale:
            let paths = vm.staleRows.filter { StaleTier.isSelectable($0.tierKind) }.map(\.path)
            return !paths.isEmpty && paths.allSatisfy { vm.selectedApps.contains($0) }
        case .outdated:
            let ids = vm.outdatedRows.filter(\.updatable).map(\.id)
            return !ids.isEmpty && ids.allSatisfy { vm.selectedOutdated.contains($0) }
        case .packages:
            return !packageRows.isEmpty && packageRows.allSatisfy { vm.selectedPackages.contains($0.id) }
        default:
            return false
        }
    }

    func toggleSelectAll() {
        switch selected {
        case .leftovers:
            selectAllLeftovers()
        case .stale:
            selectAllStale()
        case .outdated:
            selectAllOutdated()
        case .packages:
            selectAllPackages()
        default:
            break
        }
    }

    func displayTier(_ tier: String?) -> String {
        guard let tier, !tier.isEmpty else { return "-" }
        return tier.prefix(1).uppercased() + tier.dropFirst()
    }

    func tierColor(_ tier: String?) -> Color {
        switch tier.flatMap(StaleTier.init(rawValue:)) {
        case .remove:
            return Color.appRed
        case .review:
            return Color.appYellow
        case .keep:
            return Color.appGreen
        default:
            return .secondary
        }
    }

    private var revealLabel: String { "Show in Finder" }

    func revealPath(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
