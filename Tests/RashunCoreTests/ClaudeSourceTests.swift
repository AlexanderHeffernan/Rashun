import XCTest
@testable import RashunCore

final class ClaudeSourceTests: XCTestCase {
    let source = ClaudeSource()

    func testMetricIds() {
        XCTAssertEqual(source.metrics.map(\.id), [
            "claude-session",
            "claude-weekly",
            "claude-weekly-fable",
        ])
    }

    func testMetricBadges() {
        XCTAssertEqual(source.metrics.map(\.menuBarBadgeText), [
            "5h",
            "7d",
            "Fable",
        ])
    }

    func testFableWeeklyMetricIsOptIn() {
        XCTAssertEqual(source.metrics.map(\.defaultEnabled), [true, true, false])
    }

    func testParseUsageByMetric_liveResponse() throws {
        // Trimmed shape captured from api.anthropic.com/api/oauth/usage (Max plan).
        let json = """
            {
              "five_hour": {"utilization": 12.0, "resets_at": "2026-09-25T03:09:59.621245+00:00"},
              "seven_day": {"utilization": 30.5, "resets_at": "2026-09-30T07:59:59.621272+00:00"},
              "seven_day_opus": null,
              "extra_usage": {"is_enabled": false},
              "limits": [
                {"kind": "session", "percent": 12, "resets_at": "2026-09-25T03:09:59.621245+00:00"},
                {"kind": "weekly_all", "percent": 30, "resets_at": "2026-09-30T07:59:59.621272+00:00"},
                {"kind": "weekly_scoped", "percent": 45, "resets_at": "2026-09-30T08:00:00+00:00",
                 "scope": {"model": {"id": null, "display_name": "Fable"}}}
              ]
            }
            """
        let response = try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(json.utf8))
        let usages = source.parseUsageByMetric(from: response)

        let session = try XCTUnwrap(usages["claude-session"])
        XCTAssertEqual(session.remaining, 88, accuracy: 0.001)
        XCTAssertEqual(session.limit, 100, accuracy: 0.001)
        let sessionReset = try XCTUnwrap(
            ClaudeSource.parseTimestamp("2026-09-25T03:09:59+00:00"))
        XCTAssertEqual(session.resetDate, sessionReset)
        XCTAssertEqual(session.cycleStartDate, sessionReset.addingTimeInterval(-5 * 60 * 60))

        let weekly = try XCTUnwrap(usages["claude-weekly"])
        XCTAssertEqual(weekly.remaining, 69.5, accuracy: 0.001)
        let weeklyReset = try XCTUnwrap(weekly.resetDate)
        XCTAssertEqual(
            try XCTUnwrap(weekly.cycleStartDate).timeIntervalSince1970,
            weeklyReset.addingTimeInterval(-7 * 24 * 60 * 60).timeIntervalSince1970,
            accuracy: 0.001)

        let fable = try XCTUnwrap(usages["claude-weekly-fable"])
        XCTAssertEqual(fable.remaining, 55, accuracy: 0.001)
    }

    func testParseUsageByMetric_unstartedWindowHasNoResetDate() {
        let response = ClaudeUsageResponse(
            fiveHour: ClaudeUsageWindow(utilization: 0, resetsAt: nil),
            sevenDay: ClaudeUsageWindow(utilization: 0, resetsAt: nil)
        )
        let usages = source.parseUsageByMetric(from: response)
        XCTAssertEqual(usages["claude-session"]?.remaining, 100)
        XCTAssertNil(usages["claude-session"]?.resetDate)
        XCTAssertNil(usages["claude-session"]?.cycleStartDate)
    }

    func testParseUsageByMetric_clampsOverage() {
        let response = ClaudeUsageResponse(
            fiveHour: ClaudeUsageWindow(utilization: 130, resetsAt: nil),
            sevenDay: ClaudeUsageWindow(utilization: -5, resetsAt: nil)
        )
        let usages = source.parseUsageByMetric(from: response)
        XCTAssertEqual(usages["claude-session"]?.remaining, 0)
        XCTAssertEqual(usages["claude-weekly"]?.remaining, 100)
    }

    func testParseUsageByMetric_fableWeeklyIgnoresOtherModelScopes() {
        let response = ClaudeUsageResponse(
            limits: [
                ClaudeUsageLimit(
                    kind: "weekly_scoped", percent: 80, resetsAt: nil, modelDisplayName: "Opus"),
                ClaudeUsageLimit(
                    kind: "weekly_scoped", percent: 20, resetsAt: nil, modelDisplayName: "Fable"),
            ]
        )
        let usages = source.parseUsageByMetric(from: response)
        XCTAssertEqual(usages["claude-weekly-fable"]?.remaining, 80)
        XCTAssertNil(usages["claude-session"])
        XCTAssertNil(usages["claude-weekly"])
    }

    func testParseUsageByMetric_skipsMissingFableWeekly() {
        let response = ClaudeUsageResponse(
            fiveHour: ClaudeUsageWindow(utilization: 1, resetsAt: nil),
            limits: [
                ClaudeUsageLimit(kind: "session", percent: 1, resetsAt: nil),
                ClaudeUsageLimit(
                    kind: "weekly_scoped", percent: 10, resetsAt: nil, modelDisplayName: "Opus"),
            ]
        )
        let usages = source.parseUsageByMetric(from: response)
        XCTAssertNil(usages["claude-weekly-fable"])
    }

    func testParseCredentials_readsRefreshFields() throws {
        let json = """
            {"claudeAiOauth": {"accessToken": "sk-ant-oat01-test", "refreshToken": "r",
             "expiresAt": 2000000000000, "scopes": ["user:inference", "user:profile"]}}
            """
        let credentials = try source.parseCredentials(from: Data(json.utf8))
        XCTAssertEqual(credentials.accessToken, "sk-ant-oat01-test")
        XCTAssertEqual(credentials.refreshToken, "r")
        XCTAssertEqual(credentials.expiresAt, Date(timeIntervalSince1970: 2_000_000_000))
        XCTAssertEqual(credentials.scopes, ["user:inference", "user:profile"])
        XCTAssertNil(credentials.clientID)
    }

    func testNeedsRefresh_withinFiveMinutesOfExpiry() {
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        let credentials = ClaudeOAuthCredentials(
            accessToken: "a", refreshToken: "r", expiresAt: expiry, scopes: nil, clientID: nil)
        XCTAssertFalse(credentials.needsRefresh(now: expiry.addingTimeInterval(-5 * 60 - 1)))
        XCTAssertTrue(credentials.needsRefresh(now: expiry.addingTimeInterval(-5 * 60 + 1)))
        XCTAssertTrue(credentials.needsRefresh(now: expiry.addingTimeInterval(3600)))
    }

    func testCredentialStore_appliesRotatedTokensAndKeepsOtherFields() throws {
        let stored = """
            {"claudeAiOauth": {"accessToken": "old-access", "refreshToken": "old-refresh",
             "expiresAt": 1000, "scopes": ["user:inference"], "subscriptionType": "max",
             "rateLimitTier": "default_claude_max_20x"},
             "mcpOAuth": {"server": {"accessToken": "mcp"}}}
            """
        let refreshed = try JSONDecoder().decode(
            ClaudeTokenRefreshResponse.self,
            from: Data(
                #"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":28800,"scope":"user:inference user:profile"}"#
                    .utf8))
        let now = Date(timeIntervalSince1970: 1_900_000_000)

        let updated = try XCTUnwrap(
            ClaudeSource.credentialStore(
                Data(stored.utf8), applying: refreshed, postedRefreshToken: "old-refresh", now: now))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: updated) as? [String: Any])
        let oauth = try XCTUnwrap(root["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(oauth["accessToken"] as? String, "new-access")
        XCTAssertEqual(oauth["refreshToken"] as? String, "new-refresh")
        XCTAssertEqual((oauth["expiresAt"] as? NSNumber)?.int64Value, 1_900_028_800_000)
        XCTAssertEqual(oauth["scopes"] as? [String], ["user:inference", "user:profile"])
        XCTAssertEqual(oauth["subscriptionType"] as? String, "max")
        XCTAssertEqual(oauth["rateLimitTier"] as? String, "default_claude_max_20x")
        XCTAssertNotNil(root["mcpOAuth"])

        let credentials = try source.parseCredentials(from: updated)
        XCTAssertFalse(credentials.needsRefresh(now: now))
    }

    func testCredentialStore_keepsRefreshTokenWhenNotRotated() throws {
        let stored = #"{"claudeAiOauth": {"accessToken": "a", "refreshToken": "keep", "expiresAt": 1}}"#
        let refreshed = try JSONDecoder().decode(
            ClaudeTokenRefreshResponse.self,
            from: Data(#"{"access_token":"b","expires_in":60}"#.utf8))
        let updated = try XCTUnwrap(
            ClaudeSource.credentialStore(
                Data(stored.utf8), applying: refreshed, postedRefreshToken: "keep", now: Date()))
        let credentials = try source.parseCredentials(from: updated)
        XCTAssertEqual(credentials.accessToken, "b")
        XCTAssertEqual(credentials.refreshToken, "keep")
    }

    func testCredentialStore_skipsWriteWhenAnotherProcessRotatedFirst() throws {
        let stored = #"{"claudeAiOauth": {"accessToken": "c", "refreshToken": "theirs", "expiresAt": 1}}"#
        let refreshed = try JSONDecoder().decode(
            ClaudeTokenRefreshResponse.self, from: Data(#"{"access_token":"b"}"#.utf8))
        XCTAssertNil(
            try ClaudeSource.credentialStore(
                Data(stored.utf8), applying: refreshed, postedRefreshToken: "mine", now: Date()))
    }

    func testRefreshLock_matchesClaudeCodePaths() {
        let paths = ClaudeRefreshLock.paths(configDirectory: URL(fileURLWithPath: "/tmp/x/.claude"))
        XCTAssertEqual(paths.map(\.path), ["/tmp/x/.claude/.oauth_refresh.lock", "/tmp/x/.claude.lock"])
    }

    func testRefreshLock_excludesOtherHoldersAndTakesOverStaleLocks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rashun-claude-lock-\(UUID().uuidString)")
        let configDirectory = root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ClaudeRefreshLock.paths(configDirectory: configDirectory)
        let now = Date()

        // Claude Code holds only the legacy lock: Rashun must not proceed, and must not leave
        // the first lock behind.
        try FileManager.default.createDirectory(at: paths[1], withIntermediateDirectories: false)
        XCTAssertNil(ClaudeRefreshLock.tryAcquire(paths: paths, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths[0].path))

        // A lock last touched over a minute ago belongs to a dead process.
        let lock = try XCTUnwrap(
            ClaudeRefreshLock.tryAcquire(paths: paths, now: now.addingTimeInterval(61)))
        XCTAssertNil(ClaudeRefreshLock.tryAcquire(paths: paths, now: now))
        lock.release()
        XCTAssertFalse(paths.contains { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertNotNil(ClaudeRefreshLock.tryAcquire(paths: paths, now: now))
    }

    func testParseCredentials_missingOAuthBlock() {
        XCTAssertThrowsError(
            try source.parseCredentials(from: Data("{}".utf8))
        ) { error in
            guard case ClaudeFetchError.accessTokenMissing = error else {
                return XCTFail("Expected accessTokenMissing, got \(error)")
            }
        }
    }

    private let cachedUsages = ["claude-session": UsageResult(remaining: 80, limit: 100)]

    func testFetchPlan_emptyCacheFetches() {
        XCTAssertEqual(ClaudeSource.fetchPlan(state: ClaudeUsageCacheState(), now: Date()), .fetch)
    }

    func testFetchPlan_recentResultIsReusedWithinMinimumInterval() {
        let now = Date()
        let state = ClaudeUsageCacheState(fetchedAt: now.addingTimeInterval(-60), usages: cachedUsages)
        XCTAssertEqual(ClaudeSource.fetchPlan(state: state, now: now), .useCached(cachedUsages))
    }

    func testFetchPlan_olderResultFetchesAgain() {
        let now = Date()
        let state = ClaudeUsageCacheState(
            fetchedAt: now.addingTimeInterval(-ClaudeSource.minimumFetchInterval - 1),
            usages: cachedUsages)
        XCTAssertEqual(ClaudeSource.fetchPlan(state: state, now: now), .fetch)
    }

    func testFetchPlan_rateLimitedServesStaleResultWithoutFetching() {
        let now = Date()
        let state = ClaudeUsageCacheState(
            fetchedAt: now.addingTimeInterval(-10 * 60), usages: cachedUsages,
            rateLimitedUntil: now.addingTimeInterval(120))
        XCTAssertEqual(ClaudeSource.fetchPlan(state: state, now: now), .useCached(cachedUsages))
    }

    func testFetchPlan_rateLimitedWithoutUsableResultBlocksUntilRetry() {
        let now = Date()
        let retryAt = now.addingTimeInterval(120)
        let tooOld = ClaudeUsageCacheState(
            fetchedAt: now.addingTimeInterval(-ClaudeSource.staleUsageLimit - 1),
            usages: cachedUsages, rateLimitedUntil: retryAt)
        XCTAssertEqual(ClaudeSource.fetchPlan(state: tooOld, now: now), .rateLimited(retryAt: retryAt))

        let empty = ClaudeUsageCacheState(rateLimitedUntil: retryAt)
        XCTAssertEqual(ClaudeSource.fetchPlan(state: empty, now: now), .rateLimited(retryAt: retryAt))
    }

    func testFetchPlan_expiredRateLimitFetches() {
        let now = Date()
        let state = ClaudeUsageCacheState(rateLimitedUntil: now.addingTimeInterval(-1))
        XCTAssertEqual(ClaudeSource.fetchPlan(state: state, now: now), .fetch)
    }

    func testMapping_rateLimitedMentionsRetry() {
        let error = ClaudeFetchError.rateLimited(retryAt: Date().addingTimeInterval(300))
        let mapped = source.mapFetchError(for: source.metrics[0].id, error)
        XCTAssertEqual(mapped.shortMessage, "Claude API rate limited")
        XCTAssertTrue(mapped.detailedMessage.contains("try again after"))
    }

    func testMapping_credentialsMissing() {
        let error = ClaudeFetchError.credentialsMissing(location: "/Users/test/.claude/.credentials.json")
        let mapped = source.mapFetchError(for: source.metrics[0].id, error)
        XCTAssertEqual(mapped.shortMessage, "Claude Code not signed in")
        XCTAssertTrue(mapped.detailedMessage.contains("/Users/test/.claude/.credentials.json"))
    }

    func testMapping_accessTokenExpired() {
        let error = ClaudeFetchError.accessTokenExpired(statusCode: 401)
        let mapped = source.mapFetchError(for: source.metrics[0].id, error)
        XCTAssertEqual(mapped.shortMessage, "Claude auth expired")
        XCTAssertTrue(mapped.detailedMessage.contains("Open Claude Code"))
    }

    func testMapping_apiStatusIncludesCode() {
        let error = ClaudeFetchError.usageAPIStatus(statusCode: 403, bodySnippet: "forbidden")
        let mapped = source.mapFetchError(for: source.metrics[0].id, error)
        XCTAssertEqual(mapped.shortMessage, "Claude API error (403)")
        XCTAssertTrue(mapped.detailedMessage.contains("HTTP 403"))
    }
}
