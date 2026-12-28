import AppKit
import SkydriftClient
import SkydriftCore
import Foundation

/// The one ON/OFF switch. It opens the microphone for on-device speech, or the
/// continuous stream to Gemini when Live video is picked.
extension AppState {
    var isOn: Bool { live || voice.isOn }

    var canStop: Bool {
        isOn || voice.state == .transcribing || session?.working == true || !pendingText.isEmpty
    }

    func toggle() { canStop ? turnOff() : turnOn() }

    func turnOn() {
        guard !isOn, liveVideo || localVoiceEnabled else { return }
        AppLog.shared.write("microphone turned on")
        permissions.refresh()
        if liveVideo { startLive() } else { voice.turnOn() }
        if status != .connected && status != .connecting { connect() }
        syncPill()
    }

    /// Explicit Stop discards pending speech. Only releasing a held key submits it.
    func turnOff() {
        pendingText.removeAll()
        if live { endLive() }
        if let session {
            session.userStop()
        } else {
            voice.cancel()
            overlay.model.stopAll()
        }
        syncPill()
    }

    func shortcutDown() {
        // A deliberate hold can steer running work. The ordinary toggle
        // treats a busy session as Stop and would lose this entire press.
        if activation == .holdToTalk, !liveVideo, !live {
            turnOn()
        } else {
            toggle()
        }
    }

    func shortcutUp() {
        guard activation == .holdToTalk, !liveVideo, !live else { return }
        voice.keyUp()
        syncPill()
    }

    // MARK: - On-device speech

    /// Download and load the voice model in the background.
    func prepareVoice() { if !isSample && localVoiceEnabled { voice.prepareModels() } }

    /// Route the engine here. `ClientSession.attach` sets its own callbacks
    /// first; these add what the app does with them.
    func connectVoice() {
        voice.endOfSpeechPause = 2.0
        voice.quickCommandPause = 0.65
        voice.onLevel = { [weak self] in self?.overlay.model.setMicLevel($0) }
        voice.onError = { [weak self] in
            AppLog.shared.write("voice error: \($0)")
            self?.overlay.model.showError($0)
        }
        voice.onNote = { AppLog.shared.write($0) }
        voice.onSpeechStarted = { [weak self] app in self?.speechStarted(app) }
        voice.onPartial = { [weak self] text in
            guard let self, !self.answering else { return }
            let held = self.voice.mode == .holdToTalk
            let words = ParakeetVoiceEngine.requestWords(text, needsWake: self.requireWakePhrase && !held)
            let visible = words?.isEmpty == false
            if let words, visible { self.overlay.model.partialTranscript(words) }
            else { self.overlay.model.partialTranscript("Listening") }
            AppLog.shared.write("voice id=\(self.voice.activeUtteranceID ?? 0) preview visible=\(visible)")
        }
        voice.onSpeechPreview = { [weak self] text, app, stable, _, focus in
            guard let self, !self.answering else { return }
            self.session?.sendSpeechPreview(text, app: app, stablePrefix: stable, gateOnly: true, focus: focus)
        }
        voice.speechPreviewsAvailable = { [weak self] in
            guard let self, !self.answering else { return false }
            return self.session?.canSendSpeechPreview(gateOnly: true) == true
        }
        voice.wakeShortcutsAvailable = { [weak self] in self?.session?.supportsWakeShortcutPreview == true }
        voice.heldShortcutsAvailable = { [weak self] in self?.session?.supportsHeldShortcutPreview == true }
        voice.onHeldShortcutPreview = { [weak self] text, app, focus, id in
            guard let self, !self.answering else { return false }
            return self.session?.sendWakeShortcutPreview(text, app: app, focus: focus, utteranceID: id, deliberate: true) == true
        }
        voice.onShortcutPreviewInvalidated = { [weak self] id, deliberate, app in
            self?.session?.invalidateShortcutPreview(utteranceID: id, deliberate: deliberate, app: app)
        }
        voice.onWakeShortcutPreview = { [weak self] text, app, focus, id in
            guard let self, !self.answering else { return false }
            return self.session?.sendWakeShortcutPreview(text, app: app, focus: focus, utteranceID: id) == true
        }
        voice.onSpeechPreviewCancelled = { [weak self] in self?.session?.cancelSpeechPreview() }
        voice.onTranscript = { [weak self] text, context, ax in self?.transcribed(text, context, ax) }
        overlay.model.onCommitSpeech = { [weak self] in self?.commitSpeech() }
    }

    /// Esc while speaking: cancel the current utterance without turning off the mic.
    func discardSpeech() {
        guard voice.state == .hearing else { return }
        session?.discardPendingSpokenCorrection()
        voice.discardCurrentUtterance()
        overlay.model.clearHearing()
        syncPill()
    }

    /// Return or ↑ while speaking: transcribe and send immediately without waiting for silence.
    func commitSpeech() {
        guard voice.state == .hearing else { return }
        voice.commitCurrentUtterance()
        syncPill()
    }

    /// Installs Esc (discard) and Return (send early) listeners strictly while hearing speech.
    private func syncVoiceKeyMonitors() {
        let active = !isSample && voice.state == .hearing && !live && session?.busy != true
        guard active else {
            if !voiceKeyMonitors.isEmpty {
                voiceKeyMonitors.forEach { NSEvent.removeMonitor($0) }
                voiceKeyMonitors.removeAll()
            }
            return
        }
        guard voiceKeyMonitors.isEmpty else { return }
        let mods: NSEvent.ModifierFlags = [.command, .control, .option]
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Skydrift.eventTag,
                  e.modifierFlags.intersection(mods).isEmpty else { return e }
            return MainActor.assumeIsolated {
                guard let self, self.voice.state == .hearing else { return e }
                if e.keyCode == 53 {  // Esc
                    self.discardSpeech()
                    return nil
                }
                if (e.keyCode == 36 || e.keyCode == 76), !(NSApp.keyWindow?.firstResponder is NSTextView) {  // Return / Enter
                    self.commitSpeech()
                    return nil
                }
                return e
            }
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Skydrift.eventTag,
                  e.modifierFlags.intersection(mods).isEmpty else { return }
            let code = e.keyCode
            guard code == 53 || code == 36 || code == 76 else { return }
            MainActor.assumeIsolated {
                guard let self, self.voice.state == .hearing, self.session?.busy != true else { return }
                if code == 53 {
                    self.discardSpeech()
                } else if self.overlay.model.hearing != nil {
                    self.commitSpeech()
                }
            }
        }
        voiceKeyMonitors = [local, global].compactMap { $0 }
    }

    private func speechStarted(_ app: BoundApp?) {
        let confirmation = overlay.model.confirm
        answering = confirmation != nil
        spokenDraftConfirmation = confirmation?.prompt.isDraftSend == true ? confirmation?.id : nil
        let deliberate = voice.mode == .holdToTalk
        overlay.model.speechStarted(deliberate: deliberate)
        overlay.model.partialTranscript("Listening")
        if spokenDraftConfirmation != nil { return }
        // Talking over a question never approves it. A running task keeps
        // asking until the words turn out to be meant for it.
        if deliberate || session?.working != true { overlay.model.answerConfirm(false) }
        session?.speechStarted(app: app, deliberate: deliberate, utteranceID: voice.activeUtteranceID)
    }

    private func transcribed(_ text: String, _ context: VoiceContext, _ ax: AXResult?) {
        let needsWake = requireWakePhrase && !context.deliberate
        let body = ParakeetVoiceEngine.requestWords(text, needsWake: needsWake)
        guard let body, !body.isEmpty else {
            AppLog.shared.write("voice id=\(context.utteranceID ?? 0) ignored missing wake request")
            answering = false
            spokenDraftConfirmation = nil
            overlay.model.clearHearing()
            syncPill()
            return
        }
        let refused = answering && ConfirmPrompt.isRefusal(body)
        let draftConfirmation = spokenDraftConfirmation
        answering = false
        spokenDraftConfirmation = nil
        if let draftConfirmation {
            guard overlay.model.confirm?.id == draftConfirmation else { return }
            if ConfirmPrompt.isDraftApproval(body) {
                overlay.model.answerConfirm(true)
                return
            }
            overlay.model.answerConfirm(false)
            if refused { return }
        }
        if session?.finishSpokenCorrection(text, context: context) == true { return }
        if session?.consumeSpokenStop(text, deliberate: context.deliberate) == true { return }
        guard !refused else {
            AppLog.shared.write("a spoken no answered the question")
            overlay.model.answerConfirm(false)
            session?.bargeIn(app: context.app)
            return
        }
        if let color = OverlayColor.requested(in: text) {
            overlayColor = color
            return overlay.model.say("Overlay color: \(color.name)")
        }
        heard(text, spoken: true)
        overlay.model.transcript(text, deliberate: context.deliberate || needsWake)
        if status == .connected, session?.sendTranscript(text, context: context, ax: ax) == true {
            AppLog.shared.write("voice id=\(context.utteranceID ?? 0) submitted")
            return
        }
        AppLog.shared.write("words kept until the brain answers: it is not connected")
        send(later: text)
    }

    // MARK: - Live video

    /// Why Live video cannot start, in plain words.
    var liveProblem: String? {
        if !savedKeys.contains(Self.liveKey) { return "Live video needs a Gemini API key." }
        if !permissions.granted.contains(.screen) { return "Live video needs Screen Recording." }
        return nil
    }

    func setLiveVideo(_ on: Bool) {
        guard on != liveVideo, !on || liveProblem == nil else { return }
        let wasOn = isOn
        if wasOn { turnOff() }
        liveVideo = on
        if wasOn { turnOn() }
    }

    private func startLive() {
        if let problem = liveProblem { return overlay.model.showError(problem) }
        live = true
        liveStatus = "Connecting"
        Task {
            let allowed = await Permissions.requestMicrophoneAccess()
            guard live else { return }  // turned off meanwhile
            guard allowed else {
                endLive()
                return overlay.model.showError("Microphone access is off")
            }
            openLiveMicrophone()
        }
        if status == .connected { session?.startLive(provider: LiveProviders.appDefault) }
    }

    private func openLiveMicrophone() {
        mic.onLevel = { [weak self] level in DispatchQueue.main.async { self?.overlay.model.setMicLevel(level) } }
        mic.onChunk = { [weak self] chunk in
            DispatchQueue.main.async {
                guard let self, self.live, self.status == .connected else { return }
                self.audioSeq &+= 1
                self.session?.sendAudio(chunk, seq: self.audioSeq)
            }
        }
        do {
            try mic.start()
        } catch {
            endLive()
            overlay.model.showError("Microphone unavailable")
        }
        syncPill()
    }

    func endLive() {
        guard live else { return }
        live = false
        liveStatus = nil
        mic.stop()
        session?.stopLive()
        overlay.model.setMicLevel(0)
        syncPill()
    }

    // MARK: - The pill

    static func megabytes(_ version: VoiceModelVersion) -> Double {
        switch version {
        case .parakeetMLX: 944
        case .unified: 614
        case .v3: 632
        }
    }

    /// "381 / 614 MB" while the voice model downloads. The sizes are those of
    /// the files FluidAudio fetches for each version.
    static func downloadText(_ progress: Double, version: VoiceModelVersion) -> String? {
        guard version != .parakeetMLX else { return nil }
        let share = progress / 0.95  // the loader keeps the last 5% for loading
        let size = megabytes(version)
        return share < 1 ? "\(Int(share * size)) / \(Int(size)) MB" : nil
    }

    /// Tell the pill whether the microphone is on, and why it is not hearing yet.
    func syncPill() {
        let model = overlay.model
        let on = isOn
        if model.micOn != on { model.micOn = on }
        let why = on ? waitingFor : nil
        if model.preparing != why { model.preparing = why }
        // A sentence can also end without a transcript: no words, an error, or an answer to a question.
        if voice.state != .hearing, voice.state != .transcribing { model.clearHearing() }
        syncVoiceKeyMonitors()
    }

    private var waitingFor: String? {
        if live { return status == .connected && mic.running ? nil : "Connecting" }
        guard voice.state == .preparing else { return nil }
        if voice.awaitingMicrophonePermission { return "Waiting for microphone access" }
        if case .downloading(let p) = voice.modelState, let text = Self.downloadText(p, version: voice.version) { return "Voice model \(text)" }
        return "Preparing the voice model"
    }
}
