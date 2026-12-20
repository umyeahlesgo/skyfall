import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct OSAwarenessTests {
    final class Opens {
        var calls: [(OpenTarget, Bool)] = []
    }

    final class FakeCDPTransport: CDPTransport {
        var targets: [CDPTarget]
        init(targets: [CDPTarget]) { self.targets = targets }
        func listTargets(port: Int, timeout: TimeInterval) -> [CDPTarget]? { targets }
        func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? { nil }
        func close() {}
    }

    func makeExecutor(_ mode: InputMode, target: String? = nil, opens: Opens, poster: EventPoster? = nil) -> Executor {
        let e = Executor(mode: mode, targetApp: target, poster: poster)
        e.resolveOpen = { name in
            switch name.lowercased() {
            case "safari": return .app(path: "/Applications/Safari.app")
            case "spotify", "spotify premium": return .app(path: "/Applications/Spotify.app")
            case "fixtureapp": return .app(path: "/tmp/FixtureApp.app")
            default: return nil
            }
        }
        e.performOpen = { t, activate in
            opens.calls.append((t, activate))
            return nil
        }
        return e
    }

    // MARK: - Unminimize & Reopen fallback

    @Test func unminimizeAndReopenFallbackRespectUserExplicitAndBackgroundMode() {
        let opens = Opens()
        let e = makeExecutor(.background, target: "FixtureApp", opens: opens)
        e.runningPID = { path in
            path.contains("Spotify") ? 777 : (path.contains("FixtureApp") ? 888 : nil)
        }
        var unminimized: [(pid_t, Bool)] = []
        e.unminimizeApp = { pid, activate in
            unminimized.append((pid, activate))
            return false  // simulate 0 windows to test reopen fallback
        }
        e.hasOnScreenWindows = { _ in false }

        // Model-emitted cross-app open in Private mode is refused.
        let denied = e.execute(.open(target: "Spotify"), mapping: nil, userExplicit: false)
        #expect(!denied.ok && denied.error == "off_target_app" && opens.calls.isEmpty && unminimized.isEmpty)

        // User-explicit cross-app open bypasses Private-mode restriction, activates, unminimizes, and reopens on 0 windows.
        let allowed = e.execute(.open(target: "Spotify"), mapping: nil, userExplicit: true)
        #expect(allowed.ok && allowed.via == "workspace")
        #expect(opens.calls.count == 2)  // initial open + reopen fallback for 0 windows
        #expect(opens.calls.allSatisfy { $0.1 == true })
        #expect(unminimized.count == 1 && unminimized[0].0 == 777 && unminimized[0].1 == true)

        // Non-explicit open of target app in background mode preserves performOpen(target, false)
        // and calls unminimizeApp(pid, false) only when 0 on-screen windows exist.
        opens.calls.removeAll()
        unminimized.removeAll()
        let bgNoWin = e.execute(.open(target: "FixtureApp"), mapping: nil, userExplicit: false)
        #expect(bgNoWin.ok && opens.calls.count == 1 && opens.calls[0].1 == false)
        #expect(unminimized.count == 1 && unminimized[0].0 == 888 && unminimized[0].1 == false)

        // When target app already has an on-screen window, background non-explicit open does NOT call unminimizeApp.
        unminimized.removeAll()
        e.hasOnScreenWindows = { _ in true }
        let bgVisible = e.execute(.open(target: "FixtureApp"), mapping: nil, userExplicit: false)
        #expect(bgVisible.ok && unminimized.isEmpty)
    }

    // MARK: - Dual-latch air-gapped cross-app authorization in ClientSession

    @MainActor @Test func dualLatchRequiresBothUserTurnAndWireUserExplicit() async {
        var cfg = SessionConfig()
        cfg.mode = .background
        cfg.captureMode = .app
        cfg.targetApp = "FixtureApp"
        let session = ClientSession(config: cfg)
        let opens = Opens()
        session.executor.resolveOpen = { name in
            name.lowercased() == "safari" ? .app(path: "/Applications/Safari.app") : nil
        }
        session.executor.performOpen = { t, act in opens.calls.append((t, act)); return nil }
        session.executor.runningPID = { _ in 901 }
        session.executor.unminimizeApp = { _, _ in true }
        session.executor.hasOnScreenWindows = { _ in true }

        var outcomes: [String: ExecOutcome] = [:]
        session.events.commandDone = { cmd, out in outcomes[cmd.cmd_id] = out }

        func waitCmd(_ id: String) async {
            let end = Date().addingTimeInterval(2.0)
            while outcomes[id] == nil && Date() < end {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        // 1. Model-emitted `open "Safari"` with user_explicit:true WITHOUT a prior user turn -> REJECTED!
        session.handle(Envelope(type: EventType.commands, ts: 1, data: [
            "cmds": [["cmd_id": "c_model_only", "line": "open \"Safari\"", "mode": "background", "user_explicit": true]],
        ]))
        await waitCmd("c_model_only")
        #expect(outcomes["c_model_only"]?.ok == false)
        #expect(outcomes["c_model_only"]?.error == "off_target_app")
        #expect(opens.calls.isEmpty)

        // 2. Direct user text arms latch -> single user_explicit:true open succeeds, second one is rejected!
        session.sendText("open Safari", replay: false)
        session.handle(Envelope(type: EventType.commands, ts: 2, data: [
            "cmds": [
                ["cmd_id": "c_user_ok", "line": "open \"Safari\"", "mode": "background", "user_explicit": true],
                ["cmd_id": "c_second_blocked", "line": "open \"Safari\"", "mode": "background", "user_explicit": true],
            ],
        ]))
        await waitCmd("c_second_blocked")
        #expect(outcomes["c_user_ok"]?.ok == true)
        #expect(outcomes["c_second_blocked"]?.ok == false && outcomes["c_second_blocked"]?.error == "off_target_app")

        // 3. Replay text NEVER arms the latch
        session.sendText("open Safari", replay: true)
        session.handle(Envelope(type: EventType.commands, ts: 3, data: [
            "cmds": [["cmd_id": "c_replay_blocked", "line": "open \"Safari\"", "mode": "background", "user_explicit": true]],
        ]))
        await waitCmd("c_replay_blocked")
        #expect(outcomes["c_replay_blocked"]?.ok == false && outcomes["c_replay_blocked"]?.error == "off_target_app")

        // 4. task.updated(origin: "model") clears an armed latch
        session.endAudio()
        session.handle(Envelope(type: EventType.taskUpdated, ts: 4, data: [
            "task_id": "9", "state": "active", "title": "Model task", "origin": "model",
        ]))
        session.handle(Envelope(type: EventType.commands, ts: 5, data: [
            "cmds": [["cmd_id": "c_after_model_task", "line": "open \"Safari\"", "mode": "background", "user_explicit": true]],
        ]))
        await waitCmd("c_after_model_task")
        #expect(outcomes["c_after_model_task"]?.ok == false && outcomes["c_after_model_task"]?.error == "off_target_app")

        // 5. Always Listening: silence does NOT arm latch; noteLocalVoiceSpeech() arms a single open
        session.setVoiceListen(true)
        session.handle(Envelope(type: EventType.commands, ts: 6, data: [
            "cmds": [["cmd_id": "c_al_silence", "line": "open \"Safari\"", "mode": "background", "user_explicit": true]],
        ]))
        await waitCmd("c_al_silence")
        #expect(outcomes["c_al_silence"]?.ok == false && outcomes["c_al_silence"]?.error == "off_target_app")

        // Real non-echo local speech arms latch for one command, then consumes it
        session.noteLocalVoiceSpeech()
        session.handle(Envelope(type: EventType.commands, ts: 7, data: [
            "cmds": [
                ["cmd_id": "c_al_speech_ok", "line": "open \"Safari\"", "mode": "background", "user_explicit": true],
                ["cmd_id": "c_al_speech_second_blocked", "line": "open \"Safari\"", "mode": "background", "user_explicit": true],
            ],
        ]))
        await waitCmd("c_al_speech_second_blocked")
        #expect(outcomes["c_al_speech_ok"]?.ok == true)
        #expect(outcomes["c_al_speech_second_blocked"]?.ok == false && outcomes["c_al_speech_second_blocked"]?.error == "off_target_app")

        // Disabling Always Listening ignores noteLocalVoiceSpeech()
        session.setVoiceListen(false)
        session.noteLocalVoiceSpeech()
        session.handle(Envelope(type: EventType.commands, ts: 8, data: [
            "cmds": [["cmd_id": "c_al_off_blocked", "line": "open \"Safari\"", "mode": "background", "user_explicit": true]],
        ]))
        await waitCmd("c_al_off_blocked")
        #expect(outcomes["c_al_off_blocked"]?.ok == false && outcomes["c_al_off_blocked"]?.error == "off_target_app")
    }

    // MARK: - OSContextMonitor Private-mode isolation & host-only CDP tabs

    @Test func osContextMonitorEnforcesPrivateModeIsolationAndHostOnlyCDPTabs() {
        let transport = FakeCDPTransport(targets: [
            CDPTarget(id: "1", type: "page", title: "Inbox - Gmail",
                      url: "https://mail.google.com/mail/u/0/#inbox?token=SECRET123",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/1"),
            CDPTarget(id: "2", type: "page", title: "GitHub PR",
                      url: "https://github.com/org/repo/pull/42?code=TOPSECRET",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/2"),
            CDPTarget(id: "3", type: "background_page", title: "Extension",
                      url: "chrome-extension://abc/bg.html",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/3"),
        ])
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { pid, _ in pid == 500 }

        // Host ONLY: never leaks path, fragment, or query tokens.
        let tabs = bridge.pageTabs(ownerPID: 500)
        #expect(tabs?.count == 2)
        #expect(tabs?[0] == ClientState.CDPTabInfo(index: 1, title: "Inbox - Gmail", host: "mail.google.com", active: true))
        #expect(tabs?[1] == ClientState.CDPTabInfo(index: 2, title: "GitHub PR", host: "github.com", active: false))
        #expect(bridge.pageTabs(ownerPID: 999) == nil)  // wrong PID owns nothing

        let monitor = OSContextMonitor(cdpBridge: bridge)
        monitor.collectApps = {
            [
                OSContextMonitor.AppProbe(pid: 500, name: "Google Chrome", isFrontmost: true, hasOnScreenWindow: true, hasAnyWindow: true),
                OSContextMonitor.AppProbe(pid: 501, name: "Spotify", hasMinimizedWindow: true, hasAnyWindow: true),
                OSContextMonitor.AppProbe(pid: 502, name: "Slack", isHidden: true, hasAnyWindow: true),
                OSContextMonitor.AppProbe(pid: 503, name: "Notes", hasAnyWindow: true),
                OSContextMonitor.AppProbe(pid: 504, name: "Preview"),
                OSContextMonitor.AppProbe(pid: 505, name: "Finder", hasOnScreenWindow: true, hasAnyWindow: true),
            ]
        }
        monitor.collectCDPTabs = { _ in (tabs, 500) }
        monitor.refreshNow()

        // Screen mode: emits running_apps (all 6 states) and cdp_tabs.
        let screenSnap = monitor.snapshot(isPrivate: false, boundPID: nil)
        let byName = Dictionary(uniqueKeysWithValues: (screenSnap.runningApps ?? []).map { ($0.name, $0.state) })
        #expect(byName["Google Chrome"] == "frontmost")
        #expect(byName["Finder"] == "visible")
        #expect(byName["Spotify"] == "minimized")
        #expect(byName["Slack"] == "hidden")
        #expect(byName["Notes"] == "other_space")
        #expect(byName["Preview"] == "no_window")
        #expect(screenSnap.cdpTabs?.count == 2)

        // Private mode bound to another app (pid 501): BOTH running_apps AND cdp_tabs are nil.
        let privateOther = monitor.snapshot(isPrivate: true, boundPID: 501)
        #expect(privateOther.runningApps == nil)
        #expect(privateOther.cdpTabs == nil)

        // Private mode bound to Chrome (pid 500): running_apps is STILL ALWAYS nil, cdp_tabs allowed.
        let privateChrome = monitor.snapshot(isPrivate: true, boundPID: 500)
        #expect(privateChrome.runningApps == nil)
        #expect(privateChrome.cdpTabs?.count == 2)

        // Private-mode monitor skips collectApps() entirely during refreshNow()
        var appProbes = 0
        monitor.collectApps = {
            appProbes += 1
            return []
        }
        monitor.isPrivateMode = true
        let privRefresh = monitor.refreshNow(boundPID: 500)
        #expect(appProbes == 0)
        #expect(privRefresh.runningApps == nil)
    }

    // MARK: - OpenTarget aliases

    @Test func openTargetResolvesSpokenAppAliases() {
        let installed = ["/Applications": ["Spotify.app", "Google Chrome.app", "Visual Studio Code.app"],
                         "/System/Applications": ["Messages.app"]]
        func resolve(_ name: String) -> OpenTarget? {
            OpenTarget.resolve(name, home: "/Users/test", isFolder: { _ in false }, list: { installed[$0] ?? [] })
        }
        #expect(resolve("Spotify Premium") == .app(path: "/Applications/Spotify.app"))
        #expect(resolve("Chrome") == .app(path: "/Applications/Google Chrome.app"))
        #expect(resolve("VS Code") == .app(path: "/Applications/Visual Studio Code.app"))
        #expect(resolve("iMessage") == .app(path: "/System/Applications/Messages.app"))
    }

    // MARK: - Media HID command

    @Test func mediaCommandRespectsGuideDryRunAndPrivateMode() {
        let guidePoster = RecordingPoster()
        let guide = Executor(mode: .guide, poster: guidePoster)
        let guideOut = guide.execute(.media(action: .playPause, count: 1), mapping: nil)
        #expect(!guideOut.ok && guideOut.error == Executor.guideRefusal && guidePoster.mediaLog.isEmpty)

        let dryPoster = RecordingPoster()
        let dry = Executor(mode: .dryRun, poster: dryPoster)
        let dryOut = dry.execute(.media(action: .volUp, count: 3), mapping: nil)
        #expect(dryOut.ok && dryOut.via == "dry-run" && dryOut.observed["media"] == "vol_up" && dryOut.observed["count"] == "3")
        #expect(dryPoster.mediaLog.count == 1 && dryPoster.mediaLog[0].0 == .volUp && dryPoster.mediaLog[0].1 == 3)

        // Private mode refuses media unless userExplicit == true
        let privPoster = RecordingPoster()
        let priv = Executor(mode: .background, targetApp: "Safari", poster: privPoster)
        priv.restrictClicksToTarget = true
        let privDenied = priv.execute(.media(action: .next, count: 1), mapping: nil, userExplicit: false)
        #expect(!privDenied.ok && privDenied.error == "off_target_app" && privPoster.mediaLog.isEmpty)

        let privAllowed = priv.execute(.media(action: .next, count: 1), mapping: nil, userExplicit: true)
        #expect(privAllowed.ok && privAllowed.via == "media-hid" && priv.postedCount == 1)
        #expect(privPoster.mediaLog.count == 1 && privPoster.mediaLog[0].0 == .next)
    }
}
