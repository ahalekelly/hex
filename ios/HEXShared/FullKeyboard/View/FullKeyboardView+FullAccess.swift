import UIKit

/// The strip's Full Access hints in the full keyboard: the Hex key tapped without Allow Full
/// Access says what dictation needs and where to turn it on, and a paste iOS asked about or
/// refused says where to stop it asking. Each is a strip notice for a few seconds, and only
/// the hint's own chip opens Hex.
extension FullKeyboardView {

    // MARK: - Without Full Access

    /// The Hex key without Full Access: the keys keep typing, and the strip says, for a few
    /// seconds, that dictation needs Allow Full Access and where to turn it on. Only its
    /// Open Hex chip opens Hex; nothing opens it by itself.
    func showFullAccessHint() {
        dismissStyleMenu()
        showsFullAccessHint = true
        refreshStrip()
        UIAccessibility.post(
            notification: .announcement,
            argument: "\(FullAccessHintView.title). \(FullAccessHintView.spokenPath)."
        )
        fullAccessHintHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideFullAccessHint() }
        fullAccessHintHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fullAccessHintDuration, execute: work)
    }

    func hideFullAccessHint() {
        fullAccessHintHideWork?.cancel()
        fullAccessHintHideWork = nil
        guard showsFullAccessHint else { return }
        showsFullAccessHint = false
        refreshStrip()
    }

    func openSetupFromHint() {
        keyFeedback()
        hideFullAccessHint()
        model.onOpenURL?(KeyboardLaunchRequest.setup.url)
    }

    func pasteFromClipboard() {
        if stripOffer == .dictation {
            keyFeedback()
            typingLog?.ui("paste_dictation")
            model.onPasteDictation?()
            refreshStrip()
            return
        }
        pasteCopy()
    }

    /// Reads the clipboard and types it.
    func pasteCopy(feedback: Bool = true) {
        let pasteboard = UIPasteboard.general
        // The read blocks while iOS asks Allow Paste, so its length tells whether it asked.
        let start = ProcessInfo.processInfo.systemUptime
        let read = KeyboardClipboardTracker.read(pasteboard)
        let readDuration = ProcessInfo.processInfo.systemUptime - start
        let text = read.flatMap { $0.isEmpty ? nil : $0 }
        let refused = text == nil && (pasteboard.hasStrings || pasteboard.hasURLs)
        let pointsToSetting = clipboard.shouldPointToAllowPaste(readDuration: readDuration, refused: refused)
        guard let text else {
            if pointsToSetting { showAllowPasteHint() }
            return
        }
        if feedback { keyFeedback() }
        clipboard.markPasted()
        recordManualPasteIfEnabled(text, changeCount: pasteboard.changeCount)
        if !pointsToSetting && readDuration < KeyboardClipboardTracker.askedReadDuration {
            clipboard.recordSilentPaste(pasteboard: pasteboard)
        }
        typingLog?.edit("paste", [TypingLogField("inserted", .string(text))])
        engine.commitHangulComposition()
        noteInsertForUndo(text, after: engine.typingContext)
        engine.forgetTextAroundKeys()
        engine.target.insertText(text)
        engine.textDidChange()
        typingLog?.context("paste")
        hasUnpastedCopy = false
        if pointsToSetting { showAllowPasteHint() }
        refreshStrip()
        onTextEdit?()
    }

    /// Two-line notice with a Settings chip after iOS asks Allow Paste or refuses a read.
    var allowPasteNotice: KeyboardStripNotice? {
        showsAllowPasteHint ? KeyboardClipboardTracker.allowPasteNotice : nil
    }

    /// For a few seconds after a paste iOS asked about (or refused), the strip offers a
    /// Settings chip pointing straight to Paste from Other Apps › Allow.
    func showAllowPasteHint() {
        showsAllowPasteHint = true
        refreshStrip()
        UIAccessibility.post(notification: .announcement, argument: KeyboardClipboardTracker.allowPasteHintAnnouncement)
        allowPasteHintHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideAllowPasteHint() }
        allowPasteHintHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.allowPasteHintDuration, execute: work)
    }

    /// Opens Hex to jump straight to iOS Settings › Apps › Hex.
    func openPasteSettingsFromHint() {
        hideAllowPasteHint()
        model.onOpenURL?(KeyboardLaunchRequest.pasteSettings.url)
    }

    /// Typing takes the strip back before the hint's time is up.
    func hideAllowPasteHint() {
        allowPasteHintHideWork?.cancel()
        allowPasteHintHideWork = nil
        guard showsAllowPasteHint else { return }
        showsAllowPasteHint = false
        refreshStrip()
    }

    // MARK: Missing models

    /// A notice with an Open Hex chip while a model the keyboard needs isn't installed: the
    /// one it would dictate with (`KeyboardParakeetNotice`), else Smart context autocorrect's
    /// (`offerTypingModelNotice`).
    var modelNotice: KeyboardStripNotice? {
        guard !isDictating else { return nil }
        if showsModelNotice {
            return KeyboardStripNotice(
                title: String(localized: "New speech model"),
                detail: String(localized: "Downloads in Hex on Wi-Fi"),
                button: String(localized: "Open Hex"),
                dismissible: true
            )
        }
        guard showsTypingModelNotice else { return nil }
        return KeyboardStripNotice(title: String(localized: "Finish setting up Smart context"), detail: "", button: String(localized: "Open Hex"))
    }

    /// When the keyboard appears: only with Full Access (the App Group, where the model and the
    /// counts are, and opening Hex need it), never in a password or one-time-code field, never
    /// while dictating, and as often as `KeyboardParakeetNotice` allows.
    func offerModelNotice(now: Date = Date(), awaitsDownload: Bool = KeyboardParakeetPlan.current().awaitsV2Download) {
        let notice = KeyboardParakeetNotice()
        guard !showsModelNotice, model.hasFullAccess, !isDictating,
              engine.target.isSecureTextEntry != true, engine.target.textContentType != .oneTimeCode,
              awaitsDownload, notice.mayShow(now: now) else { return }
        notice.recordShown(now: now)
        showsModelNotice = true
        typingLog?.ui("model_notice")
        refreshStrip()
    }

    /// When the keyboard appears: Smart context autocorrect's model still isn't installed a day
    /// after the keyboard started downloading it, and opening Hex would get it
    /// (`TypingLMBackgroundDownload.waitsForHex`). The Open Hex chip opens Settings › Labs at
    /// it, where its download shows. No ✕: typing hides it until the next appearance.
    func offerTypingModelNotice(onWiFi: Bool) {
        guard !showsTypingModelNotice, model.hasFullAccess, !isDictating,
              engine.target.isSecureTextEntry != true, engine.target.textContentType != .oneTimeCode,
              TypingLMHardwareGate.isEligible(), FullKeyboardSettings().smartContextAutocorrect,
              TypingLMBackgroundDownload.waitsForHex(onWiFi: onWiFi) else { return }
        TypingLMModelStore.log.notice("keyboard: asks to open Hex")
        showsTypingModelNotice = true
        refreshStrip()
    }

    private var isDictating: Bool {
        model.stagePhase == .starting || model.stagePhase == .recording || model.stagePhase == .transcribing
    }

    func openHexForModel() {
        guard showsModelNotice else {
            TypingLMModelStore.log.notice("keyboard: opens Hex for the model")
            hideModelNotice()
            return model.onOpenURL?(KeyboardLaunchRequest.smartContextSettings.url) ?? ()
        }
        KeyboardParakeetNotice().recordOpened()
        hideModelNotice()
        model.onOpenURL?(KeyboardParakeetNotice.opensHex)
    }

    /// The notice's ✕: gone at once and never shown again on this iPhone.
    func dismissModelNotice() {
        KeyboardParakeetNotice().recordDismissed()
        hideModelNotice()
    }

    /// Typing or dictating takes the strip back.
    func hideModelNotice() {
        guard showsModelNotice || showsTypingModelNotice else { return }
        showsModelNotice = false
        showsTypingModelNotice = false
        refreshStrip()
    }
}
