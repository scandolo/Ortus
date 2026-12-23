import AppKit
import Combine
import SwiftUI
@preconcurrency import UserNotifications
import OrtusCore

@MainActor
final class FocusManager: ObservableObject {
    static weak var current: FocusManager?
    @Published private(set) var isInFocus = false
    @Published private(set) var schedules: [FocusSchedule] = []
    @Published private(set) var focusStartTime: Date?
    @Published private(set) var focusEndTime: Date?
    @Published private(set) var currentSessionName: String?
    @Published private(set) var isEmergencyEnded = false
    @Published private(set) var originalFocusEndTime: Date?
    @Published private(set) var isInGracePeriod = false
    @Published private(set) var gracePeriodEndTime: Date?
    @Published private(set) var activeSelection = BlockSelection()
    @Published private(set) var activeScheduleIDs: Set<UUID> = []
    @Published var manualSelection: BlockSelection = .standard {
        didSet { if let data = try? JSONEncoder().encode(manualSelection) { UserDefaults.standard.set(data, forKey: "manualBlockSelection") } }
    }
    /// Built-in modes the user changed, by id. The originals stay in `FocusMode.builtIn`.
    @Published private(set) var editedModes: [FocusMode] = [] {
        didSet { if let data = try? JSONEncoder().encode(editedModes) { UserDefaults.standard.set(data, forKey: "editedBuiltInModes") } }
    }
    /// Optional user-built modes.
    @Published var customModes: [FocusMode] = [] {
        didSet { if let data = try? JSONEncoder().encode(customModes) { UserDefaults.standard.set(data, forKey: "customFocusModes") } }
    }
    @Published var blockingError: String?
    /// The last session that ran to its end. The agent reads it for "What did I miss?".
    @Published private(set) var finishedFocus: FinishedFocus?
    /// The Focus tab shows the end of that session until it's dismissed or another one starts.
    @Published private(set) var showsFinishedFocus = false
    let websites = WebsiteBlockingService()
    private lazy var engine = FocusEngineLock(directory: websites.directory)
    private let apps = ApplicationBlocker()
    private var timeline = FocusTimeline()
    private var timer: Timer?
    private var lastPublish = Date.distantPast
    /// When the running focus period began, kept while sessions inside it come and go.
    private var periodStart: Date?
    private var lastSlackEnd: Date?
    private var slackStatusApplied = false
    // Usage events: the focus period being tracked, how it ends, and apps Ortus closed in it.
    private var trackedFocus: UsageAnalytics.Focus?
    private var focusEndReason = "completed"
    private var appsClosedInFocus = 0
    @AppStorage("analyticsTrackedFocusStart") private var trackedFocusStart: Double = 0
    @AppStorage("analyticsFirstBlockReported") private var firstBlockReported = false

    // Keep the old preference key so existing users retain their choice.
    @AppStorage("relaunchSlackOnEnd") var relaunchSlackOnEnd = false
    @AppStorage("showNotifications") var showNotifications = true
    @AppStorage("lastEmergencyEndTimestamp") var lastEmergencyEndTimestamp: Double = 0
    @AppStorage("developerModeEnabled") private var developerModeStored = false
    @AppStorage("emergencyScheduleSuppressUntil") var emergencyScheduleSuppressUntil: Double = 0
    @AppStorage("slackStatusEnabled") var slackStatusEnabled = true
    @AppStorage("slackStatusText") var slackStatusText = "Ortus mode"
    @AppStorage("slackStatusEmoji") var slackStatusEmoji = ":no_entry_sign:"
    @AppStorage("slackDndEnabled") var slackDndEnabled = true
    var slackService: SlackService? { didSet { applySlackStatusForFocus() } }

    /// Developer tools, like "End focus (dev)". Preview builds only: in a release this
    /// stays false and the seven taps in Settings change nothing.
    var developerModeEnabled: Bool {
        get { BuildProfile.developerMode(stored: developerModeStored) }
        set { if BuildProfile.isPreview { developerModeStored = newValue } }
    }

    var canUseEmergencyEnd: Bool {
        guard lastEmergencyEndTimestamp > 0 else { return true }
        return !Calendar.current.isDate(Date(timeIntervalSince1970: lastEmergencyEndTimestamp), equalTo: Date(), toGranularity: .weekOfYear)
    }
    var nextEmergencyAvailableDate: Date? {
        guard !canUseEmergencyEnd, let start = Calendar.current.dateInterval(of: .weekOfYear, for: Date())?.start else { return nil }
        return Calendar.current.date(byAdding: .weekOfYear, value: 1, to: start)
    }

    init() {
        Self.current = self
        // Read before load(), which saves the default schedule on a fresh install.
        let freshInstall = !ScheduleStore.hasSaved()
        schedules = ScheduleStore.load()
        if let data = UserDefaults.standard.data(forKey: "manualBlockSelection"), let selection = try? JSONDecoder().decode(BlockSelection.self, from: data) { manualSelection = selection }
        if let data = UserDefaults.standard.data(forKey: "activeFocusTimeline"), let saved = try? JSONDecoder().decode(FocusTimeline.self, from: data) { timeline = saved }
        if emergencyScheduleSuppressUntil > Date().timeIntervalSince1970 {
            timeline.suppressedUntil = Date(timeIntervalSince1970: emergencyScheduleSuppressUntil)
        }
        if let data = UserDefaults.standard.data(forKey: "customFocusModes"), let saved = try? JSONDecoder().decode([FocusMode].self, from: data) { customModes = saved }
        if let data = UserDefaults.standard.data(forKey: "editedBuiltInModes"), let saved = try? JSONDecoder().decode([FocusMode].self, from: data) { editedModes = saved }
        migrateToModesIfNeeded(freshInstall: freshInstall)
        websites.registerCompanion()
        apps.onClose = { [weak self] in self?.blockedAppClosed() }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    // MARK: Chat

    /// One sentence for the chat assistant about the user's focus right now.
    func chatContext(now: Date = Date()) -> String {
        guard isInFocus, let start = focusStartTime, let end = focusEndTime else {
            guard let last = finishedFocus, last.isNews(now: now) else { return "The user is not in a focus session right now." }
            func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
            return "The user is not in a focus session right now. Their last one ran from \(time(last.start)) to \(time(last.end)) today. "
                + "It blocked: \(last.blocked.summary). When they ask what they missed, check the connected tools for what arrived "
                + "in those apps between those times, and lead with what needs them."
        }
        let elapsed = max(0, Int(now.timeIntervalSince(start) / 60))
        let left = max(0, Int((end.timeIntervalSince(now) / 60).rounded(.up)))
        let name = currentSessionName.map { " (\"\($0)\")" } ?? ""
        let ends = end.formatted(date: .omitted, time: .shortened)
        return "The user is in a focus session\(name) that started \(elapsed) minutes ago and ends at \(ends) (\(left) minutes left). Blocked: \(activeSelection.summary)."
    }

    // MARK: Modes

    var modes: [FocusMode] { FocusMode.builtIn(edited: editedModes) + customModes }
    func mode(for selection: BlockSelection) -> FocusMode? { FocusMode.matching(selection, in: modes) }
    var nextCustomModeName: String { FocusMode.nextCustomName(in: customModes) }

    /// Saves a mode, unless another mode has the same targets. Anything that used
    /// the mode's previous targets follows the edit, unless another mode still has them.
    func saveMode(_ mode: FocusMode) {
        guard !mode.blocked.isEmpty, FocusMode.duplicate(of: mode, in: modes) == nil else { return }
        let previous = modes.first { $0.id == mode.id }
        if let original = mode.original {
            editedModes.removeAll { $0.id == mode.id }
            if mode != original { editedModes.append(mode) }
        } else if let index = customModes.firstIndex(where: { $0.id == mode.id }) { customModes[index] = mode } else { customModes.append(mode) }
        Analytics.capture("mode_saved", ["new": previous == nil, "apps_count": mode.blocked.applications.count, "sites_count": mode.blocked.websites.count])
        // A copy of Socials saved by an older version must not drag Socials' schedules along.
        guard let previous, previous.blocked != mode.blocked, self.mode(for: previous.blocked) == nil else { return }
        if manualSelection == previous.blocked { manualSelection = mode.blocked }
        for schedule in schedules where schedule.blocked == previous.blocked {
            var updated = schedule; updated.blocked = mode.blocked; updateSchedule(updated)
        }
    }
    func deleteMode(_ mode: FocusMode) {
        customModes.removeAll { $0.id == mode.id }
        if manualSelection == mode.blocked { manualSelection = modes[0].blocked }
        Analytics.capture("mode_deleted")
    }

    /// One-time move to modes: new sessions default to Social, and an upgrader's schedule
    /// whose targets match no mode keeps them as a named custom mode. Runs on fresh
    /// installs too, which only set the flag (`AppDelegate.isFreshInstall` reads it).
    private func migrateToModesIfNeeded(freshInstall: Bool) {
        let key = "focusModesMigrated"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        customModes = FocusMode.migrated(schedules: schedules, custom: customModes, freshInstall: freshInstall)
        manualSelection = FocusMode.social.blocked
    }

    func addSchedule(_ schedule: FocusSchedule) {
        guard schedule.hasValidTimeRange, !schedule.blocked.isEmpty else { return }
        schedules.append(schedule); ScheduleStore.save(schedules); refresh()
        requestNotificationPermission()
        Analytics.capture("schedule_added", ["days_count": schedule.days.count])
    }
    func updateSchedule(_ schedule: FocusSchedule) {
        guard !activeScheduleIDs.contains(schedule.id), schedule.hasValidTimeRange, !schedule.blocked.isEmpty,
              let index = schedules.firstIndex(where: { $0.id == schedule.id }) else { return }
        let turnedOn = schedule.isEnabled && !schedules[index].isEnabled
        schedules[index] = schedule; ScheduleStore.save(schedules); refresh()
        if turnedOn { requestNotificationPermission() }
    }
    func deleteSchedule(_ schedule: FocusSchedule) {
        guard !activeScheduleIDs.contains(schedule.id) else { return }
        schedules.removeAll { $0.id == schedule.id }; ScheduleStore.save(schedules); refresh()
        Analytics.capture("schedule_deleted")
    }
    func activeScheduleEndTime(for scheduleID: UUID) -> Date? {
        timeline.sessions.first { $0.scheduleID == scheduleID }?.end
    }
    private func acquireEngine() -> Bool {
        if engine.isHeld { return true }
        guard engine.acquire() else {
            blockingError = "Another Ortus app has an active session. Finish that session before starting one here."
            return false
        }
        blockingError = nil
        return true
    }

    func startFocusSession(name: String = "Focus", duration: TimeInterval? = nil) {
        guard !isInFocus, !manualSelection.isEmpty, acquireEngine() else { return }
        timeline.beginManual(at: Date(), duration: duration ?? 3600, blocked: manualSelection)
        refresh(forcePublish: true)
    }
    func revertFocusSession() {
        guard isInGracePeriod else { return }
        timeline.revertManual(at: Date())
        focusEndReason = "reverted"
        refresh(forcePublish: true)
    }
    func skipGracePeriod() {
        guard isInGracePeriod else { return }
        timeline.skipGracePeriod()
        refresh(forcePublish: true)
        Analytics.capture("grace_skipped")
    }
    func endFocusSession() {
        timeline.endEarly(at: Date())
        focusEndReason = "ended_early"
        refresh(forcePublish: true)
    }
    func emergencyEndFocusSession() {
        guard isInFocus, canUseEmergencyEnd else { return }
        lastEmergencyEndTimestamp = Date().timeIntervalSince1970
        originalFocusEndTime = timeline.end
        timeline.endEarly(at: Date())
        apps.finish(relaunch: true)
        focusEndReason = "emergency"
        refresh(forcePublish: true)
    }
    func extendFocus(by seconds: TimeInterval) {
        timeline.extend(by: seconds)
        refresh(forcePublish: true)
        Analytics.capture("focus_extended", ["minutes": Int((seconds / 60).rounded())])
    }

    /// The finished session the Focus tab still has to show, if any.
    var finishedFocusToShow: FinishedFocus? {
        guard showsFinishedFocus, !isInFocus, let finishedFocus, finishedFocus.isNews() else { return nil }
        return finishedFocus
    }
    func dismissFinishedFocus() { showsFinishedFocus = false }
    #if DEBUG
    /// The snapshot harness shows the end of a session without waiting for one.
    func pinFinishedFocusForSnapshot(_ focus: FinishedFocus?) { finishedFocus = focus; showsFinishedFocus = focus != nil }
    #endif

    private func refresh(forcePublish: Bool = false) {
        let now = Date()
        timeline.reconcile(at: now, schedules: schedules)
        if !timeline.sessions.isEmpty && !acquireEngine() {
            // A schedule waiting for another controller has not started. Re-evaluate
            // its current saved choices each tick instead of keeping a stale draft.
            timeline.sessions.removeAll { $0.scheduleID != nil }
        } else if timeline.sessions.isEmpty && blockingError != nil && acquireEngine() {
            engine.release()
        }
        let effective = engine.isHeld ? timeline : FocusTimeline()
        if timeline.sessions.isEmpty, engine.isHeld {
            websites.publish(sessions: [], now: now)
            engine.release()
        }
        let selection = effective.selection
        let wasActive = isInFocus
        let previousEnd = focusEndTime
        // The session as it stood before this tick, in case this is the tick that ends it.
        // A Mac asleep at the end wakes later, so the planned end is the real one.
        let ending = periodStart.flatMap { start in previousEnd.map { FinishedFocus(start: start, end: min($0, now), blocked: activeSelection) } }
        let ranToTheEnd = focusEndReason == "completed"
        let changed = activeSelection != selection || focusEndTime != effective.end || isInFocus != !effective.sessions.isEmpty
        if activeSelection != selection { activeSelection = selection }
        if isInFocus != !effective.sessions.isEmpty { isInFocus = !effective.sessions.isEmpty }
        let start = effective.sessions.map(\.start).min()
        if focusStartTime != start { focusStartTime = start }
        periodStart = start == nil ? nil : periodStart ?? start
        if focusEndTime != effective.end { focusEndTime = effective.end }
        let name = effective.sessions.map(\.name).joined(separator: " + ")
        if currentSessionName != name { currentSessionName = name }
        let ids = Set(effective.sessions.compactMap(\.scheduleID))
        if activeScheduleIDs != ids { activeScheduleIDs = ids }
        let grace = effective.sessions.compactMap(\.graceEnd).filter { $0 > now }.max()
        if gracePeriodEndTime != grace { gracePeriodEndTime = grace }
        // A scheduled session cannot be cancelled by a manual session's grace period.
        let inGrace = gracePeriodEndTime != nil && activeScheduleIDs.isEmpty
        if isInGracePeriod != inGrace { isInGracePeriod = inGrace }
        emergencyScheduleSuppressUntil = timeline.suppressedUntil?.timeIntervalSince1970 ?? 0
        isEmergencyEnded = timeline.suppressedUntil.map { $0 > now } ?? false
        apps.update(selection.applications)
        trackFocus(wasActive: wasActive, sessions: effective.sessions, now: now)
        if wasActive && !isInFocus {
            apps.finish(relaunch: relaunchSlackOnEnd)
            clearSlackStatusForFocus()
            // Someone who ended it themselves already knows.
            if ranToTheEnd, let ending {
                finishedFocus = ending
                showsFinishedFocus = true
                sendNotification(title: "\(ending.length), done.", body: ending.openAgain, identifier: Self.finishedNotificationID)
            }
        } else if !wasActive && isInFocus {
            showsFinishedFocus = false
            // A session started by hand is no news to the person who just started it.
            if !activeScheduleIDs.isEmpty { sendNotification(title: "Focus active", body: selection.summary) }
        }
        if selection.blocksSlack {
            if !slackStatusApplied || previousEnd != focusEndTime { applySlackStatusForFocus() }
        } else { clearSlackStatusForFocus() }
        if changed || forcePublish || now.timeIntervalSince(lastPublish) >= 5 {
            if engine.isHeld { websites.publish(sessions: effective.sessions, now: now) }
            websites.publishPresence(now: now)
            if let data = try? JSONEncoder().encode(timeline) { UserDefaults.standard.set(data, forKey: "activeFocusTimeline") }
            lastPublish = now
        } else {
            websites.refreshConnections(now: now)
        }
        websites.guardBrowsers(active: isInFocus && !selection.websites.isEmpty, now: now)
    }

    /// `focus_started` and `focus_ended` once per focus period, whether it was started by hand,
    /// by a schedule, or both. A relaunch in the middle of a period doesn't count as a new start.
    private func trackFocus(wasActive: Bool, sessions: [FocusSession], now: Date) {
        if isInFocus, let focus = UsageAnalytics.focus(sessions, modes: modes) {
            if !wasActive, trackedFocusStart != focus.start.timeIntervalSince1970 {
                trackedFocusStart = focus.start.timeIntervalSince1970
                appsClosedInFocus = 0
                Analytics.capture("focus_started", focus.properties)
            }
            trackedFocus = focus
        } else if wasActive, let focus = trackedFocus {
            var properties = focus.properties
            properties["reason"] = focusEndReason
            properties["actual_minutes"] = focus.minutes(until: now)
            properties["apps_closed"] = appsClosedInFocus
            Analytics.capture("focus_ended", properties)
            trackedFocus = nil; trackedFocusStart = 0; appsClosedInFocus = 0
        }
        if !isInFocus { focusEndReason = "completed" }
    }

    /// Ortus closed a blocked app. Reported once per focus period; `first_time` marks the first
    /// session that really blocked something on this Mac, which is how we count activation.
    private func blockedAppClosed() {
        appsClosedInFocus += 1
        guard appsClosedInFocus == 1, Analytics.isActive else { return }
        Analytics.capture("blocked_app_closed", ["first_time": !firstBlockReported])
        firstBlockReported = true
    }

    private func applySlackStatusForFocus() {
        guard activeSelection.blocksSlack, let slackService, slackService.isConnected else { return }
        guard !slackStatusApplied || lastSlackEnd != focusEndTime else { return }
        slackStatusApplied = true; lastSlackEnd = focusEndTime
        let status = slackStatusEnabled; let text = slackStatusText; let emoji = slackStatusEmoji
        let end = focusEndTime; let dnd = slackDndEnabled
        let minutes = end.map { max(1, Int(ceil($0.timeIntervalSinceNow / 60))) }
        Task {
            if status { try? await slackService.setStatus(text: text, emoji: emoji, expiration: end) }
            if dnd, let minutes { try? await slackService.setSnooze(minutes: minutes) }
        }
    }
    private func clearSlackStatusForFocus() {
        guard slackStatusApplied, let slackService else { return }
        slackStatusApplied = false; lastSlackEnd = nil
        let dnd = slackDndEnabled
        Task {
            try? await slackService.clearStatus()
            if dnd { try? await slackService.endSnooze() }
        }
    }
    static let finishedNotificationID = "focus-finished"

    /// macOS asks once, right after the user locks in by hand, adds a schedule or turns one
    /// on: moments they chose, so the prompt never lands in the middle of a scheduled session.
    func requestNotificationPermission() {
        guard showNotifications, Bundle.main.bundleIdentifier != nil else { return }
        #if DEBUG
        // The snapshot harness adds schedules: it must not make macOS ask the person at the Mac.
        if ProcessInfo.processInfo.environment["ORTUS_SNAPSHOT_DIR"] != nil { return }
        #endif
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    func sendNotification(title: String, body: String, identifier: String = UUID().uuidString) {
        guard showNotifications, Bundle.main.bundleIdentifier != nil else { return }
        Task {
            // Never interrupt a scheduled session with an unexpected permission prompt.
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard settings.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = title; content.body = body; content.sound = .default
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }
}
