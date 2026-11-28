import XCTest
@testable import Codenotch

/// Magpie's default-on detection, the hidden-accounts preference, and the
/// catalog Settings lists from.
@MainActor
final class MagpieSettingsTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let name = "MagpieSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    // MARK: Default on where the CLI is found

    func testFirstLaunchTurnsMagpieOnWhenTheCLIIsFound() {
        let (defaults, _) = makeDefaults()
        let preferences = Preferences(defaults: defaults)
        preferences.reconcile(discoveredIDs: ["claude", "codex", "magpie", "kiro"], detectedIDs: ["magpie"])
        XCTAssertEqual(preferences.connectedProviders, ["claude", "codex", "magpie"])
        XCTAssertTrue(preferences.isConnected("magpie"))
        XCTAssertFalse(preferences.isConnected("kiro"), "only magpie is auto-detected")
    }

    func testMagpieStaysOffWithoutTheCLI() {
        let (defaults, _) = makeDefaults()
        let preferences = Preferences(defaults: defaults)
        preferences.reconcile(discoveredIDs: ["claude", "codex", "magpie"])
        XCTAssertEqual(preferences.connectedProviders, ["claude", "codex"])
        XCTAssertFalse(preferences.isConnected("magpie"))
    }

    func testInstallingTheCLILaterStillCountsAsTheFirstTime() {
        let (defaults, name) = makeDefaults()
        let first = Preferences(defaults: defaults)
        first.reconcile(discoveredIDs: ["claude", "codex", "magpie"])
        XCTAssertFalse(first.seenProviders.contains("magpie"), "not seen while undetected")

        let later = Preferences(defaults: UserDefaults(suiteName: name)!)
        later.reconcile(discoveredIDs: ["claude", "codex", "magpie"], detectedIDs: ["magpie"])
        XCTAssertTrue(later.isConnected("magpie"))
    }

    func testAnExplicitSwitchOffIsNeverOverwritten() {
        let (defaults, name) = makeDefaults()
        let first = Preferences(defaults: defaults)
        first.reconcile(discoveredIDs: ["claude", "codex", "magpie"], detectedIDs: ["magpie"])
        first.setConnected(false, for: "magpie")
        XCTAssertFalse(first.isConnected("magpie"))

        let relaunched = Preferences(defaults: UserDefaults(suiteName: name)!)
        relaunched.reconcile(discoveredIDs: ["claude", "codex", "magpie"], detectedIDs: ["magpie"])
        XCTAssertFalse(relaunched.isConnected("magpie"), "a seen, switched-off provider stays off")
    }

    func testAnUpgradeFromEarlierCopiesTurnsMagpieOnOnlyWhenDetectedAndNew() {
        // A copy that predates Magpie: Claude/Codex/Kiro chosen, magpie unseen.
        let (defaults, name) = makeDefaults()
        defaults.set(["claude", "codex"], forKey: "connectedProviders")
        defaults.set(["claude", "codex", "kiro"], forKey: "seenProviders")
        let upgraded = Preferences(defaults: UserDefaults(suiteName: name)!)
        upgraded.reconcile(discoveredIDs: ["claude", "codex", "kiro", "magpie"], detectedIDs: ["magpie"])
        XCTAssertTrue(upgraded.isConnected("magpie"))
        XCTAssertFalse(upgraded.isConnected("kiro"))

        // The build that shipped Magpie off by default has already seen it.
        let (other, otherName) = makeDefaults()
        other.set(["claude", "codex"], forKey: "connectedProviders")
        other.set(["claude", "codex", "magpie"], forKey: "seenProviders")
        let kept = Preferences(defaults: UserDefaults(suiteName: otherName)!)
        kept.reconcile(discoveredIDs: ["claude", "codex", "magpie"], detectedIDs: ["magpie"])
        XCTAssertFalse(kept.isConnected("magpie"))
    }

    // MARK: Hidden accounts

    func testAllAccountsAreShownByDefault() {
        let (defaults, _) = makeDefaults()
        let preferences = Preferences(defaults: defaults)
        XCTAssertTrue(preferences.magpieHiddenAccounts.isEmpty)
        XCTAssertTrue(preferences.isMagpieAccountShown("codex-0a1b2c3d"))
        XCTAssertFalse(preferences.magpieShowsAccountUser)
        XCTAssertEqual(preferences.magpieCLIPath, "")
    }

    func testTheHiddenSetPersistsAndNewAccountsAreNotInIt() {
        let (defaults, name) = makeDefaults()
        let preferences = Preferences(defaults: defaults)
        preferences.setMagpieAccount("codex-aaaa1111", shown: false)
        preferences.setMagpieAccount("kiro", shown: false)
        preferences.setMagpieAccount("kiro", shown: true)
        XCTAssertEqual(preferences.magpieHiddenAccounts, ["codex-aaaa1111"])

        let relaunched = Preferences(defaults: UserDefaults(suiteName: name)!)
        XCTAssertEqual(relaunched.magpieHiddenAccounts, ["codex-aaaa1111"])
        XCTAssertFalse(relaunched.isMagpieAccountShown("codex-aaaa1111"))
        XCTAssertTrue(relaunched.isMagpieAccountShown("grok-new0account"), "an account nobody chose is shown")
        // The provider reads this same key.
        XCTAssertEqual(UserDefaults(suiteName: name)!.stringArray(forKey: MagpieProvider.hiddenDefaultsKey),
                       ["codex-aaaa1111"])
    }

    func testTheOtherMagpieSettingsPersistUnderTheKeysTheProviderReads() {
        let (defaults, name) = makeDefaults()
        let preferences = Preferences(defaults: defaults)
        preferences.magpieShowsAccountUser = true
        preferences.magpieCLIPath = "  /Users/me/.local/bin/magpie "
        let store = UserDefaults(suiteName: name)!
        XCTAssertTrue(store.bool(forKey: MagpieProvider.showsUserDefaultsKey))
        XCTAssertEqual(store.string(forKey: MagpieCLI.pathDefaultsKey), "/Users/me/.local/bin/magpie")
        preferences.magpieCLIPath = "   "
        XCTAssertNil(store.object(forKey: MagpieCLI.pathDefaultsKey), "an empty path means search automatically")
    }

    // MARK: Catalog

    func testTheCatalogPersistsWithoutAnyAddress() throws {
        let (defaults, name) = makeDefaults()
        let catalog = MagpieAccountCatalog(defaults: defaults)
        let accounts = try MagpieUsage.accounts(from: Data(
            #"[{"agent":"codex","user":"alice","plan":"Plus"},{"agent":"codex","user":"bob","plan":"Pro"},{"agent":"kiro"}]"#.utf8))
        catalog.record(accounts)
        XCTAssertEqual(catalog.entries.map { $0.title(showsUser: false) }, ["codex #1 · Plus", "codex #2 · Pro", "kiro"])
        XCTAssertEqual(catalog.entries[0].title(showsUser: true), "codex #1 · Plus · alice")

        let stored = UserDefaults(suiteName: name)!.data(forKey: MagpieAccountCatalog.defaultsKey)!
        let text = String(data: stored, encoding: .utf8)!
        XCTAssertFalse(text.contains("alice"))
        XCTAssertFalse(text.contains("bob"))

        let reloaded = MagpieAccountCatalog(defaults: UserDefaults(suiteName: name)!)
        XCTAssertEqual(reloaded.entries.map { $0.id }, accounts.map { $0.key })
        XCTAssertEqual(reloaded.entries[0].title(showsUser: true), "codex #1 · Plus", "the address is not persisted")
    }

    func testTheCatalogFollowsTheLatestReading() throws {
        let (defaults, _) = makeDefaults()
        let catalog = MagpieAccountCatalog(defaults: defaults)
        catalog.record(try MagpieUsage.accounts(from: Data(#"[{"agent":"a"},{"agent":"b"}]"#.utf8)))
        XCTAssertEqual(catalog.entries.map { $0.id }, ["a", "b"])
        catalog.record(try MagpieUsage.accounts(from: Data(#"[{"agent":"b"},{"agent":"c"}]"#.utf8)))
        XCTAssertEqual(catalog.entries.map { $0.id }, ["b", "c"])
    }
}
