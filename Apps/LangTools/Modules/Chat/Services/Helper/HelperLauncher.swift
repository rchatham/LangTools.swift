//
//  HelperLauncher.swift
//  Chat
//
//  Finds, launches and reports on the LangTools Helper menu-bar app.
//

import Foundation
#if os(macOS)
import AppKit
import os
#endif

/// Fixed facts about the LangTools Helper app, shared with `Makefile` and the app's
/// "Bundle LangToolsCLI" build phase.
public enum HelperIdentity {
    public static let appName = "LangTools Helper"
    public static let bundleIdentifier = "com.reidchatham.langtools.helper"
    /// Where the build phase puts the helper inside the app bundle.
    static let bundledRelativePath = "Contents/Helpers/LangTools Helper.app"
    static let executableRelativePath = "Contents/MacOS/LangToolsHelper"
    /// Builds and opens the helper from a checkout, for when the app has no copy.
    public static let buildCommand = "make helper-app-open"
    public static let instructionsURL = URL(string: "https://github.com/rchatham/LangTools.swift/blob/main/cli/README.md")!
    /// The one wording for "nothing answered at the helper's address".
    public static let notRunningMessage = "The LangTools Helper isn't running."
    /// The same, with where to go about it, for errors shown without a Launch button.
    #if os(macOS)
    public static let notRunningDescription = notRunningMessage + " Launch it from Settings."
    #else
    public static let notRunningDescription = notRunningMessage + " Start it on your Mac, then try again."
    #endif
}

public extension Error {
    /// Whether this says nothing answered at the LangTools Helper's address.
    var isHelperNotRunning: Bool {
        if let error = self as? AccountLoginError { return error == .helperNotRunning }
        if let error = self as? NetworkClient.NetworkError { return error == .helperNotRunning }
        return false
    }
}

/// Where the LangTools Helper stands, as far as this app can tell.
public enum HelperAvailability: Equatable {
    /// Not checked yet.
    case unknown
    /// The helper answers at its address.
    case running
    /// Another program answers at the helper's address, so the helper can't use it.
    case portInUse
    /// Nothing answers, and there is a copy of the helper app to open.
    case stopped(appURL: URL)
    /// Nothing answers, and no copy of the helper app was found.
    case notInstalled
}

/// What answered at the helper's address.
public enum HelperProbeResult: Equatable, Sendable {
    case helper
    case otherProgram
    case nothing

    /// Tells the helper from another program on the same port. The helper answers
    /// `/health` with `{"status":"ok","version":1}` when the token matches, and with
    /// 401 `{"error":"Unauthorized."}` when it doesn't.
    public static func classify(statusCode: Int, body: Data) -> HelperProbeResult {
        switch statusCode {
        case 200:
            let health = try? JSONDecoder().decode(HelperHealthStatus.self, from: body)
            return health?.status == "ok" ? .helper : .otherProgram
        case 401:
            let payload = try? JSONDecoder().decode(HelperErrorPayload.self, from: body)
            return payload?.error == "Unauthorized." ? .helper : .otherProgram
        default:
            return .otherProgram
        }
    }
}

/// What the app is asking the user about the helper.
public enum HelperPrompt: Equatable {
    case launch
    case install
    case failed(String)
}

/// Decides when the app may interrupt the user about the helper.
public enum HelperPromptPolicy {
    /// What to ask when the app starts, or `nil` to stay quiet.
    ///
    /// Start-up is the one time the app asks without the user doing anything, so it
    /// asks only when the answer is likely "yes" and one click can act on it:
    ///
    /// - Only people who have paired a helper. Everyone else hasn't chosen to use it,
    ///   and Settings and failed requests still offer it to them.
    /// - Not after "Not Now", until the helper next runs. One answer is enough, and
    ///   starting it from Settings clears that answer.
    /// - Not when another program holds the helper's port. Launching can't fix that,
    ///   and the status row and the first failed request explain it.
    ///
    /// - Parameters:
    ///   - availability: What a fresh check found.
    ///   - isPaired: Whether a helper token is saved, so the user has used a helper before.
    ///   - declinedBefore: Whether the user answered "Not Now" and hasn't launched it since.
    public static func startupPrompt(
        availability: HelperAvailability,
        isPaired: Bool,
        declinedBefore: Bool
    ) -> HelperPrompt? {
        guard isPaired, !declinedBefore else { return nil }
        switch availability {
        case .stopped: return .launch
        case .notInstalled: return .install
        case .running, .unknown, .portInUse: return nil
        }
    }
}

#if os(macOS)
/// Finds the LangTools Helper, opens it, and tells the UI how that went.
///
/// The app is sandboxed, so it opens the helper through LaunchServices rather than
/// running it as a child: a child would inherit the sandbox, and the helper needs
/// to run docker and ssh for worker subagents.
@MainActor
public final class HelperLauncher: ObservableObject {
    public static let shared: HelperLauncher = ChatUITestEnvironment.isFixtureActive ? .fixture() : HelperLauncher()

    @Published public private(set) var availability: HelperAvailability = .unknown
    @Published public private(set) var isLaunching = false
    /// The question or failure to show; the presentation clears it when dismissed.
    @Published public var prompt: HelperPrompt?

    static let declinedStartupPromptKey = "helperLauncher.declinedStartupPrompt"

    private let probe: @Sendable () async -> HelperProbeResult
    private let address: @MainActor () -> String
    private let locate: @MainActor () -> URL?
    private let open: @MainActor (URL) async throws -> Void
    private let isPaired: @MainActor () -> Bool
    private let onRunning: @MainActor () async -> Void
    private let defaults: UserDefaults
    private let launchTimeout: TimeInterval
    private let pollInterval: TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        probe: @escaping @Sendable () async -> HelperProbeResult = { await HelperLauncher.probeHelper() },
        address: @escaping @MainActor () -> String = HelperLauncher.helperAddress,
        locate: @escaping @MainActor () -> URL? = HelperLauncher.locateHelper,
        open: @escaping @MainActor (URL) async throws -> Void = HelperLauncher.openHelper,
        isPaired: @escaping @MainActor () -> Bool = { UserDefaults.codexHelperToken.isEmpty == false },
        onRunning: @escaping @MainActor () async -> Void = { await WorkerSubagentTools.shared.refresh() },
        defaults: UserDefaults = .standard,
        launchTimeout: TimeInterval = 10,
        pollInterval: TimeInterval = 0.5,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    ) {
        self.probe = probe
        self.address = address
        self.locate = locate
        self.open = open
        self.isPaired = isPaired
        self.onRunning = onRunning
        self.defaults = defaults
        self.launchTimeout = launchTimeout
        self.pollInterval = pollInterval
        self.sleep = sleep
    }

    /// Checks whether the helper answers, and if not, whether there is a copy to open.
    public func refresh() async {
        switch await probe() {
        case .helper:
            availability = .running
        case .otherProgram:
            availability = .portInUse
        case .nothing:
            if let appURL = locate() {
                availability = .stopped(appURL: appURL)
            } else {
                availability = .notInstalled
            }
        }
    }

    /// Why the helper can't start while another program holds its address.
    public var portInUseMessage: String {
        "Another program is using \(address()), where the \(HelperIdentity.appName) listens. Quit that program, then launch the helper."
    }

    /// Opens the helper and waits for it to answer. With no copy to open, asks the
    /// user to install it instead.
    public func launch() async {
        guard !isLaunching else { return }
        isLaunching = true
        defer { isLaunching = false }

        // The helper doesn't guard against a second copy: one would fail to bind the
        // port and show its own error. So check again right before opening.
        await refresh()
        switch availability {
        case .running:
            await didStartRunning()
        case .portInUse:
            // Opening it would only fail to bind the port.
            prompt = .failed(portInUseMessage)
        case .unknown, .notInstalled:
            prompt = .install
        case .stopped(let appURL):
            do {
                try await open(appURL)
            } catch {
                prompt = .failed("\(HelperIdentity.appName) couldn't be opened: \(error.localizedDescription)")
                return
            }
            let attempts = pollInterval > 0 ? Int(launchTimeout / pollInterval) : 0
            for _ in 0..<max(1, attempts) {
                if await probe() == .helper {
                    availability = .running
                    await didStartRunning()
                    return
                }
                try? await sleep(pollInterval)
            }
            prompt = .failed("\(HelperIdentity.appName) was opened but isn't answering yet. Check its menu-bar icon, then refresh.")
        }
    }

    /// Checks the helper at app start and asks about it if the policy says to.
    public func promptAtStartupIfNeeded() async {
        await refresh()
        guard prompt == nil else { return }
        prompt = HelperPromptPolicy.startupPrompt(
            availability: availability,
            isPaired: isPaired(),
            declinedBefore: defaults.bool(forKey: Self.declinedStartupPromptKey)
        )
    }

    /// The user answered "Not Now". Later failures still offer to launch; only the
    /// start-up question takes this into account.
    public func declinePrompt() {
        defaults.set(true, forKey: Self.declinedStartupPromptKey)
        prompt = nil
    }

    /// Asks the user to launch or install the helper, after something needed it.
    public func promptAfterFailure() async {
        await refresh()
        switch availability {
        case .running: break
        case .portInUse: prompt = .failed(portInUseMessage)
        case .stopped: prompt = .launch
        case .unknown, .notInstalled: prompt = .install
        }
    }

    private func didStartRunning() async {
        defaults.removeObject(forKey: Self.declinedStartupPromptKey)
        await onRunning()
    }

    // MARK: Real seams

    /// What answers at the helper's address. Asks only an address that passes the same
    /// check as every other helper request (HTTP, loopback, explicit port), and attaches
    /// the token only through that validated route. An unpaired app still recognises
    /// the helper by its 401.
    public nonisolated static func probeHelper(
        configuration: AccountBackendConfiguration = AccountBackendConfiguration(),
        session: URLSession = LoopbackURLSession.shared
    ) async -> HelperProbeResult {
        // Settings may hold any URL; never send a request, let alone the token, elsewhere.
        guard let baseURL = try? configuration.validatedCodexHelperBaseURL() else { return .nothing }
        var request = URLRequest(url: baseURL.appending(path: "/health"))
        request.timeoutInterval = 1.5
        if let route = try? configuration.codexHelperRoute() {
            request.setValue("Bearer \(route.credential.value)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return .nothing }
        return HelperProbeResult.classify(statusCode: http.statusCode, body: data)
    }

    /// The helper's host and port, as Settings has them.
    public static func helperAddress() -> String {
        let url = UserDefaults.codexHelperBaseURL
        return "\(url.host ?? "127.0.0.1"):\(url.port ?? 8765)"
    }

    /// The copy built into this app if there is one, else whichever copy LaunchServices knows.
    public static func locateHelper() -> URL? {
        let bundled = Bundle.main.bundleURL.appending(path: HelperIdentity.bundledRelativePath)
        if FileManager.default.isExecutableFile(atPath: bundled.appending(path: HelperIdentity.executableRelativePath).path) {
            return bundled
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: HelperIdentity.bundleIdentifier)
    }

    public static func openHelper(_ appURL: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        // It lives in the menu bar; opening it shouldn't take focus from the chat.
        configuration.activates = false
        configuration.addsToRecentItems = false
        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
    }

    /// For UI tests: a helper that is installed and stopped, and "starts" when opened
    /// without any real process or network.
    static func fixture() -> HelperLauncher {
        let opened = OSAllocatedUnfairLock(initialState: false)
        return HelperLauncher(
            probe: { opened.withLock { $0 } ? .helper : .nothing },
            locate: { URL(fileURLWithPath: "/Applications/LangTools Helper.app") },
            open: { _ in opened.withLock { $0 = true } },
            isPaired: { false },
            onRunning: {},
            sleep: { _ in }
        )
    }
}
#endif
