import Foundation

/// Every Magpie account the last `magpie accounts --json` reading listed,
/// shown or not, so Settings can offer a checklist before the next 30–60 s
/// run has finished.
///
/// What is persisted has no address in it: an id (a hash, not the user), the
/// agent, the plan and the account's place among its agent's. The address
/// stays in memory for the session, and is only ever drawn when
/// `magpieShowsAccountUser` is on.
final class MagpieAccountCatalog: @unchecked Sendable {
    struct Entry: Codable, Equatable, Identifiable {
        let id: String
        let agent: String
        let plan: String?
        let ordinal: Int
        let agentCount: Int
        /// Memory only; never encoded.
        var user: String? = nil

        private enum CodingKeys: String, CodingKey { case id, agent, plan, ordinal, agentCount }

        init(id: String, agent: String, plan: String?, ordinal: Int, agentCount: Int, user: String? = nil) {
            self.id = id; self.agent = agent; self.plan = plan
            self.ordinal = ordinal; self.agentCount = agentCount; self.user = user
        }

        init(_ account: MagpieUsage.Account) {
            self.init(id: account.key, agent: account.agent, plan: account.plan,
                      ordinal: account.ordinal, agentCount: account.agentCount, user: account.user)
        }

        func title(showsUser: Bool) -> String {
            var title = agent
            if agentCount > 1 { title += " #\(ordinal)" }
            if let plan, !plan.isEmpty { title += " · " + plan }
            if showsUser, let user, !user.isEmpty, user != "<redacted>" { title += " · " + user }
            return title
        }
    }

    static let shared = MagpieAccountCatalog()
    static let defaultsKey = "magpieKnownAccounts"
    static let didChange = Notification.Name("MagpieAccountCatalogDidChange")

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var stored: [Entry]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.stored = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    var entries: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    /// Replace the list with what the CLI just said. An account that is gone
    /// from the CLI drops out of the checklist; its hidden flag stays in the
    /// preference, so it is still hidden if it comes back.
    func record(_ accounts: [MagpieUsage.Account]) {
        let next = accounts.map(Entry.init)
        lock.lock()
        let changed = next != stored
        stored = next
        lock.unlock()
        guard changed else { return }
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.defaultsKey) }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
