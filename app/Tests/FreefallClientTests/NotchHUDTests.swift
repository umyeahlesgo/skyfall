import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct NotchHUDTests {
    final class FakeSink: PCMSink {
        var chunks: [Data] = []
        var flushes = 0
        func play(_ pcm: Data) { chunks.append(pcm) }
        func flush() { flushes += 1 }
    }

    final class FakeSpeech: SpeechEngine {
        let name = "fake"
        var spoken: [String] = []
        var stops = 0
        func speak(_ text: String) { spoken.append(text) }
        func stop() { stops += 1 }
    }

    final class Box<T> {
        var value: T
        init(_ v: T) { value = v }
    }

    func waitUntil(_ cond: () -> Bool, timeout: Double = 2.0) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - NotchHUDModel 6 states + VAD + follow-up arc

    @MainActor @Test func notchHUDTransitionsAcrossAllSixActiveStates() {
        let hud = NotchHUDModel()
        #expect(hud.state == .off)

        // 1. Always Listening + unmuted -> .localIdle
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: false)
        #expect(hud.state == .localIdle)

        // 2. Always Listening + muted -> .muted
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: true, live: false, ptt: false)
        #expect(hud.state == .muted)

        // 3. Push-to-talk / wake armed -> .listening
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: true)
        #expect(hud.state == .listening)
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: false)
        hud.applyLabel(LabelUpdated(label: "Listening", modelTier: "local", wakeArmed: true, followupS: 10.0), now: 100.0)
        #expect(hud.state == .listening)
        #expect(hud.tier == .local)
        #expect(hud.followupRemaining == 10.0)
        #expect(hud.followupProgress == 1.0)

        // 4. Brain working -> .working with tier badge and target app
        hud.applyLabel(LabelUpdated(label: "Working", detail: "Drafting reply", modelTier: "hydrogen",
                                    wakeArmed: false, followupS: 0, targetApp: "Mail"), now: 101.0)
        #expect(hud.state == .working)
        #expect(hud.tier == .hydrogen)
        #expect(hud.targetApp == "Mail")

        // 5. Live mode -> .live with LIVE · CLOUD tier
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: true, ptt: false)
        #expect(hud.state == .live)
        #expect(hud.tier == .liveCloud)

        // 6. Approval card overrides everything -> .approval
        let req = ConfirmRequest(confirmID: "cf_1", cmdID: "c_1", summary: "Send email to Alex",
                                 countdown: 10, persistent: true, category: "send",
                                 app: "Mail", recipient: "alex@example.com", previewText: "See you at 3pm")
        hud.showApproval(req, countdown: 10, now: 102.0)
        #expect(hud.state == .approval)
        #expect(hud.approval?.app == "Mail")
        #expect(hud.approval?.recipient == "alex@example.com")
        #expect(hud.approval?.previewText == "See you at 3pm")

        // Disabling HUD hides it (.off)
        hud.enabled = false
        #expect(hud.state == .off)
    }

    @MainActor @Test func local40msVADSpeechSpikeDetectorIgnoresShortTransients() {
        let hud = NotchHUDModel()
        // Short 20 ms click/pop above threshold does NOT trigger speechSpiking
        hud.feedMicLevel(0.45, now: 1.00)
        #expect(!hud.speechSpiking)
        hud.feedMicLevel(0.45, now: 1.02)
        #expect(!hud.speechSpiking)
        hud.feedMicLevel(0.02, now: 1.03)
        #expect(!hud.speechSpiking)

        // Sustained >= 40 ms speech triggers speechSpiking
        hud.feedMicLevel(0.40, now: 2.00)
        hud.feedMicLevel(0.42, now: 2.045)
        #expect(hud.speechSpiking)

        // Remains active during brief dip, releases after >= 250 ms silence
        hud.feedMicLevel(0.01, now: 2.15)
        #expect(hud.speechSpiking)
        hud.step(now: 2.35)
        #expect(!hud.speechSpiking)
    }

    @MainActor @Test func persistentApprovalNeverAutoDeniesInNotchOrBuddyModel() {
        let hud = NotchHUDModel()
        var approved = 0
        var rejected = 0
        hud.onApprove = { approved += 1 }
        hud.onReject = { rejected += 1 }

        let persistentReq = ConfirmRequest(confirmID: "cf_persist", cmdID: "c_1", summary: "Send message",
                                           countdown: 3, persistent: true, category: "send",
                                           app: "Messages", recipient: "Mom", previewText: "On my way")
        hud.showApproval(persistentReq, countdown: 3, now: 10.0)
        #expect(hud.approval?.remaining(at: 10_000.0) == .infinity)
        hud.step(now: 10_000.0)
        #expect(hud.approval != nil && rejected == 0 && approved == 0)

        // Explicit approve works
        hud.answerApproval(true)
        #expect(hud.approval == nil && approved == 1 && rejected == 0)

        // Non-persistent confirmation DOES auto-deny when countdown expires
        let timedReq = ConfirmRequest(confirmID: "cf_timed", cmdID: "c_2", summary: "Click delete",
                                      countdown: 2, persistent: false)
        hud.showApproval(timedReq, countdown: 2, now: 20.0)
        hud.step(now: 22.5)
        #expect(hud.approval == nil && rejected == 1)

        // BuddyModel persistent confirm also never auto-denies
        let buddy = BuddyModel()
        var buddyReplies: [(String, Bool)] = []
        buddy.onConfirm = { id, ok in buddyReplies.append((id, ok)) }
        buddy.requestConfirm(id: "cf_b", summary: "Send email", countdown: 1, persistent: true,
                             category: "send", app: "Mail", recipient: "a@b.com", previewText: "Hello")
        buddy.advance(pointer: .zero, now: BuddyModel.now + 500)
        #expect(buddy.confirm != nil && buddyReplies.isEmpty)
    }

    // MARK: - GeminiSpeech request, base64 PCM decode, fallback, no key leak

    @Test func geminiSpeechRequestDecodeFallbackAndNoKeyLeak() async throws {
        // Speech.make routes .gemini with key -> GeminiSpeech, without key -> SystemSpeech
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .gemini, voice: "Puck"),
                            openAIKey: { nil }, geminiKey: { "AIza-test-key" }) is GeminiSpeech)
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .gemini, voice: "Puck"),
                            openAIKey: { nil }, geminiKey: { "   " }) is SystemSpeech)

        let sink = FakeSink()
        let reqs = Box<[URLRequest]>([])
        // 6000 bytes of PCM16LE + 1 stray odd byte -> chunked into 4800 + 1200 (odd byte dropped)
        let rawPCM = Data(repeating: 0x2A, count: 6001)
        let json: [String: Any] = [
            "candidates": [[
                "content": [
                    "parts": [[
                        "inlineData": [
                            "mimeType": "audio/L16;rate=24000",
                            "data": rawPCM.base64EncodedString(),
                        ],
                    ]],
                ],
            ]],
        ]
        let responseData = try JSONSerialization.data(withJSONObject: json)
        let tts = GeminiSpeech(key: "AIzaSecretTestKey999", voice: "Puck", sink: sink) { req in
            reqs.value.append(req)
            return responseData
        }
        tts.speak("Opening Spotify now.")
        await waitUntil { sink.chunks.count == 2 }
        #expect(sink.chunks.map(\.count) == [4_800, 1_200])

        let req = try #require(reqs.value.first)
        #expect(req.url == GeminiSpeech.endpoint)
        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaSecretTestKey999")
        #expect(!(req.url?.absoluteString.contains("AIzaSecretTestKey999") ?? false))
        let bodyData = try #require(req.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let genCfg = try #require(body["generationConfig"] as? [String: Any])
        #expect(genCfg["responseModalities"] as? [String] == ["AUDIO"])
        let speechCfg = try #require(genCfg["speechConfig"] as? [String: Any])
        let voiceCfg = try #require(speechCfg["voiceConfig"] as? [String: Any])
        let prebuilt = try #require(voiceCfg["prebuiltVoiceConfig"] as? [String: Any])
        #expect(prebuilt["voiceName"] as? String == "Puck")

        // Error falls back cleanly and NEVER leaks API key
        let fallback = FakeSpeech()
        let errors = Box<[String]>([])
        let failing = GeminiSpeech(key: "AIzaSecretTestKey999", voice: "Kore", sink: FakeSink(), fallback: fallback) { _ in
            throw GeminiSpeech.FetchError.status(403)
        }
        failing.onError = { errors.value.append($0) }
        failing.speak("Hello fallback")
        await waitUntil { !fallback.spoken.isEmpty }
        #expect(fallback.spoken == ["Hello fallback"])
        #expect(errors.value.first?.contains("HTTP 403") == true)
        #expect(!errors.value.joined().contains("AIzaSecretTestKey999"))
    }

    // MARK: - Spoken task.updated(done) summaries & SoundCues

    @MainActor @Test func clientSessionSpeaksDoneSummaryOnlyWhenEnabledAndSilentSoFar() {
        var cfg = SessionConfig()
        cfg.speakTaskDone = true
        let session = ClientSession(config: cfg)
        let fake = FakeSpeech()
        session.speaker = fake

        // Active task finishes without `say` -> speaks concise summary
        session.handle(Envelope(type: EventType.taskUpdated, ts: 1, data: [
            "task_id": "1", "state": "active", "title": "Draft email", "origin": "user",
        ]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 2, data: [
            "task_id": "1", "state": "done", "title": "Draft email", "notes": ["Saved draft in Mail"], "origin": "user",
        ]))
        #expect(fake.spoken == ["Saved draft in Mail"])

        // Task where `say` already spoke does NOT double-speak on `done`
        session.handle(Envelope(type: EventType.taskUpdated, ts: 3, data: [
            "task_id": "2", "state": "active", "title": "Check weather", "origin": "user",
        ]))
        session.handle(Envelope(type: EventType.say, ts: 4, data: ["text": "It is 72 degrees."]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 5, data: [
            "task_id": "2", "state": "done", "title": "Check weather", "notes": ["Checked weather"], "origin": "user",
        ]))
        #expect(fake.spoken == ["Saved draft in Mail", "It is 72 degrees."])

        // Instant and generic "done" summaries are skipped
        session.handle(Envelope(type: EventType.taskUpdated, ts: 6, data: [
            "task_id": "3", "state": "active", "title": "scroll down", "origin": "user",
        ]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 7, data: [
            "task_id": "3", "state": "done", "title": "scroll down", "notes": ["instant: scroll down"], "origin": "user",
        ]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 8, data: [
            "task_id": "4", "state": "active", "title": "click", "origin": "user",
        ]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 9, data: [
            "task_id": "4", "state": "done", "title": "click", "notes": ["done"], "origin": "user",
        ]))
        #expect(fake.spoken.count == 2)
    }

    @Test func soundCuesSynthesizeValidPCM16AndRespectEnabledFlag() {
        for cue in SoundCue.allCases {
            let pcm = SoundCuePlayer.pcm(for: cue)
            #expect(pcm.count >= 1000)
            #expect(pcm.count % 2 == 0)
        }
        let sink = FakeSink()
        let player = SoundCuePlayer(sink: sink)
        player.enabled = false
        player.play(.wakeArmed)
        #expect(sink.chunks.isEmpty)
    }

    // MARK: - Adversarial remediation regressions

    @MainActor @Test func notchHUDStaysOffWhenDisconnectedAndNeverAutoDeniesWhenDisabled() {
        let hud = NotchHUDModel()
        // Always Listening + disconnected MUST stay .off (both unmuted and muted)
        hud.syncVoiceMode(connected: false, alwaysListening: true, muted: false, live: false, ptt: false)
        #expect(hud.state == .off)
        hud.syncVoiceMode(connected: false, alwaysListening: true, muted: true, live: false, ptt: false)
        #expect(hud.state == .off)

        // Connecting transitions to .localIdle / .muted
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: false)
        #expect(hud.state == .localIdle)

        // Disabled Notch HUD must NEVER auto-deny a non-persistent approval card
        var rejected = 0
        hud.onReject = { rejected += 1 }
        let timedReq = ConfirmRequest(confirmID: "cf_disabled", cmdID: "c_1", summary: "Delete file",
                                      countdown: 2, persistent: false, category: "delete")
        hud.showApproval(timedReq, countdown: 2, now: 10.0)
        hud.enabled = false
        #expect(hud.state == .off)
        hud.step(now: 100.0)
        #expect(rejected == 0 && hud.approval != nil)
    }

    @MainActor @Test func notchHUDCompactSizingAndGenerousApprovalCardBounds() {
        let hud = NotchHUDModel()
        hud.presentation = .notched
        hud.notchWidth = 180
        hud.notchHeight = 32
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: false)
        let idleNotched = hud.preferredContentSize
        #expect(idleNotched.width <= 180 + 60)
        #expect(idleNotched.height == 32)

        // Muted matches exact ultra-minimal footprint of localIdle
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: true, live: false, ptt: false)
        #expect(hud.preferredContentSize == idleNotched)

        // Floating capsule idle height is 26 pt
        hud.presentation = .floatingCapsule
        hud.notchWidth = 0
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: false)
        #expect(hud.preferredContentSize.height == 26)
        #expect(hud.preferredContentSize.width <= 72)

        // Approval card: compact width (max(notchWidth + 190, 368)) and generous height growing with recipient + preview
        hud.presentation = .notched
        hud.notchWidth = 180
        hud.notchHeight = 38
        let minimal = ConfirmRequest(confirmID: "cf_min", cmdID: "c_1", summary: "Delete item",
                                     countdown: 5, persistent: false, category: "delete")
        hud.showApproval(minimal, countdown: 5, now: 1.0)
        let minSize = hud.preferredContentSize
        #expect(minSize.width == 370)
        #expect(minSize.height >= 190)

        let rich = ConfirmRequest(
            confirmID: "cf_rich", cmdID: "c_2",
            summary: "Send quarterly budget approval email with attachment to finance team",
            countdown: 10, persistent: true, category: "send",
            app: "Mail", recipient: "finance@example.com",
            previewText: "Please proceed with the Q4 allocation and confirm the updated wire instructions before Friday."
        )
        hud.showApproval(rich, countdown: 10, now: 2.0)
        let richSize = hud.preferredContentSize
        #expect(richSize.width == 370)
        #expect(richSize.height > minSize.height + 90)
    }

    @MainActor @Test func notchHUDIdleStepsSuppressTimeAndMicChurn() {
        let hud = NotchHUDModel()
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: false)
        #expect(hud.state == .localIdle && !hud.speechSpiking)

        // Ambient mic noise below VAD threshold does not mutate published micLevel or time
        hud.feedMicLevel(0.05, now: 1.0)
        hud.step(now: 1.5)
        #expect(hud.micLevel == 0)
        #expect(hud.time == 0)

        // Transitioning to .listening publishes time and significant micLevel deltas
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: false, ptt: true)
        hud.feedMicLevel(0.40, now: 2.0)
        hud.step(now: 2.0)
        #expect(hud.micLevel == 0.40)
        #expect(hud.time == 2.0)
    }

    @Test func echoSourceMultiSourceGatingDoesNotDropWhileSpeechStillActive() {
        var gate = EchoGateState()
        gate.alwaysListening = true

        // Speech starts, then a sound cue overlaps and finishes first
        gate.setSpeaking(true, source: .speech, now: 10.0)
        gate.setSpeaking(true, source: .soundCues, now: 10.1)
        gate.setSpeaking(false, source: .soundCues, now: 10.2)

        // Sound cue ended, but speech is still active: gate MUST stay active well past 0.25 s!
        #expect(gate.shouldDrop(now: 10.2))
        #expect(gate.shouldDrop(now: 11.0))
        #expect(gate.echoGateUntil == 0)

        // Speech ends -> now the 0.25 s tail starts
        gate.setSpeaking(false, source: .speech, now: 12.0)
        #expect(gate.shouldDrop(now: 12.10))
        #expect(gate.shouldDrop(now: 12.24))
        #expect(!gate.shouldDrop(now: 12.26))

        // Live mode and PTT NEVER drop audio even while active sources play
        gate.setSpeaking(true, source: .liveVoice, now: 13.0)
        gate.live = true
        #expect(!gate.shouldDrop(now: 13.0))
        gate.live = false
        gate.listening = true
        #expect(!gate.shouldDrop(now: 13.0))
    }

    @MainActor @Test func clientSessionConfirmAndTeardownRespectNotchEnabledAndCleanUp() {
        let overlay = OverlayController()
        overlay.notch.model.enabled = false

        var cfg = SessionConfig()
        cfg.mode = .dryRun
        let session = ClientSession(config: cfg, overlay: overlay)
        let fake = FakeSpeech()
        session.speaker = fake

        // When Notch HUD is disabled, confirm does NOT populate notch approval or suppress cursor pill
        let req = ConfirmRequest(confirmID: "cf_1", cmdID: "c_1", summary: "Delete draft", countdown: 5, persistent: false)
        session.confirm(req)
        #expect(overlay.model.confirm?.id == "cf_1")
        #expect(overlay.notch.model.approval == nil)
        #expect(!overlay.model.suppressConfirmPill)

        // When Notch HUD is enabled, confirm populates notch approval AND suppresses cursor pill immediately
        overlay.notch.model.enabled = true
        let req2 = ConfirmRequest(confirmID: "cf_2", cmdID: "c_2", summary: "Send email", countdown: 5, persistent: true, category: "send")
        session.confirm(req2)
        #expect(overlay.notch.model.approval?.id == "cf_2")
        #expect(overlay.model.suppressConfirmPill)

        // userStop clears BOTH cursor confirm and notch approval and silences speech
        session.userStop()
        #expect(fake.stops == 1)
        #expect(overlay.model.confirm == nil)
        #expect(overlay.notch.model.approval == nil)
        #expect(!overlay.model.suppressConfirmPill)

        // close() stops speaker and clears any pending approval
        session.confirm(req2)
        #expect(overlay.notch.model.approval != nil)
        session.close()
        #expect(fake.stops == 2)
        #expect(overlay.model.confirm == nil)
        #expect(overlay.notch.model.approval == nil)
    }

    // MARK: - Active clicker in Notch-only & Reduce Motion + Drive verification + CGEventPoster guard

    @MainActor @Test func buddyModelReduceMotionSetsClickRippleAndShowActiveClicker() {
        let buddy = BuddyModel()
        buddy.visible = false  // Notch-only mode: 100% hidden when idle
        buddy.reduceMotion = { true }
        #expect(!buddy.showActiveClicker)

        // Preview never emits a click ripple, even with Reduce Motion on
        buddy.preview(to: CGPoint(x: 400, y: 300))
        #expect(buddy.ripple == nil)
        #expect(!buddy.showActiveClicker)

        // Click flight sets clickRipple immediately under Reduce Motion so showActiveClicker renders cleanly
        let target = CGPoint(x: 520, y: 260)
        buddy.fly(to: target)
        #expect(buddy.pose.tip == target)
        #expect(buddy.ripple?.point == target)
        #expect(buddy.showActiveClicker)

        // Once the ripple expires (>0.6s), showActiveClicker hides again cleanly
        buddy.advance(pointer: .zero, now: BuddyModel.now + 0.75)
        #expect(buddy.ripple == nil)
        #expect(!buddy.showActiveClicker)
    }

    @MainActor @Test func buddyModelSnappyActiveClickerFlightAndImmediateDriveRipple() {
        let buddy = BuddyModel()
        buddy.visible = false  // Notch-only mode
        buddy.reduceMotion = { false }
        buddy.advance(pointer: .zero)
        let target = CGPoint(x: 900, y: 500)
        buddy.fly(to: target, ripple: true, snappy: true, immediateRipple: true)
        #expect(buddy.ripple?.point == target)
        #expect(buddy.showActiveClicker)
        let dur = buddy.flight?.duration ?? 0
        #expect(dur >= 0.18 && dur <= 0.28)
    }

    @Test func cgEventPosterThrowsNoPostAccessWhenPermissionMissing() {
        let poster = CGEventPoster()
        poster.canPostCheck = { false }
        #expect(throws: PostError.noPostAccess) {
            try poster.post(OSEvent(.mouseMove, x: 10, y: 20), to: .system)
        }
        #expect(throws: PostError.noPostAccess) {
            try poster.postMediaKey(.volUp, count: 1)
        }
    }

    @Test func driveModePopulatesPostActionObservedAndNoEditableFocusWarning() {
        let poster = RecordingPoster()
        let ex = Executor(mode: .drive, poster: poster)
        ex.driveProbe = { ("Google Chrome", "AXButton", "Post", false) }
        let m = Mapping(shotW: 1000, shotH: 1000, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 1000, scale: 1))

        let click = ex.execute(.click(x: 100, y: 200, button: .left, count: 1), mapping: m)
        #expect(click.ok)
        #expect(click.observed["frontmost"] == "Google Chrome")
        #expect(click.observed["focused_role"] == "AXButton")
        #expect(click.observed["focused_title"] == "Post")
        #expect(click.observed["warning"] == nil)

        // Typing into clearly non-editable focus adds warning: "no_editable_focus"
        let badType = ex.execute(.type(text: "hello"), mapping: m)
        #expect(badType.ok)
        #expect(badType.observed["warning"] == "no_editable_focus")

        // Typing into editable text field has NO warning
        ex.driveProbe = { ("Antigravity", "AXTextArea", "Ask anything...", true) }
        let okType = ex.execute(.type(text: "hello"), mapping: m)
        #expect(okType.ok && okType.observed["warning"] == nil && okType.observed["focused_role"] == "AXTextArea")

        // Secure field never reports focused_title and never emits no_editable_focus
        ex.driveProbe = { ("Safari", "AXSecureTextField", "should-not-leak", true) }
        let secType = ex.execute(.type(text: "secret"), mapping: m)
        #expect(secType.ok && secType.observed["focused_role"] == "AXSecureTextField" && secType.observed["focused_title"] == nil && secType.observed["warning"] == nil)
    }

    @Test func openLinkUnminimizesBrowserWhenNoOnScreenWindowsAndSupportsDriveCDPNavigation() {
        final class NavTransport: CDPTransport {
            var navigated: [String] = []
            func listTargets(port: Int, timeout: TimeInterval) -> [CDPTarget]? {
                [CDPTarget(id: "t1", type: "page", title: "Home", url: "https://example.com",
                           webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t1")]
            }
            func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
                if method == "Page.navigate", let u = params["url"] as? String { navigated.append(u) }
                return [:]
            }
            func close() {}
        }

        // 1. Workspace link open unminimizes minimized browser with 0 on-screen windows
        let ex = Executor(mode: .drive, poster: RecordingPoster())
        ex.performOpen = { _, _ in nil }
        ex.defaultHandler = { _ in URL(fileURLWithPath: "/Applications/Google Chrome.app") }
        ex.runningPID = { $0 == "/Applications/Google Chrome.app" ? 555 : nil }
        ex.hasOnScreenWindows = { _ in false }
        var unminimized: [(pid_t, Bool)] = []
        ex.unminimizeApp = { pid, act in unminimized.append((pid, act)); return true }
        let opened = ex.execute(.open(target: "https://x.com"), mapping: nil)
        #expect(opened.ok && opened.via == "workspace")
        #expect(unminimized.count == 1 && unminimized[0].0 == 555 && unminimized[0].1 == true)

        // 2. Active loopback CDP bridge + frontmost verified Chrome navigates via Page.navigate
        let transport = NavTransport()
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { pid, _ in pid == 555 }
        ex.cdp = bridge
        ex.frontmostPID = { 555 }
        ex.hasOnScreenWindows = { _ in true }
        let nav = ex.execute(.open(target: "https://news.ycombinator.com"), mapping: nil)
        #expect(nav.ok && nav.via == "cdp-navigate")
        #expect(transport.navigated == ["https://news.ycombinator.com"])
    }

    // MARK: - Wave 2 Movable Reply Card Model, Controller & Takeover Suppression

    @MainActor @Test func replyCardModelWordByWordRevealBacklogAccelerationAndReduceMotion() {
        let card = ReplyCardModel()
        card.reduceMotion = { false }

        // Initial reveal shows first word immediately, then advances at ~28 ms/word
        card.show("One two three four five", isFinal: false, now: 10.0)
        #expect(card.isVisible)
        #expect(card.displayedText == "One")
        #expect(card.revealedCount == 1)

        card.step(now: 10.015)
        #expect(card.revealedCount == 1)
        card.step(now: 10.030)
        #expect(card.revealedCount == 2)
        #expect(card.displayedText == "One two")

        // Streaming append preserves revealed prefix without resetting
        card.show("One two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen", isFinal: true, now: 10.035)
        #expect(card.revealedCount == 2)

        // Backlog > 8 accelerates smoothly (reveals faster than 28 ms/word)
        card.step(now: 10.120)
        #expect(card.revealedCount > 5)

        // Reduce Motion reveals immediately in full
        let reduced = ReplyCardModel()
        reduced.reduceMotion = { true }
        reduced.show("Instant reply with zero typing delay", isFinal: true, now: 20.0)
        #expect(reduced.displayedText == "Instant reply with zero typing delay")
        #expect(reduced.revealedCount == reduced.wordCount)
    }

    @MainActor @Test func replyCardModelReadingTimeFadeHoverPausePinInterruptAndCopy() {
        let card = ReplyCardModel()
        card.reduceMotion = { true }
        var copiedStrings: [String] = []
        card.writePasteboard = { copiedStrings.append($0) }

        // Reading-time scaling: clamp(3.6 + words * 0.14, 4.0, 14.0)
        #expect(ReplyCardModel.holdDuration(for: "Done.") == 4.0)
        let twentyWords = Array(repeating: "word", count: 20).joined(separator: " ")
        #expect(abs(ReplyCardModel.holdDuration(for: twentyWords) - 6.4) < 0.001)
        let hundredWords = Array(repeating: "word", count: 100).joined(separator: " ")
        #expect(ReplyCardModel.holdDuration(for: hundredWords) == 14.0)

        // 1. Copy flashes checkmark for 1.2 s and writes rawText
        card.show("Checking your calendar now.", isFinal: true, now: 100.0)
        card.copyText(now: 100.5)
        #expect(copiedStrings == ["Checking your calendar now."])
        #expect(card.copiedFlash)
        card.step(now: 101.6)
        #expect(card.copiedFlash)
        card.step(now: 101.8)
        #expect(!card.copiedFlash)

        // 2. Hover pauses auto-fade completely; unhover grants >= 1.8 s grace before fade
        card.isHovered = true
        card.step(now: 120.0)
        #expect(card.isVisible && card.opacity == 1.0)
        card.isHovered = false
        card.step(now: 120.1)
        #expect(card.isVisible && card.opacity == 1.0)
        card.step(now: 121.8)
        #expect(card.isVisible && card.opacity == 1.0)
        // Fade runs over 0.6 s after the 1.8 s grace (starts at 121.9, completes at 122.5)
        card.step(now: 122.2)
        #expect(card.isVisible && card.opacity < 1.0 && card.opacity > 0.0)
        card.step(now: 122.6)
        #expect(!card.isVisible)

        // 3. Pin pauses auto-fade and protects against clearIfUnpinned()
        card.show("Important summary to keep visible.", isFinal: true, now: 200.0)
        card.togglePin()
        #expect(card.isPinned)
        card.clearIfUnpinned()
        #expect(card.isVisible)
        card.step(now: 500.0)
        #expect(card.isVisible && card.opacity == 1.0)
        card.togglePin()
        card.clearIfUnpinned()
        #expect(!card.isVisible)

        // 4. Interrupted partial reply fades cleanly in 1.0 s instead of hanging for 5.5 s
        card.show("I was about to tell you about", isFinal: false, now: 300.0)
        card.markInterrupted(now: 300.2)
        #expect(card.isInterrupted)
        card.step(now: 300.7)
        #expect(card.isVisible && card.opacity < 0.7 && card.opacity > 0.3)
        card.step(now: 301.25)
        #expect(!card.isVisible)
    }

    @MainActor @Test func replyCardControllerPersistsCrossDisplayPinsAndDismissesOnClearInk() throws {
        let suiteName = "freefall.replycard.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mbp = NotchGeometry.ScreenMetrics(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 874),
            quartzFrame: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        let ext = NotchGeometry.ScreenMetrics(
            displayID: 2,
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 60, width: 2560, height: 1356),
            quartzFrame: CGRect(x: 1512, y: -458, width: 2560, height: 1440)
        )

        let ctrl = ReplyCardController(defaults: defaults)
        ctrl.show("Moved to external monitor", isFinal: true)
        let snapped = try #require(ctrl.finishDrag(
            droppedCardQuartz: CGRect(x: 3730, y: 780, width: 320, height: 120),
            screens: [mbp, ext],
            mainDisplayHeight: 982
        ))
        #expect(snapped.pin.displayID == 2)
        #expect(snapped.snappedCorner == .bottomRight)
        #expect(ctrl.model.isUserPinned)

        // Fresh controller reloads persisted pin from UserDefaults
        let reloaded = ReplyCardController(defaults: defaults)
        #expect(reloaded.pin(for: 2) == snapped.pin)

        // Resetting auto position clears persisted pin
        ctrl.model.resetAutoPosition()
        #expect(!ctrl.model.isUserPinned)
        #expect(ctrl.pin(for: 2) == nil)

        // OverlayController wires Esc / clearInk to dismiss replyCard
        let overlay = OverlayController()
        overlay.replyCard.show("Hello from overlay", isFinal: true)
        #expect(overlay.replyCard.model.isVisible)
        overlay.model.clearInk()
        #expect(!overlay.replyCard.model.isVisible)
        overlay.close()
    }

    @Test func ownWindowsInteractivePointSuppressesDriveTakeoverWithoutBlockingKillSwitch() {
        let replyRect = CGRect(x: 1120, y: 760, width: 360, height: 120)
        OwnWindows.setTakingClicks([replyRect], source: "replyCardTest")
        OwnWindows.isDraggingOwnUI = false
        defer {
            OwnWindows.setTakingClicks([], source: "replyCardTest")
            OwnWindows.isDraggingOwnUI = false
        }

        let tap = UserInputTap(clock: SessionClock())
        tap.agentBusy = { true }
        var decisions: [InputArbiter.Decision] = []
        tap.onDecision = { d, _ in decisions.append(d) }

        // Clicking, dragging, and moving over the Reply Card NEVER triggers Drive takeover
        #expect(OwnWindows.containsInteractivePoint(CGPoint(x: 1200, y: 800)))
        #expect(tap.handle(ObservedInput(kind: .mouseMove, time: 1.0, x: 1200, y: 800)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .mouseMove, time: 1.02, x: 1210, y: 805)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .mouseMove, time: 1.04, x: 1220, y: 810)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .mouseDown, time: 1.1, x: 1200, y: 800)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .mouseDrag, time: 1.15, x: 1230, y: 820)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .mouseUp, time: 1.2, x: 1230, y: 820)) == .ignore)
        #expect(decisions.isEmpty)

        // Fast drag outside the card rect while isDraggingOwnUI == true ALSO never triggers Drive takeover
        OwnWindows.isDraggingOwnUI = true
        #expect(OwnWindows.containsInteractivePoint(CGPoint(x: 100, y: 100)))
        #expect(tap.handle(ObservedInput(kind: .mouseDrag, time: 1.3, x: 100, y: 100)) == .ignore)
        #expect(decisions.isEmpty)

        // Double-Esc kill switch ALWAYS fires even while dragging own UI!
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 2.0)) == .interrupt)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 2.3)) == .killAll)

        // Once drag ends, clicks outside our interactive rects interrupt Drive normally
        OwnWindows.isDraggingOwnUI = false
        #expect(!OwnWindows.containsInteractivePoint(CGPoint(x: 200, y: 200)))
        #expect(tap.handle(ObservedInput(kind: .mouseDown, time: 3.0, x: 200, y: 200)) == .interrupt)
    }

    @Test func userInputTapIgnoresScrollOverOwnUIButNeverIgnoresEscape() {
        let replyRect = CGRect(x: 1120, y: 500, width: 360, height: 340)
        OwnWindows.setTakingClicks([replyRect], source: "replyCardScrollTest")
        OwnWindows.isDraggingOwnUI = false
        defer {
            OwnWindows.setTakingClicks([], source: "replyCardScrollTest")
            OwnWindows.isDraggingOwnUI = false
        }

        let tap = UserInputTap(clock: SessionClock())
        tap.agentBusy = { true }
        var decisions: [InputArbiter.Decision] = []
        var escapes = 0
        tap.onDecision = { d, _ in decisions.append(d) }
        tap.onEscape = { escapes += 1 }

        // Scrolling inside expanded Reply Card NEVER triggers Drive takeover
        #expect(UserInputTap.isOwnUIInteractive(.scrollWheel, location: CGPoint(x: 1250, y: 650)))
        #expect(UserInputTap.isOwnUIInteractive(.rightMouseDragged, location: CGPoint(x: 1250, y: 650)))
        #expect(UserInputTap.isOwnUIInteractive(.otherMouseDown, location: CGPoint(x: 1250, y: 650)))
        #expect(tap.handle(ObservedInput(kind: .scroll, time: 1.0, x: 1250, y: 650)) == .ignore)
        #expect(decisions.isEmpty)

        // Scrolling OUTSIDE our UI still interrupts Drive
        #expect(!UserInputTap.isOwnUIInteractive(.scrollWheel, location: CGPoint(x: 200, y: 200)))
        #expect(tap.handle(ObservedInput(kind: .scroll, time: 1.2, x: 200, y: 200)) == .interrupt)

        // Keyboard Esc / Esc×2 is NEVER ignored by own-UI check
        #expect(!UserInputTap.isOwnUIInteractive(.keyDown, location: CGPoint(x: 1250, y: 650)))
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 2.0)) == .interrupt)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 2.2)) == .killAll)
        #expect(escapes == 2)
    }

    @MainActor @Test func replyCardModelStreamsWordAndSubwordDeltasMonotonicallyWithoutFlicker() {
        let card = ReplyCardModel()
        card.reduceMotion = { false }

        // Delta 1: "Hello"
        card.show("Hello", isFinal: false, now: 1.00)
        #expect(card.revealedCount == 1)
        #expect(card.displayedText == "Hello")

        // Delta 2: "Hello world" -> revealedCount stays >= 1 (no delete/retype of "Hello")
        card.show("Hello world", isFinal: false, now: 1.02)
        #expect(card.revealedCount == 1)
        #expect(card.displayedText == "Hello")
        card.step(now: 1.04)
        #expect(card.revealedCount == 2)
        #expect(card.displayedText == "Hello world")

        // Delta 3: "Hello world how" -> revealedCount stays >= 2
        card.show("Hello world how", isFinal: false, now: 1.05)
        #expect(card.revealedCount == 2)
        card.step(now: 1.08)
        #expect(card.revealedCount == 3)
        #expect(card.displayedText == "Hello world how")

        // Delta 4 (subword completion): "Hello world howdy" -> stays at 3 and extends in place!
        card.show("Hello world howdy", isFinal: true, now: 1.09)
        #expect(card.revealedCount == 3)
        #expect(card.displayedText == "Hello world howdy")
    }

    @MainActor @Test func replyCardControllerIdleZeroChurnStuckDragRecoveryAndPinBehavior() throws {
        let suiteName = "freefall.replycard.remediation.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let ctrl = ReplyCardController(defaults: defaults)
        var changes = 0
        let sub = ctrl.model.objectWillChange.sink { _ in changes += 1 }
        defer { sub.cancel() }

        // H1: Repeated idle step() calls emit ZERO objectWillChange notifications
        for i in 0..<10 {
            ctrl.step(pointer: .zero, now: Double(i) * 0.016)
        }
        #expect(changes == 0)

        // C2: Stuck model.isDragging recovers cleanly when primary mouse button is released
        ctrl.activate()
        ctrl.show("Dragging test", isFinal: true)
        ctrl.model.isDragging = true
        OwnWindows.isDraggingOwnUI = true
        ctrl.primaryMouseButtonPressed = { false }
        ctrl.step(pointer: .zero, now: 1.0)
        #expect(!ctrl.model.isDragging)
        #expect(!OwnWindows.isDraggingOwnUI)

        // M5: User speech started fades streaming reply via markInterrupted(), clears final unpinned reply
        ctrl.show("Streaming answer in progress", isFinal: false)
        ctrl.handleUserSpeechStarted()
        #expect(ctrl.model.isVisible && ctrl.model.isInterrupted)
        ctrl.show("Completed answer", isFinal: true)
        ctrl.handleUserSpeechStarted()
        #expect(!ctrl.model.isVisible)

        // L1: onClearInk respects pin (clearIfUnpinned), while explicit Esc dismisses even pinned cards
        let overlay = OverlayController()
        let session = ClientSession(config: SessionConfig(), overlay: overlay)
        overlay.replyCard.show("Pinned note", isFinal: true)
        overlay.replyCard.model.isPinned = true
        overlay.model.clearInk()
        #expect(overlay.replyCard.model.isVisible)
        session.escapePressed()
        #expect(!overlay.replyCard.model.isVisible)
        overlay.close()
        ctrl.close()
    }

    @MainActor @Test func buddyModelAdvanceDoesNotMutatePoseWhenHiddenAndIdle() {
        let buddy = BuddyModel()
        buddy.visible = false
        let initialPose = buddy.pose
        var mutations = 0
        let sub = buddy.$pose.dropFirst().sink { _ in mutations += 1 }
        defer { sub.cancel() }

        for i in 1...10 {
            buddy.advance(pointer: CGPoint(x: Double(i * 10), y: Double(i * 5)), now: 100.0 + Double(i) * 0.016)
        }
        #expect(mutations == 0)
        #expect(buddy.pose == initialPose)
    }

    @MainActor @Test func notchHUDThrottlesActiveTimeTo20HzAndReplyCardCachesSizeAndBlocks() {
        let hud = NotchHUDModel()
        hud.syncVoiceMode(connected: true, alwaysListening: true, muted: false, live: true, ptt: false)
        hud.step(now: 1.00)
        #expect(hud.time == 1.00)
        // Steps < 50 ms apart do not mutate published `time`
        hud.step(now: 1.016)
        hud.step(now: 1.032)
        hud.step(now: 1.048)
        #expect(hud.time == 1.00)
        // Step >= 50 ms advances `time`
        hud.step(now: 1.055)
        #expect(hud.time == 1.055)

        let card = ReplyCardModel()
        card.reduceMotion = { true }
        card.show("# Heading\n\n- Bullet one\n- Bullet two", isFinal: true, now: 1.0)
        let b1 = card.parsedBlocks
        let b2 = card.parsedBlocks
        #expect(b1 == b2 && b1.count == 3)
        let s1 = card.estimatedSize
        let s2 = card.estimatedSize
        #expect(s1 == s2 && s1.width >= 180)
        card.isExpanded = true
        let sExpanded = card.estimatedSize
        #expect(sExpanded.width >= 180)
    }
}
