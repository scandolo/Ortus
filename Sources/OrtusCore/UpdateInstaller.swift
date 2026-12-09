import Foundation

/// Swaps the app bundle for a downloaded update once the app has quit.
public enum UpdateInstaller {
    /// Facts the install decision needs, with no filesystem access, so the rules can be tested.
    public struct Place: Equatable, Sendable {
        public var bundlePath: String
        /// This user can create and rename entries in the folder that holds the app.
        public var parentWritable: Bool
        /// The app is open from a mounted disk image, or another read-only volume under /Volumes.
        public var onDiskImage: Bool
        /// macOS is running a translocated copy (the app was never moved out of a download).
        public var translocated: Bool
        /// Short account name that owns the parent folder, when the system can say.
        public var parentOwner: String?

        public init(bundlePath: String, parentWritable: Bool, onDiskImage: Bool = false, translocated: Bool = false, parentOwner: String? = nil) {
            self.bundlePath = bundlePath
            self.parentWritable = parentWritable
            self.onDiskImage = onDiskImage
            self.translocated = translocated
            self.parentOwner = parentOwner
        }
    }

    /// Why this copy can't be swapped in place. Settings keeps the download link for each of these.
    public enum Block: Equatable, Sendable {
        case diskImage
        case translocated
        /// The folder isn't writable, and it isn't an Applications folder.
        case outsideApplications
        /// Already in an Applications folder, which this user can't change.
        case folderNotWritable(folder: String, owner: String?)

        /// Stable token for the log line. Not a path, and not an account name.
        public var checkName: String {
            switch self {
            case .diskImage: "disk-image"
            case .translocated: "translocated"
            case .outsideApplications: "outside-applications"
            case .folderNotWritable: "folder-not-writable"
            }
        }

        /// Finder can select this copy. The translocated path is a temporary mount of the
        /// app macOS is actually running, which is the file a person can drag into Applications.
        public var revealsInFinder: Bool {
            switch self {
            case .diskImage, .translocated, .outsideApplications: true
            case .folderNotWritable: false
            }
        }

        /// The status line under "Update available", including the version.
        public func statusLine(version: String) -> String {
            "Version \(version) · \(explanation)"
        }

        private var explanation: String {
            switch self {
            case .diskImage:
                return "Ortus is open from a read-only disk image. Drag it to Applications and open it from there."
            case .translocated, .outsideApplications:
                return "Move Ortus to your Applications folder, then open it from there."
            case let .folderNotWritable(folder, owner):
                if let owner {
                    return "Ortus can’t update itself in \(folder) (owned by \(owner))."
                }
                return "Ortus can’t update itself in \(folder)."
            }
        }
    }

    /// What the running app looks like on disk: resolved path, whether its folder is writable,
    /// and why a replace can't happen (`nil` when it can).
    public struct Assessment: Equatable, Sendable {
        public var bundlePath: String
        public var parentPath: String
        public var block: Block?
        public var canReplace: Bool { block == nil }
    }

    /// Whether this user can swap the bundle. The installer renames it to a sibling in the
    /// same folder and renames the new app into its place, so the folder has to be writable
    /// and the app has to be a real installed copy. The bundle's own mode doesn't matter:
    /// a rename doesn't write inside it. A root-owned app in a writable Applications folder
    /// can still be replaced. A disk image or an App Translocation mount cannot, even when
    /// a writability check would say otherwise.
    public static func canReplace(bundleAt bundle: URL) -> Bool {
        assess(bundleAt: bundle).canReplace
    }

    public static func assess(bundleAt bundle: URL) -> Assessment {
        let resolved = bundle.resolvingSymlinksInPath()
        let path = resolved.path
        let parent = parentPath(of: path)
        let translocated = isTranslocated(path)
        let place = Place(bundlePath: path,
                          parentWritable: FileManager.default.isWritableFile(atPath: parent),
                          onDiskImage: !translocated && isDiskImage(resolved),
                          translocated: translocated,
                          parentOwner: ownerAccount(of: parent))
        return Assessment(bundlePath: path, parentPath: parent, block: block(for: place))
    }

    /// The replace decision. `nil` means the install script can run.
    public static func block(for place: Place) -> Block? {
        // Translocation is itself a read-only disk image, on a temporary path. Say "move
        // the app" rather than "disk image": the person never opened a DMG.
        if place.translocated { return .translocated }
        if place.onDiskImage { return .diskImage }
        if place.parentWritable { return nil }
        let parent = parentPath(of: place.bundlePath)
        if !isApplicationsFolder(parent) { return .outsideApplications }
        return .folderNotWritable(folder: parent, owner: place.parentOwner)
    }

    /// A bash script that waits for `pid` to exit, swaps `source` in at `target`, reopens
    /// `target` with `relaunch` and deletes `work`. It gives up without touching anything
    /// if the app is still running after about a minute (a focus session blocks quitting).
    ///
    /// The old app moves aside in one rename before the new one moves in. If either step
    /// fails, the old app goes back, so a failed update never leaves a half-replaced Ortus.
    public static func script(target: URL, source: URL, work: URL, pid: Int32, relaunch: String = "open") -> String {
        let previous = target.deletingLastPathComponent().appendingPathComponent(".Ortus-previous-\(UUID().uuidString)")
        return """
        #!/bin/bash
        TARGET=\(quoted(target.path))
        SRC=\(quoted(source.path))
        WORK=\(quoted(work.path))
        OLD=\(quoted(previous.path))
        for _ in $(seq 1 300); do
            kill -0 \(pid) 2>/dev/null || break
            sleep 0.2
        done
        # If Ortus is still running, the quit was blocked — abort without touching it.
        if kill -0 \(pid) 2>/dev/null; then
            rm -rf "$WORK"
            exit 0
        fi
        if mv "$TARGET" "$OLD"; then
            if mv "$SRC" "$TARGET"; then
                xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
                rm -rf "$OLD"
            else
                rm -rf "$TARGET"
                mv "$OLD" "$TARGET"
            fi
        fi
        \(relaunch) "$TARGET"
        rm -rf "$WORK"
        """
    }

    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

    static func parentPath(of bundlePath: String) -> String {
        let parent = (bundlePath as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    /// /Applications and a home Applications folder (…/Applications/Ortus.app).
    static func isApplicationsFolder(_ parent: String) -> Bool {
        (parent as NSString).lastPathComponent == "Applications"
    }

    static func isTranslocated(_ path: String) -> Bool {
        path.contains("/AppTranslocation/")
    }

    /// A disk image mounts under /Volumes and is read-only. There is no public "is a disk
    /// image" flag, so a read-only volume there is the signal (a locked external disk
    /// gets the same answer; the fix is still to move the app). App Translocation is
    /// also a disk image; callers skip this when the path is already that mount.
    static func isDiskImage(_ url: URL) -> Bool {
        guard url.path.hasPrefix("/Volumes/") else { return false }
        return (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    static func ownerAccount(of path: String) -> String? {
        guard let name = (try? FileManager.default.attributesOfItem(atPath: path))?[.ownerAccountName] as? String else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
