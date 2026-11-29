import XCTest
import Foundation
import NIOHTTP1
import NIOConcurrencyHelpers
@testable import ApproovAsyncHTTPClient
import Approov
import MiniSDKTestSupport

/// The secure string lines show the rejection reasons when the SDK gives them, as the token line does.
final class SubstitutionLogTests: XCTestCase {
    private let validInitialConfig = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let rejected = #"""
        { "operation": "fetchSecureString",
          "response": { "status": "REJECTED", "arc": "SUBSTARC", "rejectionReasons": "reason-a,reason-b" } }
        """#
    private var targetURLString: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        targetURLString = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        let targetHost = try XCTUnwrap(URL(string: targetURLString)?.host)
        let caseName = "substitution-log-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": {
                "protectedDomains": ["\(targetHost)"],
                "initialSecureStrings": { "header-key": "header-secret", "query-key": "query-secret" } } } }
            """)
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: "Bearer ")
        ApproovService.addSubstitutionQueryParam(key: "k")
    }

    override func tearDown() {
        ApproovService.setServiceMutator(nil)
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    func testHeaderSubstitutionLineShowsTheRejectionReasons() throws {
        let headers = HTTPHeaders([("Api-Key", "Bearer header-key")])
        let lines = try captureDebugLines {
            MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(rejected)
            try update(targetURLString, headers: headers)
            try update(targetURLString, headers: headers)
        }
        let substitution = lines.filter { $0.1.contains("header substitution: Api-Key") }
        XCTAssertEqual(substitution.count, 2, "\(lines.map { $0.1 })")
        XCTAssertEqual(substitution.first?.0, .debug, "the same level as before")
        XCTAssertTrue(substitution.first?.1.hasSuffix("REJECTED, ARC: SUBSTARC, reasons: reason-a,reason-b") == true,
                      "\(substitution.map { $0.1 })")
        XCTAssertFalse(substitution.last?.1.contains("reasons:") == true, "no reasons, no reasons field")
    }

    func testQuerySubstitutionLineShowsTheRejectionReasons() throws {
        let lines = try captureDebugLines {
            MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(rejected)
            try update(targetURLString + "/p?k=query-key")
            try update(targetURLString + "/p?k=query-key")
        }
        let substitution = lines.filter { $0.1.contains("query parameter substitution: k") }
        XCTAssertEqual(substitution.count, 2, "\(lines.map { $0.1 })")
        XCTAssertEqual(substitution.first?.0, .debug, "the same level as before")
        XCTAssertTrue(substitution.first?.1.hasSuffix("REJECTED, ARC: SUBSTARC, reasons: reason-a,reason-b") == true,
                      "\(substitution.map { $0.1 })")
        XCTAssertFalse(substitution.last?.1.contains("reasons:") == true, "no reasons, no reasons field")
    }

    private func update(_ url: String, headers: HTTPHeaders = HTTPHeaders()) throws {
        _ = ApproovService.updateRequestWithApproov(request: ApproovRequest(
            url: try XCTUnwrap(URL(string: url)), method: "GET", headers: headers))
    }

    private func captureDebugLines(_ body: () throws -> Void) rethrows -> [(ApproovLogLevel, String)] {
        let lines = NIOLockedValueBox<[(ApproovLogLevel, String)]>([])
        ApproovService.logSink = { level, line in lines.withLockedValue { $0.append((level, line)) } }
        ApproovService.setLoggingLevel(.debug)
        defer {
            ApproovService.logSink = nil
            ApproovService.setLoggingLevel(.off)
        }
        try body()
        return lines.withLockedValue { $0 }
    }
}
