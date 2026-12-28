//
//  LangToolsApp.swift
//  LangToolsApp
//
//  Created by Reid Chatham on 9/23/24.
//

import Combine
import SwiftUI
import Chat
import ChatHistory
import Audio
import ExampleAgents

import LangTools
import Agents
import OpenAI
import OpenAICompatible
import Anthropic
import Gemini
import XAI
import Ollama
import OpenRouter
import ChatUI
import ToolKit

@main
struct LangToolsApp: App {
    // Use @StateObject so SwiftUI observes voiceInputHandler.objectWillChange
    // This enables instant UI updates when settings change
    @StateObject private var voiceInputHandler: VoiceInputHandlerAdapter
    /// One chat history store, session manager and library for the process.
    @StateObject private var history: ChatHistoryEnvironment

    init() {
        let fixtureActive = ChatUITestEnvironment.isFixtureActive
        if fixtureActive {
            // Validation precedes all settings/credential singletons. Reset only
            // the dedicated fixture domain, never the ordinary app's defaults.
            UserDefaults.standard.removePersistentDomain(
                forName: ChatUITestEnvironment.fixtureBundleIdentifier
            )
        }

        // When a validated fixture is active, suppress real audio providers,
        // permission requests, and settings-change callbacks that would
        // re-activate real providers.
        let adapter = VoiceInputHandlerAdapter(
            sttService: .shared,
            settings: ToolSettings.shared,
            startupRealProvidersEnabled: !fixtureActive
        )
        _voiceInputHandler = StateObject(wrappedValue: adapter)

        // The autoclosure runs when SwiftUI installs the state object, after
        // the registrations below.
        _history = StateObject(wrappedValue: ChatHistoryEnvironment.make())

        configureUITestDefaults()
        registerToolConfigurations()
        registerCardTypes()

        // Ollama model refresh probes the local Ollama server — suppress in
        // fixture mode so no real network or process interaction occurs.
        if !fixtureActive {
            initializeOllama()
            CompatibleModelCatalog.shared.refreshInBackground()
            #if os(macOS)
            // Worker subagents come from the paired LangTools Helper; without one this
            // finds none, and Settings → Tools can refresh once the helper is running.
            Task { @MainActor in await WorkerSubagentTools.shared.refresh() }
            #endif
        }
    }

    var body: some Scene {
        #if os(macOS)
        Window("LangTools.swift", id: "main") {
            ChatContainerView(history: history, voiceInputHandler: voiceInputHandler)
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .fixtureConditionalPairingAlert()
                .mobileHelperPairingPresentation()
        }
        #else
        WindowGroup {
            ChatContainerView(history: history, voiceInputHandler: voiceInputHandler)
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .fixtureConditionalPairingAlert()
                .mobileHelperPairingPresentation()
        }
        #endif
    }

    /// Routes incoming custom-scheme URLs to their owning flow: mobile helper
    /// pairing URLs to `MobileHelperPairingCoordinator`, Codex helper pairing
    /// URLs to `CodexHelperPairingCoordinator`, everything else to the account
    /// login coordinator.
    ///
    /// In fixture mode all URL handling is suppressed — no pairing or account
    /// redirect callbacks fire.
    private func handleIncomingURL(_ url: URL) {
        guard !ChatUITestEnvironment.isFixtureActive else { return }
        if MobileHelperPairingCoordinator.isPairingURL(url) {
            MobileHelperPairingCoordinator.shared.handle(url)
        } else if CodexHelperPairingCoordinator.isPairingURL(url) {
            CodexHelperPairingCoordinator.shared.handle(url)
        } else {
            AccountLoginCoordinator.shared.handleRedirect(url)
        }
    }

    @MainActor
    func registerToolConfigurations() {
        ToolManager.shared.register([
            ToolConfiguration(
                id: "calendarAgent",
                displayName: "Calendar",
                description: "Read and manage calendar events",
                iconName: "calendar",
                isAgent: true
            ),
            ToolConfiguration(
                id: "reminderAgent",
                displayName: "Reminders",
                description: "Read and manage reminders",
                iconName: "checklist",
                isAgent: true
            ),
            ToolConfiguration(
                id: "researchAgent",
                displayName: "Research",
                description: "Search the web and scrape pages",
                iconName: "magnifyingglass",
                isAgent: true
            ),
        ] + BuiltInTools.configurations())
    }

    @MainActor
    func registerCardTypes() {
        let registry = ContentCardRegistry.shared

        registry.register(
            agent: "calendarAgent",
            cardType: "calendarEvent",
            as: CalendarEventData.self,
            decode: { json in
                guard let response = try? CalendarAgentResponse(jsonString: json) else { return nil }
                let count = response.events.count
                let message = response.message ?? (count == 0
                    ? "No events found"
                    : "Found \(count) event\(count == 1 ? "" : "s")")
                return (message, response.events)
            },
            render: { events in
                ForEach(events, id: \.id) { $0.cardView() }
            }
        )
    }

    func initializeOllama() {
        _ = OllamaEndpointConfiguration.shared
        _ = OllamaService.shared
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await MainActor.run {
                OllamaService.shared.refreshModels()
            }
        }
    }

    func configureUITestDefaults() {
        guard let mode = ChatUITestEnvironment.current else { return }
        // The validated fixture bundle owns UserDefaults.standard. Preserve the
        // existing Codex scenarios; Advanced settings need known OpenAI capabilities.
        switch mode {
        case .standard:
            UserDefaults.model = .openAI(.gpt4o_mini)
        case .codexSuccess, .codexNotLoggedIn:
            UserDefaults.model = .codex(.gpt5_5)
        }
    }
}

/// Chat history for the app: one store, session manager and library.
@MainActor
final class ChatHistoryEnvironment: ObservableObject {
    let library: ChatHistoryLibrary
    /// Set when the store could not be opened and history is memory-only.
    let storageError: String?
    /// UI-test fixtures keep the single-chat layout and never touch disk.
    let isFixture: Bool
    private var retentionTask: Task<Void, Never>?

    var sessions: ChatSessionManager { library.sessions }

    private init(library: ChatHistoryLibrary, storageError: String?, isFixture: Bool) {
        self.library = library
        self.storageError = storageError
        self.isFixture = isFixture
        if !isFixture { retentionTask = library.scheduleRetention() }
    }

    static func make() -> ChatHistoryEnvironment {
        let fixtureActive = ChatUITestEnvironment.isFixtureActive
        let legacyUITestMode = UITestMode.current
        let isFixture = fixtureActive || legacyUITestMode != nil

        // Fixture mode: no real agents, no real network.
        let agents: [Agent] = fixtureActive ? [] : [CalendarAgent(), ReminderAgent(), ResearchAgent()]
        let networkClient: NetworkClientProtocol
        if let fixtureEnv = ChatUITestEnvironment.current {
            networkClient = UITestNetworkClient(mode: fixtureEnv.legacyUITestMode)
        } else if let legacyUITestMode {
            networkClient = UITestNetworkClient(mode: legacyUITestMode)
        } else {
            networkClient = NetworkClient.shared
        }

        var hooks = ChatSessionHooks.standard(networkClient: networkClient, agents: agents)
        if !fixtureActive {
            hooks.agentResultParser = ContentCardRegistry.shared.agentResultParser
        }
        hooks.alert = { error, _ in LangToolsAlerts.alert(for: error) }

        var storageError: String?
        let storage: any ChatHistoryStorage
        if isFixture {
            storage = InMemoryChatHistoryStorage()
        } else if SampleHistory.isRequested {
            storage = SampleHistory.makeStorage()
        } else {
            do {
                storage = try SwiftDataChatHistoryStorage(location: .applicationSupport(directory: "LangToolsApp"))
            } catch {
                storageError = error.localizedDescription
                storage = InMemoryChatHistoryStorage()
            }
        }
        let library = ChatHistoryLibrary(
            sessions: ChatSessionManager(storage: storage, hooks: hooks),
            exporter: ChatHistoryExporter(appName: "LangTools")
        )
        return ChatHistoryEnvironment(library: library, storageError: storageError, isFixture: isFixture)
    }
}

/// A few stored conversations in memory, for UI tests and screenshots.
/// Debug builds use it when launched with `-sampleHistory`; the real store
/// is never opened.
enum SampleHistory {
    static let launchArgument = "-sampleHistory"

    static var isRequested: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(launchArgument)
        #else
        false
        #endif
    }

    @MainActor
    static func makeStorage(now: Date = Date()) -> InMemoryChatHistoryStorage {
        let storage = InMemoryChatHistoryStorage()
        let conversations: [(title: String, hoursAgo: Double, turns: [(Chat.Role, String)])] = [
            ("Weekend trip ideas", 2, [
                (.user, "Where should I go for a weekend near Lisbon?"),
                (.assistant, "Sintra for palaces and forest walks, or Cascais for the coast. Both are under an hour by train."),
                (.user, "Which is better in the rain?"),
                (.assistant, "Sintra. The palaces are indoors, and the mist suits the hills."),
            ]),
            ("Sourdough starter", 26, [
                (.user, "My starter isn't rising. What should I check?"),
                (.assistant, "Feed it at a 1:1:1 ratio twice a day and keep it somewhere warm, around 24 to 26 °C."),
            ]),
            ("Swift concurrency notes", 24 * 6, [
                (.user, "When should I use an actor instead of a lock?"),
                (.assistant, "Use an actor when callers can await and the state has several related fields. Keep a lock for small synchronous critical sections."),
            ]),
        ]
        for conversation in conversations {
            let start = now.addingTimeInterval(-conversation.hoursAgo * 3600)
            let messages = conversation.turns.enumerated().map { index, turn in
                Message(role: turn.0, contentType: .string(turn.1), createdAt: start.addingTimeInterval(Double(index) * 30))
            }
            _ = try? storage.importConversation(
                ConversationDraft(title: conversation.title, createdAt: start, updatedAt: messages.last?.createdAt),
                messages: messages
            )
        }
        return storage
    }
}

struct ChatContainerView: View {
    @ObservedObject var history: ChatHistoryEnvironment
    @ObservedObject var voiceInputHandler: VoiceInputHandlerAdapter
    @StateObject private var listModel: ConversationListModel
    @State private var selection: UUID?
    @State private var draft = ConversationDraft()
    /// The app opens on the chat; the history sidebar starts collapsed.
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    @State private var showingHistory = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    init(history: ChatHistoryEnvironment, voiceInputHandler: VoiceInputHandlerAdapter) {
        self.history = history
        self.voiceInputHandler = voiceInputHandler
        _listModel = StateObject(wrappedValue: ConversationListModel(library: history.library))
    }

    var body: some View {
        Group {
            if history.isFixture {
                NavigationStack { chatView(for: currentSession) }
            } else {
                #if os(iOS)
                if horizontalSizeClass == .compact {
                    stackLayout
                } else {
                    splitLayout
                }
                #else
                splitLayout
                #endif
            }
        }
        .onReceive(history.library.changes) { change in
            // Select a draft in the sidebar once its first message stores it.
            if selection == nil, change == .conversationUpserted(draft.id) {
                selection = draft.id
            }
        }
        .fixtureConditionalAccessPrompts()
    }

    /// iPad and macOS: the chat fills the window and History is a sidebar
    /// the user opens with the sidebar button.
    private var splitLayout: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            historyList(style: .sidebar)
            #if os(macOS)
            .toolbar {
                ToolbarItem {
                    Button { startNewConversation(nil) } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                }
            }
            #endif
        } detail: {
            let session = currentSession
            chatView(for: session).id(session.conversationID)
        }
    }

    #if os(iOS)
    /// iPhone: the chat is the first screen. History opens as a sheet,
    /// where picking a conversation or starting a new one closes it. Its
    /// button sits on the trailing side, next to ChatView's settings button.
    private var stackLayout: some View {
        NavigationStack {
            let session = currentSession
            chatView(for: session)
                .id(session.conversationID)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showingHistory = true } label: {
                            Label("History", systemImage: "clock.arrow.circlepath")
                        }
                        .accessibilityIdentifier("chat.history")
                    }
                }
        }
        .sheet(isPresented: $showingHistory) {
            NavigationStack {
                historyList(style: .stack)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingHistory = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
    #endif

    private func historyList(style: ChatHistoryListStyle) -> some View {
        ChatHistoryListView(
            model: listModel,
            selection: $selection,
            style: style,
            title: "History",
            onSelect: { _ in showingHistory = false },
            onNewConversation: { title in
                startNewConversation(title)
                showingHistory = false
            }
        )
    }

    /// The selected conversation, or a fresh draft that is stored on its
    /// first message.
    private var currentSession: ChatSession {
        if let selection, let session = try? history.sessions.session(for: selection) {
            return session
        }
        return history.sessions.draftSession(draft)
    }

    private func startNewConversation(_ title: String?) {
        draft = ConversationDraft(title: title)
        selection = nil
    }

    private func chatView(for session: ChatSession) -> some View {
        ChatView<ChatSession>(
            title: "LangTools",
            messageService: session,
            settingsView: { chatSettingsView },
            voiceInputHandler: voiceInputHandler,
            supplementaryContent: { message in
                guard ToolSettings.shared.richContentEnabled,
                      case .contentCards(let content) = message.contentType
                else { return nil }
                return AnyView(ContentCardRegistry.shared.view(for: content))
            }
        )
    }

    private var chatSettingsView: AnyView {
        let fixtureActive = ChatUITestEnvironment.isFixtureActive
        // Fixture mode: inject a mock ProviderAccessManager so the settings
        // view never reads real Keychain credentials or refreshes real
        // provider state.
        let accessManager: ProviderAccessManager = fixtureActive
            ? ProviderAccessManager(keychainService: KeychainService.shared)
            : ProviderAccessManager.shared
        let viewModel = ChatSettingsView.ViewModel(
            clearMessages: { startNewConversation(nil) },
            accessManager: accessManager
        )
        if !history.isFixture {
            viewModel.customTabs = [.chatHistory(library: history.library)]
        }

        viewModel.onPreloadWhisperKit = { [weak voiceInputHandler] in
            voiceInputHandler?.preloadWhisperKit()
        }
        viewModel.getWhisperKitState = { [weak voiceInputHandler] in
            guard let handler = voiceInputHandler else {
                return (isLoading: false, description: "Not available")
            }
            return (
                isLoading: handler.whisperKitLoadingState.isLoading,
                description: handler.whisperKitLoadingState.description
            )
        }

        return AnyView(ChatSettingsView(viewModel: viewModel))
    }
}

extension MessageService: @retroactive ChatMessageService {
    public var chatMessages: [Message] {
        get { messages }
        set { messages = newValue }
    }

    public typealias ChatMessage = Message

    public func handleError(error: any Error) -> ChatAlertInfo? {
        LangToolsAlerts.alert(for: error)
    }
}

/// Maps provider and app errors to alerts for every chat surface.
@MainActor
enum LangToolsAlerts {
    static func alert(for error: any Error) -> ChatAlertInfo? {
        if error is MobileHelperError {
            return ChatAlertInfo(title: "Paired Helper", message: error.localizedDescription)
        }
        if UserDefaults.model.apiService == .ollama, OllamaEndpointConfiguration.shared.snapshot().isHelper {
            let actionable = OllamaEndpointConfiguration.shared.snapshot().actionableError(error)
            if actionable is MobileHelperError {
                return ChatAlertInfo(title: "Paired Helper", message: actionable.localizedDescription)
            }
        }
        switch error {
        case let error as LangToolsError:
            switch error {
            case .jsonParsingFailure(let error):
                return ChatAlertInfo(title: "JSON Parsing Error", message: error.localizedDescription)
            case .apiError(let error):
                return handleApiError(error)
            case .invalidData:
                return ChatAlertInfo(title: "Invalid Data", message: "The received data was invalid or corrupted.")
            case .invalidURL:
                return ChatAlertInfo(title: "Invalid URL", message: "The request URL was invalid.")
            case .requestFailed:
                return ChatAlertInfo(title: "Request Failed", message: "The network request failed to complete.")
            case .responseUnsuccessful(statusCode: let code, let error):
                var message = "Status code: \(code)"
                if let error {
                    message += "\nerror: " + (handleApiError(error)?.message ?? error.localizedDescription)
                }
                return ChatAlertInfo(title: "Request Unsuccessful", message: message)
            case .streamParsingFailure:
                return ChatAlertInfo(title: "Stream Error", message: "Failed to parse the response stream.")
            case .failedToDecodeStream(buffer: let buffer, error: let error):
                return ChatAlertInfo(title: "Stream Decoding Error", message: "Failed to decode stream data: \(buffer).\n\(error.localizedDescription)")
            case .invalidContentType:
                return ChatAlertInfo(title: "Invalid Content", message: "The response contained an invalid content type.")
            default:
                return nil
            }

        case let error as LangToolsRequestError:
            switch error {
            case .multipleChoiceIndexOutOfBounds:
                return ChatAlertInfo(title: "Invalid Selection", message: "The selected choice was out of bounds.")
            case .failedToDecodeFunctionArguments:
                return ChatAlertInfo(title: "Decoding Error", message: "Failed to decode function arguments.")
            case .missingRequiredFunctionArguments:
                return ChatAlertInfo(title: "Missing Arguments", message: "Required function arguments are missing.")
            case .toolIterationLimitReached:
                return ChatAlertInfo(title: "Tool Limit Reached", message: error.localizedDescription)
            }

        case is LangToolchainError:

            let model = UserDefaults.model
            let service = model.apiService
            return ChatAlertInfo(
                title: "Provider Access Required",
                button: ButtonInfo(text: "Manage Access", action: { _ in
                    AuthPresentationCoordinator.shared.present(preferredDestination: AccessDestination.destination(for: model))
                }),
                message: "Configure \(service.displayName) access to use this model. You can add an API key or connect an account from Manage Access."

            )


        case let error as NetworkClient.NetworkError:
            let model = UserDefaults.model

            return ChatAlertInfo(

                title: "Access Configuration",
                button: ButtonInfo(text: "Manage Access", action: { _ in
                    AuthPresentationCoordinator.shared.present(preferredDestination: AccessDestination.destination(for: model))
                }),
                message: error.errorDescription ?? "Update provider access settings."

            )

        case let error as CLIAccountSessionBridgeError:
            return handleCLIAccountError(error)

        default:
            // On-device generation errors (availability, guardrails, context
            // window) carry their own localized descriptions. Match on the error
            // itself, not the saved default model, so attribution stays correct.
            if error.isAppleIntelligenceError {
                return ChatAlertInfo(title: "Apple Intelligence", message: error.localizedDescription)
            }
            return nil
        }
    }

    private static func handleCLIAccountError(_ error: CLIAccountSessionBridgeError) -> ChatAlertInfo {
        let message = normalizedCLIErrorMessage(error)
        let lowercasedMessage = message.lowercased()

        if lowercasedMessage.contains("status 429") || lowercasedMessage.contains("quota") || lowercasedMessage.contains("billing") {
            return ChatAlertInfo(
                title: "OpenAI Account Quota Exceeded",
                button: ButtonInfo(
                    text: "Manage Access",
                    action: { _ in
                        AuthPresentationCoordinator.shared.present(preferredDestination: .openAI)
                    }
                ),
                message: "Your OpenAI account-backed session could not complete this request because its quota is exhausted. Add an OpenAI API key, switch to another provider, or update your OpenAI billing/quota settings.\n\n\(message)"
            )
        }

        if lowercasedMessage.contains("rate limit") {
            return ChatAlertInfo(
                title: "OpenAI Rate Limited",
                button: ButtonInfo(
                    text: "OK",
                    role: .cancel
                ),
                message: message
            )
        }

        return ChatAlertInfo(
            title: "OpenAI Account Error",
            button: ButtonInfo(
                text: "OK",
                role: .cancel
            ),
            message: message
        )
    }

    private static func normalizedCLIErrorMessage(_ error: CLIAccountSessionBridgeError) -> String {
        let rawMessage = error.errorDescription ?? "LangToolsCLI request failed."
        let withoutPrefix = rawMessage.replacingOccurrences(of: "Error: ", with: "")
        let components = withoutPrefix.components(separatedBy: "\n\nSee ")
        return components.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? withoutPrefix
    }

    static func handleApiError(_ error: Error) -> ChatAlertInfo? {
        switch error {
        case let error as OpenAIErrorResponse:
            return ChatAlertInfo(title: "OpenAI API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.error.message)
        case let error as XAIErrorResponse:
            return ChatAlertInfo(title: "xAI API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.error.message)
        case let error as GeminiErrorResponse:
            return ChatAlertInfo(title: "Gemini API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.error.message)
        case let error as AnthropicErrorResponse:
            return ChatAlertInfo(title: "Anthropic API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.error.message)
        case let error as OllamaErrorResponse:
            return ChatAlertInfo(title: "Ollama API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.error.message)
        case let error as OpenRouterErrorResponse:
            return ChatAlertInfo(title: "OpenRouter API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.error.message)
        case let error as OpenAICompatibleErrorResponse:
            return ChatAlertInfo(title: "API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.message)
        case let error as OpenAI.ChatCompletionResponse.ResponseError:
            // An error the provider reported inside a 200 response or stream.
            return ChatAlertInfo(title: "API Error", button: ButtonInfo(text: "OK", role: .cancel), message: error.errorDescription ?? error.message)
        default:
            return ChatAlertInfo(title: "API Error", button: ButtonInfo(text: "OK", role: .cancel), message: "An unexpected API error occurred.\n\(error.localizedDescription)")
        }
    }
}

/// Legacy UITestMode — the original, pre-fixture mechanism. Only active in
/// Debug + macOS; Release and non-macOS builds ignore the env var entirely.
private enum UITestMode: String {
    case codexSuccess
    case codexNotLoggedIn

    static var current: UITestMode? {
        #if DEBUG && os(macOS)
        guard let rawValue = ProcessInfo.processInfo.environment["LANGTOOLS_UI_TEST_MODE"] else {
            return nil
        }
        return UITestMode(rawValue: rawValue)
        #else
        return nil
        #endif
    }
}

// MARK: - ChatUITestEnvironment → UITestMode bridge

extension ChatUITestEnvironment {
    /// Maps fixture environment modes to the legacy UITestMode so the existing
    /// `UITestNetworkClient` can serve both paths.
    fileprivate var legacyUITestMode: UITestMode {
        switch self {
        case .codexSuccess, .standard:
            return .codexSuccess
        case .codexNotLoggedIn:
            return .codexNotLoggedIn
        }
    }
}

/// Mock network client used by both the legacy `UITestMode` and the validated
/// `ChatUITestEnvironment` fixture. All methods are canned — no real network,
/// no credential access, no provider activation.
private struct UITestNetworkClient: NetworkClientProtocol {
    static var shared: NetworkClientProtocol { Self(mode: .codexSuccess) }

    let mode: UITestMode

    /// Convenience init that accepts a legacy `UITestMode` directly (for the
    /// `ChatUITestEnvironment` bridge path).
    init(mode: UITestMode) {
        self.mode = mode
    }

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message {
        switch mode {
        case .codexSuccess:
            return Message(text: "OK", role: .assistant)
        case .codexNotLoggedIn:
            throw NetworkClient.NetworkError.accountProxyTransportFailed(
                "Codex helper reports that ChatGPT is not signed in."
            )
        }
    }

    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            switch mode {
            case .codexSuccess:
                continuation.yield("OK")
                continuation.finish()
            case .codexNotLoggedIn:
                continuation.finish(throwing: NetworkClient.NetworkError.accountProxyTransportFailed(
                    "Codex helper reports that ChatGPT is not signed in."
                ))
            }
        }
    }

    func playAudio(for text: String) async throws {}
    func agentContext(messages: [Message], model: Model, eventHandler: @escaping (AgentEvent) -> Void) throws -> AgentContext { throw NetworkClient.NetworkError.incompatibleRequest }
    func updateApiKey(_ apiKey: String, for llm: APIService) throws {}
    func removeApiKey(for llm: APIService) throws {}
    func connectAccount(_ provider: AccountLoginProvider) async throws {}
    func disconnectAccount(_ provider: AccountLoginProvider) async throws {}
}

extension ToolSettings: @retroactive VoiceInputSettingsProviding {
    public var sttProviderType: STTProviderType {
        switch sttProvider {
        case .appleSpeech:
            return .appleSpeech
        case .openAIWhisper:
            return .openAIWhisper
        case .whisperKit:
            return .whisperKit
        }
    }

    public var sttLanguageIdentifier: String? {
        sttLanguage == .auto ? nil : sttLanguage.rawValue
    }

    public var whisperKitModelVariant: String {
        whisperKitModelSize.rawValue
    }

    public var openAIStreamingChunkInterval: TimeInterval {
        streamingChunkInterval.rawValue
    }

    public var openAIApiKey: String? {
        KeychainService.shared.getApiKey(for: .openAI)
    }

    public var settingsDidChange: AnyPublisher<Void, Never> {
        objectWillChange.map { _ in () }.eraseToAnyPublisher()
    }
}

private var apiKeyInput: String = ""

/// Presents the Codex helper pairing confirmation whenever a pairing is pending.
///
/// Uses the coordinator's `pendingPairing` as both the presentation source and
/// the alert's presented data, so the confirmation always matches the pairing
/// the helper requested.
private struct CodexHelperPairingAlert: ViewModifier {
    @ObservedObject private var coordinator = CodexHelperPairingCoordinator.shared

    func body(content: Content) -> some View {
        content
            .alert(
                "Pair with Codex helper?",
                isPresented: alertPresentation,
                presenting: coordinator.pendingPairing
            ) { pairing in
                Button("Pair") { coordinator.confirm(pairing) }
                Button("Cancel", role: .cancel) { coordinator.cancel() }
            } message: { pairing in
                Text("The Codex helper at 127.0.0.1:\(pairing.port) wants to pair with LangTools Example. Pairing saves its URL and token for OpenAI account-backed sign-in.")
            }
            .alert("Codex Helper Pairing Failed", isPresented: failurePresentation) {
                Button("OK", role: .cancel) { coordinator.dismissResult() }
            } message: {
                Text(failureMessage)
            }
    }

    /// Presents while a pairing is pending; dismissing cancels it. Buttons
    /// confirm or cancel explicitly, so this only catches system dismissal.
    private var alertPresentation: Binding<Bool> {
        Binding(
            get: { coordinator.pendingPairing != nil },
            set: { presented in
                if presented == false {
                    coordinator.cancel()
                }
            }
        )
    }

    private var failurePresentation: Binding<Bool> {
        Binding(
            get: {
                if case .verificationFailed = coordinator.lastPairingResult { return true }
                return false
            },
            set: { presented in
                if presented == false {
                    coordinator.dismissResult()
                }
            }
        )
    }

    private var failureMessage: String {
        if case .verificationFailed(_, let message) = coordinator.lastPairingResult {
            return message
        }
        return ""
    }
}

private extension View {
    /// On normal app runs, presents the full Codex helper pairing alert.
    /// In fixture mode, the alert is unconditionally suppressed — no pairing or
    /// account callbacks fire.
    /// Presents the Codex helper pairing alert on normal runs; suppressed in
    /// fixture mode so no pairing or account callbacks fire.
    @ViewBuilder
    func fixtureConditionalPairingAlert() -> some View {
        if ChatUITestEnvironment.isFixtureActive {
            self
        } else {
            modifier(CodexHelperPairingAlert())
        }
    }

    /// Presents manage-access prompts on normal runs; suppressed in fixture
    /// mode so AuthSheet never fires against real `NetworkClient.shared`.
    @ViewBuilder
    func fixtureConditionalAccessPrompts() -> some View {
        if ChatUITestEnvironment.isFixtureActive {
            self
        } else {
            manageAccessPrompts()
        }
    }
}
