#if os(macOS)
import XCTest
@testable import ClaudeCodeHost
import ClaudeRemoteCore

final class CodexInteractionsTests: XCTestCase {
    func testApprovalAcceptAndDeclineUseCodexProtocol() {
        for method in ["item/commandExecution/requestApproval", "item/fileChange/requestApproval"] {
            let pending = CodexBackend.PendingApproval(rpcId: .number(1), method: method, params: .object([:]))
            XCTAssertEqual(CodexBackend.reply(for: pending, allow: true)["decision"]?.string, "accept")
            XCTAssertEqual(CodexBackend.reply(for: pending, allow: false)["decision"]?.string, "decline")
        }
        let pending = CodexBackend.PendingApproval(rpcId: .number(2), method: "item/permissions/requestApproval", params: ["permissions": ["network": ["enabled": true]]])
        XCTAssertEqual(CodexBackend.reply(for: pending, allow: true)["permissions"]?["network"]?["enabled"]?.bool, true)
        XCTAssertEqual(CodexBackend.reply(for: pending, allow: false)["permissions"]?.object?.count, 0)
    }
    func testQuestionAnswersUseCodexIDsAndSkipIsEmpty() throws {
        let params = try JSONValue.parse(#"{"questions":[{"id":"language","header":"Language","question":"Which language?","options":[{"label":"Swift","description":""}]}]}"#)
        let input = try XCTUnwrap(CodexInteractions.questionInput(params))
        let updated = AskUserQuestion.answeredInput(input, answers: ["Which language?": ["Swift"]])
        let reply = CodexInteractions.questionReply(params, updatedInput: updated, allow: true)
        XCTAssertEqual(reply["answers"]?["language"]?["answers"]?.array, [.string("Swift")])
        XCTAssertEqual(CodexInteractions.questionReply(params, updatedInput: updated, allow: false)["answers"]?.object?.count, 0)
    }
    func testMCPFormAcceptAndDecline() throws {
        let params = try JSONValue.parse(#"{"mode":"form","message":"Choose","requestedSchema":{"type":"object","properties":{"name":{"type":"string"},"enabled":{"type":"boolean"}},"required":["name","enabled"]}}"#)
        let input = try XCTUnwrap(CodexInteractions.formInput(params))
        let updated = AskUserQuestion.answeredInput(input, answers: ["name": ["example"], "enabled": ["true"]])
        let accepted = CodexInteractions.formReply(params, updatedInput: updated, allow: true)
        XCTAssertEqual(accepted["action"]?.string, "accept")
        XCTAssertEqual(accepted["content"]?["enabled"]?.bool, true)
        XCTAssertEqual(accepted["content"]?["name"]?.string, "example")
        XCTAssertEqual(CodexInteractions.formReply(params, updatedInput: updated, allow: false)["action"]?.string, "decline")
        let url = try JSONValue.parse(#"{"mode":"url","url":"https://example.com"}"#)
        let urlInput = try XCTUnwrap(CodexInteractions.formInput(url))
        let confirmed = AskUserQuestion.answeredInput(urlInput, answers: ["Have you completed the request at this link?": ["Completed"]])
        XCTAssertEqual(CodexInteractions.formReply(url, updatedInput: confirmed, allow: true)["action"]?.string, "accept")
        XCTAssertEqual(CodexInteractions.formReply(url, updatedInput: confirmed, allow: false)["action"]?.string, "decline")
    }
    func testMCPOptionalNumberAndMultipleSelections() throws {
        let params = try JSONValue.parse(#"{"mode":"form","message":"Configure","requestedSchema":{"type":"object","properties":{"count":{"type":"integer","minimum":1,"maximum":5},"tags":{"type":"array","items":{"type":"string","enum":["one","two"]}},"note":{"type":"string","maxLength":10}},"required":["count","tags"]}}"#)
        let input = try XCTUnwrap(CodexInteractions.formInput(params))
        let updated = AskUserQuestion.answeredInput(input, answers: ["count": ["3"], "tags": ["one", "two"]])
        let accepted = CodexInteractions.formReply(params, updatedInput: updated, allow: true)
        XCTAssertEqual(accepted["action"]?.string, "accept")
        XCTAssertEqual(accepted["content"]?["count"]?.int, 3)
        XCTAssertEqual(accepted["content"]?["tags"]?.array, [.string("one"), .string("two")])
        XCTAssertNil(accepted["content"]?["note"])
        let invalid = AskUserQuestion.answeredInput(input, answers: ["count": ["6"], "tags": ["one"]])
        XCTAssertEqual(CodexInteractions.formReply(params, updatedInput: invalid, allow: true)["action"]?.string, "decline")
    }

    func testNestedMCPFormValidatesBeforeAccepting() throws {
        let params = try JSONValue.parse(#"{"mode":"openai/form","message":"Configure","requestedSchema":{"type":"object","required":["profile"],"additionalProperties":false,"properties":{"profile":{"type":"object","required":["name","scores"],"properties":{"name":{"type":"string","minLength":2,"pattern":"^[a-z]+$"},"scores":{"type":"array","minItems":1,"items":{"type":"integer","minimum":1}}}}}}}"#)
        XCTAssertEqual(CodexInteractions.formInput(params)?["codexMcpJSON"]?.bool, true)
        let value = try JSONValue.parse(#"{"profile":{"name":"anna","scores":[1,2]}}"#)
        XCTAssertEqual(CodexInteractions.formReply(params, updatedInput: ["content": value], allow: true)["content"], value)
        let invalid = try JSONValue.parse(#"{"profile":{"name":"A","scores":[0]}}"#)
        XCTAssertEqual(CodexInteractions.formReply(params, updatedInput: ["content": invalid], allow: true)["action"]?.string, "decline")
        XCTAssertEqual(CodexInteractions.formReply(params, updatedInput: ["content": value], allow: false)["action"]?.string, "decline")
        XCTAssertNotNil(MCPFormValidator.validate(value, schema: ["type": "object", "$ref": "#/definitions/x"]))
    }
}
#endif
