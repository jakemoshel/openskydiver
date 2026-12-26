import Foundation

/// Client <-> brain wire contract (protocol v1).
public enum EventType {
    // client -> brain
    public static let sessionCreate = "session.create"
    public static let inputTextAppend = "input.text.append"
    public static let inputSpeechCorrect = "input.speech.correct"
    public static let inputAudioEnd = "input.audio.end"
    public static let commandResults = "computer.command.results"
    public static let inputNack = "computer.input.nack"
    public static let taskActivate = "task.activate"
    public static let taskDismiss = "task.dismiss"
    public static let taskFinish = "task.finish"
    public static let confirmReply = "confirm.reply"
    public static let clientState = "client.state"
    public static let mediaFrameMeta = "media.frame.meta"
    public static let liveStart = "live.start"
    public static let liveStop = "live.stop"
    public static let axResult = "ax.result"
    /// One finished utterance, transcribed on this Mac (`InputTextFinal`).
    public static let inputTextFinal = "input.text.final"
    public static let inputTextPreview = "input.text.preview"
    /// The user interrupts with a new request: stop what is running. Empty payload.
    public static let inputBargeIn = "input.barge_in"
    // Both ways: the client asks with an empty payload, the brain answers with the same type.
    public static let authChatGPTStatus = "auth.chatgpt.status"
    public static let authChatGPTLogin = "auth.chatgpt.login"
    // brain -> client
    public static let liveState = "live.state"
    public static let liveTranscript = "live.transcript"
    public static let liveActivity = "live.activity"
    public static let axQuery = "ax.query"
    public static let sessionCreated = "session.created"
    public static let labelUpdated = "computer.label.updated"
    public static let stopAck = "computer.stop.ack"
    public static let commands = "computer.commands"
    public static let safetyStarted = "computer.safety.started"
    public static let safetyFinished = "computer.safety.finished"
    public static let confirmRequest = "confirm.request"
    public static let inkDraw = "ink.draw"
    public static let say = "say"
    public static let taskUpdated = "task.updated"
    public static let clockReport = "clock.report"
    public static let error = "error"
}

private struct EnvelopeHeader: Decodable {
    let type: String
    let id: String
    let session: String?
    let ts: Double
}

private struct TypedPayloadContainer<Payload: Decodable>: Decodable {
    let data: Payload
}

/// Encodes an envelope with a typed payload in a single `JSONEncoder` pass,
/// producing byte-identical wire JSON to `Envelope` without round-tripping
/// through `JSONValue`.
public struct TypedEnvelope<Payload: Encodable>: Encodable {
    public var type: String
    public var id: String
    public var session: String?
    public var ts: Double
    public var data: Payload

    public init(type: String, id: String = Envelope.newID(), session: String? = nil, ts: Double, data: Payload) {
        self.type = type
        self.id = id
        self.session = session
        self.ts = ts
        self.data = data
    }

    public func encoded() throws -> String {
        try ProtocolJSON.encodeEnvelope(self)
    }
}

/// Lightweight decoded envelope header paired with the raw UTF-8 JSON bytes
/// of the wire message. Decodes typed payloads directly from `rawData`
/// without constructing an intermediate `JSONValue` tree.
public struct IncomingEnvelope: Sendable {
    public let type: String
    public let id: String
    public let session: String?
    public let ts: Double
    public let rawData: Data

    public static func decode(_ text: String) throws -> IncomingEnvelope {
        try decode(Data(text.utf8))
    }

    public static func decode(_ raw: Data) throws -> IncomingEnvelope {
        let header = try ProtocolJSON.decoder.decode(EnvelopeHeader.self, from: raw)
        return IncomingEnvelope(type: header.type, id: header.id, session: header.session, ts: header.ts, rawData: raw)
    }

    /// Decode `data` directly into a typed payload from the raw wire bytes.
    public func payload<T: Decodable>(_ type: T.Type) throws -> T {
        try ProtocolJSON.decoder.decode(TypedPayloadContainer<T>.self, from: rawData).data
    }

    /// Materialize a full `Envelope` when dynamic `JSONValue` access is needed.
    public func envelope() throws -> Envelope {
        try Envelope.decode(rawData)
    }
}

/// `{"type", "id", "session", "ts", "data"}`.
public struct Envelope: Codable, Equatable, Sendable {
    public var type: String
    public var id: String
    public var session: String?
    public var ts: Double
    public var data: JSONValue {
        didSet { rawEnvelopeData = nil }
    }
    private var rawEnvelopeData: Data?

    private enum CodingKeys: String, CodingKey {
        case type, id, session, ts, data
    }

    public init(type: String, id: String = Envelope.newID(), session: String? = nil, ts: Double, data: JSONValue = [:]) {
        self.type = type
        self.id = id
        self.session = session
        self.ts = ts
        self.data = data
        self.rawEnvelopeData = nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(String.self, forKey: .type)
        id = try c.decode(String.self, forKey: .id)
        session = try c.decodeIfPresent(String.self, forKey: .session)
        ts = try c.decode(Double.self, forKey: .ts)
        data = try c.decode(JSONValue.self, forKey: .data)
        rawEnvelopeData = nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(session, forKey: .session)
        try c.encode(ts, forKey: .ts)
        try c.encode(data, forKey: .data)
    }

    public static func == (lhs: Envelope, rhs: Envelope) -> Bool {
        lhs.type == rhs.type && lhs.id == rhs.id && lhs.session == rhs.session
            && lhs.ts == rhs.ts && lhs.data == rhs.data
    }

    public static func newID() -> String {
        "evt_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20).lowercased()
    }

    public func encoded() throws -> String {
        try ProtocolJSON.encodeEnvelope(self)
    }

    public static func decode(_ text: String) throws -> Envelope {
        try decode(Data(text.utf8))
    }

    public static func decode(_ raw: Data) throws -> Envelope {
        if let obj = try? JSONSerialization.jsonObject(with: raw, options: []),
           let dict = obj as? [String: Any],
           let type = dict["type"] as? String,
           let id = dict["id"] as? String,
           let tsNum = dict["ts"] as? NSNumber,
           CFGetTypeID(tsNum) != CFBooleanGetTypeID(),
           let rawDataVal = dict["data"]
        {
            let session: String?
            if let s = dict["session"] {
                if s is NSNull {
                    session = nil
                } else if let str = s as? String {
                    session = str
                } else {
                    return try ProtocolJSON.decoder.decode(Envelope.self, from: raw)
                }
            } else {
                session = nil
            }
            var env = Envelope(type: type, id: id, session: session, ts: tsNum.doubleValue,
                               data: try JSONValue.from(jsonObject: rawDataVal))
            env.rawEnvelopeData = raw
            return env
        }
        return try ProtocolJSON.decoder.decode(Envelope.self, from: raw)
    }

    /// Decode `data` into a typed payload.
    public func payload<T: Decodable>(_ type: T.Type) throws -> T {
        if let rawEnvelopeData {
            return try ProtocolJSON.decoder.decode(TypedPayloadContainer<T>.self, from: rawEnvelopeData).data
        }
        return try data.decode(type)
    }
}

// MARK: - Typed payloads (client -> brain)

public struct DisplayInfo: Codable, Equatable, Sendable {
    public var id: UInt32
    public var width_pt: Double
    public var height_pt: Double
    public var scale: Double
    public var origin: [Double]  // [x, y] in Quartz global points (top-left origin)

    public init(id: UInt32, widthPt: Double, heightPt: Double, scale: Double, originX: Double, originY: Double) {
        self.id = id
        self.width_pt = widthPt
        self.height_pt = heightPt
        self.scale = scale
        self.origin = [originX, originY]
    }
}

public enum InputMode: String, Codable, CaseIterable, Sendable {
    case dryRun = "dry-run"
    case background
    case drive
}

public struct SessionCreate: Codable, Equatable, Sendable {
    public var client: String
    public var displays: [DisplayInfo]
    public var modes: [String]
    public var mode: String
    public var input_backend: String
    public var target_app: String?
    /// Optional features this client implements: "ax.query", "ax.read", "live", "voice.out".
    public var capabilities: [String]?

    public init(client: String = Skydrift.clientName, displays: [DisplayInfo], mode: InputMode, inputBackend: String, targetApp: String? = nil,
                capabilities: [String]? = Skydrift.capabilities) {
        self.client = client
        self.displays = displays
        self.modes = mode == .dryRun ? ["dry-run"] : ["dry-run", mode.rawValue]
        self.mode = mode.rawValue
        self.input_backend = inputBackend
        self.target_app = targetApp
        self.capabilities = capabilities
    }
}

// MARK: - Live mode (README: Live mode)

/// Live backends the app may start. Untested ones (the Qwen Omni stub) and
/// the offline fake stay reachable from `skydrift-client` for development only.
public enum LiveProviders {
    public static let appDefault = "gemini-live:gemini-4-live"
    public static let appVendors: Set<String> = ["gemini-live", "gemini", "openai-realtime", "realtime", "openai"]

    /// `spec` when the app may use it, else the default.
    public static func forApp(_ spec: String?) -> String {
        guard let s = spec, let vendor = s.split(separator: ":").first.map(String.init),
              appVendors.contains(vendor.lowercased()) else { return appDefault }
        return s
    }
}

public struct LiveStart: Codable, Equatable, Sendable {
    public var provider: String?
    public init(provider: String? = nil) { self.provider = provider }
}

public struct LiveState: Codable, Equatable, Sendable {
    public var on: Bool
    public var provider: String?
    public var fps: Double?
    public var error: String?
}

public struct LiveTranscript: Codable, Equatable, Sendable {
    public var role: String  // user | agent
    public var text: String
    public var final: Bool?
}

public struct LiveActivity: Codable, Equatable, Sendable {
    public var who: String  // user | agent
    public var active: Bool
    public var interrupted: Bool?
}

public struct AXQuery: Codable, Equatable, Sendable {
    public var query_id: String
    public var app: String?
    /// nil: the controls. "focus": only the focused control. "text": the text of the page in front.
    /// "text_beside": the text of the page in another window of that app.
    public var want: String?
}

/// The control with keyboard focus. Its value is never sent, only whether it has one.
public struct FocusedField: Codable, Equatable, Sendable {
    public var role: String
    public var label: String
    public var address_bar: Bool
    public var empty: Bool
    /// true: inside a web page. false: the app's own control. nil: could not tell.
    public var in_page: Bool?
    public init(role: String, label: String, addressBar: Bool, empty: Bool, inPage: Bool? = nil) {
        in_page = inPage
        self.role = role
        self.label = label
        address_bar = addressBar
        self.empty = empty
    }
}

/// One actionable element, frame in screenshot pixels of the latest frame.
public struct AXElementInfo: Codable, Equatable, Sendable {
    public var role: String
    public var title: String?
    public var label: String?
    public var placeholder: String?
    public var id: String?
    public var value: String?
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int
    public init(role: String, title: String? = nil, label: String? = nil, placeholder: String? = nil, id: String? = nil, value: String? = nil,
                x: Int, y: Int, w: Int, h: Int) {
        self.role = role
        self.title = title
        self.label = label
        self.placeholder = placeholder
        self.id = id
        self.value = value
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

public struct AXResult: Codable, Equatable, Sendable {
    public var query_id: String
    public var app: String?
    public var elements: [AXElementInfo]
    /// The app's window rectangles [x, y, w, h] in frame pixels.
    public var windows: [[Int]]?
    /// [width, height] of the frame these pixel coordinates belong to.
    public var frame: [Int]?
    /// The list is incomplete (node cap, time budget or an app that stopped
    /// answering), so "only one match" cannot be concluded from it.
    public var truncated: Bool
    /// The display whose frame pixels the coordinates use.
    public var display: UInt32?
    /// The answer to `want: "focus"` and to `want: "text"`.
    public var focused: FocusedField?
    public var text: String?
    public init(queryID: String, app: String?, elements: [AXElementInfo], windows: [[Int]]? = nil, frame: [Int]? = nil, truncated: Bool = false,
                display: UInt32? = nil, focused: FocusedField? = nil, text: String? = nil) {
        self.focused = focused
        self.text = text
        query_id = queryID
        self.app = app
        self.elements = elements
        self.windows = windows
        self.frame = frame
        self.truncated = truncated
        self.display = display
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        query_id = try c.decode(String.self, forKey: .query_id)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        elements = try c.decode([AXElementInfo].self, forKey: .elements)
        windows = try c.decodeIfPresent([[Int]].self, forKey: .windows)
        frame = try c.decodeIfPresent([Int].self, forKey: .frame)
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        display = try c.decodeIfPresent(UInt32.self, forKey: .display)
        focused = try c.decodeIfPresent(FocusedField.self, forKey: .focused)
        text = try c.decodeIfPresent(String.self, forKey: .text)
    }
}

/// How long hearing one utterance took, in milliseconds. For the log only.
public struct HeardTiming: Codable, Equatable, Sendable {
    /// Sound recorded, the silence at its end included.
    public var speech_ms: Int
    /// The silence that ended it; nil when a key did.
    public var pause_ms: Int?
    /// From that end until the words were ready to send.
    public var wait_ms: Int
    /// The part of `wait_ms` the speech model took.
    public var stt_ms: Int

    public init(speechMS: Int, pauseMS: Int?, waitMS: Int, sttMS: Int) {
        speech_ms = speechMS
        pause_ms = pauseMS
        wait_ms = waitMS
        stt_ms = sttMS
    }
}

/// One utterance with what the user was looking at when they began to speak,
/// so the brain can pick dictation, a shortcut, an AX click or vision.
public struct InputTextFinal: Codable, Equatable, Sendable {
    public var text: String
    public var focused_is_text: Bool
    public var focused_role: String
    public var app_name: String
    public var app_pid: Int32?
    /// Elements read while the user spoke; nil when there was no frame to map
    /// them to, or the frame's geometry changed since.
    public var ax_snapshot: AXResult?
    /// The display the client captures or is switching to.
    public var display: UInt32?
    /// True when the focused element is a browser address bar or search field.
    public var focused_is_address_bar: Bool?
    /// Text currently highlighted in the focused element (capped to 400 chars; nil when empty or secure).
    public var selected_text: String?
    public var heard: HeardTiming?
    public var deliberate: Bool?
    /// Pairs a hands-free wake preview with its final transcript.
    public var utterance_id: Int?
    public init(text: String, focusedIsText: Bool, focusedRole: String, appName: String, appPID: Int32? = nil, axSnapshot: AXResult? = nil,
                display: UInt32? = nil, focusedIsAddressBar: Bool? = nil, selectedText: String? = nil, heard: HeardTiming? = nil, deliberate: Bool? = nil,
                utteranceID: Int? = nil) {
        self.text = text
        focused_is_text = focusedIsText
        focused_role = focusedRole
        app_name = appName
        app_pid = appPID
        ax_snapshot = axSnapshot
        self.display = display
        focused_is_address_bar = focusedIsAddressBar
        selected_text = selectedText
        self.heard = heard
        self.deliberate = deliberate
        utterance_id = utteranceID
    }
}

public struct CommandResult: Codable, Equatable, Sendable {
    public var cmd_id: String
    public var ok: Bool
    public var at: Double
    public var error: String?
    public var observed: JSONValue?

    public init(cmdID: String, ok: Bool, at: Double, error: String? = nil, observed: JSONValue? = nil) {
        self.cmd_id = cmdID
        self.ok = ok
        self.at = at
        self.error = error
        self.observed = observed
    }
}

public struct CommandResults: Codable, Equatable, Sendable {
    public var results: [CommandResult]
    public init(results: [CommandResult]) { self.results = results }
}

public enum NackScope: String, Codable, Sendable {
    case userInput = "user-input"
    case escape
    case permission
}

public struct InputNack: Codable, Equatable, Sendable {
    public var scope: NackScope
    public var cmd_ids: [String]
    public var released: [String]
    public var stop_id: String?
    public init(scope: NackScope, cmdIDs: [String], released: [String], stopID: String? = nil) {
        self.scope = scope
        self.cmd_ids = cmdIDs
        self.released = released
        stop_id = stopID
    }
}

public struct StopAck: Codable, Equatable, Sendable {
    public var stop_id: String
    public var generation: Int

    public init(stopID: String, generation: Int) {
        stop_id = stopID
        self.generation = generation
    }
}

public struct ConfirmReply: Codable, Equatable, Sendable {
    public var confirm_id: String
    public var approved: Bool
    public init(confirmID: String, approved: Bool) {
        self.confirm_id = confirmID
        self.approved = approved
    }
}

public struct ClientState: Codable, Equatable, Sendable {
    public struct Point: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }
    public struct Focus: Codable, Equatable, Sendable { public var role: String; public var title: String }
    public var held: [String]
    public var frontmost_app: String?
    public var frontmost_pid: Int?
    public var pointer: Point
    public var ax_focus: Focus?
    public var custom_words: [String: String]?
    public init(held: [String], frontmostApp: String?, pointerX: Double, pointerY: Double, axFocus: (role: String, title: String)? = nil,
                customWords: [String: String]? = nil, frontmostPID: Int? = nil) {
        self.held = held
        self.frontmost_app = frontmostApp
        self.frontmost_pid = frontmostPID
        self.pointer = Point(x: pointerX, y: pointerY)
        self.ax_focus = axFocus.map { Focus(role: $0.role, title: $0.title) }
        self.custom_words = customWords.map(CustomWords.sanitize)
    }
}

public struct FrameMeta: Codable, Equatable, Sendable {
    public var seq: UInt32
    public var width: Int
    public var height: Int
    public var display: UInt32
    public var scale: Double
    public var review_id: String?
    public var changed_rect: [Int]?  // [x, y, w, h] in frame pixels; [] = unchanged (heartbeat)
    /// Screen area the frame shows, `[x, y, w, h]` in global points, when it is
    /// a crop (the target app's windows) rather than the whole display.
    public var region: [Double]?
    /// Target-app capture: the number of the app's windows in the frame. A
    /// change (a dialog or sheet opened) always matters, however small.
    public var windows: Int?
    public init(seq: UInt32, width: Int, height: Int, display: UInt32, scale: Double, changedRect: [Int]?, region: [Double]? = nil,
                windows: Int? = nil) {
        self.seq = seq
        self.width = width
        self.height = height
        self.display = display
        self.scale = scale
        self.changed_rect = changedRect
        self.region = region
        self.windows = windows
    }
}

/// Only the server's negotiated, literal correction path accepts this.
public struct SpeechCorrection: Codable, Equatable, Sendable {
    public var text: String
    public var stop_id: String
    public var app_name: String
    public var app_pid: Int
    public var display: UInt32
    public var frame_seq: UInt32

    public init(text: String, stopID: String, app: String, pid: Int, display: UInt32, frame: UInt32) {
        self.text = text
        self.stop_id = stopID
        self.app_name = app
        self.app_pid = pid
        self.display = display
        self.frame_seq = frame
    }
}

// MARK: - Typed payloads (brain -> client)

public struct SessionCreated: Codable, Equatable, Sendable {
    public var session: String
    public var brain: String?
    public var provider: String?
    public var decider: String?
    public var speech_previews: Bool?
    public var speech_gate: Bool?
    public var wake_shortcut_preview: Bool?
    public var held_shortcut_preview: Bool?
    public var stop_barrier: Bool?
    public var voice_correction_shortcut: Bool?
    public var app_planner_policy: Int?
    public var planner_status: String?
    public var model_configuration: JSONValue?

    public var modelConfiguration: ModelRoutingConfiguration? {
        guard let fields = model_configuration?.object else { return nil }
        return ModelRoutingConfiguration(fields)
    }
}

/// What the connected brain configured, not confirmation of availability or use.
/// Unknown or malformed fields never block the rest of the session handshake.
public struct ModelRoutingConfiguration: Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case loopback
        case nonLoopback = "non_loopback"
        case notConfigured = "not_configured"
        case nonLoopbackUnsupported = "non_loopback_unsupported"
        case imagesDisabled = "images_disabled"
        case unsupported
        case builtIn = "built_in"
        case scripted
        case unknown
    }

    public let planner: Status
    public let textDecider: Status
    public let timing: Status
    public let vision: Status

    init(_ fields: [String: JSONValue]) {
        func status(_ key: String) -> Status {
            guard let raw = fields[key]?.string else { return .unknown }
            return Status(rawValue: raw) ?? .unknown
        }
        planner = status("planner")
        textDecider = status("text_decider")
        timing = status("timing")
        vision = status("vision")
    }
}

public enum AgentLabel: String, Codable, CaseIterable, Sendable {
    case listening = "Listening"
    case thinking = "Thinking"
    case working = "Working"
    case paused = "Paused"
    case waiting = "Waiting for you"
    case idle = "Idle"
}

public struct LabelUpdated: Codable, Equatable, Sendable {
    public var label: String
    public var detail: String?
    public init(label: String, detail: String? = nil) {
        self.label = label
        self.detail = detail
    }
    public var known: AgentLabel { AgentLabel(rawValue: label) ?? .working }
}

public struct WireCommand: Codable, Equatable, Sendable {
    public struct Target: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var display: UInt32?
    }
    public var cmd_id: String
    public var line: String
    public var verb: String?
    public var args: [String: JSONValue]?
    public var target: Target?
    public var mode: String?
    /// Newest frame seq the model had seen when it wrote this line.
    public var frame_seq: UInt32?
    /// Optional native fence for the small protected voice-correction route.
    public var required_foreground_pid: Int32?
    public var draft_id: String?
    /// "window": scroll at the center of the target window; the X Y of the
    /// line count only when no window is found.
    public var anchor: String?
    public init(cmdID: String, line: String = "", frameSeq: UInt32? = nil, mode: String? = nil, anchor: String? = nil,
                verb: String? = nil, args: [String: JSONValue]? = nil, requiredForegroundPID: Int32? = nil, draftID: String? = nil) {
        self.cmd_id = cmdID
        self.line = line
        self.verb = verb
        self.args = args
        self.frame_seq = frameSeq
        self.mode = mode
        self.anchor = anchor
        self.required_foreground_pid = requiredForegroundPID
        self.draft_id = draftID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cmd_id = try c.decode(String.self, forKey: .cmd_id)
        line = try c.decodeIfPresent(String.self, forKey: .line) ?? ""
        verb = try c.decodeIfPresent(String.self, forKey: .verb)
        args = try c.decodeIfPresent([String: JSONValue].self, forKey: .args)
        target = try c.decodeIfPresent(Target.self, forKey: .target)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        frame_seq = try c.decodeIfPresent(UInt32.self, forKey: .frame_seq)
        anchor = try c.decodeIfPresent(String.self, forKey: .anchor)
        required_foreground_pid = try c.decodeIfPresent(Int32.self, forKey: .required_foreground_pid)
        draft_id = try c.decodeIfPresent(String.self, forKey: .draft_id)
    }
}

public struct CommandsEvent: Codable, Equatable, Sendable {
    public var cmds: [WireCommand]
    public var turn: String?
    public var frame_seq: UInt32?
    public init(cmds: [WireCommand], turn: String? = nil, frameSeq: UInt32? = nil) {
        self.cmds = cmds
        self.turn = turn
        self.frame_seq = frameSeq
    }
}

public struct SafetyEvent: Codable, Equatable, Sendable {
    public var cmd_id: String
    public var risk: Double?
    public var outcome: String?
    public var reason: String?
}

public struct ConfirmRequest: Codable, Equatable, Sendable {
    public var confirm_id: String
    public var cmd_id: String?
    public var summary: String
    public var countdown_s: Double
    public var manual_required: Bool?
    public init(confirmID: String, cmdID: String?, summary: String, countdown: Double) {
        self.confirm_id = confirmID
        self.cmd_id = cmdID
        self.summary = summary
        self.countdown_s = countdown
        self.manual_required = nil
    }
}

public struct InkDraw: Codable, Equatable, Sendable {
    public var shape: String

    public static func isCallout(_ shape: String) -> Bool {
        shape == "box" || shape == "label" || shape == "circleAnnotation" || OutlinePreset(rawValue: shape) != nil
    }
    public var params: JSONValue
    public var color: String?
    public var ttl_ms: Int?
    /// Caption of a label or box; `text` shapes carry it in `params`.
    public var text: String?
    /// The frame `params` are pixels of.
    public var frame_seq: UInt32?
    public init(shape: String, params: JSONValue, color: String? = nil, ttlMs: Int? = nil, text: String? = nil, frameSeq: UInt32? = nil) {
        self.shape = shape
        self.params = params
        self.color = color
        self.ttl_ms = ttlMs
        self.text = text
        frame_seq = frameSeq
    }
}

public struct SayEvent: Codable, Equatable, Sendable { public var text: String }

public struct TaskUpdated: Codable, Equatable, Sendable {
    public var task_id: String
    public var state: String
    public var title: String
    public var notes: [String]?
    public init(taskID: String, state: String, title: String, notes: [String]? = nil) {
        self.task_id = taskID
        self.state = state
        self.title = title
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Task ids may arrive as numbers (the Python task store uses ints).
        if let s = try? c.decode(String.self, forKey: .task_id) {
            task_id = s
        } else {
            task_id = String(try c.decode(Int.self, forKey: .task_id))
        }
        state = try c.decode(String.self, forKey: .state)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        if let list = try? c.decode([String].self, forKey: .notes) {
            notes = list
        } else if let one = try? c.decode(String.self, forKey: .notes) {
            notes = [one]
        } else {
            notes = nil
        }
    }
}

public struct ClockReport: Codable, Equatable, Sendable {
    public var cmd_id: String
    public var obs: Double?
    public var net: Double?
    public var inf: Double?
    public var line: Double?
    public var disp: Double?
    public var app: Double?
    public var fb: Double?
}

public struct ErrorEvent: Codable, Equatable, Sendable {
    public var code: String
    public var message: String
}

public enum Skydrift {
    public static let version = "0.2.1"
    public static let clientName = "OpenSkyDiver.app/0.2.1"
    /// Value put in kCGEventSourceUserData on every event Skydrift posts, so the
    /// listen-only tap can tell agent input from user input. Same as the Python core.
    public static let eventTag: Int64 = 0x05C7_D1FE
    public static let defaultBrainURL = "ws://127.0.0.1:8765/v1/session"
    public static let capabilities = ["ax.query", "ax.read", "live", "voice.out", "stop_barrier"]
}
