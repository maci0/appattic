import AppAtticScan
import AppKit
import Foundation
import SwiftUI

struct DiskUsageView: View {
    @ViewState private var volumes: [DiskVolume] = listDiskVolumes()
    @ViewState private var root: DiskUsageNode? = nil
    @ViewState private var scanning = false
    @ViewState private var status = ""
    /// Reported once, by the next finished scan, next to its totals. A message
    /// set before a scan is replaced by the scan's own "Scanning ..." line, and
    /// the scan's result replaces that, so a notice has to wait for the result.
    @ViewState private var notice = ""
    @ViewState private var path = FileManager.default.homeDirectoryForCurrentUser.path
    @ViewState private var selected: DiskUsageNode? = nil
    /// Folders whose child list is past the cap and the user asked to see.
    @ViewState private var expandedFolders: Set<String> = []
    /// The node waiting for the trash confirmation. Moving to Trash is not
    /// undoable from here, so the button arms this instead of deleting.
    @ViewState private var pendingTrash: DiskUsageNode? = nil
    @ViewState private var activeScan: ScanTicket? = nil

    /// A walk started before the one the user asked for last. Cancelled, not
    /// merely ignored: a full-tree walk holds its whole node tree until the
    /// main queue takes the result, so a superseded walk left running keeps that
    /// memory for the length of its own tree.
    private final class ScanTicket: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    /// Rows drawn per folder. The cap keeps a folder with thousands of entries
    /// from building thousands of views, but a silent cut reads as the whole
    /// folder, so the rest are counted in a closing row.
    private static let maxRowsPerFolder = 40

    /// One outline row: a folder or file, or the closing "N more" row of a
    /// capped folder. Children are built when the outline expands a row, so a
    /// deep tree costs only what is on screen.
    private struct DiskRow: Identifiable {
        let id: String
        let node: DiskUsageNode?
        let hiddenCount: Int
        let parentPath: String
        let expanded: Set<String>

        static func of(_ node: DiskUsageNode, expanded: Set<String>) -> DiskRow {
            DiskRow(id: node.path, node: node, hiddenCount: 0, parentPath: "", expanded: expanded)
        }

        var children: [DiskRow]? {
            guard let node, !node.children.isEmpty else { return nil }
            let limit = expanded.contains(node.path) ? node.children.count : DiskUsageView.maxRowsPerFolder
            var rows = node.children.prefix(limit).map { DiskRow.of($0, expanded: expanded) }
            let hidden = node.children.count - rows.count
            if hidden > 0 {
                rows.append(DiskRow(
                    id: DiskRow.moreID(node.path), node: nil, hiddenCount: hidden,
                    parentPath: node.path, expanded: expanded))
            }
            return rows
        }

        static func moreID(_ parent: String) -> String { "\u{0}more:" + parent }
    }

    var body: some View {
        Group {
            if scanning && root == nil {
                EmptyStateView(
                    symbol: "internaldrive",
                    title: "Measuring",
                    detail: status.isEmpty ? "Scanning…" : status,
                    actionTitle: "Stop"
                ) {
                    stopScan()
                }
            } else if let root {
                tree(root)
            } else {
                devices
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .safeAreaInset(edge: .top, spacing: 0) { scanBar }
        .alert(trashConfirmTitle, isPresented: trashConfirmBinding) {
            Button("Cancel", role: .cancel) { pendingTrash = nil }
            Button("Move to Trash", role: .destructive) {
                if let node = pendingTrash { trash(node) }
                pendingTrash = nil
            }
        }
    }

    private var scanBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("Scan Home") { scan(FileManager.default.homeDirectoryForCurrentUser.path) }
                    .disabled(scanning)
                Button("Scan File System") { scan("/") }
                    .disabled(scanning)
                TextField("Folder path", text: $path)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !scanning && !path.isEmpty { scan(path) } }
                Button("Scan Path") { scan(path) }
                    .disabled(scanning || path.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            // A rescan (after a Trash, or a second root) keeps the tree on
            // screen under a progress line. Replacing the page with one line
            // of text took away the result the user was reading, and left a
            // blank pane with no way back.
            if scanning && root != nil {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(status.isEmpty ? "Scanning…" : status)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Stop") { stopScan() }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .accessibilityElement(children: .combine)
            }
            Divider()
        }
        .background(.bar)
    }

    private func tree(_ root: DiskUsageNode) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    self.root = nil
                    self.selected = nil
                } label: {
                    Label("Devices", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                Text(root.path)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(humanSize(root.metric(allocatedSize: true)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            List(selection: rowSelection(root)) {
                OutlineGroup(DiskRow.of(root, expanded: expandedFolders).children ?? [], children: \.children) { row in
                    diskRow(row)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            Divider()
            HStack(spacing: 8) {
                if let selected {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: selected.path)])
                    }
                    // The tree under them is the one being replaced by the
                    // running scan, so acting on a row now would act on a
                    // result the window is about to redraw.
                    .disabled(scanning)
                    Button("Move to Trash…") {
                        guard selected.path != root.path else { return }
                        pendingTrash = selected
                    }
                    .disabled(scanning || selected.path == root.path)
                }
                Spacer()
                Text(scanning ? "" : status)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    /// The outline selects by path. A "N more" row is not a selection: picking
    /// it shows the rest of that folder.
    private func rowSelection(_ root: DiskUsageNode) -> Binding<String?> {
        Binding(
            get: { selected?.path },
            set: { id in
                guard let id else {
                    selected = nil
                    return
                }
                let morePrefix = DiskRow.moreID("")
                if id.hasPrefix(morePrefix) {
                    expandedFolders.insert(String(id.dropFirst(morePrefix.count)))
                    return
                }
                selected = findNode(root, path: id)
            }
        )
    }

    /// Descends only through the child whose path is a prefix of the target,
    /// so a click costs the depth of the row, not the size of the tree.
    private func findNode(_ node: DiskUsageNode, path: String) -> DiskUsageNode? {
        var current = node
        while current.path != path {
            guard let next = current.children.first(where: {
                path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/")
            }) else { return nil }
            current = next
        }
        return current
    }

    @ViewBuilder
    private func diskRow(_ row: DiskRow) -> some View {
        if let node = row.node {
            HStack(spacing: 6) {
                Image(systemName: node.isDir ? "folder" : "doc")
                    .foregroundStyle(node.isDir ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                Text(diskRowLabel(node))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(humanSize(node.metric(allocatedSize: true)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .tag(row.id)
        } else {
            Text("Show \(row.hiddenCount) more")
                .foregroundStyle(Color.accentColor)
                .tag(row.id)
        }
    }

    func diskRowLabel(_ node: DiskUsageNode) -> String {
        var label = node.name
        if node.unreadable { label += " (unreadable)" }
        if node.mountPoint { label += " (other file system)" }
        return label
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let failure = diskDevicesStatus(status: status, scanning: scanning, hasRoot: false) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.appRed)
                        .accessibilityHidden(true)
                    Text(failure)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()
            }
            List {
                Section("Devices") {
                    ForEach(Array(volumes.enumerated()), id: \.offset) { _, vol in
                        Button {
                            scan(vol.rootPath)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "internaldrive")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(vol.name)
                                    Text(vol.rootPath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(humanSize(vol.bytesTotal))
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
                        .disabled(scanning)
                        .accessibilityLabel("Scan \(vol.name), \(humanSize(vol.bytesTotal))")
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: false))
        }
    }

    /// The alert names the path, not only the last component: two rows can
    /// share a name. A folder says that its contents go with it.
    private var trashConfirmTitle: String {
        guard let node = pendingTrash else { return "Move to Trash?" }
        let whereTo = redactHomePaths(node.path)
        if node.isDir {
            return "Move \(whereTo) to Trash? Everything in it goes too."
        }
        return "Move \(whereTo) to Trash?"
    }

    private var trashConfirmBinding: Binding<Bool> {
        Binding(
            get: { pendingTrash != nil },
            set: { if !$0 { pendingTrash = nil } }
        )
    }

    func scan(_ rootPath: String) {
        activeScan?.cancel()
        let ticket = ScanTicket()
        activeScan = ticket
        scanning = true
        status = "Scanning \(redactHomePaths(rootPath))"
        path = rootPath
        DispatchQueue.global(qos: .userInitiated).async {
            // A missing path used to come back as an unreadable node whose
            // total read as 0 B. Name the problem and do not install that tree.
            do {
                try validateDiskRoot(rootPath)
            } catch {
                DispatchQueue.main.async {
                    guard activeScan === ticket else { return }
                    activeScan = nil
                    scanning = false
                    root = nil
                    selected = nil
                    expandedFolders = []
                    status = (error as? LocalizedError)?.errorDescription ?? redactHomePaths(String(describing: error))
                }
                return
            }
            // One file system: the root is the volume the user picked, and its
            // siblings are separate volumes the walk would double count.
            let tree = scanDiskUsage(root: rootPath, oneFileSystem: true, cancel: { ticket.isCancelled })
            DispatchQueue.main.async {
                // A scan that a newer one superseded says nothing: the newer
                // run owns the state and will write it.
                guard activeScan === ticket else { return }
                activeScan = nil
                root = tree
                // The scan root is the whole walk. Leaving it selected armed
                // Move to Trash for every file under it.
                selected = nil
                expandedFolders = []
                // The device list is read once when the view state is created,
                // so a scan that freed or filled a volume would leave it
                // showing the sizes it had then. `listDiskVolumes` is the
                // mounted-volume list plus a capacity read per volume, cheap
                // enough to redo whenever the tree is re-measured.
                volumes = listDiskVolumes()
                scanning = false
                // A cancelled walk returns what it measured so far, so the tree
                // is real but partial. Printing the same totals a finished scan
                // prints would read as the whole disk.
                let stopped = ticket.isCancelled
                var totals = "\(humanSize(tree.metric(allocatedSize: true))) · \(diskFolderContentsLabel(items: tree.items, unreadable: tree.unreadable))"
                if tree.reportsPartialTotal() {
                    totals += " · some folders could not be read"
                }
                status = [stopped ? "Scan stopped" : nil, notice, totals]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                notice = ""
            }
        }
    }

    /// A stop returns the folders already measured rather than nothing, and
    /// says the totals are partial, so the user can act on them or rescan.
    func stopScan() {
        guard scanning, let ticket = activeScan else { return }
        ticket.cancel()
        notice = "stopped early, totals are partial"
    }

    func trash(_ node: DiskUsageNode) {
        guard node.path != root?.path else { return }
        let url = URL(fileURLWithPath: node.path)
        let name = node.name
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            notice = "Moved \(name) to Trash"
            if let p = root?.path {
                scan(p)
            } else {
                status = notice
                notice = ""
            }
        } catch {
            // A bare NSError description ("The file doesn't exist.") names no
            // action and no path, so the user is left guessing which row failed.
            status = "Could not move \(name) to Trash: "
                + redactHomePaths(error.localizedDescription)
        }
    }
}
