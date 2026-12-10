import Foundation

/// Turns ZCode's own record of a session into the stream-json events the transcript reducer takes.
///
/// ZCode keeps a session in `~/.zcode/cli/db/db.sqlite`: a row per message and, under it, a row per
/// part — the text, the reasoning, each tool call with its input and output. That is how a session
/// **owned by another process** (the ZCode app, a terminal) is mirrored onto the phone, and how a
/// stored one is read back.
///
/// A finished message goes out whole. The message a running turn is being written to is different:
/// its parts appear one by one and its text grows in place, so each read of it sends only what is new,
/// the way a live Claude stream arrives (`message_start`, block starts, deltas). When it is finished
/// the whole message follows once, in the place of what was streamed — as it does for Claude.
public struct ZCodeTranslator: Sendable {
    /// One message with the parts that make it up: the `data` of a `message` row (with its `id` added)
    /// and of the `part` rows under it (each with its `partId`).
    public struct Message: Sendable {
        public var data: JSONValue
        public var parts: [JSONValue]

        public init(data: JSONValue, parts: [JSONValue] = []) {
            self.data = data
            self.parts = parts
        }

        public var id: String { data["id"]?.string ?? "" }
        public var role: String? { data["role"]?.string }
        /// ZCode's reason for ending the message: `stop` closes the turn, `tool-calls` means another
        /// message follows. Absent while the message is still being written.
        public var finish: String? { data["finish"]?.string }
    }

    /// A turn is in flight.
    public private(set) var isRunning = false
    /// The model id of the latest assistant message (`GLM-5.4`).
    public private(set) var model: String?

    /// What was already sent for the assistant message still being written.
    private struct Open {
        var blocks: [Int] = []              // block positions announced so far
        var text: [String: Int] = [:]       // part id → characters of its text already sent
        var results: Set<String> = []       // tool call ids whose result went out
    }
    private var open: (id: String, state: Open)?
    /// Finished messages already sent whole.
    private var done: Set<String> = []
    /// Parts already shown as a note (a compaction, a retry).
    private var noted: Set<String> = []
    /// The turn being followed: when it began and what it has used so far.
    private var turnStartedAt: Double?
    private var turnSteps = 0
    private var turnInput = 0
    private var totalOutput = 0

    public init() {}

    /// The events for everything read so far, in order — what a phone opening the session is sent.
    public static func history(_ messages: [Message]) -> [JSONValue] {
        var translator = ZCodeTranslator()
        return messages.flatMap { translator.apply($0) }
    }

    /// Zero or more events for one message and its parts, as they are now. Reading the same message
    /// again sends only what changed since the last time.
    public mutating func apply(_ message: Message) -> [JSONValue] {
        guard !message.id.isEmpty else { return [] }
        switch message.role {
        case "user":
            return userMessage(message)
        case "assistant":
            if message.finish != nil { return finished(message) }
            return openMessage(message)
        default:
            return []
        }
    }

    /// Nothing will be written any more (the session's process is gone): close what was open and end
    /// the turn as stopped.
    public mutating func finish() -> [JSONValue] {
        guard isRunning else { return [] }
        var events: [JSONValue] = []
        if let opening = open { events = Self.closeBlocks(opening.state) }
        open = nil
        events.append(resultEvent(id: nil, error: "interrupted", at: nil))
        isRunning = false
        return events
    }

    // MARK: user

    private mutating func userMessage(_ message: Message) -> [JSONValue] {
        guard !done.contains(message.id) else { return [] }
        // Reminders and notifications the harness files as user turns are not something a person said.
        guard message.data["synthetic"]?.bool != true, message.data["visibility"]?.string != "model-only",
              message.data["semantics"]?["uiVisibility"]?.string == "visible" else { return [] }
        var texts: [String] = []
        var images: [JSONValue] = []
        for part in message.parts {
            switch part["type"]?.string {
            case "text":
                if let text = part["text"]?.string, !text.isEmpty { texts.append(text) }
            case "file":
                if let image = ZCodeTranslator.image(part) { images.append(image) }
                else if let name = part["filename"]?.string, !name.isEmpty { texts.append("Attachment: \(name)") }
            default:
                break
            }
        }
        let content: [JSONValue] = texts.map { .object(["type": "text", "text": .string($0)]) } + images
        guard !content.isEmpty else { return [] }
        done.insert(message.id)
        // A prompt that arrived while the last message was never marked finished cut that turn short.
        var events = isRunning ? finish() : []
        turnStartedAt = message.data["time"]?["created"]?.double
        turnSteps = 0
        turnInput = 0
        totalOutput = 0
        isRunning = true
        events.append(.object(["type": "user", "uuid": .string(message.id), "timestamp": .string(ZCodeTranslator.timestamp(message.data)),
                               "message": .object(["role": "user", "content": .array(content)])]))
        return events
    }

    /// A picture sent with a prompt, when ZCode kept it inline (a `data:` URL) rather than as a file.
    private static func image(_ part: JSONValue) -> JSONValue? {
        guard let url = part["url"]?.string, url.hasPrefix("data:"), let split = url.range(of: ";base64,") else { return nil }
        let mediaType = String(url[url.index(url.startIndex, offsetBy: 5)..<split.lowerBound])
        guard mediaType.hasPrefix("image/") else { return nil }
        return .object(["type": "image", "source": .object(["type": "base64", "media_type": .string(mediaType), "data": .string(String(url[split.upperBound...]))])])
    }

    // MARK: assistant

    /// A message with a `finish`: once, whole. If it was the one being written, what the block starts
    /// had not sent yet goes first.
    private mutating func finished(_ message: Message) -> [JSONValue] {
        guard !done.contains(message.id) else { return [] }
        var events: [JSONValue] = []
        if let opening = open {
            // It was the message being written: what the block starts left out goes first.
            events = opening.id == message.id ? remaining(opening.state, message) : finish()
            open = nil
        }
        done.insert(message.id)
        if let m = message.data["modelId"]?.string { model = m }
        let content = ZCodeTranslator.content(message.parts)
        if !content.isEmpty {
            events.append(assistantEvent(message, blocks: content.map { Self.block($0.part) }))
            for part in content.map(\.part) where part["type"]?.string == "tool" {
                events.append(contentsOf: toolResult(part, message: message.data))
            }
        }
        events += notes(message)
        turnSteps += 1
        turnInput += message.data["tokens"]?["input"]?.int ?? 0
        totalOutput += message.data["tokens"]?["output"]?.int ?? 0
        // `tool-calls` hands over to the next message; anything else ends the turn.
        if let reason = message.finish, reason != "tool-calls" {
            let failed = !["stop", "completed"].contains(reason)
            events.append(resultEvent(id: message.data["anchor"]?["turnId"]?.string,
                                      error: failed ? reason : nil,
                                      at: message.data["time"]?["updated"]?.double ?? message.data["time"]?["created"]?.double))
            isRunning = false
        }
        return events
    }

    /// What the block starts left out: the rest of the text, the results that came in, the stops.
    private func remaining(_ state: Open, _ message: Message) -> [JSONValue] {
        var state = state
        var events: [JSONValue] = []
        for (position, part) in ZCodeTranslator.content(message.parts) {
            if let delta = Self.delta(position, part, sent: state.text[Self.partId(part)] ?? 0) { events.append(delta) }
            if part["type"]?.string == "tool", let callId = part["callID"]?.string, !state.results.contains(callId) {
                events.append(contentsOf: toolResult(part, message: message.data))
                state.results.insert(callId)
            }
        }
        return events + Self.closeBlocks(state)
    }

    private static func closeBlocks(_ state: Open) -> [JSONValue] {
        state.blocks.sorted().map { .object(["type": "stream_event", "event": .object(["type": "content_block_stop", "index": .number(Double($0))])]) }
            + [.object(["type": "stream_event", "event": .object(["type": "message_stop"])])]
    }

    /// The message a turn is being written to: announce what is new in it and remember where we got to.
    private mutating func openMessage(_ message: Message) -> [JSONValue] {
        var events: [JSONValue] = []
        if let opening = open, opening.id != message.id {
            // It was never marked finished: the turn was cut short, and this is the next one.
            events = Self.closeBlocks(opening.state)
            events.append(resultEvent(id: nil, error: "interrupted", at: nil))
        }
        if let m = message.data["modelId"]?.string { model = m }
        var state = open?.id == message.id ? open!.state : Open()
        if open?.id != message.id {
            events.append(.object(["type": "stream_event", "event": .object(["type": "message_start", "message": .object(["id": .string(message.id)])])]))
        }
        for (position, part) in ZCodeTranslator.content(message.parts) {
            if !state.blocks.contains(position) {
                state.blocks.append(position)
                events.append(.object(["type": "stream_event", "event": .object([
                    "type": "content_block_start", "index": .number(Double(position)), "content_block": Self.block(part),
                ])]))
            }
            let id = Self.partId(part)
            if let delta = Self.delta(position, part, sent: state.text[id] ?? 0) {
                events.append(delta)
                state.text[id] = part["text"]?.string?.count ?? 0
            }
            if part["type"]?.string == "tool", let status = part["state"]?["status"]?.string, status == "completed" || status == "error",
               let callId = part["callID"]?.string, !state.results.contains(callId) {
                events.append(contentsOf: toolResult(part, message: message.data))
                state.results.insert(callId)
            }
        }
        events += notes(message)
        open = (message.id, state)
        isRunning = true
        return events
    }

    /// The part of a text or reasoning block that grew since the last read, if any.
    private static func delta(_ position: Int, _ part: JSONValue, sent: Int) -> JSONValue? {
        guard let text = part["text"]?.string, text.count > sent, text.hasPrefix(String(text.prefix(sent))) else { return nil }
        // Text that was rewritten rather than extended is left alone: the whole message corrects it
        // once the block is finished.
        let kind = part["type"]?.string == "text" ? "text" : "thinking"
        return .object(["type": "stream_event", "event": .object([
            "type": "content_block_delta", "index": .number(Double(position)),
            "delta": .object(["type": .string(kind + "_delta"), kind: .string(String(text.dropFirst(sent)))]),
        ])])
    }

    private static func partId(_ part: JSONValue) -> String { part["partId"]?.string ?? "" }

    // MARK: notes

    /// Parts that are not conversation but worth a row: a compaction, a model switch, a retried request.
    private mutating func notes(_ message: Message) -> [JSONValue] {
        var events: [JSONValue] = []
        let timestamp = ZCodeTranslator.timestamp(message.data)
        for part in message.parts {
            let id = Self.partId(part)
            guard !noted.contains(id) else { continue }
            let event: JSONValue?
            switch part["type"]?.string {
            case "compaction":
                event = .object(["type": "system", "subtype": "compact_boundary", "uuid": .string(id), "timestamp": .string(timestamp)])
            case "timeline":
                switch part["timelineType"]?.string {
                case "context_compaction":
                    event = .object(["type": "system", "subtype": "compact_boundary", "uuid": .string(id), "timestamp": .string(timestamp)])
                case "model_change":
                    event = part["toModel"]?["label"]?.string.map { label in
                        .object(["type": "system", "subtype": "init", "model": .string(label), "uuid": .string(id), "timestamp": .string(timestamp)])
                    }
                default:
                    event = nil
                }
            case "retry":
                let error = part["error"]?["message"]?.string ?? part["error"]?["error"]?.string ?? "the model request failed"
                event = .object(["type": "system", "subtype": "api_error", "error": .string("Retry #\(part["attempt"]?.int ?? 0): \(error)"),
                                 "uuid": .string(id), "timestamp": .string(timestamp)])
            default:
                event = nil
            }
            if let event {
                noted.insert(id)
                events.append(event)
            }
        }
        return events
    }

    // MARK: shapes

    /// The parts the model produced, in its order: by `blockIndex`, then those without one in file order.
    /// The position doubles as the reducer's block index, so a whole message lands on the blocks that
    /// were streamed before it.
    static func content(_ parts: [JSONValue]) -> [(position: Int, part: JSONValue)] {
        var next = (parts.compactMap { $0["blockIndex"]?.int }.max() ?? -1) + 1
        var out: [(position: Int, order: Int, part: JSONValue)] = []
        for (order, part) in parts.enumerated() where ["text", "reasoning", "tool"].contains(part["type"]?.string ?? "") {
            let indexed = part["blockIndex"]?.int
            out.append((indexed ?? next, order, part))
            if indexed == nil { next += 1 }
        }
        return out.sorted { $0.position != $1.position ? $0.position < $1.position : $0.order < $1.order }.map { ($0.position, $0.part) }
    }

    private func assistantEvent(_ message: Message, blocks: [JSONValue]) -> JSONValue {
        var msg: [String: JSONValue] = ["id": .string(message.id), "role": .string("assistant"), "content": .array(blocks)]
        if let m = message.data["modelId"]?.string { msg["model"] = .string(m) }
        if let tokens = message.data["tokens"] {
            // ZCode's input count already includes the cached part; the reducer adds the two up.
            let cache = tokens["cache"]?["read"]?.int ?? 0
            msg["usage"] = .object(["input_tokens": .number(Double(max((tokens["input"]?.int ?? 0) - cache, 0))),
                                    "output_tokens": .number(Double(tokens["output"]?.int ?? 0)),
                                    "cache_read_input_tokens": .number(Double(cache)), "cache_creation_input_tokens": .number(Double(tokens["cache"]?["write"]?.int ?? 0))])
        }
        return .object(["type": "assistant", "uuid": .string(message.id), "timestamp": .string(ZCodeTranslator.timestamp(message.data)), "message": .object(msg)])
    }

    private static func block(_ part: JSONValue) -> JSONValue {
        switch part["type"]?.string {
        case "text":
            return .object(["type": "text", "text": .string(part["text"]?.string ?? "")])
        case "reasoning":
            return .object(["type": "thinking", "thinking": .string(part["text"]?.string ?? "")])
        default:
            var input: JSONValue = .object([:])
            if case .object(let fields)? = part["state"]?["input"] { input = .object(fields) }
            return .object(["type": "tool_use", "id": .string(part["callID"]?.string ?? partId(part)),
                            "name": .string(part["tool"]?.string ?? "tool"), "input": input])
        }
    }

    private func toolResult(_ part: JSONValue, message: JSONValue) -> [JSONValue] {
        var callId = part["callID"]?.string ?? Self.partId(part)
        if callId.isEmpty { callId = UUID().uuidString }
        let state = part["state"]
        let isError = state?["status"]?.string == "error"
        // A call still marked running under a finished message was cut short: it has no output.
        var text = isError ? (state?["error"]?.string ?? "The tool failed") : (state?["output"]?.string ?? "")
        if isError, let output = state?["output"]?.string, !output.isEmpty, output != text { text = output + "\n" + text }
        return [.object(["type": "user", "uuid": .string("result:" + callId), "timestamp": .string(ZCodeTranslator.timestamp(message)),
                         "message": .object(["role": "user", "content": .array([
                             .object(["type": "tool_result", "tool_use_id": .string(callId), "content": .string(Self.cap(text)), "is_error": .bool(isError)]),
                         ])])])]
    }

    private func resultEvent(id: String?, error: String?, at milliseconds: Double?) -> JSONValue {
        var result: [String: JSONValue] = ["type": "result", "subtype": .string(error == nil ? "success" : "error"), "is_error": .bool(error != nil),
                                           "uuid": .string("turn:" + (id ?? UUID().uuidString))]
        if let milliseconds {
            result["timestamp"] = .string(ZCodeTimestamp.format(milliseconds))
            if let start = turnStartedAt { result["duration_ms"] = .number(max(milliseconds - start, 0)) }
        }
        result["num_turns"] = .number(Double(turnSteps))
        result["usage"] = .object(["input_tokens": .number(Double(turnInput)), "output_tokens": .number(Double(totalOutput))])
        if let error { result["result"] = .string(error == "interrupted" ? "Stopped in ZCode" : "The turn ended: \(error)") }
        return .object(result)
    }

    // MARK: helpers

    static func timestamp(_ message: JSONValue) -> String {
        ZCodeTimestamp.format(message["time"]?["created"]?.double ?? message["time"]?["updated"]?.double)
    }

    private static func cap(_ text: String, limit: Int = 30_000) -> String {
        text.count > limit ? String(text.prefix(limit)) + "\n… (truncated)" : text
    }
}

/// Milliseconds since the epoch, as ZCode files its timestamps, in the form the reducer parses.
enum ZCodeTimestamp {
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func format(_ milliseconds: Double?) -> String {
        guard let milliseconds else { return "" }
        return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1000))
    }
}
