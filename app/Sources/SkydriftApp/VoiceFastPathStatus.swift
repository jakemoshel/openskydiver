import SkydriftClient

/// Settings may show what is selected or on disk before it has been loaded.
/// These labels are observations, not actions that start or install a model.
struct SpeechModelReadiness: Equatable {
    let model: String
    let status: String

    init(version: VoiceModelVersion, state: ParakeetVoiceEngine.ModelState, filesFound: Bool) {
        model = switch version {
        case .unified: "Parakeet Unified"
        case .v3: "Parakeet v3"
        case .parakeetMLX: "Parakeet v3 (8-bit)"
        }
        status = switch state {
        case .idle: filesFound ? "Files found, not loaded" : "Not installed"
        case .downloading: version == .parakeetMLX ? "Loading" : "Preparing"
        case .ready: "Loaded"
        case .failed: "Couldn’t load"
        }
    }
}

/// Negotiation describes what the connected brain supports. Eligibility
/// describes the app's current mode and permissions, not a prediction that a
/// particular request, target app or display will pass the runtime checks.
enum VoiceShortcutEligibility: String, Equatable {
    case liveVideo = "Not used in Live video"
    case needsHandsFree = "Needs Hands-free"
    case needsHoldToTalk = "Needs Hold to Talk"

    enum Trigger: Equatable { case wakePhrase, holdToTalk }
    case microphoneOff = "Microphone access is off"
    case screenOff = "Screen Recording is off"
    case disconnected = "Brain not connected"
    case unsupported = "Not supported by this brain"
    case needsDrive = "Needs unrestricted Drive mode"
    case modelNotLoaded = "Speech model not loaded"
    case readyWhenListening = "Eligible when listening"
    case listeningEligible = "Eligible while listening"

    init(trigger: Trigger, liveVideo: Bool, handsFree: Bool, microphoneAllowed: Bool, screenAllowed: Bool,
         connected: Bool, negotiated: Bool, drive: Bool, modelLoaded: Bool, listening: Bool) {
        if liveVideo { self = .liveVideo }
        else if trigger == .wakePhrase && !handsFree { self = .needsHandsFree }
        else if trigger == .holdToTalk && handsFree { self = .needsHoldToTalk }
        else if !microphoneAllowed { self = .microphoneOff }
        else if !screenAllowed { self = .screenOff }
        else if !connected { self = .disconnected }
        else if !negotiated { self = .unsupported }
        else if !drive { self = .needsDrive }
        else if !modelLoaded { self = .modelNotLoaded }
        else { self = listening ? .listeningEligible : .readyWhenListening }
    }
}
