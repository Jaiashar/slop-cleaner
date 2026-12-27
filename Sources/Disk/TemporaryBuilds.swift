import Foundation

/// Generated Xcode files within a Claude scratch session. Never removes a scratch folder itself.
struct TemporaryBuilds {
    let paths: DiskPaths
    let now: Date
    private let fm = FileManager.default
    private static let debugDirs = ["Debug-iphonesimulator", "Debug-watchsimulator"]

    enum Output: Equatable { case compiler, library, simulatorApp }

    struct Location {
        let scratch: String
        let buildRoot: String
        let standardLayout: Bool
        let output: Output
    }

    func location(_ path: String) -> Location? {
        let root = paths.claudeScratch
        guard DiskScanner.isPlain(path), path.hasPrefix(root + "/") else { return nil }
        let parts = path.dropFirst(root.count + 1).split(separator: "/").map(String.init)
        guard parts.count >= 4, Self.sessionID(parts[0]), parts[1] == "scratchpad", !parts[2].hasPrefix(".") else { return nil }
        let scratch = root + "/" + parts[0...1].joined(separator: "/")
        let build = scratch + "/" + parts[2]
        var rest = Array(parts.dropFirst(3))
        let standard = rest.first == "Build" || BuildCleanup.xcodeFolders.contains(rest.joined(separator: "/"))
        if BuildCleanup.xcodeFolders.dropFirst().contains(rest.joined(separator: "/")) {
            return Location(scratch: scratch, buildRoot: build, standardLayout: true, output: .compiler)
        }
        if rest.prefix(2) == ["Build", "Intermediates.noindex"] || rest.first == "obj" {
            rest.removeFirst(standard ? 2 : 1)
            guard rest.count == 2, rest[0].hasSuffix(".build"), Self.debugDirs.contains(rest[1]) else { return nil }
            return Location(scratch: scratch, buildRoot: build, standardLayout: standard, output: .compiler)
        }
        if standard {
            guard rest.prefix(2) == ["Build", "Products"] else { return nil }
            rest.removeFirst(2)
        }
        guard (2...3).contains(rest.count), Self.debugDirs.contains(rest[0]), let name = rest.last else { return nil }
        if name.hasPrefix("lib"), name.hasSuffix(".a"),
           rest.count == 2 || (!(rest[1].hasPrefix(".")) && (rest[1] as NSString).pathExtension.isEmpty) {
            return Location(scratch: scratch, buildRoot: build, standardLayout: standard, output: .library)
        }
        guard rest.count == 2, name.hasSuffix(".app"), !name.hasPrefix(".") else { return nil }
        return Location(scratch: scratch, buildRoot: build, standardLayout: standard, output: .simulatorApp)
    }

    func candidates() -> [String] {
        let cutoff = now.addingTimeInterval(-LeftoverKind.temporaryBuild.minIdle)
        var found: [String] = []
        for id in list(paths.claudeScratch) where Self.sessionID(id) {
            let scratch = paths.claudeScratch + "/" + id + "/scratchpad"
            guard BuildCleanup.unredirected(scratch), let modified = mtime(scratch), modified <= cutoff else { continue }
            for name in list(scratch) where !name.hasPrefix(".") {
                let base = scratch + "/" + name
                guard BuildCleanup.unredirected(base) else { continue }
                for intermediate in [base + "/obj", base + "/Build/Intermediates.noindex"] {
                    guard BuildCleanup.unredirected(intermediate) else { continue }
                    for target in list(intermediate) where target.hasSuffix(".build") {
                        found += Self.debugDirs.map { intermediate + "/" + target + "/" + $0 }
                    }
                }
                found += BuildCleanup.xcodeFolders.dropFirst().map { base + "/" + $0 }
                for products in [base, base + "/Build/Products"] {
                    for configuration in Self.debugDirs {
                        let dir = products + "/" + configuration
                        guard BuildCleanup.unredirected(dir) else { continue }
                        for name in list(dir) where !name.hasPrefix(".") {
                            let path = dir + "/" + name
                            if name.hasSuffix(".app") || name.hasSuffix(".a") {
                                found.append(path)
                            } else if BuildCleanup.unredirected(path) {
                                found += list(path).filter { $0.hasSuffix(".a") }.map { path + "/" + $0 }
                            }
                        }
                    }
                }
            }
        }
        return found
    }

    func info(_ path: String) -> (lastUsed: Date, bytes: UInt64)? {
        let cutoff = now.addingTimeInterval(-LeftoverKind.temporaryBuild.minIdle)
        guard let location = location(path),
              BuildCleanup.unredirected(path),
              let scratch = mtime(location.scratch), let root = mtime(location.buildRoot),
              max(scratch, root) <= cutoff else { return nil }
        var lastUsed = max(scratch, root)
        if location.standardLayout {
            let plist = location.buildRoot + "/info.plist"
            guard BuildCleanup.unredirected(plist), let modified = mtime(plist),
                  let data = NSDictionary(contentsOfFile: plist),
                  let workspace = data["WorkspacePath"] as? String, workspace.hasPrefix("/"),
                  let accessed = data["LastAccessedDate"] as? Date, max(modified, accessed) <= cutoff else { return nil }
            lastUsed = max(lastUsed, modified, accessed)
        } else {
            let marker = location.buildRoot + "/obj/XCBuildData"
            var isDirectory: ObjCBool = false
            guard BuildCleanup.unredirected(marker), fm.fileExists(atPath: marker, isDirectory: &isDirectory),
                  isDirectory.boolValue, let used = mtime(marker), used <= cutoff else { return nil }
            lastUsed = max(lastUsed, used)
        }
        if location.output == .library {
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1 else { return nil }
            let used = max(BuildCleanup.date(st.st_mtimespec), BuildCleanup.date(st.st_atimespec))
            return used <= cutoff ? (max(lastUsed, used), UInt64(st.st_blocks) * 512) : nil
        }
        guard let tree = BuildCleanup.oldTree(path, since: cutoff, simulatorApp: location.output == .simulatorApp,
                                              checkFileAccess: true) else { return nil }
        return (max(lastUsed, tree.lastUsed), tree.bytes)
    }

    /// Read file contents only at deletion time so the diagnostic scan won't change its access time.
    func isGeneratedArtifact(_ path: String, at location: Location) -> Bool {
        switch location.output {
        case .compiler: return true
        case .library:
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return false }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            return (try? file.read(upToCount: 8)) == Data("!<arch>\n".utf8)
        case .simulatorApp:
            let plist = path + "/Info.plist"
            guard BuildCleanup.unredirected(plist),
                  let platforms = NSDictionary(contentsOfFile: plist)?["CFBundleSupportedPlatforms"] as? [String],
                  !platforms.isEmpty, Set(platforms).isSubset(of: ["iPhoneSimulator", "WatchSimulator"]),
                  let signature = Shell.run("/usr/bin/codesign", ["-d", "--verbose=3", path], timeout: 8),
                  signature.status == 0 else { return false }
            return signature.output.components(separatedBy: .newlines).contains("Signature=adhoc")
        }
    }

    private static func sessionID(_ id: String) -> Bool {
        id.utf8.count == 12 && id.utf8.allSatisfy { (48...57).contains($0) }
    }

    private func list(_ path: String) -> [String] { (try? fm.contentsOfDirectory(atPath: path)) ?? [] }

    private func mtime(_ path: String) -> Date? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_uid == getuid() else { return nil }
        return BuildCleanup.date(st.st_mtimespec)
    }
}
