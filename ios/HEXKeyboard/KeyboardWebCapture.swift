import Foundation
import UIKit
import WebKit

/// One in-keyboard start, from the Hex key's touch-down (or the start call without one) to
/// the first audio, as one log line.
@MainActor
struct CaptureTimeline {
    /// In the line's order. The page times the ones from `asked` to `audio` and names them so.
    enum Step: String, CaseIterable {
        case webView = "web view"
        case page
        case start
        case prepared
        case session
        case script
        case asked
        case unblocked
        case devices
        case getUserMedia
        case microphone
        case audio
        case started
        case fileOpen = "file open"
        case captured
        case firstBuffer = "first buffer"
        /// When the page got the first buffer that isn't digital silence: a running audio context
        /// delivers silent ones until the microphone does.
        case sound
        /// The touch became a tap (on lift) or a hold (0.35 s), when the keyboard shows it.
        case kept
    }

    /// Where the page got the ID of the microphone it recorded from: a start before
    /// (`KeyboardWebCapture.savedIDs`), the device list, or nowhere, for WebKit's default input.
    enum Input: String {
        case saved, listed, `default`
    }

    /// Buffers without sound before the line is written anyway, about a second of them.
    private static let silentBuffers = 16

    private let pressedAt: TimeInterval
    /// Wall clock, so a web view or page made before the touch reads negative.
    private var marks: [Step: TimeInterval] = [:]
    private var start: KeyboardWebCapture.PageStart?
    private var bufferSeconds: TimeInterval = 0
    private var buffers = 0
    private var soundBuffer: Int?
    private var isWritten = false

    init(pressedAt: TimeInterval) {
        self.pressedAt = pressedAt
    }

    mutating func mark(_ step: Step, at time: TimeInterval = Date().timeIntervalSince1970) {
        marks[step] = time
    }

    mutating func noteStarted(capture: KeyboardWebCapture, start: KeyboardWebCapture.PageStart) {
        mark(.started)
        marks[.webView] = capture.createdAt
        marks[.page] = capture.loadedAt
        marks[.script] = capture.scriptAt
        marks.merge(start.steps) { $1 }
        self.start = start
        bufferSeconds = start.bufferFrames / start.sampleRate
    }

    /// Counts a buffer, and returns the line once: when the dictation is kept and has sound.
    mutating func noteBuffer(peak: Float, capturedAt: TimeInterval, receivedAt: TimeInterval) -> String? {
        buffers += 1
        if buffers == 1 {
            marks[.captured] = capturedAt
            marks[.firstBuffer] = receivedAt
        }
        if soundBuffer == nil, peak > 0 {
            soundBuffer = buffers
            marks[.sound] = capturedAt
        }
        guard !isWritten, marks[.kept] != nil, soundBuffer != nil || buffers >= Self.silentBuffers else { return nil }
        isWritten = true
        return line
    }

    private var line: String {
        func ms(_ time: TimeInterval) -> String {
            String(format: "%+d", Int(((time - pressedAt) * 1000).rounded()))
        }
        let firstAudio = marks[.sound].map { ms($0 - bufferSeconds) } ?? "-"
        let page = marks[.page].map { $0 < pressedAt } == true ? "warm" : "cold"
        let steps = Step.allCases.map { "\($0.rawValue) \(marks[$0].map(ms) ?? "-")" }.joined(separator: ", ")
        let input = (start?.input.rawValue ?? "-") + " input"
            + (start?.rejection.map { ", saved rejected with \($0)" } ?? "")
            + (start?.reopened == true ? ", reopened" : "")
        return "first audio \(firstAudio) ms after touch-down, \(page) page, \(input), sound in buffer \(soundBuffer.map(String.init) ?? "-") (\(steps))"
    }
}

/// A Hex-key start through a warm Hex session (Keep mic warm): from touch-down to Hex's
/// recorder running, logged once the keyboard sees it.
struct WarmStartTimeline {
    let jobID: String
    let pressedAt: TimeInterval
    let sentAt: TimeInterval

    /// Logs and returns true once the snapshot shows this job recording, or gives up after 10 s.
    func observe(_ snapshot: KeyboardSnapshot, now: TimeInterval) -> Bool {
        if snapshot.state == .recording, snapshot.jobID == jobID {
            func ms(_ t: TimeInterval?) -> String { t.map { "+\(Int((($0 - pressedAt) * 1000).rounded()))" } ?? "-" }
            KeyboardProbeLog.shared.write(
                "warm start: recorder running \(ms(snapshot.recordingStartedAt)) ms after touch-down (sent \(ms(sentAt)), seen \(ms(now)))"
            )
            return true
        }
        return now - sentAt > 10
    }
}

@MainActor
final class KeyboardWebCapture: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Event {
        case started(PageStart)
        /// `at` is when the page got the buffer (wall clock).
        case samples(Data, peak: Float, at: TimeInterval)
        /// The page's audio context or microphone track changed (`KeyboardCapturePageState`).
        case state(KeyboardCapturePageState)
        /// What the page found WebKit able to do, as it loads: Lockdown Mode leaves the keyboard
        /// with no microphone at all (`KeyboardCaptureAvailability`).
        case capability(KeyboardWebCaptureCapability)
        case stopped
        case loaded
        case failed(String)
        case processTerminated
    }

    struct PageStart {
        let sampleRate: Double
        let bufferFrames: Double
        let device: String
        let input: CaptureTimeline.Input
        /// The error's name when WebKit turned the saved ID down.
        let rejection: String?
        /// Whether it opened the microphone a second time, by ID, after WebKit's default.
        let reopened: Bool
        let steps: [CaptureTimeline.Step: TimeInterval]
    }

    var onEvent: ((Event) -> Void)?
    private let counted = KeyboardMemoryTally.Alive(.capture)
    private let webView: WKWebView
    private var isLoaded = false
    private var startWhenLoaded = false
    private var capturing = false
    /// The page echoes it, so a late message from an earlier start never reaches a new one.
    private var startID = 0
    private var stopWaiters: [UUID: () -> Void] = [:]
    private(set) var isTornDown = false

    /// The stopped message follows track.stop and AudioContext.close. If WebKit hangs,
    /// destroy its page before releasing the session rather than racing a live microphone.
    func afterStopped(_ completion: @escaping () -> Void) {
        guard capturing else { completion(); return }
        let id = UUID()
        stopWaiters[id] = completion
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
            guard stopWaiters[id] != nil else { return }
            tearDown()
        }
    }

    /// A new start takes the page over, with `onEvent` for its events only. Whoever waited for
    /// the last stop to let the audio session go no longer needs to.
    func beginStart(onEvent: @escaping (Event) -> Void) {
        startID += 1
        stopWaiters.removeAll()
        self.onEvent = onEvent
    }

    private func didStop() {
        capturing = false
        let waiters = stopWaiters
        stopWaiters.removeAll()
        waiters.values.forEach { $0() }
    }
    /// When the web view was made, its page loaded and the page last asked to start (wall clock).
    let createdAt = Date().timeIntervalSince1970
    private(set) var loadedAt: TimeInterval?
    private(set) var scriptAt: TimeInterval?

    init(host: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakMessageHandler(self), name: "hex")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.02
        host.addSubview(webView)
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard.hex.local/"))
    }

    private var microphone: String?
    private var builtInFallback = true
    private var voiceIsolation = false

    /// WebKit's ID for each microphone asked for, from the last start that recorded from it.
    private static var savedIDs: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "captureDeviceIDs") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "captureDeviceIDs") }
    }

    private var savedID: String? {
        get { Self.savedIDs[savedIDKey] }
        set { if newValue != savedID { Self.savedIDs[savedIDKey] = newValue } }
    }

    private var savedIDKey: String { microphone ?? (builtInFallback ? "built-in" : "default") }

    /// Records from the input labelled `microphone` (`KeyboardLocalDictation.microphone(for:)`),
    /// else, with `builtInFallback`, the iPhone's own microphone, else WebKit's default.
    /// With `voiceIsolation` (Labs › Voice isolation) the page asks WebKit for echo
    /// cancellation and noise suppression, as iOS's voice processing does; off it asks for
    /// neither, exactly as before.
    func start(microphone: String?, builtInFallback: Bool, voiceIsolation: Bool) {
        capturing = true
        setMutesWhileHidden(HiddenRecordingTest.mode == .plain)
        self.microphone = microphone
        self.builtInFallback = builtInFallback
        self.voiceIsolation = voiceIsolation
        guard isLoaded else {
            startWhenLoaded = true
            return
        }
        scriptAt = Date().timeIntervalSince1970
        func literal(_ string: String?) -> String {
            string
                .flatMap { try? JSONEncoder().encode($0) }
                .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        }
        webView.evaluateJavaScript("hexStart(\(startID), \(literal(microphone)), \(builtInFallback), \(voiceIsolation), \(literal(savedID)))")
    }

    var isInWindow: Bool { webView.window != nil }

    /// Whether WebKit mutes the microphone while the page is hidden (a private setting).
    func setMutesWhileHidden(_ mutes: Bool) {
        let preferences = webView.configuration.preferences
        guard preferences.responds(to: NSSelectorFromString("_setInterruptAudioOnPageVisibilityChangeEnabled:")) else {
            HiddenRecordingTest.log("WebKit has no setting for muting a hidden page")
            return
        }
        preferences.setValue(mutes, forKey: "interruptAudioOnPageVisibilityChangeEnabled")
    }

    func describePage(_ completion: @escaping (String) -> Void) {
        let script = "`hidden ${document.hidden}, context ${ctx && ctx.state}, muted ${track() && track().muted}, track ${track() && track().readyState}`"
        webView.evaluateJavaScript(script) { result, error in
            completion(result as? String ?? error.map { "no answer: \($0.localizedDescription)" } ?? "no answer")
        }
    }

    func attach(to host: UIView) {
        if webView.superview !== host {
            host.addSubview(webView)
        }
    }

    func detach() {
        startWhenLoaded = false
        webView.removeFromSuperview()
    }

    func stop(discardPendingBuffer: Bool = false) {
        startWhenLoaded = false
        webView.evaluateJavaScript("hexStop(\(startID), \(discardPendingBuffer))")
    }

    #if targetEnvironment(simulator)
    func evaluate(_ script: String) {
        webView.evaluateJavaScript(script)
    }
    #endif

    /// Takes the web view out of the keyboard, after its content process ended, so it doesn't
    /// stay behind next to the new one the next dictation makes.
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        webView.evaluateJavaScript("hexStop(\(startID), true)")
        webView.loadHTMLString("", baseURL: nil)
        didStop()
        onEvent = nil
        startWhenLoaded = false
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "hex")
        webView.removeFromSuperview()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        loadedAt = Date().timeIntervalSince1970
        onEvent?(.loaded)
        if startWhenLoaded {
            startWhenLoaded = false
            start(
                microphone: microphone,
                builtInFallback: builtInFallback,
                voiceIsolation: voiceIsolation
            )
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoaded = false
        didStop()
        onEvent?(.processTerminated)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String,
              type == "capability" || body["start"] as? Int == startID else { return }
        switch type {
        case "started":
            guard let steps = body["steps"] as? [String: Double],
                  let input = (body["input"] as? String).flatMap(CaptureTimeline.Input.init) else { return }
            savedID = body["savedID"] as? String
            onEvent?(.started(PageStart(
                sampleRate: (body["rate"] as? Double) ?? 16_000,
                bufferFrames: (body["frames"] as? Double) ?? 1024,
                device: (body["device"] as? String) ?? "unknown",
                input: input,
                rejection: body["rejection"] as? String,
                reopened: (body["reopened"] as? Bool) ?? false,
                steps: Dictionary(uniqueKeysWithValues: steps.compactMap { name, ms in
                    CaptureTimeline.Step(rawValue: name).map { ($0, ms / 1000) }
                })
            )))
        case "rejected":
            savedID = nil
        case "pcm":
            guard let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded),
                  let at = body["at"] as? Double else { return }
            onEvent?(.samples(data, peak: Float((body["peak"] as? Double) ?? 0), at: at / 1000))
        case "state":
            onEvent?(.state(KeyboardCapturePageState(
                cause: (body["cause"] as? String) ?? "unknown",
                context: (body["context"] as? String) ?? "unknown",
                muted: (body["muted"] as? Bool) ?? false,
                ended: (body["ended"] as? Bool) ?? false,
                at: ((body["at"] as? Double) ?? 0) / 1000
            )))
        case "capability":
            onEvent?(.capability(KeyboardWebCaptureCapability(
                hasGetUserMedia: (body["mic"] as? Bool) ?? false,
                hasAudioContext: (body["audio"] as? Bool) ?? false
            )))
        case "stopped":
            didStop()
            onEvent?(.stopped)
        case "error":
            onEvent?(.failed((body["message"] as? String) ?? "unknown"))
        default:
            break
        }
    }

    private static let page = """
    <!doctype html><meta charset="utf-8"><script>
    let ctx, stream, source, node, running = false, startID = 0, generation = 0, revive = null, hasPermissionLabels = false;
    // A stop waiting for the buffer the processor still holds (`hexStop`), and its end, which a
    // new start waits for.
    let flushed = null, stopping = null;
    // For opening the microphone again (`heal`): the capture's constraints, when its track went
    // muted, the next try and its back-off, and the state the keyboard last heard (`report`).
    let constraints = null, mutedAt = 0, reopening = false, nextReopen = 0, backoff = 1000, reported = "";
    const post = (m) => webkit.messageHandlers.hex.postMessage(m);
    // Lockdown Mode leaves WebKit without getUserMedia and the Web Audio API, which no keyboard
    // API reports: the keyboard asks here, once per page, and says why a dictation can't start.
    post({ type: "capability", mic: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia), audio: typeof AudioContext !== "undefined" });
    const release = (s, c) => {
      if (s) s.getTracks().forEach((t) => t.stop());
      if (c) c.close().catch(() => {});
    };
    const base = { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false };
    // Labs › Voice isolation: WebKit's own voice processing, like iOS's voice modes.
    const isolated = { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: false };
    // The input named `label`, else (with `builtIn`) the iPhone's own. Labels stay empty
    // until this page has had the microphone once.
    async function chosenMicrophone(label, builtIn) {
      const inputs = (await navigator.mediaDevices.enumerateDevices()).filter((d) => d.kind === "audioinput");
      const found = (label && inputs.find((d) => d.label === label))
        || (builtIn && inputs.find((d) => /iphone|ipad|built-in/i.test(d.label)));
      return found ? found.deviceId : null;
    }
    const wanted = (label, builtIn, opened) => label ? opened === label : (builtIn && /iphone|ipad|built-in/i.test(opened));
    const track = () => stream && stream.getAudioTracks()[0];
    // Tells the keyboard the context's state and the track's whenever either changes, so it
    // doesn't take an interrupted capture's silence for the end of the dictation.
    function report(cause) {
      if (!running || !ctx) return;
      const t = track();
      const state = { context: ctx.state, muted: !!(t && t.muted), ended: !t || t.readyState === "ended" };
      const key = state.context + state.muted + state.ended;
      if (key === reported && cause === "check") return;
      reported = key;
      post({ type: "state", start: startID, cause, ...state, at: Date.now() });
    }
    function listen(t) {
      t.onmute = () => { if (t === track()) mutedAt = Date.now(); report("mute"); };
      t.onunmute = () => report("unmute");
      t.onended = () => report("ended");
    }
    // iOS gives the audio session to other sounds (a notification, an alarm, a call): WebKit
    // interrupts or suspends the context and mutes the track, may end it, and may leave either
    // so once the sound is over; the page then sends nothing. WebKit also interrupts a context
    // as it connects to the output when it wrongly takes the app to be in the background. Every
    // 250 ms, and at once when the context stops before the first buffer: resume a context that
    // isn't running, then open the microphone again for a track that ended or stayed muted 3 s,
    // trying again after 1, 2, 4, then every 8 s. The same dictation carries on.
    function heal() {
      if (!running || !ctx) return;
      report("check");
      if (ctx.state !== "running") {
        if (ctx.state !== "closed") ctx.resume().catch(() => {});
        return;
      }
      const t = track();
      const ended = !t || t.readyState === "ended";
      if (!ended && !(t.muted && Date.now() - mutedAt >= 3000)) return;
      if (reopening || Date.now() < nextReopen) return;
      reopen(ended ? "ended" : "muted");
    }
    async function reopen(why) {
      reopening = true;
      const start = generation;
      report("opening the microphone again, track " + why);
      try {
        const s = await navigator.mediaDevices.getUserMedia(constraints);
        if (start !== generation || !running) return release(s);
        const old = stream;
        try { source.disconnect(); } catch (e) {}
        stream = s;
        source = ctx.createMediaStreamSource(s);
        source.connect(node);
        listen(track());
        mutedAt = Date.now();
        if (!track().muted) backoff = 1000;
        release(old);
        report("microphone opened again");
      } catch (error) {
        report("opening the microphone again failed: " + ((error && error.name) || String(error)));
      } finally {
        reopening = false;
        nextReopen = Date.now() + backoff;
        backoff = Math.min(8000, backoff * 2);
      }
    }
    async function hexStart(number, label, builtIn, voiceIsolation, savedID) {
      if (running) return;
      // The start's steps, under their `CaptureTimeline.Step` names.
      const steps = { asked: Date.now() };
      // A hexStop while this start waits (a slide off the Hex key right after touch-down)
      // makes it stale: it releases what it opened instead of going on.
      const start = ++generation;
      const stale = () => start !== generation;
      while (stopping) await stopping;
      steps.unblocked = Date.now();
      if (stale()) return;
      running = true;
      startID = number;
      const audio = voiceIsolation ? isolated : base;
      let s = null, c = null;
      try {
        const choosing = !!label || builtIn;
        const open = (id) => navigator.mediaDevices.getUserMedia({ audio: id ? { ...audio, deviceId: { exact: id } } : audio });
        let id = choosing ? savedID : null;
        // A `CaptureTimeline.Input`.
        let input = id ? "saved" : "default";
        let rejection = null, reopened = false;
        const list = async () => {
          id = await chosenMicrophone(label, builtIn);
          input = id ? "listed" : "default";
        };
        if (choosing && !id && hasPermissionLabels) await list();
        if (stale()) return;
        steps.devices = Date.now();
        try {
          s = await open(id);
        } catch (error) {
          if (input !== "saved") throw error;
          // Whatever the error, so that an ID WebKit can't open never fails every later start.
          post({ type: "rejected", start: number });
          // Any other error (a busy microphone, no permission) isn't about the ID.
          if (!["OverconstrainedError", "NotFoundError"].includes(error.name)) throw error;
          rejection = error.name;
          id = null;
          input = "default";
          if (hasPermissionLabels) await list();
          if (stale()) return;
          s = await open(id);
        }
        if (stale()) return release(s);
        hasPermissionLabels = true;
        steps.getUserMedia = Date.now();
        if (choosing && !id) {
          // Without an ID, iOS records from a connected headset while WebKit labels the track as
          // the iPhone's microphone, so only opening it by ID makes it the one asked for.
          await list();
          if (stale()) return release(s);
          if (id) {
            release(s);
            s = await open(id);
            if (stale()) return release(s);
            reopened = true;
          }
        }
        const opened = s.getAudioTracks()[0].label;
        steps.microphone = Date.now();
        try { c = new AudioContext({ sampleRate: 16000 }); } catch (e) { c = new AudioContext(); }
        await c.resume();
        if (stale()) return release(s, c);
        stream = s;
        ctx = c;
        constraints = { audio: id ? { ...audio, deviceId: { ideal: id } } : audio };
        mutedAt = Date.now();
        listen(track());
        let hasBuffer = false;
        c.onstatechange = () => {
          report("statechange");
          // Not once it runs again: a track muted meanwhile needs a moment to unmute by itself.
          if (!hasBuffer && c.state !== "running") heal();
        };
        source = ctx.createMediaStreamSource(stream);
        const bufferFrames = ctx.sampleRate <= 24000 ? 1024 : 4096;
        node = ctx.createScriptProcessor(bufferFrames, 1, 1);
        node.onaudioprocess = (event) => {
          if (!running && !flushed) return;
          hasBuffer = true;
          const input = event.inputBuffer.getChannelData(0);
          const pcm = new Int16Array(input.length);
          let peak = 0;
          for (let i = 0; i < input.length; i++) {
            const s = Math.max(-1, Math.min(1, input[i]));
            peak = Math.max(peak, Math.abs(s));
            pcm[i] = s < 0 ? s * 0x8000 : s * 0x7fff;
          }
          const bytes = new Uint8Array(pcm.buffer);
          let binary = "";
          for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          post({ type: "pcm", start: number, data: btoa(binary), peak, at: Date.now() });
          if (flushed) flushed();
        };
        source.connect(node);
        node.connect(ctx.destination);
        revive = setInterval(heal, 250);
        steps.audio = Date.now();
        post({ type: "started", start: number, rate: ctx.sampleRate, frames: bufferFrames, device: opened, savedID: wanted(label, builtIn, opened) ? id : null, input, rejection, reopened, steps });
      } catch (error) {
        if (stale()) return release(s, c);
        running = false;
        // What it opened before taking it on; hexStop releases what it took.
        if (s !== stream) release(s, c);
        post({ type: "error", start: number, message: (error && (error.name + ": " + error.message)) || String(error) });
      }
    }
    // The processor hands audio over 1,024 samples at a time (64 ms at 16 kHz), or 4,096 (85 ms
    // at 48 kHz) when the page can't have a 16 kHz context, so at a stop it still holds
    // the end of what was said before the tap: the stop waits for that buffer (at most 250 ms,
    // for a context that went quiet) before it lets the microphone go. A second stop meanwhile
    // (the keyboard hiding) stops at once.
    async function hexStop(number, discardBuffer) {
      generation++;
      const wasRunning = running;
      running = false;
      if (revive) { clearInterval(revive); revive = null; }
      if (flushed) flushed();
      let done = () => {};
      if (wasRunning) stopping = new Promise((resolve) => (done = resolve));
      if (!discardBuffer && wasRunning && node && ctx && ctx.state === "running") {
        await new Promise((resolve) => {
          const timer = setTimeout(() => flushed && flushed(), 250);
          flushed = () => { clearTimeout(timer); flushed = null; resolve(); };
        });
      }
      try { node && node.disconnect(); source && source.disconnect(); } catch (e) {}
      if (stream) stream.getTracks().forEach((t) => t.stop());
      if (ctx) { try { await ctx.close(); } catch (e) {} }
      ctx = stream = source = node = constraints = null;
      reopening = false;
      nextReopen = 0;
      backoff = 1000;
      reported = "";
      post({ type: "stopped", start: number });
      if (wasRunning) stopping = null;
      done();
    }
    </script>
    """
}

private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
