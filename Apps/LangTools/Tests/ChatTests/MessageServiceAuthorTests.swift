import Agents
import ChatUI
import Foundation
import LangTools
import OpenAI
import ToolKit
import XCTest
@testable import Chat

/// Covers `Message.author`, `Dependencies.messageAuthor` and
/// `replyOperation`, which let several assistants answer one prompt.
@MainActor
final class MessageServiceAuthorTests: XCTestCase {
    private var author: ChatMessageAuthor?

    private func makeService(_ client: AuthorTestClient) -> MessageService {
        MessageService(
            networkClient: client,
            agents: nil,
            tools: nil,
            dependencies: .init(
                selectedModel: { .openAI(.gpt4o_mini) },
                conversationSettings: { ChatConversationSettings(systemPrompt: "base prompt") },
                keepsToolCallsInHistory: { true },
                maxToolIterations: { nil },
                enabledTools: { nil },
                toolConfigurations: { [] },
                messageAuthor: { [unowned self] in self.author }
            )
        )
    }

    func testRepliesHaveNoAuthorUnlessOneIsSet() async throws {
        let client = AuthorTestClient(replies: ["answer"])
        let service = makeService(client)

        try await service.send(message: "hi", stream: true)

        XCTAssertNil(service.messages.last?.author)
    }

    func testAReplyCarriesTheAuthorReadWhenItsSendStarted() async throws {
        let client = AuthorTestClient(replies: ["answer"])
        let service = makeService(client)
        author = ChatMessageAuthor(id: "a", name: "Ada")

        let operation = service.sendOperation(message: "hi", stream: true)
        author = ChatMessageAuthor(id: "b", name: "Bo")
        try await operation.waitForCompletion()

        XCTAssertNil(service.messages.first?.author, "The prompt is the user's")
        XCTAssertEqual(service.messages.last?.author?.name, "Ada")
    }

    func testReplyOperationAnswersTheSamePromptAfterEarlierReplies() async throws {
        let client = AuthorTestClient(replies: ["first", "second"])
        let service = makeService(client)
        author = ChatMessageAuthor(id: "a", name: "Ada")
        try await service.send(message: "both?", stream: true)

        author = ChatMessageAuthor(id: "b", name: "Bo")
        try await service.replyOperation(stream: true).waitForCompletion()

        XCTAssertEqual(service.messages.map(\.text), ["both?", "first", "second"])
        XCTAssertEqual(service.messages.map(\.author?.name), [nil, "Ada", "Bo"])
        XCTAssertEqual(service.messages.last?.responseToMessageID, service.messages.first?.uuid)
        XCTAssertEqual(
            client.requests.last?.dropFirst().map(\.text), ["both?", "first"],
            "The second reply sees the first"
        )
    }

    func testReplyOperationNeedsAPrompt() {
        let service = makeService(AuthorTestClient(replies: []))
        service.messages = [Message(text: "hello", role: .assistant)]

        XCTAssertThrowsError(try service.replyOperation()) { error in
            XCTAssertEqual(error as? MessageService.ReplyError, .noPrompt)
        }
    }

    func testAuthorRoundTripsAndOlderHistoryDecodesWithoutOne() throws {
        let message = Message(role: .assistant, contentType: .string("hi"), author: ChatMessageAuthor(id: "a", name: "Ada"))
        let decoded = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(decoded.author, message.author)
        XCTAssertEqual(decoded, message)

        let plain = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(Message(text: "old", role: .assistant)))
        XCTAssertNil(plain.author)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("author"))
    }
}

private enum AuthorTestError: Error, Equatable { case unexpected }

private final class AuthorTestClient: NetworkClientProtocol {
    var replies: [String]
    var requests: [[Message]] = []

    init(replies: [String]) { self.replies = replies }

    static var shared: NetworkClientProtocol { fatalError("No shared client") }

    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        guard !replies.isEmpty else { XCTFail("Unscripted send"); throw AuthorTestError.unexpected }
        requests.append(messages)
        let reply = replies.removeFirst()
        return AsyncThrowingStream { continuation in
            continuation.yield(reply)
            continuation.finish()
        }
    }

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message { throw AuthorTestError.unexpected }
    func playAudio(for text: String) async throws { throw AuthorTestError.unexpected }
    func agentContext(messages: [Message], model: Model, eventHandler: @escaping (AgentEvent) -> Void) throws -> AgentContext { throw AuthorTestError.unexpected }
    func updateApiKey(_ apiKey: String, for llm: APIService) throws { throw AuthorTestError.unexpected }
    func removeApiKey(for llm: APIService) throws { throw AuthorTestError.unexpected }
    func connectAccount(_ provider: AccountLoginProvider) async throws { throw AuthorTestError.unexpected }
    func disconnectAccount(_ provider: AccountLoginProvider) async throws { throw AuthorTestError.unexpected }
}
