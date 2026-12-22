import AppAtticScan
import Foundation
import SwiftUI

/// The Settings window (⌘,). It edits the same model the main window reads.
struct SettingsView: View {
    @ObservedObject var vm: ScannerViewModel

    var body: some View {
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
                                vm.persistSettings()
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
                        vm.persistSettings()
                    }
                }
            } header: {
                Text("Ignored leftovers")
            } footer: {
                if !vm.ignoredLeftovers.isEmpty {
                    Text(vm.ignoredCountLabel)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent("Version", value: appAtticVersion)
            }
        }
        .formStyle(.grouped)
        .frame(width: settingsWindowWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var includeSystemBinding: Binding<Bool> {
        Binding(
            get: { vm.includeSystemSetting },
            set: { value in
                vm.includeSystemSetting = value
                vm.persistSettings()
                vm.scan(includeSystem: value)
            }
        )
    }

    private var confirmDeleteBinding: Binding<Bool> {
        Binding(
            get: { vm.confirmDelete },
            set: { value in
                vm.confirmDelete = value
                vm.persistSettings()
            }
        )
    }
}

private let settingsWindowWidth: CGFloat = 520

func ignoredPathLabel(_ path: String) -> String {
    let url = URL(fileURLWithPath: path)
    let name = url.lastPathComponent
    let parent = url.deletingLastPathComponent().lastPathComponent
    if parent.isEmpty || parent == "/" {
        return name.isEmpty ? path : name
    }
    return parent + "/" + name
}

// MARK: - Settings persistence

extension ScannerViewModel {
    var ignoredCountLabel: String {
        let n = ignoredLeftovers.count
        return n == 1 ? "1 leftover path hidden from the list." : "\(n) leftover paths hidden from the list."
    }

    private func apply(_ settings: AppAtticSettings) {
        includeSystemSetting = settings.includeSystem
        confirmDelete = settings.confirmDelete
        ignoredLeftovers = Set(settings.ignoredLeftoverPaths)
        settingsLoadFailed = false
        settingsLoadError = ""
    }

    private func holdSettingsError(_ error: Error) {
        // The wording the user reads, kept for `persistSettings` to re-show:
        // the raw description names the account's home path and says nothing
        // about what AppAttic will not overwrite.
        errorMessage = settingsErrorUserMessage(error)
        holdsSettingsError = true
    }

    private func recheckSettingsBackup() {
        settingsBackupIsThere = FileManager.default.fileExists(atPath: settingsBackupURL().path)
    }

    /// Launch: load settings, then start from the scan cache or a fresh scan.
    func loadSettingsAndStart() {
        recheckSettingsBackup()
        do {
            apply(try loadSettings())
            start(includeSystem: includeSystemSetting)
        } catch {
            settingsLoadFailed = true
            settingsLoadError = settingsErrorUserMessage(error)
            holdSettingsError(error)
        }
    }

    /// Reload a settings file that failed at launch, then scan. The error says
    /// Rescan is the way back, and saving stays refused while the load failed.
    func rescan() {
        if settingsLoadFailed {
            do {
                apply(try loadSettings())
                holdsSettingsError = false
                errorMessage = nil
            } catch {
                settingsLoadError = settingsErrorUserMessage(error)
                holdSettingsError(error)
                return
            }
        }
        scan(includeSystem: includeSystemSetting)
    }

    func persistSettings() {
        if settingsLoadFailed {
            errorMessage = settingsLoadError
            return
        }
        do {
            try saveSettings(
                AppAtticSettings(
                    includeSystem: includeSystemSetting,
                    confirmDelete: confirmDelete,
                    ignoredLeftoverPaths: ignoredLeftovers.sorted()
                )
            )
            if holdsSettingsError {
                holdsSettingsError = false
                errorMessage = nil
            }
        } catch {
            holdSettingsError(error)
        }
    }

    /// Put the settings backup back in place of a file that no longer loads,
    /// then carry on as a normal start. The restore is the library's, so it
    /// is the same checked, keep-what-was-there copy the runbook documents:
    /// a backup that does not load changes nothing and is named, and the file
    /// it replaced stays on disk as `settings.json.bad`.
    func restoreSettingsFromBackup() {
        do {
            apply(try restoreSettingsBackup())
            holdsSettingsError = false
            errorMessage = nil
            recheckSettingsBackup()
            start(includeSystem: includeSystemSetting)
        } catch {
            recheckSettingsBackup()
            holdSettingsError(error)
        }
    }
}
