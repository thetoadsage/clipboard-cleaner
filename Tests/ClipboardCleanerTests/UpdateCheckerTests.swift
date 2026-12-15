import Foundation
import Testing

@testable import ClipboardCleaner

struct UpdateCheckerTests {
    private static func response(status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: UpdateChecker.endpoint, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private static func release(_ tag: String, draft: Bool = false, prerelease: Bool = false) -> Data {
        Data("""
        {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(prerelease),
         "html_url":"https://untrusted.example/download"}
        """.utf8)
    }

    @Test(arguments: ["1", "1.0", "1.0.0", "v1.0.0"])
    func equivalentVersions(value: String) {
        #expect(ReleaseVersion(value) == ReleaseVersion("1.0.0"))
    }

    @Test func comparesNumerically() {
        #expect(ReleaseVersion("1.10.0")! > ReleaseVersion("1.9.9")!)
        #expect(ReleaseVersion("2")! > ReleaseVersion("1.99.99")!)
        #expect(ReleaseVersion("1.0.1")! > ReleaseVersion("1")!)
    }

    @Test(arguments: ["", "v", "1.", ".1", "1..2", "1.2.3.4", "-1", "1.0-beta", " 1.0", "1.0\n", "１.０", "999999999999999999999999", "v1/path", "V1.0"])
    func rejectsInvalidVersions(value: String) {
        #expect(ReleaseVersion(value) == nil)
    }

    @Test func newerReleaseAndFixedRequest() async throws {
        let checker = UpdateChecker { request in
            #expect(request.url == UpdateChecker.endpoint)
            #expect(request.httpMethod == "GET")
            #expect(request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "ClipboardCleaner-UpdateCheck")
            #expect(request.timeoutInterval == 15)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            return (Self.release("v1.10.0"), Self.response())
        }
        let result = try await checker.check(installedVersion: "1.9.9")
        #expect(result.updateAvailable)
        #expect(result.releaseURL.absoluteString == "https://github.com/thetoadsage/clipboard-cleaner/releases/tag/v1.10.0")
    }

    @Test(arguments: ["1.0", "1.0.0", "1.1", "2"])
    func equalOrNewerInstalledBuildHasNoUpdate(installed: String) async throws {
        let checker = UpdateChecker { _ in (Self.release("v1.0.0"), Self.response()) }
        let result = try await checker.check(installedVersion: installed)
        #expect(!result.updateAvailable)
    }

    @Test(arguments: [nil, "", "0.0.0", "development", "1.0-beta"] as [String?])
    func unknownInstalledVersionDoesNotMakeRequest(installed: String?) async {
        let checker = UpdateChecker { _ in
            Issue.record("Invalid installed versions must not make a network request")
            return (Self.release("v1.0.0"), Self.response())
        }
        await #expect(throws: UpdateCheckError.unknownInstalledVersion) {
            try await checker.check(installedVersion: installed)
        }
    }

    @Test(arguments: [403, 429])
    func rateLimits(status: Int) async {
        let checker = UpdateChecker { _ in (Data(), Self.response(status: status)) }
        await #expect(throws: UpdateCheckError.rateLimited) {
            try await checker.check(installedVersion: "1.0")
        }
    }

    @Test func missingRelease() async {
        let checker = UpdateChecker { _ in (Data(), Self.response(status: 404)) }
        await #expect(throws: UpdateCheckError.noRelease) {
            try await checker.check(installedVersion: "1.0")
        }
    }

    @Test(arguments: [301, 401, 500, 503])
    func serverFailureIsNotReportedAsUpToDate(status: Int) async {
        let checker = UpdateChecker { _ in (Data(), Self.response(status: status)) }
        await #expect(throws: UpdateCheckError.serverError) {
            try await checker.check(installedVersion: "1.0")
        }
    }

    @Test(arguments: [
        "not JSON", "{}", "{\"tag_name\":\"v2.0\"}",
        String(decoding: release("v2.0", draft: true), as: UTF8.self),
        String(decoding: release("v2.0", prerelease: true), as: UTF8.self),
        String(decoding: release("v2.0-beta"), as: UTF8.self),
        String(decoding: release("../../other"), as: UTF8.self),
    ])
    func invalidReleaseIsNotReportedAsUpToDate(body: String) async {
        let checker = UpdateChecker { _ in (Data(body.utf8), Self.response()) }
        await #expect(throws: UpdateCheckError.invalidResponse) {
            try await checker.check(installedVersion: "1.0")
        }
    }

    @Test func streamingLimitStopsBeforeEndOfBody() async {
        // A reader that consumes the whole stream would hit the transport error.
        let bytes = AsyncThrowingStream<UInt8, Error> { continuation in
            for _ in 0...UpdateChecker.maxResponseBytes { continuation.yield(32) }
            continuation.finish(throwing: URLError(.networkConnectionLost))
        }
        await #expect(throws: UpdateCheckError.invalidResponse) {
            try await UpdateChecker.readBody(bytes)
        }
    }

    @Test func oversizedResponse() async {
        let checker = UpdateChecker { _ in
            (Self.release("v2.0") + Data(repeating: 32, count: 1_048_576), Self.response())
        }
        await #expect(throws: UpdateCheckError.invalidResponse) {
            try await checker.check(installedVersion: "1.0")
        }
    }

    @Test func networkFailurePropagates() async {
        let checker = UpdateChecker { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await checker.check(installedVersion: "1.0")
        }
    }

    @Test func cancellationDoesNotReturnAResult() async {
        let checker = UpdateChecker { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return (Self.release("v2.0"), Self.response())
        }
        let task = Task {
            await #expect(throws: CancellationError.self) {
                try await checker.check(installedVersion: "1.0")
            }
        }
        _ = await task.value
    }
}
