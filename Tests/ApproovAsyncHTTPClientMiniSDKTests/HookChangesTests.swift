import XCTest
import Foundation
import NIOHTTP1
import NIOCore
import AsyncHTTPClient
@testable import ApproovAsyncHTTPClient
import Approov
import MiniSDKTestSupport
import CryptoKit

/// The request on the wire is the request that the decisions hook returned. A method and a body that the hook sets
/// are sent, and the Content-Digest matches the body that is sent.
final class HookChangesTests: XCTestCase {
    private let validInitialConfig = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let changedBody = "changed-body"
    private var targetURLString: String!

    /// Sets the method to PUT and the body to `body`.
    private final class MethodAndBodyChanger: ApproovServiceMutator {
        let body: Data

        init(body: Data) {
            self.body = body
        }

        func handleInterceptorProcessedRequest(_ request: ApproovRequest, changes: ApproovRequestMutations) throws -> ApproovRequest {
            var changed = request
            changed.method = "PUT"
            changed.body = body
            return changed
        }
    }

    /// Sets the method to PUT and the body to `body` on the first hop only, the request to the redirect endpoint.
    private final class FirstHopChanger: ApproovServiceMutator {
        let body: Data

        init(body: Data) {
            self.body = body
        }

        func handleInterceptorProcessedRequest(_ request: ApproovRequest, changes: ApproovRequestMutations) throws -> ApproovRequest {
            guard request.url.path == "/redirect-to" else {
                return request
            }
            var changed = request
            changed.method = "PUT"
            changed.body = body
            return changed
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        targetURLString = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        let targetHost = try XCTUnwrap(URL(string: targetURLString)?.host)
        let caseName = "hook-changes-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": { "protectedDomains": ["\(targetHost)"] } } }
            """)
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
        let factory = try ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory()
            .setBodyDigestConfig(ApproovDefaultMessageSigning.DIGEST_SHA256, required: true)
        ApproovService.setServiceMutator(ApproovDefaultMessageSigning
            .combined(decisions: MethodAndBodyChanger(body: Data(changedBody.utf8)))
            .setDefaultFactory(factory))
    }

    override func tearDown() {
        ApproovService.setServiceMutator(nil)
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    func testHookMethodAndBodyAreSentByTheClient() throws {
        let request = try HTTPClient.Request(url: targetURLString, method: .POST,
                                             headers: HTTPHeaders([("Content-Type", "text/plain")]),
                                             body: .string("original-body"))
        let client = ApproovHTTPClient(eventLoopGroupProvider: .createNew)
        defer { try? client.syncShutdown() }
        let response = try client.execute(request: request).wait()
        let body = try XCTUnwrap(response.body)
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
        assertWireRequestIsTheHooks(reply)
    }

    func testHookMethodAndBodyAreSentByTheAsyncClient() async throws {
        var request = HTTPClientRequest(url: targetURLString)
        request.method = .POST
        request.headers = HTTPHeaders([("Content-Type", "text/plain")])
        request.body = .bytes(ByteBuffer(string: "original-body"))
        let client = ApproovHTTPClient(eventLoopGroupProvider: .createNew)
        defer { try? client.syncShutdown() }
        let response = try await client.execute(request, timeout: .seconds(30))
        let body = try await response.body.collect(upTo: 1024 * 1024)
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
        assertWireRequestIsTheHooks(reply)
    }

    func testHookMethodAndBodyAreInTheSignRequestOutput() throws {
        let request = try HTTPClient.Request(url: targetURLString, method: .POST, body: .string("original-body"))
        let signed = try ApproovService.signRequest(request)
        XCTAssertEqual(signed.method, .PUT)
        XCTAssertEqual(ApproovService.extractBodyData(from: signed.body), Data(changedBody.utf8))
        XCTAssertEqual(signed.headers.first(name: "Content-Digest"), expectedDigest)
    }

    // The next hop of a redirect takes its method and body from the request that was sent, which the hook changed:
    // a 302 after PUT stays PUT with its body, and a 307 sends the hook's body again.
    func testRedirectHopTakesTheMethodAndBodyThatWereSent() throws {
        try useFirstHopChanger()
        let client = ApproovHTTPClient(eventLoopGroupProvider: .createNew)
        defer { try? client.syncShutdown() }
        for status in [302, 307] {
            let request = try HTTPClient.Request(url: redirectURL(status: status), method: .POST,
                                                 headers: HTTPHeaders([("Content-Type", "text/plain")]),
                                                 body: .string("original-body"))
            let response = try client.execute(request: request).wait()
            let body = try XCTUnwrap(response.body)
            let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
            assertSecondHopIsTheHooksFirstHop(reply, status: status)
        }
    }

    func testRedirectHopTakesTheMethodAndBodyThatWereSentOnTheAsyncClient() async throws {
        try useFirstHopChanger()
        let client = ApproovHTTPClient(eventLoopGroupProvider: .createNew)
        defer { try? client.syncShutdown() }
        for status in [302, 307] {
            var request = HTTPClientRequest(url: try redirectURL(status: status))
            request.method = .POST
            request.headers = HTTPHeaders([("Content-Type", "text/plain")])
            request.body = .bytes(ByteBuffer(string: "original-body"))
            let response = try await client.execute(request, timeout: .seconds(30))
            let body = try await response.body.collect(upTo: 1024 * 1024)
            let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
            assertSecondHopIsTheHooksFirstHop(reply, status: status)
        }
    }

    private var location: String {
        targetURLString + "/after-redirect"
    }

    private func redirectURL(status: Int) throws -> String {
        let host = try XCTUnwrap(URL(string: targetURLString)?.host)
        let encoded = try XCTUnwrap(location.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        return "https://\(host)/redirect-to?url=\(encoded)&status=\(status)"
    }

    private func useFirstHopChanger() throws {
        let factory = try ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory()
            .setBodyDigestConfig(ApproovDefaultMessageSigning.DIGEST_SHA256, required: true)
        ApproovService.setServiceMutator(ApproovDefaultMessageSigning
            .combined(decisions: FirstHopChanger(body: Data(changedBody.utf8)))
            .setDefaultFactory(factory))
    }

    private func assertSecondHopIsTheHooksFirstHop(_ reply: [String: Any], status: Int,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(reply["url"] as? String, location, "\(status): the second hop", file: file, line: line)
        XCTAssertEqual(reply["method"] as? String, "PUT", "\(status): the method that was sent", file: file, line: line)
        XCTAssertEqual(reply["body"] as? String, changedBody, "\(status): the body that was sent", file: file, line: line)
        XCTAssertEqual(header("content-digest", in: reply), expectedDigest, "\(status): the digest of the body on the wire",
                       file: file, line: line)
    }

    private var expectedDigest: String {
        "sha-256=:" + Data(SHA256.hash(data: Data(changedBody.utf8))).base64EncodedString() + ":"
    }

    private func assertWireRequestIsTheHooks(_ reply: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(reply["method"] as? String, "PUT", "the method that the hook set", file: file, line: line)
        XCTAssertEqual(reply["body"] as? String, changedBody, "the body that the hook set", file: file, line: line)
        XCTAssertEqual(header("content-digest", in: reply), expectedDigest, "the digest of the body on the wire",
                       file: file, line: line)
        XCTAssertNotNil(header("signature", in: reply), "control: the request is signed", file: file, line: line)
    }

    private func header(_ name: String, in reply: [String: Any]) -> String? {
        let value = (reply["headers"] as? [String: Any])?[name]
        return value as? String ?? (value as? [String])?.first
    }
}
