import Foundation
import os

/// Magpie gateway usage: one window group per Magpie account, read from
/// `magpie accounts --json`.
///
/// The gateway has no HTTP usage endpoint, so the CLI is the source. A run
/// takes 30–60 s, longer than is reasonable to hold a refresh open, so the
/// run happens in the background and its last good answer is cached: a fetch
/// that finds a reading younger than five minutes returns it without
/// spawning anything, and one that has to ask waits a bounded time and
/// otherwise serves the cached reading while the run finishes on its own.
///
/// Whether the gateway itself is up is a cheap loopback request to its
/// OpenAI-compatible `/v1/models` (the same endpoint the Custom provider
/// already uses for model discovery), shown on the account line.
actor MagpieProvider: UsageProvider {
    nonisolated let id = "magpie"
    nonisolated let displayName = "Magpie"
    nonisolated let glyph = ProviderGlyph.magpie

    /// No more often than this, whatever the schedule asks.
    static let minimumInterval: TimeInterval = 300
    /// Even "refresh now" does not respawn a run younger than this.
    static let forcedMinimumInterval: TimeInterval = 60
    /// How long a fetch waits for a run before serving the cached reading.
    /// Under the store's 60 s refresh deadline.
    static let defaultWait: TimeInterval = 45

    /// `defaults write com.vinz.codenotch magpieShowsAccountUser -bool true`
    static let showsUserDefaultsKey = "magpieShowsAccountUser"
    /// `defaults write com.vinz.codenotch magpieGatewayURL http://127.0.0.1:3425/v1`
    static let gatewayDefaultsKey = "magpieGatewayURL"
    /// The account keys switched off in Settings. Stored as the hidden set, so
    /// an account the CLI lists tomorrow shows up on its own.
    static let hiddenDefaultsKey = "magpieHiddenAccounts"
    static let defaultGatewayURL = URL(string: "http://127.0.0.1:3425/v1")!

    nonisolated private let cli: (@Sendable () async throws -> Data)?
    nonisolated private let locateBinary: @Sendable () -> URL?
    nonisolated private let gatewayProbe: @Sendable () async -> Bool
    nonisolated private let showsUser: @Sendable () -> Bool
    nonisolated private let hiddenAccounts: @Sendable () -> Set<String>
    nonisolated private let catalog: MagpieAccountCatalog
    nonisolated private let now: @Sendable () -> Date
    nonisolated private let wait: TimeInterval

    private var lastGood: (data: Data, at: Date)?
    private var lastError: Error?
    private var lastAttempt: Date?
    private var inflight: Task<Void, Never>?
    nonisolated(unsafe) private var lastSummary: String?

    init(cli: (@Sendable () async throws -> Data)? = nil,
         locateBinary: @escaping @Sendable () -> URL? = { MagpieCLI.locateBinary() },
         gatewayProbe: (@Sendable () async -> Bool)? = nil,
         showsUser: @escaping @Sendable () -> Bool = {
             UserDefaults.standard.bool(forKey: MagpieProvider.showsUserDefaultsKey)
         },
         hiddenAccounts: @escaping @Sendable () -> Set<String> = {
             Set(UserDefaults.standard.stringArray(forKey: MagpieProvider.hiddenDefaultsKey) ?? [])
         },
         catalog: MagpieAccountCatalog = .shared,
         now: @escaping @Sendable () -> Date = { Date() },
         wait: TimeInterval = MagpieProvider.defaultWait) {
        self.cli = cli
        self.locateBinary = locateBinary
        self.gatewayProbe = gatewayProbe ?? { await MagpieProvider.probeGateway() }
        self.showsUser = showsUser
        self.hiddenAccounts = hiddenAccounts
        self.catalog = catalog
        self.now = now
        self.wait = wait
    }

    /// A Mac without the magpie CLI does not grow a ring for it.
    nonisolated var isVisibleWhenAbsent: Bool { cli != nil || locateBinary() != nil }

    nonisolated var signInRoute: SignInRoute {
        .command("magpie accounts", name: "Magpie")
    }

    nonisolated func forgetCachedCredential() {
        // No credential is held: the CLI owns all of Magpie's state.
    }

    nonisolated func account() -> ProviderAccount? {
        guard isVisibleWhenAbsent else { return nil }
        return ProviderAccount(label: nil, plan: lastSummary, source: "Magpie CLI", manageURL: nil)
    }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        try await fetchSnapshot(freshness: .standard)
    }

    func fetchSnapshot(freshness: UsageFreshness) async throws -> ProviderSnapshot {
        let data = try await currentData(force: freshness == .fromSource)
        let everyone = try MagpieUsage.accounts(from: data)
        catalog.record(everyone)
        let reading = try MagpieUsage.reading(accounts: everyone, showsUser: showsUser(),
                                              hidden: hiddenAccounts(), now: now())
        let gatewayLive = await gatewayProbe()
        let summary = Self.summary(gatewayLive: gatewayLive, reading: reading)
        lastSummary = summary
        return ProviderSnapshot(
            id: id,
            displayName: displayName,
            glyph: glyph,
            fidelity: .official,
            status: .ok,
            windows: reading.windows,
            headlineID: reading.headlineID,
            plan: summary
        )
    }

    /// "Gateway live · 3/35 accounts active". With accounts hidden the count is
    /// of the ones shown and says so: "3/20 accounts active (15 hidden)".
    static func summary(gatewayLive: Bool, reading: MagpieUsage.Reading) -> String {
        let gateway = gatewayLive ? L10n.t("Gateway live") : L10n.t("Gateway down")
        var text = "\(gateway) · \(reading.liveAccountCount)/\(reading.accounts.count) " + L10n.t("accounts active")
        if reading.hiddenCount > 0 { text += " (\(reading.hiddenCount) " + L10n.t("hidden") + ")" }
        return text
    }

    // MARK: - The cached CLI run

    private func currentData(force: Bool) async throws -> Data {
        let interval = force ? Self.forcedMinimumInterval : Self.minimumInterval
        if inflight == nil {
            if let lastAttempt, now().timeIntervalSince(lastAttempt) < interval {
                // Asked too recently: serve what the last run left behind.
                if let lastGood { return lastGood.data }
                if let lastError { throw lastError }
            } else {
                start()
            }
        }

        let deadline = Date().addingTimeInterval(wait)
        while inflight != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        if inflight == nil, let lastError, lastGood == nil { throw lastError }
        if let lastGood { return lastGood.data }
        // Still running, and nothing cached yet: the run keeps going and the
        // next refresh picks its answer up.
        throw UsageProviderError.timedOut
    }

    private func start() {
        lastAttempt = now()
        let cli = self.cli
        let locateBinary = self.locateBinary
        inflight = Task { [weak self] in
            let result: Result<Data, Error>
            do {
                let data: Data
                if let cli {
                    data = try await cli()
                } else if let binary = locateBinary() {
                    data = try await MagpieCLI.runAsync(binary: binary)
                } else {
                    throw UsageProviderError.needsAuth
                }
                // Only output that parses is worth caching over the last one.
                _ = try MagpieUsage.accounts(from: data)
                result = .success(data)
            } catch {
                result = .failure(error)
            }
            await self?.settle(result)
        }
    }

    private func settle(_ result: Result<Data, Error>) {
        switch result {
        case .success(let data):
            lastGood = (data, now())
            lastError = nil
        case .failure(let error):
            Log.usage.debug("magpie: run failed: \(String(describing: error), privacy: .public)")
            lastError = error
        }
        inflight = nil
    }

    // MARK: - Gateway

    static func gatewayURL(defaults: UserDefaults = .standard) -> URL {
        defaults.string(forKey: gatewayDefaultsKey).flatMap(URL.init(string:)) ?? defaultGatewayURL
    }

    /// Any HTTP answer from `/models` means the gateway is up; 401 included,
    /// since a key-protected gateway is still a live one.
    static func probeGateway(base: URL = gatewayURL(), session: URLSession = .shared) async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("models"))
        request.timeoutInterval = 3
        guard let (_, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { return false }
        return status < 500
    }
}
