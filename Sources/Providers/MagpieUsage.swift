import CryptoKit
import Foundation

/// What `magpie accounts --json` reports, turned into rings.
///
/// The Magpie gateway has no HTTP usage endpoint — `/v1/usage`, `/quota` and
/// `/api/usage` all answer 404 — so the CLI is the only source. Its shape:
///
/// ```
/// [ { "agent": "codex", "user": "someone@example.com", "active": true, "on": true,
///     "windows": [ { "name": "5h", "used": 42, "remaining": 58 } ],
///     "asOf": "2026-11-28T11:00:00Z", "readAt": "2026-11-28T11:02:00Z" } ]
/// ```
///
/// One account is one window *group*, the way Antigravity groups its model
/// families, so the tooltip lists every account with its own windows. A reset
/// time is read when a window carries one (`resetAt`, `resetsAt`, `reset_at`,
/// `resets_at`, `reset`) and left nil otherwise: the ring then simply does not
/// claim to know when the window rolls over.
///
/// The account's `user` is usually an email address. It stays out of the UI
/// unless `showsUser` is set, so a screenshot of the notch never leaks it.
enum MagpieUsage {
    struct Window: Equatable {
        let name: String
        let used: Double?
        let remaining: Double?
        let resetsAt: Date?
        /// The CLI's own rendering, e.g. "100 / 100". Preferred when present.
        var display: String? = nil
        /// "credits" or "usd".
        var unit: String? = nil

        var isMoney: Bool { unit?.lowercased() == "usd" }

        /// What the row prints: the CLI's `display` when it gave one, dollars
        /// for a `usd` window, otherwise nothing and the percentage stands.
        var text: String? {
            if let display, !display.isEmpty { return display }
            if isMoney, let used {
                let usedText = String(format: "$%.2f", used)
                if let remaining { return usedText + " / " + String(format: "$%.2f", used + remaining) }
                return usedText
            }
            return nil
        }

        /// `used / (used + remaining)`. Percentages (`42`/`58`) and counts
        /// (`420`/`580`) give the same fraction, so the unit never has to be
        /// guessed. Nil when neither side is stated.
        var usedFraction: Double? {
            switch (used, remaining) {
            case let (u?, r?) where u + r > 0: return max(0, u) / (max(0, u) + max(0, r))
            case let (u?, nil) where u <= 1 && u >= 0: return u
            default: return nil
            }
        }
    }

    struct Account: Equatable {
        let agent: String
        let user: String?
        let active: Bool
        let on: Bool
        let windows: [Window]
        let asOf: Date?
        let readAt: Date?
        var plan: String? = nil
        /// Prepaid balance as the CLI prints it, e.g. "$0.0061".
        var balance: String? = nil
        /// Free text; may carry an address, so never shown unredacted.
        var error: String? = nil
        /// Set when the account's sign-in has expired. Free text with names in
        /// it, so the UI shows a badge, not the sentence.
        var lapsed: String? = nil
        /// Unused rate-limit resets: how many, and until when.
        var resetCount: Int? = nil
        var resetsUntil: Date? = nil
        /// Stable across runs and reorderings: the agent, plus a short hash of
        /// the user when there is one (the address itself is never stored),
        /// plus `#n` for an exact repeat. Empty on a hand-built account.
        var id: String = ""
        /// 1-based position among accounts of the same agent, and how many
        /// share the agent. Only for labels.
        var ordinal: Int = 1
        var agentCount: Int = 1

        /// The key window ids and the hidden set use.
        var key: String { id.isEmpty ? MagpieUsage.slug(agent) : id }

        /// Switched on, selected by the gateway, and still signed in.
        var isLive: Bool { active && on && lapsed == nil }

        /// How old the reading is. `asOf` can be days behind on an account the
        /// gateway has not touched lately, and the UI says so.
        func age(at now: Date) -> TimeInterval? {
            (asOf ?? readAt).map { now.timeIntervalSince($0) }
        }
    }

    /// A reading older than this is labelled with its age.
    static let staleAfter: TimeInterval = 6 * 3600

    struct Reading: Equatable {
        /// The accounts that are shown: hidden ones are not in here.
        let accounts: [Account]
        let windows: [LimitWindow]
        let headlineID: String?
        /// How many accounts the reading had before the hidden set was applied.
        var hiddenCount: Int = 0

        var liveAccountCount: Int { accounts.filter(\.isLive).count }
    }

    // MARK: - Parsing

    static func accounts(from data: Data) throws -> [Account] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            throw UsageProviderError.badResponse(status: 0)
        }
        // A bare array is the documented shape; `{ "accounts": [...] }` is
        // accepted too, so a CLI that wraps its output does not blank the ring.
        let list: [[String: Any]]
        if let array = json as? [[String: Any]] {
            list = array
        } else if let object = json as? [String: Any], let array = object["accounts"] as? [[String: Any]] {
            list = array
        } else {
            throw UsageProviderError.badResponse(status: 0)
        }
        return assignIDs(list.enumerated().map { index, raw in account(raw, index: index) })
    }

    /// Gives every account its stable id and its place among its agent's.
    static func assignIDs(_ accounts: [Account]) -> [Account] {
        var used = Set<String>()
        var seen: [String: Int] = [:]
        var totals: [String: Int] = [:]
        for account in accounts { totals[slug(account.agent), default: 0] += 1 }
        return accounts.map { account in
            let agent = slug(account.agent)
            var id = agent
            if let user = account.user?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !user.isEmpty, user != "<redacted>" {
                let digest = SHA256.hash(data: Data(user.utf8))
                id += "-" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()
            }
            if used.contains(id) {
                var n = 2
                while used.contains("\(id)#\(n)") { n += 1 }
                id = "\(id)#\(n)"
            }
            used.insert(id)
            seen[agent, default: 0] += 1
            var copy = account
            copy.id = id
            copy.ordinal = seen[agent] ?? 1
            copy.agentCount = totals[agent] ?? 1
            return copy
        }
    }

    /// "codex · Plus", or "codex #2 · Plus" when an agent appears more than
    /// once. The address only with `showsUser`.
    static func accountTitle(_ account: Account, showsUser: Bool) -> String {
        var title = account.agent
        if account.agentCount > 1 { title += " #\(account.ordinal)" }
        if let plan = account.plan, !plan.isEmpty { title += " · " + plan }
        if showsUser, let user = account.user, !user.isEmpty, user != "<redacted>" { title += " · " + user }
        return title
    }

    static func reading(from data: Data, showsUser: Bool = false, hidden: Set<String> = [],
                        now: Date = Date()) throws -> Reading {
        try reading(accounts: accounts(from: data), showsUser: showsUser, hidden: hidden, now: now)
    }

    /// `hidden` holds account keys. A hidden account is dropped before
    /// anything else, so it reaches neither the rows, nor the headline ring,
    /// nor the active count.
    static func reading(accounts all: [Account], showsUser: Bool = false, hidden: Set<String> = [],
                        now: Date = Date()) throws -> Reading {
        let accounts = all.filter { !hidden.contains($0.key) }
        guard !accounts.isEmpty || all.isEmpty else {
            throw UsageProviderError.nothingMetered(L10n.t("Every Magpie account is hidden in Settings"))
        }
        // Live accounts first, so the tooltip opens on what is in use.
        let ordered = accounts.enumerated().sorted { lhs, rhs in
            if lhs.element.isLive != rhs.element.isLive { return lhs.element.isLive }
            return lhs.offset < rhs.offset
        }.map { $0.element }

        var windows: [LimitWindow] = []
        var seenIDs = Set<String>()
        var headline: (id: String, fraction: Double, live: Bool)?

        for account in ordered {
            let group = groupLabel(for: account, showsUser: showsUser, now: now)
            for window in account.windows {
                var id = "magpie:\(account.key):\(slug(window.name))"
                var suffix = 2
                while seenIDs.contains(id) {
                    id = "magpie:\(account.key):\(slug(window.name))-\(suffix)"
                    suffix += 1
                }
                seenIDs.insert(id)
                let fraction = window.usedFraction
                let text = window.text
                // A count only when it is one: dollars and fractional credits
                // would be rounded into something the CLI never said.
                let remaining = window.remaining.flatMap { value -> Int? in
                    guard text == nil, !window.isMoney, value == value.rounded() else { return nil }
                    return Int(value)
                }
                windows.append(LimitWindow(
                    id: id,
                    group: group,
                    label: window.name,
                    usedFraction: fraction,
                    remaining: remaining,
                    usedText: text,
                    resetsAt: window.resetsAt,
                    prefersUsedText: text != nil
                ))
                // The ring means the tightest window of a live account; an
                // account that is off only takes it when nothing is live.
                if let fraction {
                    let better: Bool
                    if let current = headline {
                        if account.isLive != current.live { better = account.isLive }
                        else { better = fraction > current.fraction }
                    } else {
                        better = true
                    }
                    if better { headline = (id, fraction, account.isLive) }
                }
            }
            if let balance = account.balance, !balance.isEmpty {
                let id = "magpie:\(account.key):balance"
                if seenIDs.insert(id).inserted {
                    windows.append(LimitWindow(id: id, group: group, label: L10n.t("Balance"),
                                               usedText: balance, prefersUsedText: true))
                }
            }
        }

        guard !windows.isEmpty else {
            throw UsageProviderError.nothingMetered(L10n.t("Magpie reports no usage windows yet"))
        }
        return Reading(accounts: accounts, windows: windows, headlineID: headline?.id ?? windows.first?.id,
                       hiddenCount: all.count - accounts.count)
    }

    /// "codex · active · Free plan". Badges for an expired sign-in, an error,
    /// unused resets and a stale reading. The address only when asked for, and
    /// never the free text of `lapsed` or `error`, which name people.
    static func groupLabel(for account: Account, showsUser: Bool, now: Date = Date()) -> String {
        var parts = [account.agentCount > 1 ? "\(account.agent) #\(account.ordinal)" : account.agent]
        if account.lapsed != nil { parts.append(L10n.t("sign-in expired")) }
        else if !account.on { parts.append(L10n.t("off")) }
        else if account.active { parts.append(L10n.t("active")) }
        else { parts.append(L10n.t("standby")) }
        if let plan = account.plan, !plan.isEmpty { parts.append(plan) }
        if let error = account.error, !error.isEmpty {
            parts.append(showsUser ? L10n.t("error") + ": " + redact(error) : L10n.t("error"))
        }
        if let count = account.resetCount, count > 0 {
            parts.append(count == 1 ? L10n.t("1 reset left") : "\(count) " + L10n.t("resets left"))
        }
        if let age = account.age(at: now), age > staleAfter {
            parts.append(L10n.t("as of") + " " + ageText(age))
        }
        if showsUser, let user = account.user, !user.isEmpty, user != "<redacted>" {
            parts.append(user)
        }
        return parts.joined(separator: " · ")
    }

    /// "11d ago", "7h ago".
    static func ageText(_ age: TimeInterval) -> String {
        let hours = Int(age / 3600)
        return hours >= 48 ? "\(hours / 24)d ago" : "\(hours)h ago"
    }

    /// Email addresses out of free text.
    static func redact(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "<email>")
    }

    // MARK: - Fields

    private static func account(_ raw: [String: Any], index: Int) -> Account {
        let agent = (raw["agent"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (raw["name"] as? String) ?? "account \(index + 1)"
        let windows = (raw["windows"] as? [[String: Any]] ?? []).enumerated().map { i, w in
            Window(
                name: (w["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "window \(i + 1)",
                used: number(w["used"]),
                remaining: number(w["remaining"]),
                resetsAt: date(w["resetsAt"] ?? w["resetAt"] ?? w["reset_at"] ?? w["resets_at"] ?? w["reset"]),
                display: w["display"] as? String,
                unit: w["unit"] as? String
            )
        }
        let resets = raw["resets"] as? [String: Any]
        return Account(
            agent: agent,
            user: raw["user"] as? String,
            active: bool(raw["active"]) ?? false,
            on: bool(raw["on"]) ?? true,
            windows: windows,
            asOf: date(raw["asOf"]),
            readAt: date(raw["readAt"]),
            plan: raw["plan"] as? String,
            balance: (raw["balance"] as? String) ?? number(raw["balance"]).map { String(format: "$%.4f", $0) },
            error: raw["error"] as? String,
            lapsed: (raw["lapsed"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            resetCount: number(resets?["count"]).map { Int($0) }
                ?? (resets?["each"] as? [Any]).map(\.count),
            resetsUntil: date(resets?["until"])
        )
    }

    static func number(_ any: Any?) -> Double? {
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        if let s = any as? String {
            return Double(s.trimmingCharacters(in: CharacterSet(charactersIn: " %")))
        }
        return nil
    }

    static func bool(_ any: Any?) -> Bool? {
        if let b = any as? Bool { return b }
        if let s = any as? String { return ["true", "yes", "on", "1"].contains(s.lowercased()) }
        return nil
    }

    /// ISO 8601 (with or without fractional seconds), or a Unix timestamp in
    /// seconds or milliseconds.
    static func date(_ any: Any?) -> Date? {
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let value = n.doubleValue
            guard value > 0 else { return nil }
            return Date(timeIntervalSince1970: value > 1e12 ? value / 1000 : value)
        }
        guard let raw = any as? String else { return nil }
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if let value = Double(s) { return date(NSNumber(value: value)) }
        // Fractional seconds are cut out and added back by hand: Python's
        // `isoformat()` writes six digits ("12:20:29.504788+01:00"), more
        // than every ISO8601DateFormatter version will take.
        var whole = s
        var fraction: Double = 0
        if let dot = s.range(of: #"\.\d+"#, options: .regularExpression) {
            fraction = Double("0" + s[dot]) ?? 0
            whole.removeSubrange(dot)
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        guard let base = plain.date(from: whole) else { return nil }
        return base.addingTimeInterval(fraction)
    }

    static func slug(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let mapped = text.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let result = String(mapped)
        return result.isEmpty ? "x" : result
    }
}
