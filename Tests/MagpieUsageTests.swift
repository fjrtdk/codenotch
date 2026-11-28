import XCTest
@testable import Codenotch

/// Fixture derived from real redacted `magpie accounts --json` output
/// (Magpie 0.1.4984, 28 Nov 2026): users replaced with placeholders, the
/// cline/codex/error entries added in the same shape to cover the optional
/// keys (`balance`, `resets`, `error`, `lapsed`).
enum MagpieFixture {
    static let json = """
    [{"agent":"workbuddy-ai","user":"<redacted>","plan":"Free plan","active":true,"on":true,"windows":[{"name":"Credits","used":100,"remaining":0,"resetsAt":"2026-11-30T15:59:59Z","display":"100 / 100","unit":"credits"},{"name":"Extra credits","used":60,"remaining":40,"display":"90 / 150","unit":"credits"}],"asOf":"2026-11-28T12:20:29.504788+01:00","readAt":"2026-11-28T12:20:29.504776+01:00"},
     {"agent":"trae-global","user":"<redacted>","plan":"Free plan","active":true,"on":true,"windows":[{"name":"Dollar Usage","used":1.4,"remaining":98.6,"resetsAt":"2026-11-30T23:59:59Z","unit":"usd"}],"lapsed":"<name>'s Trae Global sign-in has expired — sign in again","asOf":"2026-11-17T13:01:05+01:00","readAt":"2026-11-17T13:01:06+01:00"},
     {"agent":"cline","user":"<redacted>","plan":"Pay as you go","active":true,"on":true,"windows":[],"balance":"$0.0061","asOf":"2026-11-28T12:19:00+01:00","readAt":"2026-11-28T12:19:01+01:00"},
     {"agent":"codex","user":"<redacted>","plan":"Plus","active":true,"on":true,"windows":[{"name":"5h","used":12.5,"remaining":87.5,"resetsAt":"2026-11-28T15:00:00Z","unit":"credits"},{"name":"Weekly","used":40,"remaining":60,"resetsAt":"2026-12-03T00:00:00Z","unit":"credits"}],"resets":{"count":1,"until":"2026-12-12T22:56:30Z","each":[{"id":"x","until":"2026-12-12T22:56:30Z"}]},"asOf":"2026-11-28T12:18:00+01:00","readAt":"2026-11-28T12:18:01+01:00","futureKey":{"ignored":true}},
     {"agent":"kimi","user":"<redacted>","active":false,"on":false,"windows":[{"name":"Weekly","used":5,"remaining":95}],"error":"quota read failed for someone@example.com: 401","asOf":"2026-11-28T12:00:00Z","readAt":"2026-11-28T12:00:01Z"}]
    """

    static var data: Data { json.data(using: .utf8)! }
    /// 12:30 Copenhagen on the day the sample was pulled.
    static let now = ISO8601DateFormatter().date(from: "2026-11-28T11:30:00Z")!
}

final class MagpieUsageTests: XCTestCase {
    private func reading(showsUser: Bool = false) throws -> MagpieUsage.Reading {
        try MagpieUsage.reading(from: MagpieFixture.data, showsUser: showsUser, now: MagpieFixture.now)
    }

    func testParsesEveryAccountLeniently() throws {
        let accounts = try MagpieUsage.accounts(from: MagpieFixture.data)
        XCTAssertEqual(accounts.map(\.agent), ["workbuddy-ai", "trae-global", "cline", "codex", "kimi"])
        XCTAssertEqual(accounts[0].plan, "Free plan")
        XCTAssertEqual(accounts[0].windows.count, 2)
        XCTAssertEqual(accounts[2].balance, "$0.0061")
        XCTAssertEqual(accounts[3].resetCount, 1)
        XCTAssertNotNil(accounts[3].resetsUntil)
        XCTAssertNotNil(accounts[1].lapsed)
        XCTAssertFalse(accounts[1].isLive, "a lapsed sign-in is not live")
        XCTAssertFalse(accounts[4].isLive)
    }

    func testResetTimesAreReadWhenPresentAndNilWhenMissing() throws {
        let accounts = try MagpieUsage.accounts(from: MagpieFixture.data)
        let credits = accounts[0].windows[0]
        XCTAssertEqual(credits.resetsAt, ISO8601DateFormatter().date(from: "2026-11-30T15:59:59Z"))
        XCTAssertNil(accounts[0].windows[1].resetsAt, "Extra credits has no resetsAt")
    }

    func testIsoDatesWithMicrosecondsAndOffsets() {
        let date = MagpieUsage.date("2026-11-28T12:20:29.504788+01:00")
        let expected = ISO8601DateFormatter().date(from: "2026-11-28T11:20:29Z")!
        XCTAssertNotNil(date)
        XCTAssertEqual(date!.timeIntervalSince(expected), 0.504788, accuracy: 0.001)
        XCTAssertEqual(MagpieUsage.date("2026-11-17T13:01:05+01:00"),
                       ISO8601DateFormatter().date(from: "2026-11-17T12:01:05Z"))
        XCTAssertEqual(MagpieUsage.date(1_764_000_000_000 as NSNumber), Date(timeIntervalSince1970: 1_764_000_000))
        XCTAssertNil(MagpieUsage.date("not a date"))
        XCTAssertNil(MagpieUsage.date(nil))
    }

    func testOneGroupPerAccountWithLiveAccountsFirst() throws {
        let r = try reading()
        let groups = r.windows.compactMap(\.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        XCTAssertEqual(groups.count, 5)
        XCTAssertTrue(groups[0].hasPrefix("workbuddy-ai · active"))
        XCTAssertTrue(groups[1].hasPrefix("cline · active"))
        XCTAssertTrue(groups[2].hasPrefix("codex · active"))
        XCTAssertTrue(groups.contains { $0.hasPrefix("trae-global · sign-in expired") })
        XCTAssertTrue(groups.contains { $0.hasPrefix("kimi · off") })
        XCTAssertEqual(Set(r.windows.map(\.id)).count, r.windows.count, "window ids are unique")
    }

    func testDisplayIsPreferredAndUsdIsMoney() throws {
        let r = try reading()
        let credits = try XCTUnwrap(r.windows.first { $0.id == "magpie:workbuddy-ai:credits" })
        XCTAssertEqual(credits.usedText, "100 / 100")
        XCTAssertTrue(credits.prefersUsedText)
        XCTAssertEqual(credits.usedFraction ?? -1, 1, accuracy: 0.0001)
        let dollars = try XCTUnwrap(r.windows.first { $0.id == "magpie:trae-global:dollar-usage" })
        XCTAssertEqual(dollars.usedText, "$1.40 / $100.00")
        XCTAssertNil(dollars.remaining, "dollars are not a count")
        XCTAssertEqual(dollars.usedFraction ?? -1, 0.014, accuracy: 0.0001)
        let fiveHour = try XCTUnwrap(r.windows.first { $0.id == "magpie:codex:5h" })
        XCTAssertNil(fiveHour.usedText)
        XCTAssertNil(fiveHour.remaining, "87.5 is not a whole count")
        XCTAssertEqual(fiveHour.usedFraction ?? -1, 0.125, accuracy: 0.0001)
    }

    func testBalanceBecomesARow() throws {
        let r = try reading()
        let balance = try XCTUnwrap(r.windows.first { $0.id == "magpie:cline:balance" })
        XCTAssertEqual(balance.usedText, "$0.0061")
        XCTAssertNil(balance.usedFraction)
    }

    func testHeadlineIsTheTightestLiveWindow() throws {
        XCTAssertEqual(try reading().headlineID, "magpie:workbuddy-ai:credits")
        XCTAssertEqual(try reading().liveAccountCount, 3)
    }

    func testUsersAndErrorsAreHiddenByDefault() throws {
        let labels = try reading().windows.compactMap(\.group).joined(separator: "\n")
        XCTAssertFalse(labels.contains("@"))
        XCTAssertFalse(labels.contains("<name>"))
        XCTAssertFalse(labels.contains("redacted"))
        XCTAssertTrue(labels.contains("kimi · off · error"))
        XCTAssertFalse(labels.contains("401"))
    }

    func testOptInShowsUserAndRedactedError() throws {
        let account = MagpieUsage.Account(agent: "codex", user: "me@example.com", active: true, on: true,
                                          windows: [], asOf: nil, readAt: nil,
                                          error: "failed for someone@example.com")
        let hidden = MagpieUsage.groupLabel(for: account, showsUser: false)
        XCTAssertFalse(hidden.contains("@"))
        let shown = MagpieUsage.groupLabel(for: account, showsUser: true)
        XCTAssertTrue(shown.contains("me@example.com"))
        XCTAssertTrue(shown.contains("failed for <email>"))
        XCTAssertFalse(shown.contains("someone@example.com"))
    }

    func testStaleReadingsSayHowOld() throws {
        let groups = try reading().windows.compactMap(\.group)
        XCTAssertTrue(groups.contains { $0.hasPrefix("trae-global") && $0.contains("as of 10d ago") })
        XCTAssertFalse(groups.contains { $0.hasPrefix("codex") && $0.contains("as of") })
    }

    func testResetsAreBadged() throws {
        let groups = try reading().windows.compactMap(\.group)
        XCTAssertTrue(groups.contains { $0.hasPrefix("codex") && $0.contains("1 reset left") })
    }

    func testEmptyAndMalformedOutput() {
        XCTAssertThrowsError(try MagpieUsage.reading(from: Data("[]".utf8))) { error in
            guard case UsageProviderError.nothingMetered = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try MagpieUsage.accounts(from: Data("plugin noise".utf8))) { error in
            guard case UsageProviderError.badResponse = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try MagpieUsage.accounts(from: Data(#"{"accounts":[{"agent":"a"}]}"#.utf8)).count, 1)
    }

    func testMissingFieldsDegradeGracefully() throws {
        let accounts = try MagpieUsage.accounts(from: Data(#"[{"windows":[{"used":"3"}]}]"#.utf8))
        XCTAssertEqual(accounts[0].agent, "account 1")
        XCTAssertEqual(accounts[0].windows[0].name, "window 1")
        XCTAssertNil(accounts[0].windows[0].usedFraction)
        XCTAssertNil(accounts[0].windows[0].resetsAt)
        XCTAssertTrue(accounts[0].on)
        XCTAssertFalse(accounts[0].active)
    }

    // MARK: Account identity and hiding

    private static let repeated = """
    [{"agent":"codex","user":"alice","plan":"Plus","active":true,"on":true,"windows":[{"name":"5h","used":10,"remaining":90}]},
     {"agent":"codex","user":"bob","plan":"Pro","active":true,"on":true,"windows":[{"name":"5h","used":80,"remaining":20}]},
     {"agent":"kiro","user":"alice","plan":"Free","active":true,"on":true,"windows":[{"name":"Credits","used":1,"remaining":99}]}]
    """

    func testIDsAreStableHashesAndNeverCarryTheAddress() throws {
        let first = try MagpieUsage.accounts(from: Data(Self.repeated.utf8))
        XCTAssertEqual(first.count, 3)
        XCTAssertEqual(Set(first.map(\.key)).count, 3)
        for account in first {
            XCTAssertFalse(account.key.contains("alice"))
            XCTAssertFalse(account.key.contains("bob"))
        }
        XCTAssertTrue(first[0].key.hasPrefix("codex-"))
        // Reordering the CLI's list does not change who is who.
        let reordered = Self.repeated.replacingOccurrences(
            of: #"{"agent":"kiro","user":"alice","plan":"Free","active":true,"on":true,"windows":[{"name":"Credits","used":1,"remaining":99}]}"#,
            with: "")
        XCTAssertNotEqual(reordered, Self.repeated)
        let swapped = """
        [{"agent":"kiro","user":"alice","plan":"Free","active":true,"on":true,"windows":[]},
         {"agent":"codex","user":"bob","plan":"Pro","active":true,"on":true,"windows":[]},
         {"agent":"codex","user":"alice","plan":"Plus","active":true,"on":true,"windows":[]}]
        """
        let second = try MagpieUsage.accounts(from: Data(swapped.utf8))
        XCTAssertEqual(second.map(\.key), [first[2].key, first[1].key, first[0].key])
        // Case and padding in the user do not matter.
        let padded = try MagpieUsage.accounts(from: Data(#"[{"agent":"codex","user":" ALICE "}]"#.utf8))
        XCTAssertEqual(padded[0].key, first[0].key)
    }

    func testRepeatedAgentsAreNumberedInTitlesAndSingleOnesAreNot() throws {
        let accounts = try MagpieUsage.accounts(from: Data(Self.repeated.utf8))
        XCTAssertEqual(MagpieUsage.accountTitle(accounts[0], showsUser: false), "codex #1 · Plus")
        XCTAssertEqual(MagpieUsage.accountTitle(accounts[1], showsUser: false), "codex #2 · Pro")
        XCTAssertEqual(MagpieUsage.accountTitle(accounts[2], showsUser: false), "kiro · Free")
        XCTAssertEqual(MagpieUsage.accountTitle(accounts[2], showsUser: true), "kiro · Free · alice")
        XCTAssertTrue(MagpieUsage.groupLabel(for: accounts[1], showsUser: false).hasPrefix("codex #2 · active"))
    }

    func testAnExactRepeatStillGetsItsOwnKey() throws {
        let twins = try MagpieUsage.accounts(from: Data(
            #"[{"agent":"a","user":"u"},{"agent":"a","user":"u"},{"agent":"b"},{"agent":"b"}]"#.utf8))
        XCTAssertEqual(Set(twins.map(\.key)).count, 4)
        XCTAssertTrue(twins[1].key.hasSuffix("#2"))
        XCTAssertEqual(twins[2].key, "b")
        XCTAssertEqual(twins[3].key, "b#2")
    }

    func testHidingRemovesAnAccountFromTheRowsTheRingAndTheCount() throws {
        let accounts = try MagpieUsage.accounts(from: Data(Self.repeated.utf8))
        let all = try MagpieUsage.reading(accounts: accounts)
        XCTAssertEqual(all.headlineID, "magpie:\(accounts[1].key):5h", "bob's 80% is the tightest")
        XCTAssertEqual(all.hiddenCount, 0)

        let hidden = try MagpieUsage.reading(accounts: accounts, hidden: [accounts[1].key])
        XCTAssertEqual(hidden.hiddenCount, 1)
        XCTAssertEqual(hidden.accounts.count, 2)
        XCTAssertEqual(hidden.liveAccountCount, 2)
        XCTAssertFalse(hidden.windows.contains { $0.id.contains(accounts[1].key) })
        XCTAssertEqual(hidden.headlineID, "magpie:\(accounts[0].key):5h", "the ring ignores the hidden account")
        XCTAssertEqual(hidden.windows.compactMap(\.group).filter { $0.hasPrefix("codex") }.count, 1)
    }

    func testANewAccountShowsUpWithoutAnyChoice() throws {
        let before = try MagpieUsage.accounts(from: Data(Self.repeated.utf8))
        let hiddenSet: Set<String> = [before[1].key]
        let later = Self.repeated.replacingOccurrences(of: "]}]", with: "]},{\"agent\":\"grok\",\"user\":\"carol\",\"active\":true,\"on\":true,\"windows\":[{\"name\":\"Weekly\",\"used\":3,\"remaining\":97}]}]")
        let after = try MagpieUsage.reading(from: Data(later.utf8), hidden: hiddenSet)
        XCTAssertEqual(after.accounts.map(\.agent), ["codex", "kiro", "grok"])
        XCTAssertEqual(after.hiddenCount, 1)
    }

    func testHidingEverythingIsAnErrorNotAnEmptyRing() throws {
        let accounts = try MagpieUsage.accounts(from: Data(Self.repeated.utf8))
        XCTAssertThrowsError(try MagpieUsage.reading(accounts: accounts, hidden: Set(accounts.map(\.key)))) { error in
            guard case UsageProviderError.nothingMetered = error else { return XCTFail("\(error)") }
        }
    }
}
