import Foundation
import OrtusCore

struct BlockingTests {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }
    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    func normalizesURLsAndRejectsUnsafeInput() throws {
        expect(try WebsiteDomain.normalize(" HTTPS://WWW.LinkedIn.COM/feed?x=1 ") == "www.linkedin.com")
        expect(try WebsiteDomain.normalize("mail.google.com.") == "mail.google.com")
        expect(try WebsiteDomain.normalize("https://bücher.de") == "xn--bcher-kva.de")
        for invalid in ["", "localhost", "*.google.com", "https://user:pass@example.com", "javascript:alert(1)", "127.0.0.1", "bad..com", "bad.com\nnext.com", "https://-bad.com", "https://bad.com\\@good.com"] {
            expectThrows { try WebsiteDomain.normalize(invalid) }
        }
        expect(WebsiteDomain.matches(host: "www.linkedin.com", domain: "linkedin.com"))
        expect(!WebsiteDomain.matches(host: "notlinkedin.com", domain: "linkedin.com"))
        expect(!WebsiteDomain.matches(host: "linkedin.com.evil.example", domain: "linkedin.com"))
    }

    func newAndMigratedDefaults() throws {
        let key = "Ortus.tests" // one fixed name: each run would otherwise leave an empty plist behind
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        expect(!ScheduleStore.hasSaved(defaults: defaults)) // a fresh install
        let firstLoad = ScheduleStore.load(defaults: defaults)
        expect(ScheduleStore.hasSaved(defaults: defaults))
        expect(firstLoad.first?.blocked == .standard)
        expect(firstLoad.first?.isEnabled == false)
        expect(firstLoad.first?.startTimeString == "8:00" && firstLoad.first?.endTimeString == "12:00")
        expect(ScheduleStore.load(defaults: defaults) == firstLoad) // stable IDs across restarts
        ScheduleStore.save([], defaults: defaults)
        expect(ScheduleStore.load(defaults: defaults).isEmpty) // intentionally deleting all schedules persists
        let legacy = """
        {"id":"6CDAA593-E909-4F76-B9A1-149D3718B5D5","name":"Focus Time","days":[2],"startHour":9,"startMinute":0,"endHour":12,"endMinute":0,"isEnabled":true}
        """
        let schedule = try JSONDecoder().decode(FocusSchedule.self, from: Data(legacy.utf8))
        expect(schedule.blocked == .standard)
        expect(schedule.startHour == 9) // a saved schedule keeps its time when the default changes
        let custom = try JSONDecoder().decode(FocusSchedule.self, from: Data(legacy.replacingOccurrences(of: "Focus Time", with: "Writing").utf8))
        expect(custom.blocked == .slackOnly)
        expect(try JSONDecoder().decode(FocusSchedule.self, from: JSONEncoder().encode(schedule)) == schedule)
    }

    func overnightWindowUsesStartDayAndExclusiveEnd() {
        let schedule = FocusSchedule(days: [.monday], startHour: 22, endHour: 2)
        expect(schedule.activeWindow(at: date("2026-10-06T01:00:00Z"), calendar: calendar)?.end == date("2026-10-06T02:00:00Z"))
        expect(schedule.activeWindow(at: date("2026-10-06T02:00:00Z"), calendar: calendar) == nil)
        expect(schedule.activeWindow(at: date("2026-10-05T01:00:00Z"), calendar: calendar) == nil)
        expect(FocusSchedule(startHour: 9, endHour: 9).activeWindow(at: date("2026-10-05T09:00:00Z"), calendar: calendar) == nil)
    }

    func recoversDefaultScheduleIdentityFromEarlyPreview() throws {
        let key = "Ortus.tests" // one fixed name: each run would otherwise leave an empty plist behind
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        let now = date("2026-10-05T10:00:00Z")
        let first = FocusSession(scheduleID: UUID(), name: "Focus Time", start: now, end: now.addingTimeInterval(7200), blocked: .standard)
        let duplicate = FocusSession(scheduleID: UUID(), name: "Focus Time", start: now.addingTimeInterval(60), end: first.end, blocked: .standard)
        let manual = FocusSession(name: "Manual Focus", start: now, end: first.end, blocked: .standard)
        let old = FocusTimeline(sessions: [first, duplicate, manual])
        defaults.set(try JSONEncoder().encode(old), forKey: "activeFocusTimeline")
        let schedules = ScheduleStore.load(defaults: defaults)
        expect(schedules.first?.id == first.scheduleID)
        let repaired = try JSONDecoder().decode(FocusTimeline.self, from: defaults.data(forKey: "activeFocusTimeline")!)
        expect(repaired.sessions == [first, manual]) // preserve deadline and independent manual session
        expect(ScheduleStore.load(defaults: defaults) == schedules)
    }

    func overlappingSchedulesExpireIndependently() throws {
        let a = FocusSchedule(name: "Mail break", days: [.monday], startHour: 9, endHour: 11, blocked: .init(websites: ["mail.google.com"]))
        let b = FocusSchedule(name: "Writing", days: [.monday], startHour: 10, endHour: 12, blocked: .init(websites: ["linkedin.com"], applications: [.slack]))
        var timeline = FocusTimeline()
        timeline.reconcile(at: date("2026-10-05T09:30:00Z"), schedules: [a,b], calendar: calendar)
        expect(timeline.selection.websites == ["mail.google.com"])
        timeline.reconcile(at: date("2026-10-05T10:30:00Z"), schedules: [a,b], calendar: calendar)
        expect(timeline.selection.websites == ["linkedin.com", "mail.google.com"])
        expect(timeline.selection.blocksSlack)
        timeline.reconcile(at: date("2026-10-05T11:00:00Z"), schedules: [a,b], calendar: calendar)
        expect(timeline.selection.websites == ["linkedin.com"])
        expect(timeline.selection.blocksSlack)
        timeline.reconcile(at: date("2026-10-05T12:00:00Z"), schedules: [a,b], calendar: calendar)
        expect(timeline.sessions.isEmpty)
    }

    func manualSessionCombinesWithScheduleAndGraceOnlyCancelsManual() {
        let now = date("2026-10-05T10:00:00Z")
        let schedule = FocusSchedule(days: [.monday], blocked: .init(websites: ["linkedin.com"]))
        var timeline = FocusTimeline()
        timeline.beginManual(at: now, duration: 3600, blocked: .slackOnly)
        timeline.reconcile(at: now.addingTimeInterval(5), schedules: [schedule], calendar: calendar)
        expect(timeline.selection.blocksSlack)
        expect(timeline.selection.websites == ["linkedin.com"])
        timeline.revertManual(at: now.addingTimeInterval(10))
        expect(!timeline.selection.blocksSlack)
        expect(timeline.sessions.count == 1)
    }

    func skippingGraceLocksManualSessionWithoutChangingFocus() throws {
        let now = date("2026-10-05T10:00:00Z")
        let scheduled = FocusSession(scheduleID: UUID(), name: "Scheduled", start: now,
                                     end: now.addingTimeInterval(7200), blocked: .init(websites: ["linkedin.com"]))
        var timeline = FocusTimeline(sessions: [scheduled])
        timeline.beginManual(at: now, duration: 3600, blocked: .slackOnly)
        var expected = timeline.sessions[1]
        expect(expected.graceEnd == now.addingTimeInterval(30))
        expected.graceEnd = nil
        timeline.skipGracePeriod()
        expect(timeline.sessions == [scheduled, expected])
        timeline.revertManual(at: now.addingTimeInterval(5))
        expect(timeline.sessions == [scheduled, expected])
        timeline = try JSONDecoder().decode(FocusTimeline.self, from: JSONEncoder().encode(timeline))
        timeline.revertManual(at: now.addingTimeInterval(10))
        expect(timeline.sessions == [scheduled, expected])
    }

    func restartAndEmergencySuppressionPreserveFocusState() throws {
        let now = date("2026-10-05T10:00:00Z")
        let schedule = FocusSchedule(days: [.monday])
        var timeline = FocusTimeline()
        timeline.reconcile(at: now, schedules: [schedule], calendar: calendar)
        var edited = schedule
        edited.blocked = .slackOnly
        timeline.reconcile(at: now, schedules: [edited], calendar: calendar)
        expect(timeline.selection == .standard) // active snapshot cannot be weakened
        timeline = try JSONDecoder().decode(FocusTimeline.self, from: JSONEncoder().encode(timeline))
        expect(timeline.sessions.count == 1)
        timeline.endEarly(at: now)
        timeline.reconcile(at: now.addingTimeInterval(60), schedules: [schedule], calendar: calendar)
        expect(timeline.sessions.isEmpty)
        expect(timeline.suppressedUntil == date("2026-10-05T12:00:00Z"))
        timeline.reconcile(at: date("2026-10-12T10:00:00Z"), schedules: [schedule], calendar: calendar)
        expect(timeline.sessions.count == 1)
    }

    func browserRulesUseLongestMatchingSessionAndCrashLease() {
        let now = date("2026-10-05T10:00:00Z")
        let sessions = [60.0,120.0].map { duration in
            FocusSession(name: "Focus", start: now, end: now.addingTimeInterval(duration), blocked: .init(websites: ["linkedin.com"]))
        }
        let policy = BrowserPolicy(sessions: sessions, now: now)
        expect(policy.rules.count == 1)
        expect(policy.rules.first?.expiresAt == now.addingTimeInterval(120).timeIntervalSince1970)
        expect(policy.effective(at: now.addingTimeInterval(19)).rules.count == 1)
        expect(policy.effective(at: now.addingTimeInterval(20)).rules.isEmpty)
        var invalid = policy
        invalid.schemaVersion = 2
        expect(invalid.effective(at: now).rules.isEmpty)
        invalid = policy; invalid.heartbeatExpiresAt += 86400
        expect(invalid.effective(at: now).rules.isEmpty)
    }

    func browserWithoutExtensionIsWarnedThenClosedAndStartsOverWhenReopened() {
        let now = date("2026-10-05T10:00:00Z")
        var guardian = BrowserGuard()
        func tick(_ second: Int, _ unprotected: Set<Int32> = [7], inUse: Int32? = 7) -> [Int32: BrowserGuard.Step] {
            guardian.update(unprotected: unprotected, inUse: inUse, now: now + TimeInterval(second))
        }
        for second in 0...9 { expect(tick(second).isEmpty) } // still launching
        expect(tick(10) == [7: .warn])
        expect(guardian.closesAt(7) == now + 70)
        expect(tick(11).isEmpty) // warned once
        expect(tick(69, inUse: nil).isEmpty) // switching away doesn't stop the countdown
        expect(tick(70, inUse: nil) == [7: .close])
        expect(tick(71, [8], inUse: 8).isEmpty) // reopened: new process
        expect(guardian.closesAt(7) == nil)
        expect(tick(72, []).isEmpty) // extension back on
        for second in 73...82 { expect(tick(second, [8], inUse: 8).isEmpty) }
        expect(tick(83, [8], inUse: 8) == [8: .warn])
        expect(tick(84, []).isEmpty) // fixed during the countdown: called off
        expect(guardian.closesAt(8) == nil)
    }

    func browserIsOnlyWarnedAfterTenSecondsInUse() {
        let now = date("2026-10-05T10:00:00Z")
        var guardian = BrowserGuard()
        // In the background, or in front with no window: never reopened to warn, however long.
        for second in 0...120 { expect(guardian.update(unprotected: [7], inUse: nil, now: now + TimeInterval(second)).isEmpty) }
        // Coming back after that is a fresh start: a profile reconnecting in a few seconds sees no warning.
        for second in 121...130 { expect(guardian.update(unprotected: [7], inUse: 7, now: now + TimeInterval(second)).isEmpty) }
        expect(guardian.update(unprotected: [7], inUse: nil, now: now + 131).isEmpty)
        // Time in use adds up across visits: nine seconds before, one more now.
        expect(guardian.update(unprotected: [7], inUse: 7, now: now + 140).isEmpty)
        expect(guardian.update(unprotected: [7], inUse: 7, now: now + 141) == [7: .warn])
        // A Mac waking from sleep with the browser in front counts two seconds, not the night.
        var asleep = BrowserGuard()
        expect(asleep.update(unprotected: [9], inUse: 9, now: now).isEmpty)
        expect(asleep.update(unprotected: [9], inUse: 9, now: now + 3600).isEmpty)
    }

    func selectionDeduplicatesAndKeepsEscapeToolsAvailable() {
        let selection = BlockSelection.union([.standard, .standard, .init(applications: [.init(bundleID: "com.ortus.preview", name: "Ortus Preview"), .init(bundleID: "com.ortusmode.app", name: "Ortus"), .init(bundleID: "com.apple.finder", name: "Finder")])])
        expect(selection == .standard)
        expect(selection.summary.contains("Gmail"))
        expect(selection.applications.count == 1)
    }


    func onlyOneAppCanOwnFocusAtATime() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OrtusLockTest-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = FocusEngineLock(directory: directory)
        let second = FocusEngineLock(directory: directory)
        expect(first.acquire())
        expect(first.acquire()) // same owner is idempotent
        expect(!second.acquire())
        first.release()
        expect(second.acquire())
        second.release()
        expect(first.acquire())
        first.release()
    }

    func presetEditingPreservesUnrelatedTargets() {
        var selection = BlockSelection(websites: ["example.com"], applications: [.slack])
        let gmail = BlockingPreset.all.first { $0.id == "gmail" }!
        selection.set(gmail, enabled: true)
        expect(selection.websites == ["example.com", "gmail.com", "mail.google.com"])
        selection.set(gmail, enabled: false)
        expect(selection.websites == ["example.com"])
        expect(selection.blocksSlack)
    }

    func partialPresetsDescribeActualCoverage() {
        let slack = BlockingPreset.all.first { $0.id == "slack" }!
        let website = BlockSelection(websites: ["slack.com"])
        let app = BlockSelection.slackOnly
        expect(website.contains(slack) && !website.fullyContains(slack))
        expect(app.contains(slack) && !app.fullyContains(slack))
        expect(website.summary == "Slack website" && app.summary == "Slack app")
        expect(website.detail(for: slack) == "Website only · desktop app stays open")
        expect(app.detail(for: slack) == "Desktop app only · website stays open")
        expect(BlockSelection.standard.fullyContains(slack))
        expect(BlockSelection.standard.summary == "Gmail · LinkedIn · Slack")
        expect(BlockSelection(websites: ["mail.google.com"]).summary == "mail.google.com")
    }

    func builtInModesAreNamedAndRecognised() {
        expect(FocusMode.matching(FocusMode.social.blocked, in: FocusMode.builtIn)?.id == "social")
        expect(FocusMode.matching(.standard, in: FocusMode.builtIn) == nil)
        expect(FocusMode.social.blocked.summary == "Facebook · Instagram · LinkedIn · Reddit · TikTok · X")
        expect(FocusMode.messages.blocked.summary == "Gmail · Slack · WhatsApp")
        expect(BlockingPreset.all.allSatisfy { FocusMode.everything.blocked.fullyContains($0) })
        expect(FocusMode.builtIn.allSatisfy(\.isBuiltIn) && !FocusMode(name: "Mine", blocked: .slackOnly).isBuiltIn)
    }

    func editedBuiltInModesKeepTheirPlaceAndTheirOriginal() {
        var socials = FocusMode.social
        socials.name = "Feeds"; socials.blocked = .union([socials.blocked, .init(websites: ["youtube.com"])])
        let modes = FocusMode.builtIn(edited: [socials])
        expect(modes.map(\.id) == FocusMode.builtIn.map(\.id) && modes[0] == socials && modes[1] == .messages)
        expect(modes[0].isBuiltIn && modes[0].original == .social)
        expect(FocusMode(name: "Mine", blocked: .slackOnly).original == nil)
        expect(FocusMode.matching(FocusMode.social.blocked, in: modes) == nil && FocusMode.matching(socials.blocked, in: modes)?.name == "Feeds")
        expect(FocusMode.builtIn(edited: []) == FocusMode.builtIn)
    }

    func aFinishedFocusSaysHowLongAndWhatIsOpen() {
        let end = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        func finished(_ minutes: Double, _ blocked: BlockSelection = .standard) -> FinishedFocus {
            FinishedFocus(start: end.addingTimeInterval(-minutes * 60), end: end, blocked: blocked)
        }
        expect([0.2, 45, 60, 90, 120, 150, 240].map { finished($0).length } == ["1 min", "45 min", "1 hour", "90 min", "2 hours", "2 h 30 min", "4 hours"])
        expect(finished(60).openAgain == "Your apps and sites are open again.")
        expect(finished(60, FocusMode.social.blocked).openAgain == "Your sites are open again.")
        expect(finished(60, .slackOnly).openAgain == "Your apps are open again.")
        expect(finished(60).isNews(now: end.addingTimeInterval(3600)) && !finished(60).isNews(now: end.addingTimeInterval(86400)))
    }

    func onlyUpgradersGetCustomModesFromSchedules() {
        let standard = FocusSchedule(blocked: .standard)
        // A fresh install's default schedule is the app's suggestion: no "Custom 1".
        expect(FocusMode.migrated(schedules: [standard], custom: [], freshInstall: true).isEmpty)
        // An upgrader keeps each list that matches no mode, once.
        let writing = FocusSchedule(name: "Writing", blocked: .standard)
        let socials = FocusSchedule(name: "Mornings", blocked: FocusMode.social.blocked)
        let upgraded = FocusMode.migrated(schedules: [standard, writing, socials], custom: [], freshInstall: false)
        expect(upgraded.map(\.name) == ["Custom 1"] && upgraded.first?.blocked == .standard)
        expect(FocusMode.nextCustomName(in: upgraded) == "Custom 2")
    }

    func aListNamesOneMode() {
        // A copy of Socials saved by an older version: Socials stays the one chosen.
        let copy = FocusMode(name: "Custom 1", blocked: FocusMode.social.blocked)
        let modes = FocusMode.builtIn + [copy]
        expect(FocusMode.matching(copy.blocked, in: modes)?.id == FocusMode.social.id)
        expect(FocusMode.duplicate(of: copy, in: modes)?.name == "Socials")
        // Editing a mode without changing its list is fine; copying another custom mode isn't.
        let mine = FocusMode(name: "Mine", blocked: .slackOnly)
        expect(FocusMode.duplicate(of: mine, in: modes + [mine]) == nil)
        expect(FocusMode.duplicate(of: FocusMode(name: "Custom 2", blocked: .slackOnly), in: modes + [mine])?.name == "Mine")
    }

    func storeAndUnpackedExtensionsAreBothAllowed() throws {
        expect(BrowserCompanion.storeExtensionID == "lheanmgemlbnpeonkdbbinmankaineao")
        expect(BrowserCompanion.storeListingURL().absoluteString == "https://chromewebstore.google.com/detail/lheanmgemlbnpeonkdbbinmankaineao")
        expect(BrowserCompanion.allowedOrigins(unpackedID: "unpacked", storeID: "store") == ["chrome-extension://unpacked/", "chrome-extension://store/"])
        expect(BrowserCompanion.allowedOrigins(unpackedID: "same", storeID: "same") == ["chrome-extension://same/"])
        expect(BrowserCompanion.allowedOrigins(unpackedID: "only", storeID: nil) == ["chrome-extension://only/"])
        expect(BrowserCompanion.allowedOrigins(unpackedID: "only", storeID: "") == ["chrome-extension://only/"])
        // The host manifest and the in-app button both read this file. They have to name the same store build.
        let identityURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("BrowserExtension/identity.json")
        let identity = try JSONSerialization.jsonObject(with: Data(contentsOf: identityURL)) as? [String: String]
        let unpackedID = identity?["id"] ?? ""
        expect(!unpackedID.isEmpty && unpackedID != BrowserCompanion.storeExtensionID)
        expect(identity?["storeID"] == BrowserCompanion.storeExtensionID)
        let origins = BrowserCompanion.allowedOrigins(unpackedID: unpackedID, storeID: identity?["storeID"])
        expect(origins == ["chrome-extension://\(unpackedID)/", "chrome-extension://\(BrowserCompanion.storeExtensionID)/"])
    }

    /// The extension is connected but not allowed in incognito: Ortus names that exact problem
    /// and opens that extension's Details page. Any profile allowed in incognito protects its browser.
    /// The setup offers the browsers the user uses, default first, and not the ones already connected.
    func setupSuggestsTheBrowsersInUse() {
        let (chrome, dia, arc, edge) = ("com.google.Chrome", "company.thebrowser.dia", "company.thebrowser.Browser", "com.microsoft.edgemac")
        let now = Date()
        let installed = [chrome, dia, arc, edge]
        let lastUsed = [chrome: now - 3600, arc: now - 86_400, edge: now - 90 * 86_400]
        // Edge last ran three months ago, so it's left out; the default browser comes first.
        expect(SupportedBrowser.suggested(installed: installed, defaultBrowser: dia, running: [], lastUsed: lastUsed, connected: [], now: now) == [dia, chrome, arc])
        // A connected browser drops out; a running one counts as used.
        expect(SupportedBrowser.suggested(installed: installed, defaultBrowser: dia, running: [edge], lastUsed: lastUsed, connected: [chrome], now: now) == [dia, edge, arc])
        // Nothing looks used (a fresh Mac): every installed browser is offered.
        expect(SupportedBrowser.suggested(installed: [chrome, arc], defaultBrowser: "com.apple.Safari", running: [], lastUsed: [:], connected: [], now: now) == [chrome, arc])
        // Everything used is connected: nothing left to add.
        expect(SupportedBrowser.suggested(installed: installed, defaultBrowser: chrome, running: [], lastUsed: [:], connected: [chrome], now: now).isEmpty)
        expect(SupportedBrowser.names == "Chrome, Dia, Arc, Comet, Edge, Brave, Vivaldi or Opera")
        expect(["Dia/User Data", "Comet", "Vivaldi", "com.operasoftware.Opera", "Google/Chrome"].allSatisfy(CompanionRegistration.browserFolders.contains))
    }

    func connectedButNotInIncognitoIsNamed() {
        let store = BrowserCompanion.storeExtensionID
        expect(BrowserCompanion.extensionID(fromOrigin: "chrome-extension://\(store)/") == store)
        for bad in ["chrome-extension://short/", "https://\(store)/", "chrome-extension://\(String(repeating: "z", count: 32))/"] {
            expect(BrowserCompanion.extensionID(fromOrigin: bad) == nil)
        }
        func client(_ bundleID: String, _ incognito: Bool?, _ extensionID: String? = nil) -> BrowserClient {
            BrowserClient(id: UUID().uuidString, browser: "x", updatedAt: 0, bundleID: bundleID, incognito: incognito, extensionID: extensionID)
        }
        let unpacked = String(repeating: "b", count: 32)
        expect(BrowserCompanion.incognitoOff([client("com.google.Chrome", false, unpacked)]) == ["com.google.Chrome": unpacked])
        expect(BrowserCompanion.incognitoOff([client("com.google.Chrome", false)]) == ["com.google.Chrome": store]) // older bridge
        expect(BrowserCompanion.incognitoOff([client("company.thebrowser.Browser", false), client("company.thebrowser.Browser", true)]).isEmpty)
        expect(BrowserCompanion.incognitoOff([client("com.google.Chrome", nil)]).isEmpty) // an extension too old to say
    }

    func nativeFramingIsLittleEndianAndBounded() {
        let data = Data("{\"hello\":true}".utf8)
        let frame = NativeMessage.frame(data)
        expect(NativeMessage.length(Data(frame.prefix(4))) == data.count)
        expect(Data(frame.dropFirst(4)) == data)
        expect(NativeMessage.length(Data([0,0,0,0])) == nil)
        expect(NativeMessage.length(Data([255,255,255,255])) == nil)
        expect(NativeMessage.length(Data([2,0])) == nil)
    }
}

// A plain Swift runner works with Apple's Command Line Tools as well as Xcode.
// The CLT-only toolchain doesn't ship XCTest or swift-testing.
func expect(_ condition: Bool, file: StaticString = #file, line: UInt = #line) {
    precondition(condition, "Expectation failed", file: file, line: line)
}
private func expectThrows(_ body: () throws -> String, file: StaticString = #file, line: UInt = #line) {
    do { _ = try body(); preconditionFailure("Expected invalid input to throw", file: file, line: line) } catch {}
}
@main
struct CoreChecks {
    static func main() throws {
        let checks = BlockingTests()
        try checks.normalizesURLsAndRejectsUnsafeInput()
        try checks.newAndMigratedDefaults()
        checks.overnightWindowUsesStartDayAndExclusiveEnd()
        try checks.recoversDefaultScheduleIdentityFromEarlyPreview()
        try checks.overlappingSchedulesExpireIndependently()
        checks.manualSessionCombinesWithScheduleAndGraceOnlyCancelsManual()
        try checks.skippingGraceLocksManualSessionWithoutChangingFocus()
        try checks.restartAndEmergencySuppressionPreserveFocusState()
        checks.browserRulesUseLongestMatchingSessionAndCrashLease()
        checks.browserWithoutExtensionIsWarnedThenClosedAndStartsOverWhenReopened()
        checks.browserIsOnlyWarnedAfterTenSecondsInUse()
        checks.selectionDeduplicatesAndKeepsEscapeToolsAvailable()
        try checks.storeAndUnpackedExtensionsAreBothAllowed()
        checks.nativeFramingIsLittleEndianAndBounded()
        checks.connectedButNotInIncognitoIsNamed()
        checks.setupSuggestsTheBrowsersInUse()
        try checks.onlyOneAppCanOwnFocusAtATime()
        checks.presetEditingPreservesUnrelatedTargets()
        checks.partialPresetsDescribeActualCoverage()
        checks.builtInModesAreNamedAndRecognised()
        checks.editedBuiltInModesKeepTheirPlaceAndTheirOriginal()
        checks.aFinishedFocusSaysHowLongAndWhatIsOpen()
        checks.onlyUpgradersGetCustomModesFromSchedules()
        checks.aListNamesOneMode()
        let chat = ChatTests()
        chat.hidesPlumbingAndNamesSteps()
        chat.parallelCallsKeepOneLabelAndMatchResultsByID()
        chat.thinkingNarrationAndHelpersFoldIntoSteps()
        chat.hidesSavedResultReadsAndReportsFailures()
        chat.parsesAnswersIntoBlocksAndQuoteCards()
        chat.labelsTimesRelativeToNow()
        try chat.claudeLocationMustBeARunnableFile()
        SunriseAvatarTests().everyoneKeepsTheirOwnSunrise()
        let update = UpdateTests()
        update.feedOnlyPointsAtOurHosts()
        update.versionsCompareNumerically()
        try update.verifierRejectsCodeThatIsntOurRelease()
        try update.updateNeverLeavesABrokenApp()
        update.replaceNeedsAWritableFolderAndBundle()
        let credentials = CredentialTests()
        credentials.migrationKeepsTheKeychainValueAndCopiesTheRest()
        credentials.migrationKeepsTheFileWhenAWriteFails()
        let companion = CompanionTests()
        try companion.hostManifestsDoNotWaitForTheUnpackedFolder()
        try companion.registrationCopiesTheExtensionAndFollowsAMovedApp()
        BuildProfileTests().developerModeIsPreviewOnly()
        let usage = UsageAnalyticsTests()
        usage.onlyAUUIDLinksAWebsiteVisitor()
        usage.activeDayIsReportedOncePerCalendarDay()
        usage.focusDescribesKindModeAndSizeWithoutNames()
        try AgentTests.runAll()
        try InstallerTests.runAll()
        print("PASS: 57 Ortus core checks (validation, migration, stable default identity, schedules, overlap, grace skip, recovery, browser lease, browser guard, incognito off, browser suggestions, store extension, framing, modes, mode migration, duplicate modes, edited built-in modes, finished focus, chat stream, chat blocks, sunrise avatars, Claude Code location, update feed, update verification, safe update swap, credential migration, companion registration, preview-only developer mode, usage events, agent engines: Codex events, sign-in status, Codex commands, desktop app copies, Claude Code release manifest, install signature checks)")
    }
}
