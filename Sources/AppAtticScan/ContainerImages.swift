import Foundation

/// Container images no container uses, as Packages rows (`kind == "image"`).
///
/// One engine per CLI: `docker` (Docker Desktop, OrbStack, Colima with the
/// Docker runtime), `podman`, `nerdctl` (Colima or Lima with containerd), and
/// Apple's `container`. Each row is named by the image reference, or by its
/// short ID when the image is untagged, so the name is also the argument
/// `image rm` takes.

/// The engines, in listing order. `rawValue` is the CLI name and the row's
/// `manager`.
public enum ContainerEngine: String, CaseIterable, Sendable {
    case docker
    case podman
    case nerdctl
    case container
}

/// Images Apple's `container` runtime itself needs: the VM init image and
/// the image builder. Removing them breaks the runtime, so they are never rows.
private let appleRuntimeImagePrefixes = [
    "ghcr.io/apple/containerization/",
    "ghcr.io/apple/container-builder-shim/",
]

/// Length of the short image ID `docker images` prints.
private let shortImageIdLength = 12

private func shortImageId(_ id: String) -> String {
    let bare = id.hasPrefix("sha256:") ? String(id.dropFirst("sha256:".count)) : id
    return String(bare.prefix(shortImageIdLength))
}

/// `docker.io/library/alpine:latest`, `docker.io/alpine:latest` and
/// `alpine:latest` name one image; nerdctl prints the first form where docker
/// prints the last.
private func normalizedImageRef(_ ref: String) -> String {
    for prefix in ["docker.io/library/", "docker.io/"] where ref.hasPrefix(prefix) {
        return String(ref.dropFirst(prefix.count))
    }
    return ref
}

/// Docker's decimal size strings: `0B`, `512kB`, `7.8MB`, `1.23GB`. Nil for
/// anything else, which leaves the row unsized rather than wrongly sized.
func parseDecimalSize(_ text: String) -> Int? {
    let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
    let s = text.trimmingCharacters(in: .whitespaces)
    for (suffix, scale) in units where s.hasSuffix(suffix) {
        guard let n = Double(s.dropLast(suffix.count)), n.isFinite, n >= 0 else { return nil }
        let bytes = (n * scale).rounded()
        return bytes < Double(Int.max) ? Int(bytes) : nil
    }
    return nil
}

private func imageRow(name: String, engine: ContainerEngine, sizeBytes: Int?) -> PackageEntry? {
    guard isSafeCommandArgument(name) else { return nil }
    return makePackage(name: name, manager: engine.rawValue, kind: "image", sizeBytes: sizeBytes)
}

/// `docker image ls --format '{{json .}}'` and `docker container ls --all
/// --format '{{json .}}'`, one JSON object per line; nerdctl prints the same.
/// An image is in use when a container's `Image` names it by reference or by
/// an ID prefix (a container keeps the ID once its image is retagged).
func parseDockerStyleUnusedImages(images: String, containers: String, engine: ContainerEngine) -> [PackageEntry] {
    func objects(_ text: String) -> [[String: Any]] {
        text.split(separator: "\n").compactMap { parseJSONDocument(String($0)) as? [String: Any] }
    }
    let used = Set(objects(containers).compactMap { $0["Image"] as? String }.map(normalizedImageRef))
    return objects(images).compactMap { img in
        guard let id = img["ID"] as? String, !id.isEmpty else { return nil }
        let repo = img["Repository"] as? String ?? "<none>"
        let tag = img["Tag"] as? String ?? "<none>"
        let short = shortImageId(id)
        let tagged = repo != "<none>" && tag != "<none>"
        let ref = normalizedImageRef("\(repo):\(tag)")
        let inUse = used.contains { u in
            if tagged && (u == ref || (tag == "latest" && u == normalizedImageRef(repo))) { return true }
            let bare = u.hasPrefix("sha256:") ? String(u.dropFirst("sha256:".count)) : u
            return bare.count >= shortImageIdLength && bare.allSatisfy(\.isHexDigit) && bare.hasPrefix(short)
        }
        if inUse { return nil }
        return imageRow(name: tagged ? ref : short, engine: engine, sizeBytes: (img["Size"] as? String).flatMap(parseDecimalSize))
    }
}

/// `podman images --format json`: one array, with a per-image container count.
func parsePodmanUnusedImages(_ text: String) -> [PackageEntry] {
    guard let arr = parseJSONDocument(text) as? [[String: Any]] else { return [] }
    return arr.compactMap { img in
        guard let id = img["Id"] as? String, !id.isEmpty else { return nil }
        if (img["Containers"] as? Int ?? 0) > 0 { return nil }
        let names = (img["Names"] as? [String] ?? []).map(normalizedImageRef)
        return imageRow(name: names.first ?? shortImageId(id), engine: .podman, sizeBytes: img["Size"] as? Int)
    }
}

/// `container image list --format json` and `container list --all --format
/// json`. Size is the sum of the image's platform variants.
func parseAppleContainerUnusedImages(images: String, containers: String) -> [PackageEntry] {
    guard let imgs = parseJSONDocument(images) as? [[String: Any]] else { return [] }
    let ctrs = parseJSONDocument(containers) as? [[String: Any]] ?? []
    let used = Set(ctrs.compactMap {
        (($0["configuration"] as? [String: Any])?["image"] as? [String: Any])?["reference"] as? String
    })
    return imgs.compactMap { img in
        guard let name = (img["configuration"] as? [String: Any])?["name"] as? String, !name.isEmpty else { return nil }
        if used.contains(name) { return nil }
        if appleRuntimeImagePrefixes.contains(where: { name.hasPrefix($0) }) { return nil }
        let sizes = (img["variants"] as? [[String: Any]] ?? []).compactMap { $0["size"] as? Int }
        return imageRow(name: name, engine: .container, sizeBytes: sizes.isEmpty ? nil : sizes.reduce(0, addBytes))
    }
}

/// The listing commands per engine: images first, then containers (nil when
/// the image listing carries its own container count).
private func listingArgs(_ engine: ContainerEngine) -> (images: [String], containers: [String]?) {
    switch engine {
    case .docker, .nerdctl:
        return (["image", "ls", "--format", "{{json .}}"], ["container", "ls", "--all", "--format", "{{json .}}"])
    case .podman:
        return (["images", "--format", "json"], nil)
    case .container:
        return (["image", "list", "--format", "json"], ["list", "--all", "--format", "json"])
    }
}

/// Unused images from every engine that is installed and running. An engine
/// whose CLI answers with an error is stopped (Colima down, Docker Desktop
/// quit), which is the normal state of a laptop, not a failed check: it is
/// named in the progress line and lists nothing, and the scan stays cacheable.
public func collectContainerImages(
    progress: ((String) -> Void)? = nil,
    which: WhichFn = whichCommand,
    run: CommandRun = runCommand
) -> [PackageEntry] {
    var out: [PackageEntry] = []
    for engine in ContainerEngine.allCases {
        guard let exe = which(engine.rawValue) else { continue }
        let args = listingArgs(engine)
        let (rc, images, _) = run([exe] + args.images, 30)
        guard rc == 0 else {
            progress?("  · \(engine.rawValue): engine not running, images not listed")
            continue
        }
        var containers = ""
        if let cargs = args.containers {
            let (crc, cout, _) = run([exe] + cargs, 30)
            // Without the container list every image would read as unused,
            // and a script built from that removes images still in use.
            guard crc == 0 else {
                progress?("  · \(engine.rawValue): containers not listed, images skipped")
                continue
            }
            containers = cout
        }
        switch engine {
        case .docker, .nerdctl:
            out.append(contentsOf: parseDockerStyleUnusedImages(images: images, containers: containers, engine: engine))
        case .podman:
            out.append(contentsOf: parsePodmanUnusedImages(images))
        case .container:
            out.append(contentsOf: parseAppleContainerUnusedImages(images: images, containers: containers))
        }
    }
    return out
}

/// Fingerprint lines: the image and container ID lists of every installed
/// engine, so a pull, a removal, or a container that let go of its image
/// invalidates the saved scan. A stopped engine stamps as stopped.
func containerEngineStamps(which: WhichFn, run: CommandRun) -> [String] {
    ContainerEngine.allCases.compactMap { engine in
        guard let exe = which(engine.rawValue) else { return nil }
        let quiet: ([String], [String]) = engine == .container
            ? (["image", "list", "--quiet"], ["list", "--all", "--quiet"])
            : (["image", "ls", "--quiet", "--no-trunc"], ["container", "ls", "--all", "--quiet", "--no-trunc"])
        let (rcI, imgs, _) = run([exe] + quiet.0, 10)
        let (rcC, ctrs, _) = run([exe] + quiet.1, 10)
        guard rcI == 0, rcC == 0 else { return "ctr:\(engine.rawValue):stopped" }
        let ids = (imgs + "\n" + ctrs).split(separator: "\n").map(String.init).sorted()
        return "ctr:\(engine.rawValue):\(stampJoin(ids))"
    }
}
