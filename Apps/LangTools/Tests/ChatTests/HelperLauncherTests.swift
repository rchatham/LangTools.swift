#if os(macOS)
import XCTest
@testable import Chat

@MainActor
final class HelperLauncherTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let appURL = URL(fileURLWithPath: "/Applications/LangTools Helper.app")

    override func setUp() async throws {
        suiteName = "HelperLauncherTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// A helper that starts answering once it has been opened `answersAfterProbes` probes ago.
    private final class FakeHelper: @unchecked Sendable {
        private let lock = NSLock()
        private var answering: Bool
        /// Another program holds the helper's port.
        var otherProgram = false
        private var probesUntilAnswering: Int?
        private(set) var opened: [URL] = []
        private(set) var onRunningCalls = 0
        var installedAt: URL?
        var openError: Error?
        /// Probes after opening that still fail before the helper answers; `nil` means it never does.
        var probesToStart: Int? = 0

        init(answering: Bool = false, installedAt: URL? = nil) {
            self.answering = answering
            self.installedAt = installedAt
        }

        func probe() -> HelperProbeResult {
            lock.lock(); defer { lock.unlock() }
            if otherProgram { return .otherProgram }
            if let remaining = probesUntilAnswering {
                if remaining == 0 { answering = true; probesUntilAnswering = nil } else { probesUntilAnswering = remaining - 1 }
            }
            return answering ? .helper : .nothing
        }

        func open(_ url: URL) throws {
            lock.lock(); defer { lock.unlock() }
            opened.append(url)
            if let openError { throw openError }
            probesUntilAnswering = probesToStart
        }

        func didRun() { lock.lock(); onRunningCalls += 1; lock.unlock() }

        /// The user quits the helper from its menu.
        func quit() { lock.lock(); answering = false; probesUntilAnswering = nil; lock.unlock() }
    }

    private func makeLauncher(_ helper: FakeHelper, isPaired: Bool = true) -> HelperLauncher {
        HelperLauncher(
            probe: { helper.probe() },
            address: { "127.0.0.1:8765" },
            locate: { helper.installedAt },
            open: { try helper.open($0) },
            isPaired: { isPaired },
            onRunning: { helper.didRun() },
            defaults: defaults,
            launchTimeout: 2,
            pollInterval: 0.5,
            sleep: { _ in }
        )
    }

    // MARK: Availability

    func testRefreshReportsRunningWhenTheHelperAnswers() async {
        let launcher = makeLauncher(FakeHelper(answering: true, installedAt: appURL))
        await launcher.refresh()
        XCTAssertEqual(launcher.availability, .running)
    }

    func testRefreshReportsStoppedWithTheCopyToOpen() async {
        let launcher = makeLauncher(FakeHelper(installedAt: appURL))
        await launcher.refresh()
        XCTAssertEqual(launcher.availability, .stopped(appURL: appURL))
    }

    func testRefreshReportsNotInstalledWithoutACopy() async {
        let launcher = makeLauncher(FakeHelper())
        await launcher.refresh()
        XCTAssertEqual(launcher.availability, .notInstalled)
    }

    func testRefreshReportsAnotherProgramOnThePort() async {
        let helper = FakeHelper(installedAt: appURL)
        helper.otherProgram = true
        let launcher = makeLauncher(helper)
        await launcher.refresh()
        XCTAssertEqual(launcher.availability, .portInUse)
    }

    // MARK: Telling the helper apart

    func testHealthyHelperIsRecognised() {
        let body = Data(#"{"status":"ok","version":1}"#.utf8)
        XCTAssertEqual(HelperProbeResult.classify(statusCode: 200, body: body), .helper)
    }

    func testHelperRefusingTheTokenIsStillTheHelper() {
        let body = Data(#"{"error":"Unauthorized."}"#.utf8)
        XCTAssertEqual(HelperProbeResult.classify(statusCode: 401, body: body), .helper)
    }

    func testOtherServersAreNotTheHelper() {
        XCTAssertEqual(HelperProbeResult.classify(statusCode: 404, body: Data()), .otherProgram, "e.g. a static file server")
        XCTAssertEqual(HelperProbeResult.classify(statusCode: 200, body: Data("<html></html>".utf8)), .otherProgram)
        XCTAssertEqual(HelperProbeResult.classify(statusCode: 401, body: Data()), .otherProgram)
    }

    // MARK: Probing only the helper's validated address

    private func probe(
        helperURL: String,
        token: String,
        respond: @escaping (URLRequest) -> (Int, String)
    ) async -> (HelperProbeResult, [URLRequest]) {
        ProbeURLProtocol.reset(respond: respond)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProbeURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let result = await HelperLauncher.probeHelper(
            configuration: AccountBackendConfiguration(codexHelperBaseURL: URL(string: helperURL)!, codexHelperToken: token),
            session: session
        )
        return (result, ProbeURLProtocol.requests)
    }

    func testProbeNeverContactsANonLoopbackAddress() async {
        let (result, requests) = await probe(helperURL: "http://example.com:8765", token: "secret-token") { _ in (200, #"{"status":"ok","version":1}"#) }
        XCTAssertEqual(result, .nothing)
        XCTAssertTrue(requests.isEmpty, "The token must not leave the machine")

        let (httpsResult, httpsRequests) = await probe(helperURL: "https://127.0.0.1:8765", token: "secret-token") { _ in (200, "") }
        XCTAssertEqual(httpsResult, .nothing)
        XCTAssertTrue(httpsRequests.isEmpty)
    }

    func testProbeSendsTheTokenToTheValidatedHelper() async throws {
        let (result, requests) = await probe(helperURL: "http://127.0.0.1:8765", token: "secret-token") { _ in (200, #"{"status":"ok","version":1}"#) }
        XCTAssertEqual(result, .helper)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8765/health")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-token")
    }

    func testUnpairedProbeSendsNoTokenAndRecognisesTheHelper() async throws {
        let (result, requests) = await probe(helperURL: "http://127.0.0.1:8765", token: "") { _ in (401, #"{"error":"Unauthorized."}"#) }
        XCTAssertEqual(result, .helper)
        XCTAssertNil(try XCTUnwrap(requests.first).value(forHTTPHeaderField: "Authorization"))
    }

    // MARK: Launching

    func testLaunchOpensTheHelperAndWaitsForItToAnswer() async {
        let helper = FakeHelper(installedAt: appURL)
        helper.probesToStart = 2
        let launcher = makeLauncher(helper)

        await launcher.launch()

        XCTAssertEqual(helper.opened, [appURL])
        XCTAssertEqual(launcher.availability, .running)
        XCTAssertEqual(helper.onRunningCalls, 1, "Worker subagents refresh once the helper is up")
        XCTAssertNil(launcher.prompt)
        XCTAssertFalse(launcher.isLaunching)
    }

    func testLaunchDoesNotOpenASecondCopyWhenOneIsRunning() async {
        let helper = FakeHelper(answering: true, installedAt: appURL)
        let launcher = makeLauncher(helper)

        await launcher.launch()

        XCTAssertEqual(helper.opened, [], "A second copy would fail to bind the helper's port")
        XCTAssertEqual(launcher.availability, .running)
        XCTAssertEqual(helper.onRunningCalls, 1)
    }

    func testLaunchWithoutACopyAsksToInstall() async {
        let helper = FakeHelper()
        let launcher = makeLauncher(helper)

        await launcher.launch()

        XCTAssertEqual(helper.opened, [])
        XCTAssertEqual(launcher.prompt, .install)
    }

    func testLaunchReportsAHelperThatNeverAnswers() async {
        let helper = FakeHelper(installedAt: appURL)
        helper.probesToStart = nil
        let launcher = makeLauncher(helper)

        await launcher.launch()

        XCTAssertEqual(helper.opened, [appURL])
        guard case .failed(let message) = launcher.prompt else { return XCTFail("Expected a failure, got \(String(describing: launcher.prompt))") }
        XCTAssertTrue(message.contains("isn't answering"))
        XCTAssertEqual(helper.onRunningCalls, 0)
    }

    func testLaunchReportsAnOpenFailure() async {
        struct Refused: LocalizedError { var errorDescription: String? { "not permitted" } }
        let helper = FakeHelper(installedAt: appURL)
        helper.openError = Refused()
        let launcher = makeLauncher(helper)

        await launcher.launch()

        XCTAssertEqual(launcher.prompt, .failed("LangTools Helper couldn't be opened: not permitted"))
        XCTAssertEqual(launcher.availability, .stopped(appURL: appURL))
    }

    func testLaunchDoesNotOpenTheHelperWhenItsPortIsTaken() async {
        let helper = FakeHelper(installedAt: appURL)
        helper.otherProgram = true
        let launcher = makeLauncher(helper)

        await launcher.launch()

        XCTAssertEqual(helper.opened, [], "It would only fail to bind the port")
        XCTAssertEqual(launcher.availability, .portInUse)
        guard case .failed(let message) = launcher.prompt else { return XCTFail("Expected a failure, got \(String(describing: launcher.prompt))") }
        XCTAssertTrue(message.contains("127.0.0.1:8765"))
    }

    // MARK: Prompts

    func testAFailureOffersToLaunchAStoppedHelper() async {
        let launcher = makeLauncher(FakeHelper(installedAt: appURL))
        await launcher.promptAfterFailure()
        XCTAssertEqual(launcher.prompt, .launch)
    }

    func testAFailureOffersToInstallAMissingHelper() async {
        let launcher = makeLauncher(FakeHelper())
        await launcher.promptAfterFailure()
        XCTAssertEqual(launcher.prompt, .install)
    }

    func testAFailureAsksNothingWhenTheHelperIsRunning() async {
        let launcher = makeLauncher(FakeHelper(answering: true, installedAt: appURL))
        await launcher.promptAfterFailure()
        XCTAssertNil(launcher.prompt)
    }

    func testDecliningIsRememberedUntilTheHelperNextRuns() async {
        let helper = FakeHelper(installedAt: appURL)
        let launcher = makeLauncher(helper)

        launcher.declinePrompt()
        XCTAssertTrue(defaults.bool(forKey: HelperLauncher.declinedStartupPromptKey))
        XCTAssertNil(launcher.prompt)

        await launcher.launch()
        XCTAssertFalse(defaults.bool(forKey: HelperLauncher.declinedStartupPromptKey))
    }

    // MARK: Start-up policy

    func testStartupNeverAsksAboutARunningOrUncheckedHelper() {
        for isPaired in [true, false] {
            for declined in [true, false] {
                XCTAssertNil(HelperPromptPolicy.startupPrompt(availability: .running, isPaired: isPaired, declinedBefore: declined))
                XCTAssertNil(HelperPromptPolicy.startupPrompt(availability: .unknown, isPaired: isPaired, declinedBefore: declined))
                XCTAssertNotEqual(
                    HelperPromptPolicy.startupPrompt(availability: .portInUse, isPaired: isPaired, declinedBefore: declined),
                    .launch,
                    "Launching can't help while another program holds the port"
                )
            }
        }
    }

    func testStartupAsksAPairedUserAboutAStoppedHelper() {
        XCTAssertEqual(
            HelperPromptPolicy.startupPrompt(availability: .stopped(appURL: appURL), isPaired: true, declinedBefore: false),
            .launch
        )
    }

    func testStartupAsksAPairedUserToInstallAMissingHelper() {
        XCTAssertEqual(
            HelperPromptPolicy.startupPrompt(availability: .notInstalled, isPaired: true, declinedBefore: false),
            .install
        )
    }

    func testStartupLeavesUnpairedUsersAlone() {
        for availability in [HelperAvailability.stopped(appURL: appURL), .notInstalled, .portInUse] {
            XCTAssertNil(
                HelperPromptPolicy.startupPrompt(availability: availability, isPaired: false, declinedBefore: false),
                "\(availability)"
            )
        }
    }

    func testStartupRespectsNotNow() {
        for availability in [HelperAvailability.stopped(appURL: appURL), .notInstalled, .portInUse] {
            XCTAssertNil(
                HelperPromptPolicy.startupPrompt(availability: availability, isPaired: true, declinedBefore: true),
                "\(availability)"
            )
        }
    }

    func testStartupStaysQuietWhileAnotherProgramHoldsThePort() {
        XCTAssertNil(HelperPromptPolicy.startupPrompt(availability: .portInUse, isPaired: true, declinedBefore: false))
    }

    func testNotNowLastsUntilTheHelperNextRuns() async {
        let helper = FakeHelper(installedAt: appURL)

        let firstStart = makeLauncher(helper)
        await firstStart.promptAtStartupIfNeeded()
        XCTAssertEqual(firstStart.prompt, .launch)
        firstStart.declinePrompt()

        let secondStart = makeLauncher(helper)
        await secondStart.promptAtStartupIfNeeded()
        XCTAssertNil(secondStart.prompt, "Not Now holds across app launches")

        // Launched from Settings, then quit from its menu.
        await secondStart.launch()
        XCTAssertEqual(secondStart.availability, .running)
        helper.quit()

        let thirdStart = makeLauncher(helper)
        await thirdStart.promptAtStartupIfNeeded()
        XCTAssertEqual(thirdStart.prompt, .launch, "Running the helper again resets Not Now")
    }

    func testStartupPromptComesFromThePolicy() async {
        let launcher = makeLauncher(FakeHelper(installedAt: appURL), isPaired: true)
        await launcher.promptAtStartupIfNeeded()
        XCTAssertEqual(launcher.availability, .stopped(appURL: appURL))
        XCTAssertEqual(
            launcher.prompt,
            HelperPromptPolicy.startupPrompt(availability: .stopped(appURL: appURL), isPaired: true, declinedBefore: false)
        )
    }
}
/// Answers probe requests and records them, so a test can see what was sent where.
private final class ProbeURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var respond: ((URLRequest) -> (Int, String))?
    private static var recorded: [URLRequest] = []

    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }

    static func reset(respond: @escaping (URLRequest) -> (Int, String)) {
        lock.lock(); defer { lock.unlock() }
        self.respond = respond
        recorded = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recorded.append(request)
        let respond = Self.respond
        Self.lock.unlock()
        guard let respond, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (status, body) = respond(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
