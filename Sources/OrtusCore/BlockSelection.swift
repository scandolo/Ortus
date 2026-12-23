import Foundation

public enum WebsiteDomain {
    public enum Invalid: LocalizedError {
        case domain
        public var errorDescription: String? { "Enter a website such as linkedin.com or a full https:// URL." }
    }

    /// Store host names only. Never interpret input as a regex, shell command, or script.
    public static func normalize(_ input: String) throws -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("*"), !trimmed.contains("\\"),
              !trimmed.contains(where: { $0.isWhitespace }) else { throw Invalid.domain }
        let value = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, var host = url.host(percentEncoded: false)?.lowercased() else { throw Invalid.domain }
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.count <= 253, labels.count >= 2, labels.allSatisfy({ label in
            !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }), !labels.allSatisfy({ Int($0) != nil }) else { throw Invalid.domain }
        return host
    }

    public static func matches(host: String, domain: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == domain || host.hasSuffix("." + domain)
    }
}

public struct BlockedApplication: Codable, Hashable, Identifiable, Sendable {
    public var bundleID: String
    public var name: String
    public var id: String { bundleID }
    public init(bundleID: String, name: String) { self.bundleID = bundleID; self.name = name }
    public static let slack = Self(bundleID: "com.tinyspeck.slackmacgap", name: "Slack")
    public static let whatsApp = Self(bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp")
    public static func isBlockable(_ id: String) -> Bool {
        !id.hasPrefix("com.ortus.") && !id.hasPrefix("com.ortusmode.") && !["com.apple.finder", "com.apple.systempreferences", "com.apple.loginwindow"].contains(id)
    }
}

public struct BlockSelection: Codable, Equatable, Sendable {
    public var websites: [String]
    public var applications: [BlockedApplication]
    public init(websites: [String] = [], applications: [BlockedApplication] = []) {
        self.websites = Array(Set(websites.compactMap { try? WebsiteDomain.normalize($0) })).sorted()
        var seen = Set<String>()
        self.applications = applications.filter { BlockedApplication.isBlockable($0.bundleID) && seen.insert($0.bundleID).inserted }
            .sorted { $0.bundleID < $1.bundleID }
    }
    public static let standard = Self(websites: ["mail.google.com", "gmail.com", "linkedin.com", "slack.com"], applications: [.slack])
    public static let slackOnly = Self(applications: [.slack])
    public var websiteCount: Int {
        Set(websites.map { ["gmail.com", "mail.google.com"].contains($0) ? "Gmail" : $0 }).count
    }
    public var isEmpty: Bool { websites.isEmpty && applications.isEmpty }
    public var blocksSlack: Bool { applications.contains { $0.bundleID == BlockedApplication.slack.bundleID } }
    public func contains(_ preset: BlockingPreset) -> Bool {
        preset.selection.websites.contains(where: websites.contains) || preset.selection.applications.contains { app in applications.contains { $0.id == app.id } }
    }
    public func fullyContains(_ preset: BlockingPreset) -> Bool {
        preset.selection.websites.allSatisfy(websites.contains) && preset.selection.applications.allSatisfy { app in applications.contains { $0.id == app.id } }
    }
    public func detail(for preset: BlockingPreset) -> String {
        guard contains(preset), !fullyContains(preset) else { return preset.detail }
        if preset.id == "slack" {
            return blocksSlack ? "Desktop app only · website stays open" : "Website only · desktop app stays open"
        }
        return preset.selection.websites.filter(websites.contains).joined(separator: ", ") + " only"
    }
    public mutating func set(_ preset: BlockingPreset, enabled: Bool) {
        if enabled { self = .union([self, preset.selection]) }
        else {
            websites.removeAll { preset.selection.websites.contains($0) }
            applications.removeAll { app in preset.selection.applications.contains { $0.id == app.id } }
        }
    }
    public static func union(_ selections: [Self]) -> Self {
        Self(websites: selections.flatMap(\.websites), applications: selections.flatMap(\.applications))
    }
    public var summary: String {
        var names: [String] = []
        for domain in websites {
            let name = switch domain {
            case "gmail.com", "mail.google.com": websites.contains("gmail.com") && websites.contains("mail.google.com") ? "Gmail" : domain
            case "slack.com": blocksSlack ? "Slack" : "Slack website"
            default: BlockingPreset.all.first { $0.id != "slack" && $0.id != "gmail" && $0.selection.websites.contains(domain) && fullyContains($0) }?.title ?? domain
            }
            if !names.contains(name) { names.append(name) }
        }
        for app in applications {
            let preset = BlockingPreset.all.first { $0.selection.applications.contains(app) && fullyContains($0) }
            let name = app.id == BlockedApplication.slack.id && !websites.contains("slack.com") ? "Slack app" : preset?.title ?? app.name
            if !names.contains(name) { names.append(name) }
        }
        return names.isEmpty ? "Nothing selected" : names.joined(separator: " · ")
    }
}

public struct BlockingPreset: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let symbol: String
    public let selection: BlockSelection
    public static let all: [Self] = social + messages
    public static let social: [Self] = [
        .init(id: "linkedin", title: "LinkedIn", detail: "Website and its subdomains", symbol: "person.2", selection: .init(websites: ["linkedin.com"])),
        .init(id: "x", title: "X", detail: "x.com and twitter.com", symbol: "xmark", selection: .init(websites: ["x.com", "twitter.com"])),
        .init(id: "instagram", title: "Instagram", detail: "Website", symbol: "camera", selection: .init(websites: ["instagram.com"])),
        .init(id: "facebook", title: "Facebook", detail: "Website", symbol: "f.cursive", selection: .init(websites: ["facebook.com"])),
        .init(id: "reddit", title: "Reddit", detail: "Website", symbol: "bubble.left", selection: .init(websites: ["reddit.com"])),
        .init(id: "tiktok", title: "TikTok", detail: "Website", symbol: "music.note", selection: .init(websites: ["tiktok.com"]))
    ]
    public static let messages: [Self] = [
        .init(id: "gmail", title: "Gmail", detail: "Mail websites · other Google services stay open", symbol: "envelope", selection: .init(websites: ["mail.google.com", "gmail.com"])),
        .init(id: "slack", title: "Slack", detail: "Desktop app and website", symbol: "bubble.left.and.bubble.right", selection: .init(websites: ["slack.com"], applications: [.slack])),
        .init(id: "whatsapp", title: "WhatsApp", detail: "Desktop app and website", symbol: "phone.bubble", selection: .init(websites: ["web.whatsapp.com"], applications: [.whatsApp]))
    ]
}

/// A named set of things to block. Built-in modes ship with the app; custom modes
/// are optional and built by the user.
public struct FocusMode: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var blocked: BlockSelection
    public init(id: String = UUID().uuidString, name: String, blocked: BlockSelection) {
        self.id = id; self.name = name; self.blocked = blocked
    }
    public var isBuiltIn: Bool { Self.builtIn.contains { $0.id == id } }

    public static let social = Self(id: "social", name: "Socials", blocked: .union(BlockingPreset.social.map(\.selection)))
    public static let messages = Self(id: "messages", name: "Messages", blocked: .union(BlockingPreset.messages.map(\.selection)))
    public static let everything = Self(id: "everything", name: "Everything", blocked: .union(BlockingPreset.all.map(\.selection)))
    /// `social` is the default for new sessions.
    public static let builtIn = [social, messages, everything]
    /// The built-in modes with the user's edits in place of the originals, in the same order.
    public static func builtIn(edited: [Self]) -> [Self] {
        builtIn.map { mode in edited.first { $0.id == mode.id } ?? mode }
    }
    /// A built-in mode as it ships; nil for a custom mode.
    public var original: Self? { Self.builtIn.first { $0.id == id } }

    /// The mode whose targets are exactly `selection`, if any. Older versions could save
    /// two modes with one list; the first is the one a picker shows as chosen.
    public static func matching(_ selection: BlockSelection, in modes: [Self]) -> Self? {
        modes.first { $0.blocked == selection }
    }

    /// Another mode with exactly `mode`'s targets. A custom mode that has one can't be
    /// saved: two modes with one list can't be told apart in a picker.
    public static func duplicate(of mode: Self, in modes: [Self]) -> Self? {
        modes.first { $0.id != mode.id && $0.blocked == mode.blocked }
    }

    /// "Custom 1", "Custom 2"…: the first such name no custom mode uses.
    public static func nextCustomName(in custom: [Self]) -> String {
        var n = custom.count + 1
        while custom.contains(where: { $0.name == "Custom \(n)" }) { n += 1 }
        return "Custom \(n)"
    }

    /// Custom modes after the one-time move to modes: each schedule whose targets match
    /// no mode keeps them as a named mode. A fresh install adds none, because its
    /// default schedule is the app's suggestion, not a list the user made.
    public static func migrated(schedules: [FocusSchedule], custom: [Self], freshInstall: Bool) -> [Self] {
        guard !freshInstall else { return custom }
        var custom = custom
        for schedule in schedules where !schedule.blocked.isEmpty && matching(schedule.blocked, in: builtIn + custom) == nil {
            custom.append(Self(name: nextCustomName(in: custom), blocked: schedule.blocked))
        }
        return custom
    }
}
