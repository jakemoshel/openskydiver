import AppKit
import Foundation
import SkydriftCore

/// Connects the on-device voice engine to a session: each finished utterance
/// goes to the brain with its context, and what it asks for replaces what runs.
extension ClientSession {
    /// Route `voice` into this session. Call again for each new session; the
    /// engine keeps running across reconnects.
    @MainActor public func attach(_ voice: ParakeetVoiceEngine) {
        voice.boundApp = { [weak self] in self?.utteranceApp() }
        voice.prefetchAX = { [weak self] app in await self?.prefetchAX(app) }
        voice.onSpeechStarted = { [weak self, weak voice] app in
            self?.speechStarted(app: app, deliberate: voice?.mode == .holdToTalk, utteranceID: voice?.activeUtteranceID)
        }
        voice.onSpeechPreview = { [weak self] text, app, stable, gateOnly, focus in
            self?.sendSpeechPreview(text, app: app, stablePrefix: stable, gateOnly: gateOnly, focus: focus)
        }
        voice.speechPreviewsAvailable = { [weak self] in self?.canSendSpeechPreview(gateOnly: false) == true }
        voice.wakeShortcutsAvailable = { [weak self] in self?.supportsWakeShortcutPreview == true }
        voice.heldShortcutsAvailable = { [weak self] in self?.supportsHeldShortcutPreview == true }
        voice.onHeldShortcutPreview = { [weak self] text, app, focus, id in
            self?.sendWakeShortcutPreview(text, app: app, focus: focus, utteranceID: id, deliberate: true) == true
        }
        voice.onShortcutPreviewInvalidated = { [weak self] id, deliberate, app in
            self?.invalidateShortcutPreview(utteranceID: id, deliberate: deliberate, app: app)
        }
        voice.interruptibleWorkActive = { [weak self] in
            guard let self else { return false }
            return self.hasVoiceInterruptibleWork || self.spokenCorrection != nil
        }
        voice.onControlPartial = { [weak self] text in self?.consumeSpokenPartialStop(text) == true }
        voice.onFinalControl = { [weak self] text in
            guard let self else { return false }
            if self.spokenCorrection != nil {
                // A replacement still needs its protected final context.
                guard SpokenRunStop.isPlainNo(text) || SpokenRunStop.isLeadingStop(text) else { return false }
                self.endSpokenCorrection(warn: false)
                return true
            }
            return self.consumeSpokenStop(text, deliberate: self.deliberateSpeech != nil)
        }
        voice.onAddressedControlPartial = { [weak self] text in
            guard let self, SpokenRunStop.isAddressedAbort(text) || SpokenRunStop.isRepeatedAbort(text) else { return }
            if self.spokenCorrection != nil { self.endSpokenCorrection(warn: false) }
            else if self.hasVoiceInterruptibleWork { self.userStop() }
        }
        voice.onWakeShortcutPreview = { [weak self] text, app, focus, id in
            self?.sendWakeShortcutPreview(text, app: app, focus: focus, utteranceID: id) == true
        }
        voice.onSpeechPreviewCancelled = { [weak self] in self?.cancelSpeechPreview() }
        voice.onTranscript = { [weak self] text, context, ax in self?.sendTranscript(text, context: context, ax: ax) }
        stopVoice = { [weak voice] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { voice?.cancel() }
            } else {
                DispatchQueue.main.async { voice?.cancel() }
            }
        }
    }

    /// The app an utterance is about: the session's target when there is one,
    /// else the app the user works in, never Skydrift.
    func utteranceApp() -> BoundApp? {
        guard let target = config.targetApp else { return Apps.lastNonSelfFrontmostApp }
        return AXSearch.app(target: target, bound: capturer?.bound).map { BoundApp(pid: $0.processIdentifier, name: $0.localizedName ?? target) }
    }

    /// Something was said. While a task runs it may be meant for someone else,
    /// so the task goes on until the brain has read the words and says
    /// "Paused". Holding the talk key is meant for us: `deliberate`.
    public func speechStarted(app: BoundApp?, deliberate: Bool, utteranceID: Int? = nil) {
        if spokenCorrection != nil { return rejectSpokenCorrection() }
        if deliberate, let utteranceID, let app { deliberateSpeech = (utteranceID, app) }
        else { deliberateSpeech = nil }
        voiceInterruptedRun = working || overlay?.model.confirm != nil
        voicePreviewDispatched = false
        if working, !deliberate { voice.flush() } else { bargeIn(app: app, deliberate: deliberate, utteranceID: utteranceID) }
    }

    /// Recognize a spoken abort locally, before waiting for a final transcript
    /// or sending anything to a decision model. The same hard stop releases
    /// input and rejects late commands; a fresh request can steer afterwards.
    @discardableResult public func consumeSpokenStop(_ text: String, deliberate: Bool = false) -> Bool {
        guard hasVoiceInterruptibleWork else { return false }
        guard (deliberate && SpokenRunStop.matches(text)) || SpokenRunStop.isAddressedAbort(text)
                || SpokenRunStop.isRepeatedAbort(text) else {
            // An unaddressed final control must not fall through to the brain as a new task.
            return SpokenRunStop.matches(text) || SpokenRunStop.isRepeatPrefix(text)
        }
        voiceInterruptedRun = false
        voicePreviewDispatched = false
        userStop()
        return true
    }

    /// A leading No during an active hold stops the old request just as Stop
    /// does. Only this utterance may finish, and only its final can redirect.
    @discardableResult public func consumeSpokenPartialStop(_ text: String) -> Bool {
        if SpokenRunStop.isRepeatedAbort(text) {
            if spokenCorrection != nil { endSpokenCorrection(warn: false); return true }
            return consumeSpokenStop(text)
        }
        if spokenCorrection != nil {
            if SpokenRunStop.isLeadingStop(text) { endSpokenCorrection(warn: false) }
            return true
        }
        if hasVoiceInterruptibleWork, SpokenRunStop.isLeadingNo(text), let speech = deliberateSpeech,
           supportsVoiceCorrectionShortcut, connection.isOpen, config.mode == .drive, config.driveConsent,
           config.targetApp == nil, let mapping = latest, mapping.display.id == captureDisplay,
           utteranceApp()?.pid == speech.app.pid, let frame = history.latest,
           clock.now() - frame.ts <= Self.correctionFrameAge {
            hardStop(keepMicrophone: true)
            guard let stopID = stopBarrier.pendingID else {
                userStop()
                return true
            }
            let id = UUID()
            spokenCorrection = ProtectedSpokenCorrection(id: id, utteranceID: speech.id, app: speech.app,
                                                         mapping: mapping, frame: frame.seq, stopID: stopID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.spokenCorrection?.id == id else { return }
                self.rejectSpokenCorrection()
            }
            return true
        }
        let deliberate = deliberateSpeech != nil
        guard deliberate || SpokenRunStop.isAddressedAbort(text) else { return false }
        return consumeSpokenStop(text, deliberate: deliberate)
    }

    /// Do not let a protected final fall through to dictation or offline
    /// retry. The original utterance ID belongs to the stopped request.
    @discardableResult public func finishSpokenCorrection(_ text: String, context: VoiceContext) -> Bool {
        guard var correction = spokenCorrection else { return false }
        if SpokenRunStop.isPlainNo(text) || SpokenRunStop.isLeadingStop(text) {
            endSpokenCorrection(warn: false)
            return true
        }
        guard correction.accepts(context),
              let replacement = SpokenRunStop.correctionShortcut(text), hasCurrentCorrectionView(correction) else {
            rejectSpokenCorrection()
            return true
        }
        correction.receivedFinal = true
        correction.shortcut = replacement
        spokenCorrection = correction
        stopVoice?()  // the microphone is not retained during ACK or focus verification
        if correction.acknowledged, stopBarrier.pendingID == nil {
            resolveSpokenCorrection(correction.id)
        } else if stopBarrier.pendingID == correction.stopID {
            holdSpokenCorrection(correction.id, stopID: correction.stopID)
        } else {
            rejectSpokenCorrection()
        }
        return true
    }

    func resolveSpokenCorrection(_ id: UUID) {
        guard let correction = spokenCorrection, correction.id == id,
              correction.acknowledged, stopBarrier.pendingID == nil, correction.receivedFinal,
              let replacement = correction.shortcut, hasCurrentCorrectionView(correction) else {
            return rejectSpokenCorrection()
        }
        let pid = correction.app.pid
        axWork.async { [weak self] in
            let focus = AXSearch.focusedTextFieldSnapshot(for: pid)
            DispatchQueue.main.async {
                guard let self, self.spokenCorrection?.id == id else { return }
                guard self.stopBarrier.pendingID == nil, Self.isSafeCorrectionFocus(focus),
                      self.hasCurrentCorrectionView(correction), let frame = self.history.latest else {
                    return self.rejectSpokenCorrection()
                }
                self.spokenCorrection = nil
                self.deliberateSpeech = nil
                self.executor.bind(to: correction.app.pid)
                self.followDisplay(of: correction.app.pid)
                self.resumeInput()
                self.publishState(force: true)
                // Typed routing applies user aliases and can fall back to a
                // planner. A protected correction must do neither.
                self.send(EventType.inputSpeechCorrect, SpeechCorrection(
                    text: replacement, stopID: correction.stopID, app: correction.app.name,
                    pid: Int(correction.app.pid), display: correction.mapping.display.id, frame: frame.seq
                ))
            }
        }
    }

    public func discardPendingSpokenCorrection() { rejectSpokenCorrection() }

    func rejectSpokenCorrection() { endSpokenCorrection(warn: true) }

    private func endSpokenCorrection(warn: Bool) {
        guard spokenCorrection != nil else { return }
        spokenCorrection = nil
        deliberateSpeech = nil
        clearHeldSpokenCorrection()
        // The safety stop already happened at the first partial. Preserve
        // its outstanding acknowledgement instead of creating another stop.
        if stopped { stopVoice?() }
        else { userStop() }
        if warn { overlay?.model.showError("Stopped. Repeat the new request.") }
    }

    private static let correctionFrameAge = 1.5

    private func hasCurrentCorrectionView(_ correction: ProtectedSpokenCorrection) -> Bool {
        guard supportsVoiceCorrectionShortcut, connection.isOpen, stopped,
              utteranceApp() == correction.app, Apps.frontmost?.processIdentifier == correction.app.pid,
              latest == correction.mapping, captureDisplay == correction.mapping.display.id,
              let frame = history.latest, frame.seq >= correction.frame else { return false }
        return clock.now() - frame.ts <= Self.correctionFrameAge
    }

    static func isSafeCorrectionFocus(_ focus: FocusedElement) -> Bool {
        !focus.role.isEmpty && focus.role != "AXSecureTextField" && !focus.isTextField
            && !focus.isAddressBar && focus.selectedText?.isEmpty != false
    }

    /// A new request: stop the running action and aim what follows at `app`.
    public func bargeIn(app: BoundApp?, deliberate: Bool = false, utteranceID: Int? = nil) {
        if spokenCorrection != nil { return rejectSpokenCorrection() }
        let redirect = deliberate ? beginSteeringBarrier() : nil
        halt(nack: nil)
        voice.flush()
        executor.bind(to: app?.pid)
        let display = followDisplay(of: app?.pid)  // before `prefetchAX` maps the app's elements
        var info: [String: JSONValue] = ["deliberate": .bool(deliberate)]
        if supportsWakeShortcutPreview || supportsHeldShortcutPreview, let utteranceID {
            info["utterance_id"] = .number(Double(utteranceID))
            info["display"] = .number(Double(display))
            if let app {
                info["app_pid"] = .number(Double(app.pid))
                info["app_name"] = .string(app.name)
            }
            publishState()  // bind readiness to the current app, not the last periodic tick
        }
        if let redirect { info["stop_id"] = .string(redirect) }
        send(EventType.inputBargeIn, info)
        if deliberate, config.requiresAppPlannerPolicy, connection.isOpen, !stopped {
            capturer?.requestFreshFrame(on: display)
        }
    }

    /// Read `app`'s elements while the user is still speaking.
    @MainActor func prefetchAX(_ app: BoundApp?) async -> AXResult? {
        guard let app, let mapping = expectedMapping else { return nil }
        let id = "utt_" + UUID().uuidString.lowercased()
        if prefetched.count > 8 { prefetched.removeAll() }  // utterances that were never sent
        prefetched[id] = mapping
        return await withCheckedContinuation { c in
            axWork.async {
                let running = NSRunningApplication(processIdentifier: app.pid)
                let snap = AXSearch.snapshot(of: running, mapping: mapping)
                c.resume(returning: AXResult(queryID: id, app: snap.app, elements: snap.elements,
                                             windows: AXSearch.windowRects(of: running, mapping: mapping),
                                             frame: [mapping.shotW, mapping.shotH], truncated: snap.truncated,
                                             display: mapping.display.id))
            }
        }
    }

    public func canSendSpeechPreview(gateOnly: Bool = false) -> Bool {
        supportsSpeechPreviews && connection.isOpen && stopBarrier.pendingID == nil
            && !working && !stopped && (!gateOnly || supportsSpeechGate)
    }

    public func sendSpeechPreview(_ text: String, app: BoundApp?, stablePrefix: String = "", gateOnly: Bool = false,
                                  focus: FocusedElement = .none) {
        guard canSendSpeechPreview(gateOnly: gateOnly), let app else { return }
        voicePreviewDispatched = true
        struct Preview: Encodable {
            let text: String
            let app_pid: pid_t
            let stable_prefix: String?
            let gate_only: Bool?
            let focused_is_text: Bool
            let focused_is_address_bar: Bool
            let focused_role: String
            let selected_text: String?
        }
        send(EventType.inputTextPreview, Preview(text: text, app_pid: app.pid,
                                               stable_prefix: supportsSpeechGate ? stablePrefix : nil,
                                               gate_only: supportsSpeechGate ? gateOnly : nil,
                                               focused_is_text: focus.isTextField,
                                               focused_is_address_bar: focus.isAddressBar,
                                               focused_role: focus.role,
                                               selected_text: focus.role == "AXSecureTextField" ? nil : AXSearch.cleanSelectedText(focus.selectedText)))
    }

    /// Do not send arbitrary hands-free partial text to the planner.
    public func sendWakeShortcutPreview(_ text: String, app: BoundApp?, focus: FocusedElement, utteranceID: Int,
                                       deliberate: Bool = false) -> Bool {
        guard (deliberate ? supportsHeldShortcutPreview : supportsWakeShortcutPreview), connection.isOpen, !working, !stopped,
              stopBarrier.pendingID == nil, config.mode == .drive, config.targetApp == nil,
              let app, let display = captureDisplay,
              latest?.display.id == display, !focus.isTextField, !focus.isAddressBar,
              focus.role != "AXSecureTextField", focus.selectedText?.isEmpty != false else { return false }
        voicePreviewDispatched = true
        var info: [String: JSONValue] = [
            "text": .string(text), "stable_prefix": .string(text), "app_pid": .number(Double(app.pid)),
            "gate_only": .bool(true), "utterance_id": .number(Double(utteranceID)),
            "focused_is_text": .bool(false), "focused_is_address_bar": .bool(false),
            "focused_role": .string(focus.role), "display": .number(Double(display)),
        ]
        if deliberate, let target = WakeShortcutSpeech.appTarget(text) {
            guard !WakeShortcutSpeech.isAddressed(text), let name = AppCatalog.voiceAppTarget(target, in: AppCatalog.installed()) else { return false }
            info["resolved_app"] = .string(name)
        }
        info[deliberate ? "shortcut_only" : "wake_only"] = .bool(true)
        send(EventType.inputTextPreview, info)
        return true
    }

    public func invalidateShortcutPreview(utteranceID: Int, deliberate: Bool, app: BoundApp?) {
        guard !stopped, let app, connection.isOpen, (deliberate ? supportsHeldShortcutPreview : supportsWakeShortcutPreview) else { return }
        let info: [String: JSONValue] = [
            "text": .string(" "), "shortcut_invalidated": .bool(true), "gate_only": .bool(true),
            "utterance_id": .number(Double(utteranceID)), "app_pid": .number(Double(app.pid)),
            (deliberate ? "shortcut_only" : "wake_only"): .bool(true),
        ]
        send(EventType.inputTextPreview, info)
    }

    public func cancelSpeechPreview() {
        deliberateSpeech = nil
        if spokenCorrection != nil { return rejectSpokenCorrection() }
        voicePreviewDispatched = false
        guard supportsSpeechPreviews, connection.isOpen else { return }
        send(EventType.inputTextPreview, ["text": ""])
    }

    /// Send one finished utterance. False when there is no connection.
    @discardableResult
    public func sendTranscript(_ text: String, context: VoiceContext, ax: AXResult?) -> Bool {
        if finishSpokenCorrection(text, context: context) { return true }
        deliberateSpeech = nil
        if consumeSpokenStop(text) { return true }
        if stopped && SpokenRunStop.matches(text) { return true }
        if holdTranscriptIfStopping(text, context) { return true }
        voiceInterruptedRun = false
        voicePreviewDispatched = false
        guard connection.isOpen, !config.requiresAppPlannerPolicy || sessionID != nil else { return false }
        resumeInput()
        // A long utterance can outlast the planner's screen freshness window.
        // Refresh the current display without rebinding an in-flight task.
        if config.requiresAppPlannerPolicy, let display = captureDisplay {
            capturer?.requestFreshFrame(on: display)
        }
        send(EventType.inputTextFinal, working ? payloadWhileWorking(text, context: context, ax: ax)
            : finalPayload(text, context: context, ax: ax))
        return true
    }

    /// Nothing is aimed at the new app yet: `label` does it when the brain
    /// pauses the task for these words. They name the display to expect then.
    func payloadWhileWorking(_ text: String, context: VoiceContext, ax: AXResult?) -> InputTextFinal {
        nextApp = context.app.map { ($0, clock.now() + Self.judgingTime) }
        let display = homeDisplay(of: context.app?.pid) ?? captureDisplay
        var p = finalPayload(text, context: context, ax: ax?.display == display ? ax : nil)
        p.display = capturing ? display : nil
        return p
    }

    /// The snapshot is dropped when its pixels fit neither the newest frame
    /// nor the display capture is moving to: the target window moved, or the
    /// move failed, and they would point elsewhere.
    func finalPayload(_ text: String, context: VoiceContext, ax: AXResult?) -> InputTextFinal {
        let mapping = ax.flatMap { prefetched.removeValue(forKey: $0.query_id) }
        let fits = mapping != nil && (mapping == latest || mapping == capturer?.expectedMapping)
        let selected = context.focused.role == "AXSecureTextField"
            ? nil : AXSearch.cleanSelectedText(context.focused.selectedText)
        return InputTextFinal(text: text, focusedIsText: context.focused.isTextField, focusedRole: context.focused.role,
                              appName: context.app?.name ?? "", appPID: context.app?.pid,
                              axSnapshot: fits ? ax : nil, display: captureDisplay,
                              focusedIsAddressBar: context.focused.isAddressBar,
                              selectedText: selected, heard: context.heard, deliberate: context.deliberate ? true : nil,
                              utteranceID: (supportsWakeShortcutPreview || supportsHeldShortcutPreview) ? context.utteranceID : nil)
    }

    // MARK: - ChatGPT sign-in (the answers arrive in `events.auth`)

    public func verifyCloudPlanner() { send("planner.verify", [String: String]()) }

    public func requestChatGPTStatus() { send(EventType.authChatGPTStatus, [String: String]()) }
    public func startChatGPTLogin() { send(EventType.authChatGPTLogin, [String: String]()) }
}


struct ProtectedSpokenCorrection: Sendable {
    let id: UUID
    let utteranceID: Int
    let app: BoundApp
    let mapping: Mapping
    let frame: UInt32
    let stopID: String
    var acknowledged = false
    var receivedFinal = false
    var shortcut: String?

    func accepts(_ context: VoiceContext) -> Bool {
        !receivedFinal && context.deliberate && context.utteranceID == utteranceID && context.app == app
            && ClientSession.isSafeCorrectionFocus(context.focused)
    }
}

/// Treat a leading stop/no or a clearly punctuated correction as control, not
/// dictation. The caller applies this only to a current run. Don't scan for
/// these words in arbitrary prose (e.g. "write no" or "open Stopwatch").
enum SpokenRunStop {
    private static let lead = #"^\s*(?:(?:hey|okay|ok|please)[,\s]+)?(?:(?:open\s*sky\s*(?:diver|drive)|skydrift)[,\s]+)?"#
    private static let stop = #"stop\b(?=\s*(?:[,;.!?—–]|$)|\s+(?:it|this|that|now|please|the run)\b)"#
    private static let no = #"no\b(?=\s*[.!?]*\s*$|[,\s]+(?:wait|stop|actually|instead|don.?t|open|switch|click|scroll)\b)"#
    private static let command = "(?:" + stop + "|" + no + ")"
    private static let leading = "(?i)" + lead + command
    private static let correction = #"(?i)(?:[.!?—–]\s*"# + command + #"|\bno[,\s]+(?:wait|stop|actually|instead)\b)"#
    // Speech engines often separate an interruption with a comma rather
    // than a sentence break. Only accept that weak separator after a clear
    // desktop command, not after dictation such as "type 1, stop, 3".
    private static let commandTail = "(?i)" + lead
        + #"(?:open|launch|switch to|scroll|click|press)\s+[^!?;,.]+[,;]\s*"# + command

    private static let spokenAddress = #"(?i)(?:^|[.!?,;—–]\s*)(?:(?:hey|hi|okay|ok|please)[,\s]+)?(?:open\s*sky\s*(?:diver|drive)|skydrift)[,\s]+"#
    private static let trailingAbort = #"(?:stop(?:\s+(?:it|this|that|now|please|the run))?|no)\s*[.!?]*\s*$"#

    private static let leadingRegex = compile(leading)
    private static let correctionRegex = compile(correction)
    private static let commandTailRegex = compile(commandTail)
    private static let addressedAbortRegex = compile(spokenAddress + trailingAbort)
    private static let leadingNoRegex = compile("(?i)^\\s*" + no)
    private static let plainNoRegex = compile(#"(?i)^\s*no\s*[.!?]*\s*$"#)
    private static let leadingStopRegex = compile("(?i)" + lead + stop)

    private static func compile(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func hasMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    static func isAddressedAbort(_ text: String) -> Bool {
        hasMatch(addressedAbortRegex, in: text)
    }

    private static func repetition(_ text: String) -> (word: Substring, count: Int)? {
        let words = text.lowercased().split { $0.isWhitespace || $0.isPunctuation }
        guard let word = words.first, word == "stop" || word == "no",
              words.allSatisfy({ $0 == word }) else { return nil }
        return (word, words.count)
    }

    static func isRepeatedAbort(_ text: String) -> Bool {
        guard let repeatPhrase = repetition(text) else { return false }
        return repeatPhrase.count >= (repeatPhrase.word == "stop" ? 4 : 3)
    }

    static func isRepeatPrefix(_ text: String) -> Bool {
        repetition(text) != nil
    }

    static func isLeadingNo(_ text: String) -> Bool {
        hasMatch(leadingNoRegex, in: text)
    }

    static func isPlainNo(_ text: String) -> Bool {
        hasMatch(plainNoRegex, in: text)
    }

    static func isLeadingStop(_ text: String) -> Bool {
        hasMatch(leadingStopRegex, in: text)
    }

    static func correctionShortcut(_ text: String) -> String? {
        let words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
        // Refuse arbitrary apps, URLs, missing terminal «instead», and tails.
        guard words.count == 4, words[0] == "no" || words[0] == "no,",
              ["instead", "instead.", "instead!", "instead?"].contains(String(words[3])) else { return nil }
        if words[1] == "scroll" && (words[2] == "up" || words[2] == "down") {
            return "scroll \(words[2])"
        }
        guard words[1] == "open" else { return nil }
        switch words[2] {
        case "calculator": return "open Calculator"
        case "calendar": return "open Calendar"
        case "finder": return "open Finder"
        case "notes": return "open Notes"
        case "textedit": return "open TextEdit"
        default: return nil
        }
    }

    static func matches(_ text: String) -> Bool {
        hasMatch(leadingRegex, in: text)
            || hasMatch(correctionRegex, in: text)
            || hasMatch(commandTailRegex, in: text)
    }
}
