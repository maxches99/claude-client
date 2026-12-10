#if os(macOS) || os(Linux)
import Foundation
import ClaudeRemoteCore

/// Converts Codex's questions to the existing phone form and maps answers back to RPC IDs.
enum CodexInteractions {
    static func questionInput(_ params: JSONValue) -> JSONValue? {
        guard let questions = params["questions"]?.array, !questions.isEmpty else { return nil }
        var seen = Set<String>()
        for q in questions {
            guard let id = q["id"]?.string, !id.isEmpty, let text = q["question"]?.string,
                  !text.isEmpty, seen.insert(text).inserted else { return nil }
        }
        return .object(["questions": .array(questions)])
    }

    static func questionReply(_ params: JSONValue, updatedInput: JSONValue?, allow: Bool) -> JSONValue {
        guard allow, let answers = updatedInput?["answers"]?.object else { return .object(["answers": .object([:])]) }
        var result: [String: JSONValue] = [:]
        for question in params["questions"]?.array ?? [] {
            guard let id = question["id"]?.string, let text = question["question"]?.string,
                  let answer = answers[text]?.string, !answer.isEmpty else { continue }
            result[id] = .object(["answers": .array([.string(answer)])])
        }
        return .object(["answers": .object(result)])
    }

    /// Converts standard MCP form fields into the phone's question form.
    static func formInput(_ params: JSONValue) -> JSONValue? {
        if params["mode"]?.string == "url", let raw = params["url"]?.string,
           let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
            return .object(["heading": .string(params["message"]?.string ?? "Complete this request"),
                            "url": .string(raw), "questions": .array([
                                .object(["question": "Have you completed the request at this link?", "options": .array([
                                    .object(["label": "Completed"])
                                ])])
                            ])])
        }
        guard ["form", "openai/form", "openaiForm"].contains(params["mode"]?.string ?? ""),
              let schema = params["requestedSchema"], schema.object != nil else { return nil }
        let advanced = JSONValue.object(["heading": .string(params["message"]?.string ?? "MCP request"),
                                         "codexMcpJSON": true, "schema": schema, "questions": .array([])])
        guard let fields = schema["properties"]?.object else { return advanced }
        if params["mode"]?.string != "form" { return advanced }
        let required = Set((params["requestedSchema"]?["required"]?.array ?? []).compactMap(\.string))
        guard required.isSubset(of: Set(fields.keys)) else { return advanced }
        var questions: [JSONValue] = []
        for key in fields.keys.sorted() {
            guard let schema = fields[key], let type = schema["type"]?.string,
                  ["string", "boolean", "number", "integer", "array"].contains(type) else { return advanced }
            let simpleKeys: Set<String> = ["type", "title", "description", "default", "enum", "enumNames", "oneOf", "items", "minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum", "format"]
            if schema.object?.keys.contains(where: { !simpleKeys.contains($0) }) == true { return advanced }
            var q: [String: JSONValue] = ["question": .string(key), "header": .string(schema["title"]?.string ?? key),
                                          "schema": schema, "required": .bool(required.contains(key))]
            let options = choices(schema)
            if type == "array" && options == nil { return advanced }
            if type == "boolean" { q["options"] = .array([.object(["label": "true"]), .object(["label": "false"])]) }
            else if let options { q["options"] = .array(options) }
            if type == "array" { q["multiSelect"] = true }
            questions.append(.object(q))
        }
        return .object(["heading": .string(params["message"]?.string ?? "MCP request"), "questions": .array(questions), "codexMcpForm": true])
    }

    private static func choices(_ schema: JSONValue) -> [JSONValue]? {
        let source = schema["type"]?.string == "array" ? (schema["items"] ?? .null) : schema
        if let values = source["enum"]?.array {
            guard values.allSatisfy({ $0.string != nil }) else { return nil }
            let names = source["enumNames"]?.array ?? []
            return values.enumerated().map { index, value in
                .object(["label": value, "description": index < names.count ? names[index] : .string("")])
            }
        }
        if let values = (source["oneOf"] ?? source["anyOf"])?.array {
            guard values.allSatisfy({ $0["const"]?.string != nil }) else { return nil }
            return values.map { .object(["label": $0["const"]!, "description": $0["title"] ?? .string("")]) }
        }
        return nil
    }

    static func formReply(_ params: JSONValue, updatedInput: JSONValue?, allow: Bool) -> JSONValue {
        if params["mode"]?.string == "url" {
            let answer = updatedInput?["answers"]?["Have you completed the request at this link?"]?.string
            return .object(["action": allow && answer == "Completed" ? "accept" : "decline"])
        }
        if allow, let input = formInput(params), input["codexMcpJSON"]?.bool == true,
           let value = updatedInput?["content"], let schema = params["requestedSchema"],
           MCPFormValidator.validate(value, schema: schema) == nil {
            return .object(["action": "accept", "content": value])
        }
        guard allow, let input = formInput(params), let fields = params["requestedSchema"]?["properties"]?.object else {
            return .object(["action": "decline"])
        }
        let lists = updatedInput?["answerLists"]?.object ?? [:]
        let legacy = updatedInput?["answers"]?.object ?? [:]
        var content: [String: JSONValue] = [:]
        for question in AskUserQuestion.questions(in: input) {
            let key = question.question
            let values = lists[key]?.array?.compactMap(\.string) ?? legacy[key]?.string.map { [$0] } ?? []
            guard AskUserQuestion.valid(values, for: question), let schema = fields[key] else { return .object(["action": "decline"]) }
            if values.isEmpty { continue }
            if let choices = choices(schema) {
                let permitted = Set(choices.compactMap { $0["label"]?.string })
                guard values.allSatisfy({ permitted.contains($0) }) else { return .object(["action": "decline"]) }
            }
            switch schema["type"]?.string {
            case "boolean": content[key] = .bool(values[0] == "true")
            case "number", "integer": content[key] = .number(Double(values[0])!)
            case "array": content[key] = .array(values.map { .string($0) })
            case "string": content[key] = .string(values[0])
            default: return .object(["action": "decline"])
            }
        }
        let value = JSONValue.object(content)
        guard let schema = params["requestedSchema"], MCPFormValidator.validate(value, schema: schema) == nil else {
            return .object(["action": "decline"])
        }
        return .object(["action": "accept", "content": value])
    }
}
#endif
