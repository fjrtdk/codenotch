import AppKit
import XCTest
@testable import Codenotch

/// `MagpieProvider` with everything injected: no CLI is spawned and no
/// gateway is contacted.
final class MagpieProviderTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class Clock: @unchecked Sendable {
        var now = MagpieFixture.now
    }

    private func isolatedCatalog() -> MagpieAccountCatalog {
        let name = "MagpieProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return MagpieAccountCatalog(defaults: defaults)
    }

    private func provider(runs: Counter, clock: Clock = Clock(), live: Bool = true,
                          hidden: Set<String> = [], catalog: MagpieAccountCatalog? = nil,
                          output: @escaping @Sendable () throws -> Data = { MagpieFixture.data },
                          wait: TimeInterval = 5) -> MagpieProvider {
        MagpieProvider(
            cli: { _ = runs.next(); return try output() },
            locateBinary: { nil },
            gatewayProbe: { live },
            showsUser: { false },
            hiddenAccounts: { hidden },
            catalog: catalog ?? isolatedCatalog(),
            now: { clock.now },
            wait: wait
        )
    }

    func testHiddenAccountsLeaveTheViewTheRingAndTheCount() async throws {
        let snapshot = try await provider(runs: Counter(), hidden: ["workbuddy-ai"]).fetchSnapshot()
        XCTAssertFalse(snapshot.windows.contains { $0.id.hasPrefix("magpie:workbuddy-ai:") })
        XCTAssertFalse(snapshot.windows.compactMap(\.group).contains { $0.hasPrefix("workbuddy-ai") })
        XCTAssertEqual(snapshot.windowGroupCount, 4)
        // The ring moves to the tightest remaining live window (trae-global is lapsed).
        XCTAssertEqual(snapshot.headlineID, "magpie:codex:weekly")
        XCTAssertEqual(snapshot.plan, "Gateway live · 2/4 accounts active (1 hidden)")
    }

    func testTheCatalogKeepsHiddenAccountsSoTheyCanBeSwitchedBackOn() async throws {
        let catalog = isolatedCatalog()
        _ = try await provider(runs: Counter(), hidden: ["codex", "kimi"], catalog: catalog).fetchSnapshot()
        XCTAssertEqual(catalog.entries.map(\.id), ["workbuddy-ai", "trae-global", "cline", "codex", "kimi"])
    }

    func testEveryAccountHiddenIsSaidNotShownAsEmpty() async {
        let all: Set<String> = ["workbuddy-ai", "trae-global", "cline", "codex", "kimi"]
        do {
            _ = try await provider(runs: Counter(), hidden: all).fetchSnapshot()
            XCTFail("expected a throw")
        } catch UsageProviderError.nothingMetered {
        } catch {
            XCTFail("\(error)")
        }
    }

    func testSnapshotCarriesEveryAccountAndTheGatewayState() async throws {
        let runs = Counter()
        let snapshot = try await provider(runs: runs).fetchSnapshot()
        XCTAssertEqual(snapshot.id, "magpie")
        XCTAssertEqual(snapshot.glyph, .magpie)
        XCTAssertEqual(snapshot.headlineID, "magpie:workbuddy-ai:credits")
        XCTAssertEqual(snapshot.windowGroupCount, 5)
        XCTAssertEqual(snapshot.plan, "Gateway live · 3/5 accounts active")
        XCTAssertEqual(runs.count, 1)
    }

    func testGatewayDownIsSaid() async throws {
        let snapshot = try await provider(runs: Counter(), live: false).fetchSnapshot()
        XCTAssertEqual(snapshot.plan, "Gateway down · 3/5 accounts active")
    }

    func testPollsNoMoreThanEveryFiveMinutes() async throws {
        let runs = Counter()
        let clock = Clock()
        let p = provider(runs: runs, clock: clock)
        _ = try await p.fetchSnapshot()
        clock.now = clock.now.addingTimeInterval(299)
        _ = try await p.fetchSnapshot()
        _ = try await p.fetchSnapshot(freshness: .live)
        XCTAssertEqual(runs.count, 1, "a reading under five minutes old is reused")
        clock.now = clock.now.addingTimeInterval(2)
        _ = try await p.fetchSnapshot()
        XCTAssertEqual(runs.count, 2)
    }

    func testRefreshNowStillRespectsAOneMinuteFloor() async throws {
        let runs = Counter()
        let clock = Clock()
        let p = provider(runs: runs, clock: clock)
        _ = try await p.fetchSnapshot()
        clock.now = clock.now.addingTimeInterval(30)
        _ = try await p.fetchSnapshot(freshness: .fromSource)
        XCTAssertEqual(runs.count, 1)
        clock.now = clock.now.addingTimeInterval(31)
        _ = try await p.fetchSnapshot(freshness: .fromSource)
        XCTAssertEqual(runs.count, 2)
    }

    func testAFailedRunKeepsTheLastGoodReading() async throws {
        let runs = Counter()
        let clock = Clock()
        let p = provider(runs: runs, clock: clock, output: {
            if runs.count > 1 { throw UsageProviderError.timedOut }
            return MagpieFixture.data
        })
        let first = try await p.fetchSnapshot()
        clock.now = clock.now.addingTimeInterval(301)
        let second = try await p.fetchSnapshot()
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(first.windows, second.windows)
    }

    func testUnparseableOutputIsNotCached() async {
        let p = provider(runs: Counter(), output: { Data("plugin: loading...".utf8) })
        do {
            _ = try await p.fetchSnapshot()
            XCTFail("expected a throw")
        } catch UsageProviderError.badResponse {
        } catch {
            XCTFail("\(error)")
        }
    }

    func testASlowRunServesTheCacheAndFinishesInTheBackground() async throws {
        let runs = Counter()
        let clock = Clock()
        let p = provider(runs: runs, clock: clock, output: {
            if runs.count > 1 { Thread.sleep(forTimeInterval: 1.0) }
            return MagpieFixture.data
        }, wait: 0.2)
        _ = try await p.fetchSnapshot()
        clock.now = clock.now.addingTimeInterval(301)
        let cached = try await p.fetchSnapshot()
        XCTAssertFalse(cached.windows.isEmpty, "the cached reading is served while the run continues")
        XCTAssertEqual(runs.count, 2)
    }

    func testNoBinaryMeansAbsent() async {
        let p = MagpieProvider(locateBinary: { nil }, gatewayProbe: { false }, catalog: isolatedCatalog())
        XCTAssertFalse(p.isVisibleWhenAbsent)
        XCTAssertNil(p.account())
        do {
            _ = try await p.fetchSnapshot()
            XCTFail("expected a throw")
        } catch UsageProviderError.needsAuth {
        } catch {
            XCTFail("\(error)")
        }
    }

    func testTheMarkIsTheMagpieAsset() {
        XCTAssertEqual(ProviderGlyph.magpie.rawValue, "magpie")
        XCTAssertEqual(ProviderGlyph.magpie.assetName, "glyph-magpie")
        XCTAssertNotNil(NSImage(named: ProviderGlyph.magpie.assetName), "glyph-magpie is in the asset catalogue")
    }
}

final class MagpieCLITests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("magpie-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func script(_ relative: String, _ body: String) throws -> URL {
        let url = directory.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    func testFindsTheLocalBinFirst() throws {
        let local = try script("home/.local/bin/magpie", "true")
        try script("bin/magpie", "true")
        let found = MagpieCLI.locateBinary(
            environment: ["HOME": directory.appendingPathComponent("home").path,
                          "PATH": directory.appendingPathComponent("bin").path],
            configuredPath: nil)
        XCTAssertEqual(found?.path, local.path)
    }

    func testFallsBackToPATH() throws {
        let onPath = try script("bin/magpie", "true")
        let found = MagpieCLI.locateBinary(
            environment: ["HOME": directory.appendingPathComponent("nohome").path,
                          "PATH": "relative/bin:" + directory.appendingPathComponent("bin").path],
            configuredPath: nil)
        // /opt/homebrew/bin and /usr/local/bin come before PATH; on a runner
        // without magpie installed there, PATH is what answers.
        if !MagpieCLI.isRunnable("/opt/homebrew/bin/magpie"), !MagpieCLI.isRunnable("/usr/local/bin/magpie"),
           !MagpieCLI.isRunnable("/usr/bin/magpie") {
            XCTAssertEqual(found?.path, onPath.path)
        }
    }

    func testAConfiguredPathWinsAndIsNotSecondGuessed() throws {
        let custom = try script("custom/magpie", "true")
        try script("home/.local/bin/magpie", "true")
        let env = ["HOME": directory.appendingPathComponent("home").path]
        XCTAssertEqual(MagpieCLI.locateBinary(environment: env, configuredPath: custom.path)?.path, custom.path)
        XCTAssertNil(MagpieCLI.locateBinary(environment: env, configuredPath: "/nonexistent/magpie"))
        XCTAssertEqual(MagpieCLI.locateBinary(environment: env.merging(["MAGPIE_CLI_PATH": custom.path]) { $1 },
                                              configuredPath: nil)?.path, custom.path)
    }

    func testRunReadsStdoutOnlyAndIgnoresStderrNoise() throws {
        let binary = try script("magpie", #"echo "plugin: loading codex adapter" >&2; echo '[{"agent":"a","windows":[]}]'; echo "plugin: done" >&2"#)
        let data = try MagpieCLI.run(binary: binary, timeout: 10)
        XCTAssertEqual(try MagpieUsage.accounts(from: data).map(\.agent), ["a"])
    }

    func testANonZeroExitIsAnError() throws {
        let binary = try script("magpie", "echo nope >&2; exit 3")
        XCTAssertThrowsError(try MagpieCLI.run(binary: binary, timeout: 10))
    }

    func testAHungRunTimesOut() throws {
        let binary = try script("magpie", "sleep 30")
        let started = Date()
        XCTAssertThrowsError(try MagpieCLI.run(binary: binary, timeout: 1)) { error in
            guard case UsageProviderError.timedOut = error else { return XCTFail("\(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}
