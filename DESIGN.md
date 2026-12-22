---
name: AppAttic
description: Native cleanup utility for leftovers, unused apps, and outdated packages
colors:
  bg: "#ffffff"
  chrome: "#e6e6e6"
  darkBg: "#1e1e1e"
  darkChrome: "#2e2e2e"
  text: "#1f1f1f"
  darkText: "#f5f5f5"
  blue: "#0a84ff"
  red: "#ff453a"
  yellow: "#ffd60a"
  green: "#30d158"
  greenLight: "#1c6e30"
  redLight: "#c01c28"
  yellowLight: "#9e6600"
typography:
  body:
    fontFamily: "system-ui, -apple-system, sans-serif"
    fontSize: "13px"
    fontWeight: 400
    lineHeight: 1.35
  small:
    fontFamily: "system-ui, -apple-system, sans-serif"
    fontSize: "11px"
    fontWeight: 400
    lineHeight: 1.2
  title:
    fontFamily: "system-ui, -apple-system, sans-serif"
    fontSize: "13px"
    fontWeight: 600
    lineHeight: 1.2
  mono:
    fontFamily: "ui-monospace, SFMono-Regular, monospace"
    fontSize: "13px"
    fontWeight: 400
    lineHeight: 1.35
rounded:
  sm: "4px"
  md: "6px"
components:
  sidebar:
    textColor: "{colors.text}"
    width: "210px ideal on macOS, 200px opening width on Qt"
  detail:
    backgroundColor: "{colors.bg}"
    textColor: "{colors.text}"
---

# Design System: AppAttic

## Overview

AppAttic is a native utility. Linux Qt follows the TMOG cockpit rules in [`docs/tmog-design-language.md`](docs/tmog-design-language.md): summary first, dense type, label/value/accent hierarchy, missing values stay on screen, one hue per concept, brightness on live data. Tree actions apply to a parent or to one selected child. Installed software sorts by size, and uninstall is a verb on that list. Phosphor palettes, VFD seven-segment meters, and bloom stay Dave's personal chrome.

Two scan stacks ship. They are not one shared core.

| Surface | UI | Scan |
|---------|----|------|
| macOS | SwiftUI, `Sources/AppAttic` | Swift `AppAtticScan` |
| Linux | C++ Qt 6 Widgets, `ui/linux-qt` | Zig WASM plugins. Native code keeps windows, lists, the inspector, buttons, and system alerts |
| Windows | Not shipped. `Package.swift` has no WinUI target | None |

The Swift CLI (`appattic`) uses `AppAtticScan` and does not load the WASM core. Direction for the Linux core: [`docs/specs/2026-08-26-zig-wasm-core-design.md`](docs/specs/2026-08-26-zig-wasm-core-design.md). Build on the distro you run (Arch, Fedora, Debian/Ubuntu, openSUSE). An Ubuntu-built binary is not assumed to start on Arch. Pacman and apt are the same job through different plugins.

Brand is the product language (leftovers, stale, outdated).

## Colors

The macOS window uses system colors only (window, sidebar material, `.secondary` text, `.bar` material under the action bar); `Theme.swift` adds nothing but the status colors. The Qt window takes every other color from the desktop's `QPalette`: lists, the sidebar, and the inspector fill with `Base`, chrome with `Window`, and secondary text is `PlaceholderText` (`toneFrom` in `ui/linux-qt/main.cpp`). A theme whose placeholder color misses 4.5:1 against `Window` or `Base` gets it stepped toward `Text` until it clears (`aaPaletteWithReadablePlaceholder` in `ui/linux-qt/uistyle.h`). The style draws frames, separators, and group boxes; the window sets no separator color of its own.

Interactive accent is system blue. Status colors: red for orphaned and REMOVE, amber for REVIEW, shadow, and an outdated version, green for KEEP. Rows also carry a text status.

The three status colors are the same bytes in the AppKit window (`Theme.swift`), the Qt window (`toneFrom`), and the CLI (`CliTone` in `CLIParse.swift`). Light: REMOVE `#c01c28`, REVIEW `#9e6600`, KEEP `#1c6e30`. Dark: REMOVE `#ff453a`, REVIEW `#ffd60a`, KEEP `#30d158`. Light KEEP used to be `#248a3d` in the AppKit window and the CLI (4.40:1 on white). It now matches the Qt green. `testLightTonesClearTheContrastFloor` in `tests/AppAtticScanTests/CLIParseTests.swift` measures the light CLI tones against 4.5:1 on white. The CLI reads `COLORFGBG` and falls back to the light set.

The product mark (`packaging/appattic.svg`) uses dark fill `#1e1e1e`, dark chrome `#2e2e2e`, accent `#0a84ff`, KEEP `#30d158`, and REMOVE `#ff453a`.

## Typography

macOS uses the system text styles that `Table`, `Form`, and `List` apply, with no custom sizes; inspector paths use `.callout.monospaced()`. Linux Qt uses the desktop's fonts and bundles none. The `aa*Font` functions in `ui/linux-qt/uistyle.h` name the roles: body is the application font, small is `QFontDatabase::SmallestReadableFont`, mono is `QFontDatabase::FixedFont`, title is the application font at DemiBold, and numeric adds tabular figures (Qt 6.7 and later). Overview totals are title-weight values under sentence-case labels in secondary text. Inspector facts are a `QFormLayout` of "Label:" and value. Paths and scripts use the fixed-width font.

On macOS, spacing comes from the system containers. On Qt, it comes from the style: layouts keep their default margins and spacing, and `aaStyleMargins` reads `PM_Layout*Margin` where a pane sets its own. Widths that scale with text are character counts (`kSearchFieldChars`, `kHintLineChars`).

The Linux sidebar is a `QListWidget` on the `Base` fill with theme icons (`aaThemeIcon`: freedesktop names, then a `QStyle` standard pixmap) and Settings pinned at the bottom. Toolbars are `QToolBar` with icon and text.

## Layout

macOS is a `NavigationSplitView`: a `.sidebar` `List` with SF Symbol rows and count badges in Review and Tools sections, plus detail. The window title is the page name and the subtitle is the count and scan status. The toolbar holds scan progress, the Packages filter, Select All, Rescan (⌘R), and `.searchable` search. List pages are a `Table` (checkbox, name, secondary columns, size) beside a fixed-width grouped-`Form` inspector (`inspectorWidth` in `ContentView.swift`). No `HSplitView` there: it sizes the table past its visible pane and clips the last column. The action bar (count, size, Delete…) sits on `.bar` material when something is checked. Settings is a grouped `Form` in its own window.

Linux is a `QSplitter`: sidebar, then the page. Overview and the list pages have a toolbar: Rescan, then on list pages Select All, and the Packages Kind combo and search at the trailing edge. Settings has none, and Disk Usage carries its own; Rescan stays in the Scan menu (F5). On the Disk Usage toolbar, Stop, Rescan, Up, and Open show the icon alone with the name in the tooltip, so the toolbar fits the default window; Move to Trash keeps its label. A list page is a sortable `QTreeView` beside an inspector in a second `QSplitter`; clicking a header sorts by that column, and each page opens sorted by size, largest first. Outdated has no size column and opens in that same fill order with no sort indicator. The action bar (count, size, Delete and the other verbs) sits under the list when something is checked. The row count and scan progress sit at the trailing edge of the status bar. Settings is a centered column of `QGroupBox` sections (Scan, Deletion, Ignored leftovers) in a scroll area.

Overview is a Summary group of totals (label, value, semantic color on leftovers), then three dense lists in group boxes. The Linux Installed instrument stays "Not scanned" (`linuxInstalledInstrumentText` in `ui/linux-qt/finding.cpp`). Empty structure stays visible while a scan runs. While a scan is running and that page has no rows yet, totals read as in progress and lists show the current plugin plus N/M.

Sidebar items: Overview, Leftovers, Stale Apps, Outdated, Packages, Disk Usage, and Settings on Linux. macOS opens Settings as a `Settings` scene (⌘,, `SettingsView.swift`), and `APPATTIC_PAGE=settings` opens it over the overview. Disk Usage is a device list plus a scan view (tree, rings or treemap, allocated vs apparent, this-file-system-only). Charts are native Qt painting on Linux (`DiskChart` in `ui/linux-qt/diskchart.cpp`). Fills scale value and saturation from the window palette, the highlight color marks the selection, and each cell label uses the better of black or white. macOS shows the tree and the devices. Delete from Disk Usage is Move to Trash after its own confirm, on both shells (`DiskUsageView.swift`, `DiskPage::trashSelected`). That confirm is separate from `confirmDelete`.

Lists are compact rows with a header and secondary columns, sorted by size. Empty, scanning, and error states use short copy. The cleanup script preview is a sheet.

Packages is one dense list, default sort by size, with manager and kind columns. Kind is Orphan (distro auto, nothing still needs it, including dpkg `rc` config remnants), Global (npm/pnpm/bun `-g`, top-level pip user-site, pipx, uv tool, Deno `~/.deno/bin`), or Image (a container image no container uses, from `docker`, `podman`, `nerdctl`, or Apple `container`; `ContainerImages.swift`, CLI and macOS only). AUR outdated uses paru, yay, or pikaur (`-Qua`). Named distro upgrades and package removes run through `pkexec` or `sudo` when the script needs root (`rootcmd` in `Cleanup.swift` and `ui/linux-qt/finding.cpp`). yum is the dnf plugin when `dnf` is missing. PPA source files under `/etc/apt/sources.list.d` show on Leftovers as review. Removing one is `rm` of that file. A segmented toolbar picker (macOS: All, Leaves, Globals, Images) or a combo (Linux: All, Leaves, Globals). Expand a row to see dependency children when the manager gives a tree. Remove the parent and its unused deps, or remove one child when that node is selected alone. Mark as manually installed is a keep verb for apt, pacman, dnf, and zypper. Outdated stays version skew.

The selected list row uses system blue with white text, including secondary columns.

Cleanup membership is a leftover tickbox on Linux (`listMarkUsesTickbox`), an `in` mark on the other Linux lists, and a checkbox column on every macOS table. The inspector toggle and toolbar Select All stay in sync with it.

Do not rebuild leftover, stale, or outdated lists on every scan progress tick. Progress is a status string plus a determinate N/M bar. The string names the plugin that is running.

The leftover inspector has Ignore leftover, which hides that path on later scans until Settings clears the ignore list. Leftovers also lists user overlays (`~/.local/bin`, `~/bin`, `~/.cargo/bin`, `~/.local/share/applications`) that hide a same-named file from a package manager. Those rows use status `shadow` (amber), show the packaged path in the inspector, and cleanup removes only the overlay.

## Confirm

`confirmDelete` defaults to on (`Settings.swift`, `ui/linux-qt/settings.h`). Settings exposes it as "Confirm before running" on macOS and the matching checkbox on Linux. On means delete, package update, and mark-manual show the alert and the script before they run. Off runs that script immediately (`requestAction` in `ContentView.swift`, `confirmDelete` in `ui/linux-qt/main.cpp`). Disk Usage Move to Trash keeps its own alert either way.

## Scan cache

The Swift CLI and the macOS UI reuse a fresh scan cache. The toolbar status reads `cached · scanned <date>` when `from_cache` is set (`Scanner.swift`). `--fresh` bypasses the cache. The Linux Qt window has no scan cache. Each open scans live, and the toolbar count is the row total for the current run.

## Elevation and depth

Flat native window. The sidebar uses the platform list material (AppKit sidebar material, Qt `QListWidget` on `Base`). Detail and inspector share the list fill. Qt panes are split by the style's own splitter handle and grouped by its `QGroupBox` frame. The selection bar is window chrome, like Finder's status bar.

## Shapes

Platform controls. No custom pills or metric cards.

## Components

### Sidebar

Tappable sidebar rows. Changing selection switches the detail pane. Do not use AppKit `List` for this sidebar.

Toolbar tools: Rescan always. Search on Leftovers, Stale Apps, Outdated, and Packages. Select All on leftover, stale, outdated, and packages lists (updatable Homebrew, Flatpak, apt, pacman, AUR, dnf, yum, and zypper rows on Outdated). The count of visible rows sits in the window subtitle on macOS and at the trailing edge of the status bar on Linux. On macOS, when a scan is not running, the status line next to that count can show the cache age above. A running scan replaces it with the current plugin and N/M, and a compact progress bar. Empty search results say what missed and offer Clear search. Action buttons stay disabled while a scan or a script is running.

### Tables and rows

Header plus name and secondary columns: location, modified, and size for leftovers; status, last used, and size for stale; manager and current to latest for outdated; manager, kind, and size for packages. AppKit does not put a native checkbox inside the list. The first column shows `in` when the item is in the cleanup, update, remove, or mark-manual set. Linux leftovers use a native tickbox in that column.

### Alerts and sheets

When `confirmDelete` is on, Delete and Update use a system alert, and the script preview is a sheet of copyable `sh`. Nothing auto-runs an upgrade or `rm`. Homebrew casks from an untrusted tap are report-only in the Swift scan (`BrewInfo.swift` reads Homebrew's "Refusing to load cask" error and sets kind `untrusted`). The Zig `brew` plugin does not read that error, so the Linux Qt list offers those casks for update like any other. See the core spec.

## Do

- Keep density at native utility scale: system text styles on macOS, the desktop's fonts on Linux, compact rows.
- Let the Linux Qt style and palette draw sidebar rows, toolbars, table headers, group boxes, and splitters. Overlay only the sidebar count.
- Keep missing numbers on screen (`unknown`, `Not scanned`).
- Spend color on leftover and remove (red), review, shadow, and outdated (amber), and keep (green).
- Keep scan and `rm` off the main thread.
- Pin sidebar items to the top of the pane (Settings pinned under the page list on Linux).

## Don't

- Don't use Gtk, Electron, or a web view for the Linux UI. Linux is `ui/linux-qt`.
- Don't `rm` Flatpak or Snap wrapper binaries (`/usr/bin/flatpak`, `/usr/bin/snap`). Uninstall through `flatpak uninstall` or `snap remove`.
- Don't put KEEP or system items in generated cleanup scripts.
- Don't treat outdated (a newer version exists) as unused (stale) or as a package leaf. They are separate lists.
- Don't copy TMOG VFD meters, bloom, or saturation-11 chrome.
