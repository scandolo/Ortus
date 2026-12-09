import Foundation
import OrtusCore

struct UpdateTests {
    func feedOnlyPointsAtOurHosts() {
        func parse(_ json: String) -> UpdateFeed.Entry? { UpdateFeed.parse(Data(json.utf8)) }
        let entry = parse(#"{"version":"1.2.3","zip":"https://ortusmode.com/download/Ortus-macOS.zip"}"#)
        expect(entry?.version == "1.2.3")
        expect(entry?.zip.absoluteString == "https://ortusmode.com/download/Ortus-macOS.zip")
        expect(parse(#"{"version":"v1.2.4","zip":"https://github.com/scandolo/Ortus/releases/latest/download/Ortus-macOS.zip"}"#)?.version == "1.2.4")
        for zip in ["http://ortusmode.com/a.zip", "https://evil.example/a.zip", "https://ortusmode.com.evil.example/a.zip",
                    "https://user@ortusmode.com/a.zip", "file:///tmp/a.zip", "https://raw.githubusercontent.com/a.zip"] {
            expect(parse(#"{"version":"1.2.3","zip":"\#(zip)"}"#) == nil)
        }
        expect(parse(#"{"version":"latest","zip":"https://ortusmode.com/a.zip"}"#) == nil)
        expect(parse(#"{"zip":"https://ortusmode.com/a.zip"}"#) == nil)
        expect(parse("not json") == nil)
    }

    func versionsCompareNumerically() {
        expect(UpdateFeed.isVersion("1.0.10", newerThan: "1.0.9"))
        expect(UpdateFeed.isVersion("1.1", newerThan: "1.0.99"))
        expect(!UpdateFeed.isVersion("1.0.0", newerThan: "1.0"))
        expect(!UpdateFeed.isVersion("1.0.9", newerThan: "1.0.10"))
    }

    /// The checks binary is ad-hoc (linker) signed, like a local build: it must not pass.
    func verifierRejectsCodeThatIsntOurRelease() throws {
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        expectFailure { try UpdateVerifier.verify(appAt: me, newerThan: "0") }
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("ortus-checks-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        expectFailure { try UpdateVerifier.verify(appAt: empty, newerThan: "0") }
    }

    /// Runs the real swap script on temporary folders. A swap that can't finish (a non-admin
    /// account can't touch /Applications) must leave the old app whole and reopen it,
    /// never empty it and nest the new app inside, which macOS then calls damaged.
    func updateNeverLeavesABrokenApp() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("OrtusUpdateChecks-\(UUID().uuidString)", isDirectory: true)
        defer {
            // A mode 0555 bundle is renamed aside by the swap, so restore the tree before deleting it.
            func unlock(_ url: URL) {
                try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                guard let children = try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return }
                for child in children { unlock(child) }
            }
            unlock(root)
            try? files.removeItem(at: root)
        }
        func makeApp(_ app: URL, version: String) throws {
            try files.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try Data(version.utf8).write(to: app.appendingPathComponent("Contents/version"))
        }
        func version(_ app: URL) -> String? { try? String(contentsOf: app.appendingPathComponent("Contents/version"), encoding: .utf8) }
        // A process that has already exited, so the script doesn't wait.
        let exited = Process()
        exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exited.run()
        exited.waitUntilExit()
        /// Installs a new app over `target` and returns what the script reopened.
        func update(_ target: URL) throws -> String {
            let work = root.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
            let source = work.appendingPathComponent("unzipped/Ortus.app", isDirectory: true)
            try makeApp(source, version: "new")
            let bash = Process(), output = Pipe()
            bash.executableURL = URL(fileURLWithPath: "/bin/bash")
            bash.arguments = ["-c", UpdateInstaller.script(target: target, source: source, work: work, pid: exited.processIdentifier, relaunch: "/bin/echo")]
            bash.standardOutput = output
            bash.standardError = FileHandle.nullDevice
            try bash.run()
            bash.waitUntilExit()
            expect(!files.fileExists(atPath: work.path))
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .newlines)
        }

        let writable = root.appendingPathComponent("Applications/Ortus.app", isDirectory: true)
        try makeApp(writable, version: "old")
        let writableAssessment = UpdateInstaller.assess(bundleAt: writable)
        let resolvedWritable = writable.resolvingSymlinksInPath()
        expect(writableAssessment.canReplace)
        expect(writableAssessment.bundlePath == resolvedWritable.path)
        expect(writableAssessment.parentPath == resolvedWritable.deletingLastPathComponent().path)
        expect(try update(writable) == writable.path)
        expect(version(writable) == "new")
        expect(try files.contentsOfDirectory(atPath: writable.deletingLastPathComponent().path) == ["Ortus.app"])

        let readOnly = root.appendingPathComponent("Locked/Ortus.app", isDirectory: true)
        try makeApp(readOnly, version: "old")
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.deletingLastPathComponent().path)
        expect(!files.isWritableFile(atPath: readOnly.deletingLastPathComponent().path)) // as root nothing is read-only
        expect(UpdateInstaller.assess(bundleAt: readOnly).block == .some(.outsideApplications)) // so Settings offers the download instead
        expect(try update(readOnly) == readOnly.path)
        expect(version(readOnly) == "old")
        expect(!files.fileExists(atPath: readOnly.appendingPathComponent("Ortus.app").path))

        // macOS refuses to rename a directory this user can't write, even to a sibling in a
        // writable folder. The script must leave the old app in place.
        let someoneElses = root.appendingPathComponent("Shared/Ortus.app", isDirectory: true)
        try makeApp(someoneElses, version: "old")
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: someoneElses.path)
        guard case let .bundleNotWritable(owner)? = UpdateInstaller.assess(bundleAt: someoneElses).block else {
            preconditionFailure("Expected a non-writable bundle to block the install")
        }
        expect(owner == NSUserName())
        expect(try update(someoneElses) == someoneElses.path)
        expect(version(someoneElses) == "old")
        expect(!files.fileExists(atPath: someoneElses.appendingPathComponent("Ortus.app").path))

        // In Applications, but this user can't change the folder: name that folder, don't offer a move.
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = applications.appendingPathComponent("Ortus.app", isDirectory: true)
        try makeApp(installed, version: "old")
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: applications.path)
        let blocked = UpdateInstaller.assess(bundleAt: installed)
        guard case let .folderNotWritable(folder, owner)? = blocked.block else {
            preconditionFailure("Expected the Applications folder to block the install, got \(String(describing: blocked.block))")
        }
        expect(folder == installed.resolvingSymlinksInPath().deletingLastPathComponent().path)
        expect(owner == NSUserName())
    }

    /// The decision is a pure function of the path and a few flags. macOS will not rename
    /// a directory the caller can't write, so the bundle has to be writable as well as its folder.
    func replaceNeedsAWritableFolderAndBundle() {
        func place(_ path: String, writable: Bool, bundleWritable: Bool = true, disk: Bool = false, translocated: Bool = false, owner: String? = nil, bundleOwner: String? = nil) -> UpdateInstaller.Place {
            UpdateInstaller.Place(bundlePath: path, parentWritable: writable, bundleWritable: bundleWritable, onDiskImage: disk, translocated: translocated, parentOwner: owner, bundleOwner: bundleOwner)
        }
        func reason(_ path: String, writable: Bool, bundleWritable: Bool = true, disk: Bool = false, translocated: Bool = false, owner: String? = nil, bundleOwner: String? = nil) -> UpdateInstaller.Block? {
            UpdateInstaller.block(for: place(path, writable: writable, bundleWritable: bundleWritable, disk: disk, translocated: translocated, owner: owner, bundleOwner: bundleOwner))
        }
        expect(reason("/Applications/Ortus.app", writable: true) == nil)
        expect(reason("/Users/ada/Applications/Ortus.app", writable: true) == nil)
        expect(reason("/Users/ada/Downloads/Ortus.app", writable: true) == nil)
        // The folder can be writable and still not enough: a root-owned bundle won't rename.
        expect(reason("/Applications/Ortus.app", writable: true, bundleWritable: false, bundleOwner: "root")
            == .some(.bundleNotWritable(owner: "root")))
        expect(reason("/Applications/Ortus.app", writable: true, bundleWritable: false)
            == .some(.bundleNotWritable(owner: nil)))

        expect(reason("/Volumes/Ortus/Ortus.app", writable: false, disk: true) == .some(.diskImage))
        expect(reason("/Volumes/Ortus/Ortus.app", writable: true, disk: true) == .some(.diskImage))

        let translocated = "/private/var/folders/xx/yy/T/AppTranslocation/ABC/d/Ortus.app"
        expect(reason(translocated, writable: false, disk: true, translocated: true) == .some(.translocated))
        expect(reason(translocated, writable: true, translocated: true) == .some(.translocated))

        expect(reason("/Users/ada/Downloads/Ortus.app", writable: false) == .some(.outsideApplications))
        expect(reason("/Users/ada/Desktop/Ortus.app", writable: false, owner: "ada") == .some(.outsideApplications))

        expect(reason("/Applications/Ortus.app", writable: false, owner: "root")
            == .some(.folderNotWritable(folder: "/Applications", owner: "root")))
        expect(reason("/Users/ada/Applications/Ortus.app", writable: false)
            == .some(.folderNotWritable(folder: "/Users/ada/Applications", owner: nil)))

        let version = "1.2.10"
        expect(UpdateInstaller.Block.diskImage.statusLine(version: version)
            == "Version 1.2.10 · Ortus is open from a read-only disk image. Drag it to Applications and open it from there.")
        expect(UpdateInstaller.Block.translocated.statusLine(version: version)
            == "Version 1.2.10 · Move Ortus to your Applications folder, then open it from there.")
        expect(UpdateInstaller.Block.outsideApplications.statusLine(version: version)
            == UpdateInstaller.Block.translocated.statusLine(version: version))
        expect(UpdateInstaller.Block.folderNotWritable(folder: "/Applications", owner: "root").statusLine(version: version)
            == "Version 1.2.10 · Ortus can’t update itself in /Applications (owned by root).")
        expect(UpdateInstaller.Block.folderNotWritable(folder: "/Applications", owner: nil).statusLine(version: version)
            == "Version 1.2.10 · Ortus can’t update itself in /Applications.")
        expect(UpdateInstaller.Block.bundleNotWritable(owner: "root").statusLine(version: version)
            == "Version 1.2.10 · Ortus can’t replace this copy (owned by root).")
        expect(UpdateInstaller.Block.bundleNotWritable(owner: nil).statusLine(version: version)
            == "Version 1.2.10 · Ortus can’t replace this copy.")
        expect(UpdateInstaller.Block.diskImage.revealsInFinder)
        expect(UpdateInstaller.Block.translocated.revealsInFinder)
        expect(UpdateInstaller.Block.outsideApplications.revealsInFinder)
        expect(!UpdateInstaller.Block.folderNotWritable(folder: "/Applications", owner: "root").revealsInFinder)
        expect(!UpdateInstaller.Block.bundleNotWritable(owner: "root").revealsInFinder)
        expect(UpdateInstaller.Block.diskImage.checkName == "disk-image")
        expect(UpdateInstaller.Block.translocated.checkName == "translocated")
        expect(UpdateInstaller.Block.outsideApplications.checkName == "outside-applications")
        expect(UpdateInstaller.Block.folderNotWritable(folder: "/Applications", owner: nil).checkName == "folder-not-writable")
        expect(UpdateInstaller.Block.bundleNotWritable(owner: nil).checkName == "bundle-not-writable")
    }

    private func expectFailure(_ body: () throws -> String, file: StaticString = #file, line: UInt = #line) {
        do { _ = try body(); preconditionFailure("Expected verification to fail", file: file, line: line) }
        catch UpdateVerifier.Failure.signature { }
        catch { preconditionFailure("Unexpected error \(error)", file: file, line: line) }
    }
}
