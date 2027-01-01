import Agents
import ChatUI
import Foundation
import LangTools
import OpenAI
import XCTest
@testable import Chat

@MainActor
final class MessageServiceConversationTests: XCTestCase {
    private func makeService(
        networkClient: NetworkClientProtocol,
        keepsToolCallsInHistory: Bool = true
    ) throws -> MessageService {
        let suiteName = "MessageServiceConversationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(keepsToolCallsInHistory, forKey: "keepsToolCallsInHistory")
        return MessageService(networkClient: networkClient, toolSettings: ToolSettings(defaults: defaults))
    }

    func testOpposingRetentionSettingsRemainIsolatedAcrossServiceInstances() async throws {
        let retained = try makeService(
            networkClient: ToolEventNetworkStub(completesTool: true, responseBeforeFinish: "follow-up", finishError: nil),
            keepsToolCallsInHistory: true
        )
        let discarded = try makeService(
            networkClient: ToolEventNetworkStub(completesTool: true, responseBeforeFinish: "follow-up", finishError: nil),
            keepsToolCallsInHistory: false
        )
        var retainedStatuses: [ChatToolCall.Status] = []
        var discardedSnapshots: [Message] = []
        retained.messageUpdatedCallback = { message in
            retainedStatuses.append(contentsOf: message.toolCalls.map(\.status))
        }
        discarded.messageUpdatedCallback = { discardedSnapshots.append($0) }

        // Constructing and using the opposing instance must not alter this one.
        try await retained.send(message: "retain first")
        try await discarded.send(message: "discard")
        try await retained.send(message: "retain again")

        let retainedCalls = retained.messages.flatMap(\.toolCalls)
        XCTAssertEqual(retainedCalls.map(\.status), [.success, .success])
        XCTAssertEqual(retainedCalls.map(\.result), ["completed result", "completed result"])
        XCTAssertEqual(retainedStatuses, [.pending, .success, .pending, .success])
        XCTAssertTrue(discarded.messages.flatMap(\.toolCalls).isEmpty)
        XCTAssertFalse(discardedSnapshots.isEmpty)
        XCTAssertTrue(discardedSnapshots.allSatisfy { $0.toolCalls.isEmpty && $0.providerToolResults.isEmpty })
        XCTAssertEqual(discarded.messages.map(\.text), ["discard", "follow-up"])
    }

    func testSendsReuseConversationAndClearRotatesBeforeCleanup() async throws {
        let client = ConversationNetworkStub()
        let service = try makeService(networkClient: client)

        try await service.send(message: "first")
        try await service.send(message: "second")
        XCTAssertEqual(client.conversationIDs.count, 2)
        XCTAssertEqual(Set(client.conversationIDs).count, 1)
        let oldID = try XCTUnwrap(client.conversationIDs.first)

        service.clearMessages()
        try await service.send(message: "after clear")
        let newID = try XCTUnwrap(client.conversationIDs.last)
        XCTAssertNotEqual(newID, oldID)

        for _ in 0..<100 where client.endedConversationIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(client.endedConversationIDs, [oldID])
    }

    func testClearCancelsAndDrainsAllOldSendsBeforeEndingConversation() async throws {
        let client = DelayedConversationNetworkStub()
        let service = try makeService(networkClient: client)
        let firstOldSend = Task { try await service.send(message: "old-1") }
        let secondOldSend = Task { try await service.send(message: "old-2") }

        for _ in 0..<100 where client.delayedResponseCount < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.delayedResponseCount, 2)
        let oldID = try XCTUnwrap(client.conversationIDs.first)

        service.clearMessages()
        try await service.send(message: "fresh")
        XCTAssertEqual(service.messages.count, 2)

        for oldSend in [firstOldSend, secondOldSend] {
            do {
                try await oldSend.value
                XCTFail("Expected the old conversation send to be cancelled")
            } catch is CancellationError {
                // Expected.
            }
        }
        for _ in 0..<100 where client.endedConversationIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.endedConversationIDs, [oldID])
        XCTAssertEqual(client.terminationCountObservedAtEnd, 2)
        XCTAssertEqual(service.messages.map(\.text), ["fresh", "fresh-response"])
    }

    func testFailedFollowupPreservesCompletedToolEvents() async throws {
        let client = ToolEventNetworkStub(completesTool: true)
        let service = try makeService(networkClient: client)

        do {
            try await service.send(message: "use a tool")
            XCTFail("Expected the follow-up to fail")
        } catch is ToolFollowupError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let assistant = service.messages.first(where: { $0.isAssistant })
        XCTAssertEqual(assistant?.toolCalls.count, 1)
        XCTAssertEqual(assistant?.toolCalls.first?.status, .success)
        XCTAssertEqual(assistant?.toolCalls.first?.result, "completed result")
    }

    func testFailedFollowupMarksIncompleteToolCallFailed() async throws {
        let client = ToolEventNetworkStub(completesTool: false)
        let service = try makeService(networkClient: client)
        var persistedStatusSnapshots: [[ChatToolCall.Status]] = []
        service.messageUpdatedCallback = { message in
            let statuses = message.toolCalls.filter { $0.name == "test_tool" }.map(\.status)
            if !statuses.isEmpty { persistedStatusSnapshots.append(statuses) }
        }

        do {
            try await service.send(message: "use a tool")
            XCTFail("Expected the follow-up to fail")
        } catch is ToolFollowupError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let call = service.messages.first(where: { $0.isAssistant })?.toolCalls.first
        XCTAssertEqual(call?.status, .failure)
        XCTAssertEqual(call?.result, "The tool follow-up failed.")
        XCTAssertEqual(persistedStatusSnapshots, [[.pending], [.failure]])
    }

    func testSuccessfulStreamMarksIncompleteToolCallFailed() async throws {
        let client = ToolEventNetworkStub(completesTool: false, finishError: nil)
        let service = try makeService(networkClient: client)
        var persistedStatusSnapshots: [[ChatToolCall.Status]] = []
        service.messageUpdatedCallback = { message in
            let statuses = message.toolCalls.filter { $0.name == "test_tool" }.map(\.status)
            if !statuses.isEmpty { persistedStatusSnapshots.append(statuses) }
        }

        try await service.send(message: "use a tool")

        let call = service.messages.first(where: { $0.isAssistant })?.toolCalls.first
        XCTAssertEqual(call?.status, .failure)
        XCTAssertEqual(call?.result, "Tool call ended without a completion result.")
        XCTAssertEqual(persistedStatusSnapshots, [[.pending], [.failure]])
    }

    func testCompletionWithoutResultPreservesItsImmediateFailureOnEarlierSplitMessage() async throws {
        let client = ToolEventNetworkStub(
            completesTool: false,
            emitsCompletionWithoutResult: true,
            responseBeforeFinish: "partial follow-up"
        )
        let service = try makeService(networkClient: client)

        do {
            try await service.send(message: "use a tool")
            XCTFail("Expected the follow-up to fail")
        } catch is ToolFollowupError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let call = service.messages.flatMap(\.toolCalls).first
        XCTAssertEqual(call?.status, .failure)
        XCTAssertEqual(call?.result, "Tool call ended without a completion result.")
        XCTAssertTrue(service.messages.contains(where: { $0.text == "partial follow-up" }))
    }

    func testConcurrentSendsRouteToolEventsToSeparateMessages() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let first = Task { try await service.send(message: "first") }
        let second = Task { try await service.send(message: "second") }

        for _ in 0..<100 where client.registeredRequestCount < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.registeredRequestCount, 2)

        client.emitToolEvents(for: "second", toolName: "second_tool", result: "second result")
        client.emitToolEvents(for: "first", toolName: "first_tool", result: "first result")
        client.finishRequest(for: "second", response: "second response")
        client.finishRequest(for: "first", response: "first response")

        try await first.value
        try await second.value

        let toolMessages = service.messages.filter { !$0.toolCalls.isEmpty }
        XCTAssertEqual(toolMessages.count, 2)
        XCTAssertTrue(toolMessages.allSatisfy { $0.toolCalls.count == 1 })
        XCTAssertEqual(Set(toolMessages.compactMap { $0.toolCalls.first?.name }), ["first_tool", "second_tool"])
        XCTAssertEqual(Set(toolMessages.compactMap { $0.toolCalls.first?.result }), ["first result", "second result"])
        assertToolMessage(before: "first response", hasName: "first_tool", result: "first result", in: service.messages)
        assertToolMessage(before: "second response", hasName: "second_tool", result: "second result", in: service.messages)
    }

    func testOrphanCompletionDoesNotAttachToAnotherConcurrentSendsToolAnchor() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let first = Task { try await service.send(message: "first orphan") }
        let second = Task { try await service.send(message: "second tool") }

        for _ in 0..<100 where client.registeredRequestCount < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "first orphan", toolName: "removed_tool", selectionID: "first-id")
        for _ in 0..<100 where !service.messages.flatMap(\.toolCalls).contains(where: { $0.name == "removed_tool" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let removedAnchorID = try XCTUnwrap(
            service.messages.first(where: { $0.toolCalls.contains(where: { $0.name == "removed_tool" }) })?.uuid
        )
        service.messages.removeAll(where: { $0.uuid == removedAnchorID })

        client.yieldResponse("first ", for: "first orphan")
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "first " }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let firstTextID = try XCTUnwrap(service.messages.first(where: { $0.text == "first " })?.uuid)

        client.emitToolCalled(for: "second tool", toolName: "other_tool", selectionID: "second-id")
        for _ in 0..<100 where !service.messages.flatMap(\.toolCalls).contains(where: { $0.name == "other_tool" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let otherAnchorID = try XCTUnwrap(
            service.messages.first(where: { $0.toolCalls.contains(where: { $0.name == "other_tool" }) })?.uuid
        )

        client.emitToolCompleted(
            for: "first orphan",
            result: "orphan result",
            selectionID: "first-id"
        )
        for _ in 0..<100 where !service.messages.flatMap(\.toolCalls).contains(where: { $0.result == "orphan result" }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(
            service.messages.first(where: { $0.uuid == otherAnchorID })?.toolCalls.map(\.name),
            ["other_tool"]
        )
        let orphanAnchor = try XCTUnwrap(
            service.messages.first(where: { $0.toolCalls.contains(where: { $0.result == "orphan result" }) })
        )
        XCTAssertNotEqual(orphanAnchor.uuid, otherAnchorID)
        XCTAssertNotEqual(orphanAnchor.uuid, firstTextID)

        client.yieldResponse("continued", for: "first orphan")
        client.emitToolCompleted(for: "second tool", result: "other result", selectionID: "second-id")
        client.finishRequest(for: "first orphan")
        client.finishRequest(for: "second tool")
        try await first.value
        try await second.value

        XCTAssertEqual(service.messages.first(where: { $0.uuid == firstTextID })?.text, "first continued")
    }

    func testToolStartIsVisibleBeforeAnyResponseChunk() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "pending") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "pending", toolName: "slow_tool")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }

        let call = try XCTUnwrap(service.messages.flatMap(\.toolCalls).first)
        XCTAssertEqual(call.name, "slow_tool")
        XCTAssertEqual(call.status, .pending)
        XCTAssertNil(call.result)
        XCTAssertEqual(service.bufferedEventCountForTesting, 0)

        client.finishRequest(for: "pending")
        try await send.value
    }

    func testToolCompletionUpdatesVisibleCallBeforeAnyResponseChunk() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "success") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "success", toolName: "slow_tool")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .pending {
            try await Task.sleep(for: .milliseconds(5))
        }
        let callID = try XCTUnwrap(service.messages.flatMap(\.toolCalls).first?.id)

        client.emitToolCompleted(for: "success", result: "done")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }

        let call = try XCTUnwrap(service.messages.flatMap(\.toolCalls).first)
        XCTAssertEqual(call.id, callID)
        XCTAssertEqual(call.result, "done")
        XCTAssertEqual(service.bufferedEventCountForTesting, 0)

        client.finishRequest(for: "success")
        try await send.value
    }

    func testToolFailureUpdatesVisibleCallBeforeAnyResponseChunk() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "failure") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "failure", toolName: "fragile_tool")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .pending {
            try await Task.sleep(for: .milliseconds(5))
        }
        let callID = try XCTUnwrap(service.messages.flatMap(\.toolCalls).first?.id)

        client.emitToolCompleted(for: "failure", result: "boom", isError: true)
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .failure {
            try await Task.sleep(for: .milliseconds(5))
        }

        let call = try XCTUnwrap(service.messages.flatMap(\.toolCalls).first)
        XCTAssertEqual(call.id, callID)
        XCTAssertEqual(call.result, "boom")
        XCTAssertEqual(service.bufferedEventCountForTesting, 0)

        client.finishRequest(for: "failure")
        try await send.value
    }

    func testToolCompletionUpdatesOriginalCardAfterResponseAnchorChanges() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "interleaved") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "interleaved", toolName: "slow_tool", selectionID: "provider-call")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }

        let originalAnchor = try XCTUnwrap(service.messages.first(where: { !$0.toolCalls.isEmpty }))
        let originalAnchorID = originalAnchor.uuid
        let originalCall = try XCTUnwrap(originalAnchor.toolCalls.first)
        let originalCallID = originalCall.id
        XCTAssertEqual(originalCall.status, .pending)
        XCTAssertNil(originalCall.result)

        client.yieldResponse("parent output", for: "interleaved")
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "parent output" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let parentOutputIndex = try XCTUnwrap(service.messages.firstIndex(where: { $0.text == "parent output" }))

        client.emitToolCompleted(for: "interleaved", result: "tool result", selectionID: "provider-call")
        client.finishRequest(for: "interleaved")
        try await send.value

        let calls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual((try calls.conversationElement(at: 0)).id, originalCallID)
        XCTAssertEqual((try calls.conversationElement(at: 0)).status, .success)
        XCTAssertEqual((try calls.conversationElement(at: 0)).result, "tool result")

        let finalAnchorIndex = try XCTUnwrap(service.messages.firstIndex(where: { $0.uuid == originalAnchorID }))
        XCTAssertEqual(service.messages[finalAnchorIndex].uuid, originalAnchorID)
        XCTAssertLessThan(finalAnchorIndex, parentOutputIndex)
    }

    func testEarlierToolCompletionDoesNotSplitNewerStreamedTextAnchor() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "completion between chunks") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(
            for: "completion between chunks",
            toolName: "slow_tool",
            selectionID: "provider-call"
        )
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }

        client.yieldResponse("first ", for: "completion between chunks")
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "first " }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let textAnchorID = try XCTUnwrap(
            service.messages.first(where: { $0.text == "first " })?.uuid
        )

        client.emitToolCompleted(
            for: "completion between chunks",
            result: "tool result",
            selectionID: "provider-call"
        )
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }

        client.yieldResponse("second", for: "completion between chunks")
        client.finishRequest(for: "completion between chunks")
        try await send.value

        let textMessages = service.messages.filter { $0.isAssistant && $0.isStringContent }
        XCTAssertEqual(textMessages.count, 1)
        XCTAssertEqual(textMessages.first?.uuid, textAnchorID)
        XCTAssertEqual(textMessages.first?.text, "first second")
    }

    func testIDLessToolCompletionsUpdateOriginalCardsInFIFOOrderAfterResponseAnchorChanges() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "id-less interleaved") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitIDLessToolCalled(for: "id-less interleaved", toolName: "first_tool")
        client.emitIDLessToolCalled(for: "id-less interleaved", toolName: "second_tool")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }

        let originalAnchor = try XCTUnwrap(service.messages.first(where: { !$0.toolCalls.isEmpty }))
        let originalAnchorID = originalAnchor.uuid
        let originalCalls = originalAnchor.toolCalls
        XCTAssertEqual(originalCalls.count, 2)
        XCTAssertEqual(originalCalls.map(\.status), [.pending, .pending])

        client.yieldResponse("parent output", for: "id-less interleaved")
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "parent output" }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        client.emitToolCompleted(for: "id-less interleaved", result: "first result", selectionID: "")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCompleted(for: "id-less interleaved", result: "second result", selectionID: "")
        client.finishRequest(for: "id-less interleaved")
        try await send.value

        let completedCalls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual(completedCalls.map(\.id), originalCalls.map(\.id))
        XCTAssertEqual(completedCalls.map(\.name), ["first_tool", "second_tool"])
        XCTAssertEqual(completedCalls.map(\.status), [.success, .success])
        XCTAssertEqual(completedCalls.map(\.result), ["first result", "second result"])
        XCTAssertEqual(
            service.messages.first(where: { !$0.toolCalls.isEmpty })?.uuid,
            originalAnchorID
        )
    }

    func testCompletionWithoutResultImmediatelyFailsEarliestPendingCallWithoutSplittingText() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let request = "missing completion result"
        let send = Task { try await service.send(message: request) }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: request, toolName: "first_tool", selectionID: "first")
        client.emitIDLessToolCalled(for: request, toolName: "second_tool")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }

        client.yieldResponse("first ", for: request)
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "first " }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let textAnchorID = try XCTUnwrap(service.messages.first(where: { $0.text == "first " })?.uuid)

        client.emitToolCompletedWithoutResult(for: request)
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .failure {
            try await Task.sleep(for: .milliseconds(5))
        }

        var calls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual((try calls.conversationElement(at: 0)).status, .failure)
        XCTAssertEqual((try calls.conversationElement(at: 0)).result, "Tool call ended without a completion result.")
        XCTAssertEqual((try calls.conversationElement(at: 1)).status, .pending)
        XCTAssertNil((try calls.conversationElement(at: 1)).result)

        client.emitToolCompleted(for: request, result: "second result", selectionID: "")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).dropFirst().first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.yieldResponse("second", for: request)
        client.finishRequest(for: request)
        try await send.value

        calls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual((try calls.conversationElement(at: 1)).status, .success)
        XCTAssertEqual((try calls.conversationElement(at: 1)).result, "second result")
        let textMessages = service.messages.filter { $0.isAssistant && $0.isStringContent }
        XCTAssertEqual(textMessages.count, 1)
        XCTAssertEqual(textMessages.first?.uuid, textAnchorID)
        XCTAssertEqual(textMessages.first?.text, "first second")
    }

    func testEmptyCompletionsPreferIDLessCallsThenMatchIdentifiedCallsInFIFOOrder() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let request = "empty completion mixed queue"
        let send = Task { try await service.send(message: request) }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: request, toolName: "first_identified", selectionID: "first")
        client.emitIDLessToolCalled(for: request, toolName: "id_less")
        client.emitToolCalled(for: request, toolName: "second_identified", selectionID: "second")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }

        client.emitToolCompleted(for: request, result: "id-less result", selectionID: "")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).dropFirst().first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }
        var calls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual(calls.map(\.status), [.pending, .success, .pending])
        XCTAssertEqual((try calls.conversationElement(at: 1)).result, "id-less result")

        client.emitToolCompleted(for: request, result: "first result", selectionID: "")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCompleted(for: request, result: "second result", selectionID: "")
        client.finishRequest(for: request)
        try await send.value

        calls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual(calls.map(\.status), [.success, .success, .success])
        XCTAssertEqual(calls.map(\.result), ["first result", "id-less result", "second result"])
    }

    func testUnmatchedIdentifiedCompletionDoesNotConsumeIDLessPendingCall() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "mixed selection ids") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitIDLessToolCalled(for: "mixed selection ids", toolName: "id_less_tool")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let idLessCallID = try XCTUnwrap(service.messages.flatMap(\.toolCalls).first?.id)

        client.emitToolCompleted(
            for: "mixed selection ids",
            result: "identified orphan",
            selectionID: "unknown-id"
        )
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }

        var calls = service.messages.flatMap(\.toolCalls)
        let idLessCall = try XCTUnwrap(calls.first(where: { $0.id == idLessCallID }))
        XCTAssertEqual(idLessCall.status, .pending)
        XCTAssertNil(idLessCall.result)
        XCTAssertEqual(calls.first(where: { $0.id != idLessCallID })?.result, "identified orphan")

        client.emitToolCompleted(for: "mixed selection ids", result: "id-less result", selectionID: "")
        client.finishRequest(for: "mixed selection ids")
        try await send.value

        calls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual(calls.first(where: { $0.id == idLessCallID })?.status, .success)
        XCTAssertEqual(calls.first(where: { $0.id == idLessCallID })?.result, "id-less result")
        let unknownCompletion = calls.first(where: { $0.id != idLessCallID })
        XCTAssertEqual(unknownCompletion?.name, "tool")
        XCTAssertNil(unknownCompletion?.arguments)
        XCTAssertEqual(unknownCompletion?.result, "identified orphan")
    }

    func testBackToBackToolCallbacksPublishPendingBeforeSuccess() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        var observedStatuses: [ChatToolCall.Status] = []
        service.messageUpdatedCallback = { message in
            if let call = message.toolCalls.first(where: { $0.name == "immediate_tool" }) {
                observedStatuses.append(call.status)
            }
        }
        let send = Task { try await service.send(message: "back-to-back") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolEvents(
            for: "back-to-back",
            toolName: "immediate_tool",
            result: "immediate result"
        )
        client.finishRequest(for: "back-to-back")
        try await send.value

        XCTAssertEqual(observedStatuses, [.pending, .success])
        let call = try XCTUnwrap(service.messages.flatMap(\.toolCalls).first)
        XCTAssertEqual(call.status, .success)
        XCTAssertEqual(call.result, "immediate result")
    }

    func testUnresolvableTrackedCompletionDoesNotConsumeAnotherPendingCall() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "missing tracked call") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(
            for: "missing tracked call",
            toolName: "removed_tool",
            arguments: #"{"removed":true}"#,
            selectionID: "tracked"
        )
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let originalAnchorID = try XCTUnwrap(service.messages.first(where: { !$0.toolCalls.isEmpty })?.uuid)

        client.yieldResponse("parent output", for: "missing tracked call")
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "parent output" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "missing tracked call", toolName: "remaining_tool", selectionID: "tracked")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let remainingCallID = try XCTUnwrap(
            service.messages.first(where: { $0.text == "parent output" })?.toolCalls.first?.id
        )
        service.messages.removeAll(where: { $0.uuid == originalAnchorID })

        client.emitToolCompleted(for: "missing tracked call", result: "orphan result", selectionID: "tracked")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let remainingPendingCall = try XCTUnwrap(
            service.messages.flatMap(\.toolCalls).first(where: { $0.id == remainingCallID })
        )
        XCTAssertEqual(remainingPendingCall.status, .pending)
        XCTAssertNil(remainingPendingCall.result)

        client.emitToolCompleted(for: "missing tracked call", result: "remaining result", selectionID: "tracked")
        client.finishRequest(for: "missing tracked call")
        try await send.value

        let calls = try XCTUnwrap(
            service.messages.first(where: { $0.text == "parent output" })?.toolCalls
        )
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.first(where: { $0.id == remainingCallID })?.status, .success)
        XCTAssertEqual(calls.first(where: { $0.id == remainingCallID })?.result, "remaining result")
        let orphanCall = calls.first(where: { $0.id != remainingCallID })
        XCTAssertEqual(orphanCall?.name, "removed_tool")
        XCTAssertEqual(orphanCall?.arguments, #"{"removed":true}"#)
        XCTAssertEqual(orphanCall?.status, .success)
        XCTAssertEqual(orphanCall?.result, "orphan result")
        XCTAssertEqual(service.messages.filter { !$0.toolCalls.isEmpty }.count, 1)
    }

    func testRemovedOnlyToolAnchorPlacesOrphanBeforeLiveTextWithoutSplittingStream() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let request = "removed only anchor"
        let send = Task { try await service.send(message: request) }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(
            for: request,
            toolName: "removed_tool",
            arguments: #"{"removed":true}"#,
            selectionID: "tracked"
        )
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let removedAnchorID = try XCTUnwrap(service.messages.first(where: { !$0.toolCalls.isEmpty })?.uuid)

        client.yieldResponse("first ", for: request)
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "first " }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let textAnchorID = try XCTUnwrap(service.messages.first(where: { $0.text == "first " })?.uuid)
        service.messages.removeAll(where: { $0.uuid == removedAnchorID })

        client.emitToolCompleted(for: request, result: "orphan result", selectionID: "tracked")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.yieldResponse("second", for: request)
        client.finishRequest(for: request)
        try await send.value

        let orphanIndex = try XCTUnwrap(service.messages.firstIndex(where: { !$0.toolCalls.isEmpty }))
        let textIndex = try XCTUnwrap(service.messages.firstIndex(where: { $0.uuid == textAnchorID }))
        XCTAssertLessThan(orphanIndex, textIndex)
        XCTAssertEqual(service.messages[orphanIndex].toolCalls.first?.name, "removed_tool")
        XCTAssertEqual(service.messages[orphanIndex].toolCalls.first?.arguments, #"{"removed":true}"#)
        XCTAssertEqual(service.messages[orphanIndex].toolCalls.first?.result, "orphan result")
        XCTAssertEqual(service.messages[textIndex].text, "first second")
        XCTAssertTrue(service.messages[textIndex].toolCalls.isEmpty)
    }

    func testRepeatedProviderSelectionIDsCompleteCallsInFIFOOrder() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "repeated") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "repeated", toolName: "first_tool", selectionID: "ollama")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "repeated", toolName: "second_tool", selectionID: "ollama")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }

        let originalCalls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual(originalCalls.count, 2)
        XCTAssertNotEqual((try originalCalls.conversationElement(at: 0)).id, (try originalCalls.conversationElement(at: 1)).id)

        client.emitToolCompleted(for: "repeated", result: "first result", selectionID: "ollama")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCompleted(for: "repeated", result: "second result", selectionID: "ollama")
        client.finishRequest(for: "repeated")
        try await send.value

        let completedCalls = service.messages.flatMap(\.toolCalls)
        XCTAssertEqual(completedCalls.count, 2)
        XCTAssertEqual(completedCalls.map(\.id), originalCalls.map(\.id))
        XCTAssertEqual(completedCalls.map(\.name), ["first_tool", "second_tool"])
        XCTAssertEqual(completedCalls.map(\.status), [.success, .success])
        XCTAssertEqual(completedCalls.map(\.result), ["first result", "second result"])
    }

    func testResponseObservedBeforeToolCallbackIsAppliedFirst() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let requestRegistered = expectation(description: "request registered")
        let responseUpdateDelivered = expectation(description: "response update delivered")
        let releaseResponse = AsyncTestGate()
        var snapshots: [(text: String?, toolCallCount: Int)] = []

        client.requestRegistered = { message in
            guard message == "response before tool" else { return }
            requestRegistered.fulfill()
        }
        service.messageUpdatedCallback = { message in
            guard message.isAssistant else { return }
            snapshots.append((message.text, message.toolCalls.count))
        }
        service.responseChunkPreApplyHook = {
            responseUpdateDelivered.fulfill()
            await releaseResponse.wait()
        }

        let send = Task { try await service.send(message: "response before tool") }
        await fulfillment(of: [requestRegistered], timeout: 1)
        client.yieldResponse("response text", for: "response before tool")
        await fulfillment(of: [responseUpdateDelivered], timeout: 1)

        client.emitToolCalled(
            for: "response before tool",
            toolName: "later_tool",
            selectionID: "later-call"
        )
        client.emitToolCompleted(
            for: "response before tool",
            result: "tool result",
            selectionID: "later-call"
        )
        await releaseResponse.open()
        service.responseChunkPreApplyHook = nil
        client.finishRequest(for: "response before tool")
        try await send.value

        let responseSnapshotIndex = try XCTUnwrap(
            snapshots.firstIndex(where: { $0.text == "response text" && $0.toolCallCount == 0 })
        )
        let toolSnapshotIndex = try XCTUnwrap(
            snapshots.firstIndex(where: { $0.toolCallCount > 0 })
        )
        XCTAssertLessThan(responseSnapshotIndex, toolSnapshotIndex)
        XCTAssertEqual(service.messages.filter(\.isAssistant).count, 1)
        XCTAssertEqual(service.messages.first(where: \.isAssistant)?.text, "response text")
        XCTAssertEqual(service.messages.flatMap(\.toolCalls).first?.status, .success)
        XCTAssertEqual(service.bufferedEventCountForTesting, 0)
    }

    func testToolActivityPrecedesCombinedStreamedParentOutput() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        let send = Task { try await service.send(message: "ordered") }

        for _ in 0..<100 where client.registeredRequestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCalled(for: "ordered", toolName: "ordered_tool")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.emitToolCompleted(for: "ordered", result: "tool result")
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).first?.status != .success {
            try await Task.sleep(for: .milliseconds(5))
        }

        client.yieldResponse("parent ", for: "ordered")
        client.yieldResponse("output", for: "ordered")
        client.finishRequest(for: "ordered")
        try await send.value

        let toolMessageIndices = service.messages.indices.filter { !service.messages[$0].toolCalls.isEmpty }
        let parentIndices = service.messages.indices.filter { service.messages[$0].text == "parent output" }
        XCTAssertEqual(toolMessageIndices.count, 1)
        XCTAssertEqual(parentIndices.count, 1)
        XCTAssertLessThan(try XCTUnwrap(toolMessageIndices.first), try XCTUnwrap(parentIndices.first))
        XCTAssertEqual(service.messages.flatMap(\.toolCalls).map(\.name), ["ordered_tool"])
    }

    private func assertToolMessage(before response: String, hasName name: String, result: String, in messages: [Message], file: StaticString = #filePath, line: UInt = #line) {
        guard let responseIndex = messages.firstIndex(where: { $0.text == response }) else {
            XCTFail("Missing response \(response)", file: file, line: line)
            return
        }
        guard let toolIndex = messages.firstIndex(where: { message in
            message.toolCalls.contains { $0.name == name && $0.result == result }
        }) else {
            XCTFail("Missing tool call \(name)", file: file, line: line)
            return
        }
        XCTAssertLessThan(toolIndex, responseIndex, file: file, line: line)
    }

    func testOverlappingSendsKeepToolCallbacksAttachedToTheirRequestAndDiscardLateCallbacks() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)

        let firstSend = Task { try await service.send(message: "first") }
        for _ in 0..<100 where client.requestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let secondSend = Task { try await service.send(message: "second") }
        for _ in 0..<100 where client.requestCount < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.requestCount, 2)

        try client.yield("first-preamble", request: 0)
        try client.yield("second-preamble", request: 1)
        for _ in 0..<100 where service.messages.filter(\.isAssistant).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }

        try client.emitToolLifecycle(request: 0, name: "first_tool", result: "first-result")
        try client.emitToolLifecycle(request: 1, name: "second_tool", result: "second-result")
        for _ in 0..<100 where service.messages.filter({ !$0.toolCalls.isEmpty }).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try client.finish(request: 1)
        try client.finish(request: 0)
        try await firstSend.value
        try await secondSend.value

        let firstUserID = try XCTUnwrap(service.messages.first(where: { $0.isUser && $0.text == "first" })?.uuid)
        let secondUserID = try XCTUnwrap(service.messages.first(where: { $0.isUser && $0.text == "second" })?.uuid)
        XCTAssertEqual(service.messages.first(where: { $0.text == "first-preamble" })?.responseToMessageID, firstUserID)
        XCTAssertEqual(service.messages.first(where: { $0.text == "second-preamble" })?.responseToMessageID, secondUserID)
        let cardMessages = service.messages.filter { !$0.toolCalls.isEmpty }
        XCTAssertEqual(cardMessages.count, 2)
        XCTAssertEqual(cardMessages.flatMap(\.toolCalls).map(\.name).sorted(), ["first_tool", "second_tool"])
        for message in cardMessages {
            XCTAssertEqual(message.toolCalls.count, 1)
            let call = (try message.toolCalls.conversationElement(at: 0))
            let isFirstRequest = call.name == "first_tool"
            XCTAssertEqual(call.result, isFirstRequest ? "first-result" : "second-result")
            XCTAssertEqual(message.text, isFirstRequest ? "first-preamble" : "second-preamble")
            XCTAssertEqual(message.responseToMessageID, isFirstRequest ? firstUserID : secondUserID)
        }

        XCTAssertEqual(service.bufferedEventCountForTesting, 0)
        try client.emitToolLifecycle(request: 0, name: "late_tool", result: "late-result")
        XCTAssertEqual(
            service.bufferedEventCountForTesting,
            0,
            "A completed send must reject callbacks instead of retaining them in its event buffer"
        )
    }

    func testClearingToolHistoryNotifiesPersistenceForAnchorMessage() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client, keepsToolCallsInHistory: false)
        var persistedToolCallNames: [UUID: [String]] = [:]
        var persistedProviderResults: [UUID: [String: String]] = [:]
        service.messageUpdatedCallback = { message in
            persistedToolCallNames[message.uuid] = message.toolCalls.map(\.name)
            persistedProviderResults[message.uuid] = message.providerToolResults
        }

        let send = Task { try await service.send(message: "history") }
        for _ in 0..<100 where client.requestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.requestCount, 1)

        try client.yield("preamble", request: 0)
        for _ in 0..<100 where service.messages.first(where: \.isAssistant) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let anchor = try XCTUnwrap(service.messages.first(where: \.isAssistant))
        anchor.providerToolResults = ["history_tool-id": "raw-result"]

        try client.emitToolLifecycle(request: 0, name: "history_tool", result: "visible-result")
        for _ in 0..<100 where anchor.toolCalls.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(anchor.toolCalls.map(\.name), ["history_tool"], "Sanitizing persistence must not hide the live card")
        XCTAssertEqual(persistedToolCallNames[anchor.uuid], [])
        XCTAssertEqual(anchor.providerToolResults, [:])
        XCTAssertEqual(persistedProviderResults[anchor.uuid], [:])

        try client.yield("follow-up", request: 0)
        try client.finish(request: 0)
        try await send.value

        XCTAssertEqual(anchor.toolCalls, [])
        XCTAssertEqual(anchor.providerToolResults, [:])
        XCTAssertEqual(persistedToolCallNames[anchor.uuid], [])
        XCTAssertEqual(persistedProviderResults[anchor.uuid], [:])
    }

    func testHistoryDisabledClearsToolCardsWhenStreamFinishesWithoutFollowUp() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client, keepsToolCallsInHistory: false)
        let send = Task { try await service.send(message: "no follow-up") }
        for _ in 0..<100 where client.requestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }

        try client.yield("preamble", request: 0)
        for _ in 0..<100 where service.messages.first(where: \.isAssistant) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let anchor = try XCTUnwrap(service.messages.first(where: \.isAssistant))
        try client.emitToolLifecycle(request: 0, name: "private_tool", result: "private-result")
        try client.finish(request: 0)
        try await send.value

        XCTAssertEqual(anchor.text, "preamble")
        XCTAssertTrue(anchor.toolCalls.isEmpty)
        XCTAssertTrue(anchor.providerToolResults.isEmpty)
    }

    func testHistoryDisabledKeepsCardsLiveUntilTerminalSend() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client, keepsToolCallsInHistory: false)
        let send = Task { try await service.send(message: "empty follow-up") }
        for _ in 0..<100 where client.requestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }

        try client.emitToolLifecycle(request: 0, name: "private_tool", result: "private-result")
        for _ in 0..<100 where service.messages.first(where: { !$0.toolCalls.isEmpty }) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let anchor = try XCTUnwrap(service.messages.first(where: { !$0.toolCalls.isEmpty }))
        XCTAssertEqual(anchor.toolCalls.map(\.name), ["private_tool"])
        XCTAssertTrue(anchor.providerToolResults.isEmpty)

        try client.finish(request: 0)
        try await send.value

        XCTAssertTrue(anchor.toolCalls.isEmpty)
        XCTAssertTrue(anchor.providerToolResults.isEmpty)
        XCTAssertEqual(service.messages.map(\.role), [.user])
        XCTAssertEqual(service.messages.map(\.text), ["empty follow-up"])
    }

    func testHistoryDisabledClearsLiveCardsWhenStreamThrows() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client, keepsToolCallsInHistory: false)
        let send = Task { try await service.send(message: "error") }
        for _ in 0..<100 where client.requestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }

        try client.emitToolLifecycle(request: 0, name: "private_tool", result: "private-result")
        for _ in 0..<100 where service.messages.first(where: { !$0.toolCalls.isEmpty }) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let anchor = try XCTUnwrap(service.messages.first(where: { !$0.toolCalls.isEmpty }))
        XCTAssertEqual(anchor.toolCalls.map(\.name), ["private_tool"])

        try client.fail(request: 0)
        do {
            try await send.value
            XCTFail("Expected stream failure")
        } catch OverlappingStubError.failed {
            // Expected.
        }

        XCTAssertTrue(anchor.toolCalls.isEmpty)
        XCTAssertTrue(anchor.providerToolResults.isEmpty)
    }

    func testHistoryDisabledOverlappingSendSnapshotExcludesLiveToolCards() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client, keepsToolCallsInHistory: false)
        let firstSend = Task { try await service.send(message: "first") }
        for _ in 0..<100 where client.requestCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }

        try client.emitToolLifecycle(request: 0, name: "private_tool", result: "private-result")
        for _ in 0..<100 where service.messages.first(where: { !$0.toolCalls.isEmpty }) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let liveAnchor = try XCTUnwrap(service.messages.first(where: { !$0.toolCalls.isEmpty }))
        service.messages.append(
            .contentCards(
                ContentCardsContent(
                    cardType: "test-cards",
                    message: "cards summary",
                    cardsJSON: "[]",
                    cardCount: 0
                )
            )
        )

        let secondSend = Task { try await service.send(message: "second") }
        for _ in 0..<100 where client.requestCount < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(liveAnchor.toolCalls.map(\.name), ["private_tool"], "Taking a request snapshot must not hide the live card")
        XCTAssertTrue(try client.toolCallNamesSent(request: 1).isEmpty)
        XCTAssertTrue(try client.providerToolResultsSent(request: 1).isEmpty)
        XCTAssertEqual(try client.messageRolesSent(request: 1), [.system, .user, .assistant, .user])
        XCTAssertEqual(
            Array(try client.messageTextsSent(request: 1).suffix(3)),
            ["first", "cards summary", "second"],
            "The empty tool anchor must be omitted while content-card messages remain in the request"
        )
        guard case .contentCards = (try client.messageContentTypesSent(request: 1).conversationElement(at: 2)) else {
            return XCTFail("Expected the content-card message to retain its semantic content type")
        }

        try client.finish(request: 1)
        try client.finish(request: 0)
        try await secondSend.value
        try await firstSend.value
        XCTAssertTrue(liveAnchor.toolCalls.isEmpty)
    }

    func testOperationAppendsUserSynchronouslyAndEstablishesAtStreamCreation() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)

        let operation = service.sendOperation(message: "prompt", stream: true)
        XCTAssertEqual(service.messages.map(\.text), ["prompt"])
        XCTAssertEqual(service.messages.first?.uuid, operation.messageID)

        try await operation.waitUntilEstablished()
        XCTAssertEqual(client.requestCount, 1)
        try client.finish(request: 0)
        try await operation.waitForCompletion()
    }

    func testStreamCreationFailureFailsEstablishmentAndRetainsPrompt() async throws {
        let client = LegacyNetworkStub(failsStreamCreation: true)
        let service = try makeService(networkClient: client)
        let operation = service.sendOperation(message: "cannot establish", stream: true)

        do {
            try await operation.waitUntilEstablished()
            XCTFail("Expected establishment failure")
        } catch OverlappingStubError.failed {
            // Expected.
        }
        do {
            try await operation.waitForCompletion()
            XCTFail("Expected operation failure")
        } catch OverlappingStubError.failed {
            // Expected.
        }

        XCTAssertEqual(client.streamRequestCount, 1)
        XCTAssertEqual(service.messages.map(\.text), ["cannot establish"])
        XCTAssertEqual(
            service.messages.first?.sendFailure?.message,
            OverlappingStubError.failed.localizedDescription
        )
    }

    func testPreEstablishmentCancellationDoesNotCreateStreamOrFailure() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)
        let operation = service.sendOperation(message: "cancel before establishment", stream: true)

        operation.cancel()

        do {
            try await operation.waitUntilEstablished()
            XCTFail("Expected establishment cancellation")
        } catch is CancellationError {
            // Expected.
        }
        do {
            try await operation.waitForCompletion()
            XCTFail("Expected operation cancellation")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(client.requestCount, 0)
        XCTAssertEqual(service.messages.map(\.text), ["cancel before establishment"])
        XCTAssertNil(service.messages.first?.sendFailure)
    }

    func testCancellationPersistsPendingToolCallFailureOnce() async throws {
        let client = ControlledToolEventNetworkStub()
        let service = try makeService(networkClient: client)
        var persistedStatusSnapshots: [[ChatToolCall.Status]] = []
        service.messageUpdatedCallback = { message in
            let statuses = message.toolCalls.filter { $0.name == "pending_tool" }.map(\.status)
            if !statuses.isEmpty { persistedStatusSnapshots.append(statuses) }
        }
        let operation = service.sendOperation(message: "cancel pending tool", stream: true)

        try await operation.waitUntilEstablished()
        client.emitToolCalled(
            for: "cancel pending tool",
            toolName: "pending_tool",
            selectionID: "pending"
        )
        for _ in 0..<100 where service.messages.flatMap(\.toolCalls).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }

        operation.cancel()
        do {
            try await operation.waitForCompletion()
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(service.messages.flatMap(\.toolCalls).first?.status, .failure)
        XCTAssertEqual(persistedStatusSnapshots, [[.pending], [.failure]])
    }

    func testOperationCancellationIsScopedAndPreservesPartialWithoutFailure() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)
        let first = service.sendOperation(message: "first", stream: true)
        let second = service.sendOperation(message: "second", stream: true)

        try await first.waitUntilEstablished()
        try await second.waitUntilEstablished()
        try client.yield("first partial", request: 0)
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "first partial" }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        first.cancel()
        try client.yield("second response", request: 1)
        try client.finish(request: 1)

        do {
            try await first.waitForCompletion()
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        try await second.waitForCompletion()

        let firstUser = try XCTUnwrap(service.messages.first(where: { $0.uuid == first.messageID }))
        XCTAssertNil(firstUser.sendFailure)
        XCTAssertFalse(firstUser.wasResponseStopped, "Programmatic cancellation must not be labeled a user stop")
        XCTAssertTrue(service.messages.contains(where: { $0.text == "first partial" }))
        XCTAssertTrue(service.messages.contains(where: { $0.text == "second response" }))
    }

    func testUserStopMarksOriginalPromptAndPreservesPartialResponseWithoutProviderToken() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)
        let operation = service.sendOperation(message: "stop this response", stream: true)
        let messageID = try XCTUnwrap(operation.messageID)

        try await operation.waitUntilEstablished()
        try client.yield("unfinished answer", request: 0)
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "unfinished answer" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        service.markResponseStopped(messageID: messageID)
        operation.cancel()
        do {
            try await operation.waitForCompletion()
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }

        let user = try XCTUnwrap(service.messages.first(where: { $0.uuid == messageID }))
        XCTAssertTrue(user.wasResponseStopped)
        XCTAssertNil(user.sendFailure)
        XCTAssertTrue(service.messages.contains(where: { $0.text == "unfinished answer" }))
        let decoded = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(user))
        XCTAssertTrue(decoded.wasResponseStopped)
        let partial = try XCTUnwrap(service.messages.first(where: { $0.text == "unfinished answer" }))
        XCTAssertEqual(partial.responseToMessageID, messageID)
        let decodedPartial = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(partial))
        XCTAssertEqual(decodedPartial.responseToMessageID, messageID)

        let next = service.sendOperation(message: "next prompt", stream: true)
        try await next.waitUntilEstablished()
        XCTAssertEqual(
            try client.messageTextsSent(request: 1),
            [service.systemMessage(), "stop this response", "unfinished answer", "next prompt"]
        )
        try client.finish(request: 1)
        try await next.waitForCompletion()
    }

    func testSystemPromptAdditionIsAppendedOnlyWhenTheHostSetsOne() throws {
        let service = try makeService(networkClient: OverlappingNetworkStub())
        let base = service.systemMessage()

        service.systemPromptAddition = { nil }
        XCTAssertEqual(service.systemMessage(), base)
        service.systemPromptAddition = { "  \n " }
        XCTAssertEqual(service.systemMessage(), base)
        service.systemPromptAddition = { "Host rule." }
        XCTAssertEqual(service.systemMessage(), base + "\n\nHost rule.")
    }

    func testAssistantTextTransformShapesStreamedTextShownAndSentAsHistory() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)
        var persisted: [String?] = []
        service.messageUpdatedCallback = { if $0.isAssistant { persisted.append($0.text) } }
        var transformedIDs: Set<UUID> = []
        var rawSnapshots: [String] = []
        var finalCalls = 0
        service.assistantTextTransform = { text, messageID, isFinal in
            transformedIDs.insert(messageID)
            rawSnapshots.append(text)
            if isFinal { finalCalls += 1 }
            let visible = text.components(separatedBy: "<meta>").first ?? text
            return visible.trimmingCharacters(in: .whitespaces)
        }

        let operation = service.sendOperation(message: "hello", stream: true)
        try await operation.waitUntilEstablished()
        try client.yield("Visible answer", request: 0)
        try client.yield(" <meta>hidden", request: 0)
        try client.finish(request: 0)
        try await operation.waitForCompletion()

        let reply = try XCTUnwrap(service.messages.last)
        XCTAssertTrue(reply.isAssistant)
        XCTAssertEqual(reply.text, "Visible answer")
        XCTAssertEqual(transformedIDs, [reply.uuid], "The transform is told which message it shapes")
        XCTAssertEqual(rawSnapshots.last, "Visible answer <meta>hidden", "Each call sees all the raw text")
        XCTAssertEqual(finalCalls, 1, "The finished reply gets one final pass")
        XCTAssertFalse(persisted.contains { $0?.contains("hidden") == true }, "Hidden text is never persisted")

        let next = service.sendOperation(message: "next prompt", stream: true)
        try await next.waitUntilEstablished()
        XCTAssertEqual(
            try client.messageTextsSent(request: 1),
            [service.systemMessage(), "hello", "Visible answer", "next prompt"],
            "History carries the transformed text, not the hidden markup"
        )
        try client.finish(request: 1)
        try await next.waitForCompletion()
    }

    func testFinalPassRestoresTextHeldBackWhenAStoppedReplyEndsMidMarkup() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)
        var persisted: [String?] = []
        service.messageUpdatedCallback = { if $0.isAssistant { persisted.append($0.text) } }
        // Like a host that hides an unfinished tag while streaming but keeps it once final.
        service.assistantTextTransform = { text, _, isFinal in
            isFinal ? text : (text.components(separatedBy: "<meta").first ?? text)
        }

        let operation = service.sendOperation(message: "hello", stream: true)
        try await operation.waitUntilEstablished()
        try client.yield("Kept text <meta and the rest", request: 0)
        for _ in 0..<100 where service.messages.last?.text != "Kept text " {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(service.messages.last?.text, "Kept text ", "Held back while streaming")

        operation.cancel()
        do {
            try await operation.waitForCompletion()
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(service.messages.last?.text, "Kept text <meta and the rest",
                       "A stopped reply keeps everything the model wrote")
        XCTAssertEqual(persisted.last, "Kept text <meta and the rest", "And that is what is saved")
    }

    func testFailureIsRetainedExcludedFromHistoryAndRetryCleansOnlyOwnedMessages() async throws {
        let client = OverlappingNetworkStub()
        let service = try makeService(networkClient: client)
        service.agentResultParser = { _, _ in
            .contentCards(
                ContentCardsContent(
                    cardType: "retry-test-card",
                    message: "failed card",
                    cardsJSON: "[]",
                    cardCount: 0
                )
            )
        }
        let failedOperation = service.sendOperation(message: "failed prompt", stream: true)
        let failedMessageID = try XCTUnwrap(failedOperation.messageID)

        try await failedOperation.waitUntilEstablished()
        service.enqueueAgentEvent(
            .started(agent: "RetryAgent", parent: nil, task: "produce a card"),
            for: failedOperation.id
        )
        service.enqueueAgentEvent(
            .completed(agent: "RetryAgent", result: #"{"result":"card"}"#),
            for: failedOperation.id
        )
        try client.yield("failed partial", request: 0)
        for _ in 0..<100 where !service.messages.contains(where: { $0.text == "failed partial" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let ownedToolAnchorID = try XCTUnwrap(
            service.messages.first(where: { !$0.toolCalls.isEmpty })?.uuid
        )
        let ownedCardID = try XCTUnwrap(
            service.messages.first(where: {
                if case .contentCards = $0.contentType { return true }
                return false
            })?.uuid
        )
        let ownedPartialID = try XCTUnwrap(
            service.messages.first(where: { $0.text == "failed partial" })?.uuid
        )
        try client.fail(request: 0)
        do {
            try await failedOperation.waitForCompletion()
            XCTFail("Expected failure")
        } catch OverlappingStubError.failed {
            // Expected.
        }

        let failedUser = try XCTUnwrap(service.messages.first(where: { $0.uuid == failedMessageID }))
        XCTAssertEqual(failedUser.sendFailure?.message, OverlappingStubError.failed.localizedDescription)
        XCTAssertTrue(service.messages.contains(where: { $0.text == "failed partial" }))

        let nextOperation = service.sendOperation(message: "next prompt", stream: true)
        try await nextOperation.waitUntilEstablished()
        XCTAssertEqual(
            Array(try client.messageTextsSent(request: 1).compactMap { $0 }.suffix(1)),
            ["next prompt"],
            "Failed attempts must remain visible without entering provider history"
        )
        XCTAssertFalse(try client.messageTextsSent(request: 1).contains("failed prompt"))
        XCTAssertFalse(try client.messageTextsSent(request: 1).contains("failed partial"))
        try client.yield("next response", request: 1)
        try client.finish(request: 1)
        try await nextOperation.waitForCompletion()

        let retryOperation = try service.retryOperation(messageID: failedMessageID, stream: true)
        XCTAssertEqual(retryOperation.messageID, failedMessageID)
        XCTAssertTrue(service.messages.last === failedUser)
        XCTAssertEqual(service.messages.last?.uuid, failedMessageID)
        XCTAssertEqual(service.messages.filter { $0.text == "failed prompt" }.count, 1)
        XCTAssertFalse(service.messages.contains(where: {
            [ownedToolAnchorID, ownedCardID, ownedPartialID].contains($0.uuid)
        }))
        XCTAssertTrue(service.messages.contains(where: { $0.text == "next response" }))
        XCTAssertNil(failedUser.sendFailure)
        XCTAssertEqual(service.messages.map(\.role), [.user, .assistant, .user])
        XCTAssertEqual(service.messages.map(\.text), ["next prompt", "next response", "failed prompt"])

        try await retryOperation.waitUntilEstablished()
        XCTAssertEqual(
            try client.messageRolesSent(request: 2),
            [.system, .user, .assistant, .user]
        )
        XCTAssertEqual(
            try client.messageTextsSent(request: 2),
            [service.systemMessage(), "next prompt", "next response", "failed prompt"]
        )
        XCTAssertEqual(
            try client.messageTextsSent(request: 2).filter { $0 == "failed prompt" }.count,
            1
        )
        try client.yield("retry response", request: 2)
        try client.finish(request: 2)
        try await retryOperation.waitForCompletion()

        XCTAssertEqual(service.messages.filter { $0.text == "failed prompt" }.count, 1)
        XCTAssertTrue(service.messages.first(where: { $0.uuid == failedMessageID }) === failedUser)
        XCTAssertNil(failedUser.sendFailure)

        let finalOperation = service.sendOperation(message: "final prompt", stream: true)
        try await finalOperation.waitUntilEstablished()
        XCTAssertEqual(
            try client.messageRolesSent(request: 3),
            [.system, .user, .assistant, .user, .assistant, .user]
        )
        XCTAssertEqual(
            try client.messageTextsSent(request: 3),
            [
                service.systemMessage(),
                "next prompt",
                "next response",
                "failed prompt",
                "retry response",
                "final prompt"
            ]
        )
        XCTAssertEqual(
            try client.messageTextsSent(request: 3).compactMap { $0 }.reduce(into: [:]) { counts, text in
                counts[text, default: 0] += 1
            },
            [
                service.systemMessage(): 1,
                "next prompt": 1,
                "next response": 1,
                "failed prompt": 1,
                "retry response": 1,
                "final prompt": 1
            ]
        )
        try client.yield("final response", request: 3)
        try client.finish(request: 3)
        try await finalOperation.waitForCompletion()

        XCTAssertEqual(
            service.messages.map(\.role),
            [.user, .assistant, .user, .assistant, .user, .assistant]
        )
        XCTAssertEqual(
            service.messages.map(\.text),
            ["next prompt", "next response", "failed prompt", "retry response", "final prompt", "final response"]
        )
        XCTAssertTrue((try service.messages.conversationElement(at: 2)) === failedUser)
        XCTAssertEqual((try service.messages.conversationElement(at: 2)).uuid, failedMessageID)
    }

    func testSendFailureIsTransientAcrossCoding() throws {
        let message = Message(text: "prompt", role: .user)
        message.sendFailure = ChatSendFailure(message: "offline")

        let decoded = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))

        XCTAssertNil(decoded.sendFailure)
        XCTAssertEqual(decoded.uuid, message.uuid)
    }

    func testLegacyNetworkClientUsesCompatibilityPath() async throws {
        let client = LegacyNetworkStub()
        let service = try makeService(networkClient: client)

        try await service.send(message: "legacy")

        XCTAssertEqual(client.streamRequestCount, 1)
    }
}

private extension Array {
    /// Report a failed prerequisite through XCTest instead of trapping on an index.
    func conversationElement(at index: Int, file: StaticString = #filePath, line: UInt = #line) throws -> Element {
        try XCTUnwrap(
            indices.contains(index) ? self[index] : nil,
            "Expected element at index \(index), but found \(count) elements",
            file: file,
            line: line
        )
    }
}

private final class OverlappingNetworkStub: NetworkClientProtocol, @unchecked Sendable {
    static let shared: NetworkClientProtocol = OverlappingNetworkStub()

    private struct Request {
        let eventHandler: (LangToolsToolEvent) -> Void
        let continuation: AsyncThrowingStream<String, Error>.Continuation
        let toolCallNames: [String]
        let providerToolResults: [String: String]
        let messageRoles: [Role]
        let messageTexts: [String?]
        let messageContentTypes: [ContentType]
    }

    private let lock = NSLock()
    private var requests: [Request] = []

    var requestCount: Int {
        lock.withLock { requests.count }
    }

    func emitToolLifecycle(request index: Int, name: String, result: String) throws {
        let handler = try lock.withLock { try requests.conversationElement(at: index).eventHandler }
        let id = "\(name)-id"
        handler(.toolCalled(OverlapSelection(id: id, name: name, arguments: "{}")))
        handler(.toolCompleted(OverlapResult(tool_selection_id: id, result: result)))
    }

    func yield(_ chunk: String, request index: Int) throws {
        let continuation = try lock.withLock { try requests.conversationElement(at: index).continuation }
        continuation.yield(chunk)
    }

    func finish(request index: Int) throws {
        let continuation = try lock.withLock { try requests.conversationElement(at: index).continuation }
        continuation.finish()
    }

    func fail(request index: Int) throws {
        let continuation = try lock.withLock { try requests.conversationElement(at: index).continuation }
        continuation.finish(throwing: OverlappingStubError.failed)
    }

    func toolCallNamesSent(request index: Int) throws -> [String] {
        try lock.withLock { try requests.conversationElement(at: index).toolCallNames }
    }

    func providerToolResultsSent(request index: Int) throws -> [String: String] {
        try lock.withLock { try requests.conversationElement(at: index).providerToolResults }
    }

    func messageRolesSent(request index: Int) throws -> [Role] {
        try lock.withLock { try requests.conversationElement(at: index).messageRoles }
    }

    func messageTextsSent(request index: Int) throws -> [String?] {
        try lock.withLock { try requests.conversationElement(at: index).messageTexts }
    }

    func messageContentTypesSent(request index: Int) throws -> [ContentType] {
        try lock.withLock { try requests.conversationElement(at: index).messageContentTypes }
    }

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message {
        throw NetworkClient.NetworkError.incompatibleRequest
    }

    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        let toolCallNames = messages.flatMap { $0.toolCalls.map(\.name) }
        let providerToolResults = messages.reduce(into: [String: String]()) { results, message in
            results.merge(message.providerToolResults) { _, latest in latest }
        }
        return AsyncThrowingStream { continuation in
            lock.withLock {
                requests.append(
                    Request(
                        eventHandler: toolEventHandler,
                        continuation: continuation,
                        toolCallNames: toolCallNames,
                        providerToolResults: providerToolResults,
                        messageRoles: messages.map(\.role),
                        messageTexts: messages.map(\.text),
                        messageContentTypes: messages.map(\.contentType)
                    )
                )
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

private enum OverlappingStubError: Error {
    case failed
}

private struct OverlapSelection: LangToolsToolSelection {
    let id: String?
    let name: String?
    let arguments: String
}

private struct OverlapResult: LangToolsToolSelectionResult {
    let tool_selection_id: String
    let result: String
    let is_error: Bool

    init(tool_selection_id: String, result: String, is_error: Bool) {
        self.tool_selection_id = tool_selection_id
        self.result = result
        self.is_error = is_error
    }

    init(tool_selection_id: String, result: String) {
        self.init(tool_selection_id: tool_selection_id, result: result, is_error: false)
    }
}

private final class ConversationNetworkStub: ConversationAwareNetworkClientProtocol {
    static let shared: NetworkClientProtocol = ConversationNetworkStub()
    private(set) var conversationIDs: [UUID] = []
    private(set) var endedConversationIDs: [UUID] = []

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message {
        Message(text: "legacy", role: .assistant)
    }

    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield("legacy")
            continuation.finish()
        }
    }

    func performChatCompletionRequest(messages: [Message], model: Model, conversationID: UUID, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message {
        conversationIDs.append(conversationID)
        return Message(text: "response", role: .assistant)
    }

    func streamChatCompletionRequest(messages: [Message], model: Model, conversationID: UUID, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        conversationIDs.append(conversationID)
        return AsyncThrowingStream { continuation in
            continuation.yield("response")
            continuation.finish()
        }
    }

    func endConversation(id: UUID) async { endedConversationIDs.append(id) }
    func playAudio(for text: String) async throws {}
    func agentContext(messages: [Message], model: Model, eventHandler: @escaping (AgentEvent) -> Void) throws -> AgentContext { throw NetworkClient.NetworkError.incompatibleRequest }
    func updateApiKey(_ apiKey: String, for llm: APIService) throws {}
    func removeApiKey(for llm: APIService) throws {}
    func connectAccount(_ provider: AccountLoginProvider) async throws {}
    func disconnectAccount(_ provider: AccountLoginProvider) async throws {}
}

private final class DelayedConversationNetworkStub: ConversationAwareNetworkClientProtocol, @unchecked Sendable {
    static let shared: NetworkClientProtocol = DelayedConversationNetworkStub()
    private let lock = NSLock()
    private var delayedContinuations: [AsyncThrowingStream<String, Error>.Continuation] = []
    private var streamCount = 0
    private var terminatedStreamCount = 0
    private(set) var conversationIDs: [UUID] = []
    private(set) var endedConversationIDs: [UUID] = []
    private(set) var terminationCountObservedAtEnd = 0
    var delayedResponseCount: Int { delayedContinuations.count }

    func streamChatCompletionRequest(messages: [Message], model: Model, conversationID: UUID, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        conversationIDs.append(conversationID)
        streamCount += 1
        if streamCount <= 2 {
            return AsyncThrowingStream { continuation in
                continuation.onTermination = { [weak self] _ in
                    self?.recordTermination()
                }
                delayedContinuations.append(continuation)
            }
        }
        return AsyncThrowingStream { continuation in
            continuation.yield("fresh-response")
            continuation.finish()
        }
    }

    private func recordTermination() {
        lock.withLock { terminatedStreamCount += 1 }
    }

    private func terminationCount() -> Int {
        lock.withLock { terminatedStreamCount }
    }

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message { Message(text: "legacy", role: .assistant) }
    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> { throw NetworkClient.NetworkError.incompatibleRequest }
    func performChatCompletionRequest(messages: [Message], model: Model, conversationID: UUID, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message { Message(text: "response", role: .assistant) }
    func endConversation(id: UUID) async {
        terminationCountObservedAtEnd = terminationCount()
        endedConversationIDs.append(id)
    }
    func playAudio(for text: String) async throws {}
    func agentContext(messages: [Message], model: Model, eventHandler: @escaping (AgentEvent) -> Void) throws -> AgentContext { throw NetworkClient.NetworkError.incompatibleRequest }
    func updateApiKey(_ apiKey: String, for llm: APIService) throws {}
    func removeApiKey(for llm: APIService) throws {}
    func connectAccount(_ provider: AccountLoginProvider) async throws {}
    func disconnectAccount(_ provider: AccountLoginProvider) async throws {}
}

private struct TestToolSelection: LangToolsToolSelection {
    let id: String?
    let name: String?
    let arguments: String
}

private struct TestToolResult: LangToolsToolSelectionResult {
    let tool_selection_id: String
    let result: String
    let is_error: Bool
}

private enum ToolFollowupError: LocalizedError {
    case failed

    var errorDescription: String? { "The tool follow-up failed." }
}

private final class ToolEventNetworkStub: NetworkClientProtocol {
    static let shared: NetworkClientProtocol = ToolEventNetworkStub(completesTool: true)
    private let completesTool: Bool
    private let emitsCompletionWithoutResult: Bool
    private let responseBeforeFinish: String?
    private let finishError: ToolFollowupError?

    init(
        completesTool: Bool,
        emitsCompletionWithoutResult: Bool = false,
        responseBeforeFinish: String? = nil,
        finishError: ToolFollowupError? = .failed
    ) {
        self.completesTool = completesTool
        self.emitsCompletionWithoutResult = emitsCompletionWithoutResult
        self.responseBeforeFinish = responseBeforeFinish
        self.finishError = finishError
    }

    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        toolEventHandler(.toolCalled(TestToolSelection(id: "call-1", name: "test_tool", arguments: "{}")))
        if completesTool {
            toolEventHandler(.toolCompleted(TestToolResult(tool_selection_id: "call-1", result: "completed result", is_error: false)))
        } else if emitsCompletionWithoutResult {
            toolEventHandler(.toolCompleted(nil))
        }
        return AsyncThrowingStream { continuation in
            if let responseBeforeFinish {
                continuation.yield(responseBeforeFinish)
            }
            if let finishError {
                continuation.finish(throwing: finishError)
            } else {
                continuation.finish()
            }
        }
    }

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message { throw ToolFollowupError.failed }
    func playAudio(for text: String) async throws {}
    func agentContext(messages: [Message], model: Model, eventHandler: @escaping (AgentEvent) -> Void) throws -> AgentContext { throw NetworkClient.NetworkError.incompatibleRequest }
    func updateApiKey(_ apiKey: String, for llm: APIService) throws {}
    func removeApiKey(for llm: APIService) throws {}
    func connectAccount(_ provider: AccountLoginProvider) async throws {}
    func disconnectAccount(_ provider: AccountLoginProvider) async throws {}
}

private actor AsyncTestGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let waiting = continuations
        continuations.removeAll()
        waiting.forEach { $0.resume() }
    }
}

private final class ControlledToolEventNetworkStub: NetworkClientProtocol {
    static let shared: NetworkClientProtocol = ControlledToolEventNetworkStub()

    private struct Request {
        let continuation: AsyncThrowingStream<String, Error>.Continuation
        let toolEventHandler: (LangToolsToolEvent) -> Void
    }

    private var requests: [String: Request] = [:]
    var registeredRequestCount: Int { requests.count }
    var requestRegistered: ((String) -> Void)?

    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        let message = messages.last(where: { $0.isUser })?.text ?? ""
        return AsyncThrowingStream { continuation in
            requests[message] = Request(continuation: continuation, toolEventHandler: toolEventHandler)
            requestRegistered?(message)
        }
    }

    func emitToolCalled(
        for message: String,
        toolName: String,
        arguments: String = "{}",
        selectionID: String? = nil
    ) {
        guard let request = requests[message] else {
            XCTFail("Missing request for \(message)")
            return
        }
        request.toolEventHandler(
            .toolCalled(
                TestToolSelection(
                    id: selectionID ?? message,
                    name: toolName,
                    arguments: arguments
                )
            )
        )
    }

    func emitIDLessToolCalled(for message: String, toolName: String) {
        guard let request = requests[message] else {
            XCTFail("Missing request for \(message)")
            return
        }
        request.toolEventHandler(
            .toolCalled(
                TestToolSelection(
                    id: nil,
                    name: toolName,
                    arguments: "{}"
                )
            )
        )
    }

    func emitToolCompleted(
        for message: String,
        result: String,
        isError: Bool = false,
        selectionID: String? = nil
    ) {
        guard let request = requests[message] else {
            XCTFail("Missing request for \(message)")
            return
        }
        request.toolEventHandler(
            .toolCompleted(
                TestToolResult(
                    tool_selection_id: selectionID ?? message,
                    result: result,
                    is_error: isError
                )
            )
        )
    }

    func emitToolCompletedWithoutResult(for message: String) {
        guard let request = requests[message] else {
            XCTFail("Missing request for \(message)")
            return
        }
        request.toolEventHandler(.toolCompleted(nil))
    }

    func emitToolEvents(for message: String, toolName: String, result: String) {
        emitToolCalled(for: message, toolName: toolName)
        emitToolCompleted(for: message, result: result)
    }

    func yieldResponse(_ response: String, for message: String) {
        guard let request = requests[message] else {
            XCTFail("Missing request for \(message)")
            return
        }
        request.continuation.yield(response)
    }

    func finishRequest(for message: String, response: String? = nil) {
        guard let request = requests[message] else {
            XCTFail("Missing request for \(message)")
            return
        }
        if let response {
            request.continuation.yield(response)
        }
        request.continuation.finish()
    }

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message { Message(text: "response", role: .assistant) }
    func playAudio(for text: String) async throws {}
    func agentContext(messages: [Message], model: Model, eventHandler: @escaping (AgentEvent) -> Void) throws -> AgentContext { throw NetworkClient.NetworkError.incompatibleRequest }
    func updateApiKey(_ apiKey: String, for llm: APIService) throws {}
    func removeApiKey(for llm: APIService) throws {}
    func connectAccount(_ provider: AccountLoginProvider) async throws {}
    func disconnectAccount(_ provider: AccountLoginProvider) async throws {}
}

private final class LegacyNetworkStub: NetworkClientProtocol {
    static let shared: NetworkClientProtocol = LegacyNetworkStub()
    private(set) var streamRequestCount = 0
    private let failsStreamCreation: Bool

    init(failsStreamCreation: Bool = false) {
        self.failsStreamCreation = failsStreamCreation
    }

    func performChatCompletionRequest(messages: [Message], model: Model, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) async throws -> Message {
        Message(text: "legacy", role: .assistant)
    }

    func streamChatCompletionRequest(messages: [Message], model: Model, stream: Bool, tools: [Tool]?, toolChoice: OpenAI.ChatCompletionRequest.ToolChoice?, toolEventHandler: @escaping (LangToolsToolEvent) -> Void) throws -> AsyncThrowingStream<String, Error> {
        streamRequestCount += 1
        if failsStreamCreation {
            throw OverlappingStubError.failed
        }
        return AsyncThrowingStream { continuation in
            continuation.yield("legacy")
            continuation.finish()
        }
    }

    func playAudio(for text: String) async throws {}
    func agentContext(messages: [Message], model: Model, eventHandler: @escaping (AgentEvent) -> Void) throws -> AgentContext { throw NetworkClient.NetworkError.incompatibleRequest }
    func updateApiKey(_ apiKey: String, for llm: APIService) throws {}
    func removeApiKey(for llm: APIService) throws {}
    func connectAccount(_ provider: AccountLoginProvider) async throws {}
    func disconnectAccount(_ provider: AccountLoginProvider) async throws {}
}
