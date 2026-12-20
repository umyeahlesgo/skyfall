import AppKit
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct AXSearchTests {
    @Test func targetSetButNotFoundReadsNoApp() {
        // Whatever app is frontmost, a missing target never falls back to it.
        let missing = "freefall-no-such-app-\(UUID().uuidString)"
        #expect(AXSearch.app(target: missing) == nil)
        let m = Mapping(shotW: 1280, shotH: 831, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2))
        let (name, els) = AXSearch.elements(of: AXSearch.app(target: missing), mapping: m)
        #expect(name == nil && els.isEmpty)
        #expect(AXSearch.windowRects(of: AXSearch.app(target: missing), mapping: m).isEmpty)
    }

    @Test func boundTargetThatExitedReadsNoApp() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["5"]
        try p.run()
        let id = try #require(ProcessIdentity.of(p.processIdentifier))
        // A command-line process is no NSRunningApplication, so nil is fine
        // here; it must never be some other process.
        let alive = AXSearch.app(target: "sleep", bound: id)
        #expect(alive == nil || alive?.processIdentifier == p.processIdentifier)
        p.terminate()
        p.waitUntilExit()
        #expect(AXSearch.app(target: "sleep", bound: id) == nil)  // never another process, never the frontmost app
    }

    @Test func boundTargetWinsOverName() throws {
        let me = ProcessInfo.processInfo.processIdentifier
        let id = try #require(ProcessIdentity.of(me))
        // The name points at Finder; only the bound instance (or nothing, as
        // the test runner is no GUI app) may be read, never Finder.
        let a = AXSearch.app(target: "Finder", bound: id)
        #expect(a == nil || a?.processIdentifier == me)
        #expect(a?.bundleIdentifier != "com.apple.finder")
    }

    @Test func stateReportsNoOtherFrontmostAppWhileATargetIsSet() {
        #expect(ClientSession.reportedFrontmost(name: "Mail", pid: 10, hasTarget: true, targetPID: 20) == nil)
        #expect(ClientSession.reportedFrontmost(name: "Mail", pid: 10, hasTarget: true, targetPID: nil) == nil)
        #expect(ClientSession.reportedFrontmost(name: "FixtureApp", pid: 20, hasTarget: true, targetPID: 20) == "FixtureApp")
        #expect(ClientSession.reportedFrontmost(name: "Mail", pid: 10, hasTarget: false, targetPID: nil) == "Mail")
    }

    @Test func secureFieldsAreNeverListed() {
        #expect(AXSearch.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(AXSearch.isSecure(role: "AXSecureTextField", subrole: ""))
        #expect(!AXSearch.isSecure(role: "AXTextField", subrole: ""))
    }

    @Test func rolesAndActionableIncludeWebControls() {
        for role in ["AXSwitch", "AXSlider", "AXIncrementor"] {
            #expect(AXSearch.roles.contains(role))
            #expect(ElementReader.actionable.contains(role))
        }
    }

    @Test func chromiumBundleDetectionMatchesBrowsersOnly() {
        #expect(AXNode.isChromiumBundle("com.google.Chrome"))
        #expect(AXNode.isChromiumBundle("company.thebrowser.Browser"))
        #expect(AXNode.isChromiumBundle("com.brave.Browser"))
        #expect(AXNode.isChromiumBundle("com.microsoft.edgemac"))
        #expect(!AXNode.isChromiumBundle("com.apple.Safari"))
        #expect(!AXNode.isChromiumBundle("com.apple.finder"))
        #expect(!AXNode.isChromiumBundle(nil))
    }

    @Test func axExtractorsDecodeStringsBoolsAndFrames() throws {
        #expect(AXNode.extractString("hello" as CFString) == "hello")
        #expect(AXNode.extractString(NSNumber(value: 42)) == "42")
        #expect(AXNode.extractString(nil) == nil)
        #expect(AXNode.extractBool(kCFBooleanTrue) == true)
        #expect(AXNode.extractBool(kCFBooleanFalse) == false)
        #expect(AXNode.extractBool(nil) == nil)

        var pt = CGPoint(x: 12, y: 34)
        var sz = CGSize(width: 200, height: 80)
        let pVal = try #require(AXValueCreate(.cgPoint, &pt))
        let sVal = try #require(AXValueCreate(.cgSize, &sz))
        #expect(AXNode.extractFrame(position: pVal, size: sVal) == CGRect(x: 12, y: 34, width: 200, height: 80))

        var axErr = AXError.attributeUnsupported
        let errVal = try #require(AXValueCreate(.axError, &axErr))
        #expect(AXNode.extractFrame(position: errVal, size: sVal) == nil)
    }

    @Test func axNodeSummaryReportsSecureTextFieldAndOmitsValue() {
        let sec = AXNode.buildSummary(role: "AXTextField", subrole: "AXSecureTextField",
                                      title: "Password", id: "pw", label: nil, value: "super-secret")
        #expect(sec["role"] == "AXSecureTextField")
        #expect(sec["subrole"] == "AXSecureTextField")
        #expect(sec["title"] == "Password")
        #expect(sec["id"] == "pw")
        #expect(sec["value"] == nil)

        let secRole = AXNode.buildSummary(role: "AXSecureTextField", subrole: "",
                                          title: nil, id: nil, label: "PIN", value: "1234")
        #expect(secRole["role"] == "AXSecureTextField")
        #expect(secRole["label"] == "PIN")
        #expect(secRole["value"] == nil)

        let plain = AXNode.buildSummary(role: "AXTextField", subrole: "",
                                        title: "Email", id: nil, label: nil, value: "a@b.com")
        #expect(plain["role"] == "AXTextField")
        #expect(plain["subrole"] == nil)
        #expect(plain["value"] == "a@b.com")
    }

    @Test func axClickPressFilterRejectsStaticTextAndHugeGroups() {
        #expect(!Executor.canAXPress(role: "AXStaticText", frame: CGRect(x: 0, y: 0, width: 80, height: 20), actions: [kAXPressAction]))
        #expect(!Executor.canAXPress(role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 100, height: 100), actions: [kAXPressAction]))
        #expect(!Executor.canAXPress(role: "AXWebArea", frame: CGRect(x: 0, y: 0, width: 100, height: 100), actions: [kAXPressAction]))
        #expect(!Executor.canAXPress(role: "AXApplication", frame: CGRect(x: 0, y: 0, width: 100, height: 100), actions: [kAXPressAction]))
        #expect(!Executor.canAXPress(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 800, height: 600), actions: [kAXPressAction]))
        #expect(!Executor.canAXPress(role: "AXGroup", frame: nil, actions: [kAXPressAction]))
        #expect(Executor.canAXPress(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 200, height: 44), actions: [kAXPressAction]))
        #expect(Executor.canAXPress(role: "AXButton", frame: nil, actions: [kAXPressAction]))
        #expect(!Executor.canAXPress(role: "AXButton", frame: nil, actions: []))
    }

    @Test func windowControlTrafficLightsSynthesizeLabelsAndAreAlwaysIncluded() {
        #expect(AXSearch.windowControlLabel(role: "AXButton", subrole: "AXCloseButton") == "Close window")
        #expect(AXSearch.windowControlLabel(role: "AXButton", subrole: "AXMinimizeButton") == "Minimize window")
        #expect(AXSearch.windowControlLabel(role: "AXButton", subrole: "AXFullScreenButton") == "Maximize green full screen button")
        #expect(AXSearch.windowControlLabel(role: "AXButton", subrole: "AXZoomButton") == "Maximize green full screen button")
        #expect(AXSearch.windowControlLabel(role: "AXGroup", subrole: "AXCloseButton") == nil)

        // Empty title & label -> synthesizes human-readable label and always includes even with no ancestor/help.
        for subrole in ["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXZoomButton"] {
            let label = AXSearch.synthesizedLabel(
                role: "AXButton", subrole: subrole, isEditable: false,
                title: "", label: "", placeholder: "", id: "", value: ""
            )
            #expect(label != nil && !label!.isEmpty)
            #expect(AXSearch.shouldInclude(
                role: "AXButton", subrole: subrole, isEditable: false, pressable: true,
                title: "", label: "", placeholder: "", id: "", value: "", help: "", ancestor: ""
            ))
        }
        // Existing title/label is preserved (no override synthesized).
        #expect(AXSearch.synthesizedLabel(
            role: "AXButton", subrole: "AXCloseButton", isEditable: false,
            title: "Close", label: "", placeholder: "", id: "", value: ""
        ) == nil)
    }

    @Test func editableGroupsAndUnnamedTextFieldsAreAlwaysIncludedWithFallbackLabel() {
        // Unnamed empty AXTextField / AXTextArea / contenteditable AXGroup -> always included + "text input" label.
        for role in ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXGroup"] {
            #expect(AXSearch.shouldInclude(
                role: role, subrole: "", isEditable: true, pressable: false,
                title: "", label: "", placeholder: "", id: "", value: "", help: "", ancestor: ""
            ))
            #expect(AXSearch.synthesizedLabel(
                role: role, subrole: "", isEditable: true,
                title: "", label: "", placeholder: "", id: "", value: ""
            ) == "text input")
        }
        // Editable input that already has a placeholder does not synthesize a redundant label.
        #expect(AXSearch.synthesizedLabel(
            role: "AXGroup", subrole: "", isEditable: true,
            title: "", label: "", placeholder: "Ask anything...", id: "", value: ""
        ) == nil)
        // Non-editable unnamed AXGroup with no ancestor/help is still excluded.
        #expect(!AXSearch.shouldInclude(
            role: "AXGroup", subrole: "", isEditable: false, pressable: false,
            title: "", label: "", placeholder: "", id: "", value: "", help: "", ancestor: ""
        ))
    }

    @Test func clampedShotRectKeepsPartiallyOffscreenElementsAndDropsFullyOffscreen() throws {
        let m = Mapping(shotW: 1280, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1280, heightPt: 800, scale: 2))
        // Origin 2pt off-screen on left & top -> clamped to (0, 0), NOT dropped!
        let partial = try #require(AXSearch.clampedShotRect(CGRect(x: -2, y: -3, width: 202, height: 53), mapping: m))
        #expect(partial.x == 0 && partial.y == 0 && partial.w >= 198 && partial.h >= 49)
        // Extending past right/bottom edge -> clamped within shotW/shotH.
        let rightEdge = try #require(AXSearch.clampedShotRect(CGRect(x: 1200, y: 760, width: 140, height: 100), mapping: m))
        #expect(rightEdge.x == 1200 && rightEdge.y == 760 && rightEdge.x + rightEdge.w <= m.shotW && rightEdge.y + rightEdge.h <= m.shotH)
        // Completely off-screen -> nil.
        #expect(AXSearch.clampedShotRect(CGRect(x: -200, y: 10, width: 100, height: 40), mapping: m) == nil)
        #expect(AXSearch.clampedShotRect(CGRect(x: 1400, y: 10, width: 100, height: 40), mapping: m) == nil)
        // Interactive roles prioritize controls and exclude noisy AXImage & AXStaticText.
        #expect(!AXSearch.roles.contains("AXImage"))
        #expect(!AXSearch.roles.contains("AXStaticText"))
    }

    @Test func electronAXDeadlineAndGroupIPCFiltersAvoidIPCStorm() {
        #expect(AXSearch.collectDeadline == 0.18)

        // Editable probe: subrole hinting editable/text is allowed even with a title or wide frame.
        #expect(AXSearch.shouldProbeGroupEditable(subrole: "AXTextInput", title: "Composer", label: "", frame: CGRect(x: 0, y: 0, width: 900, height: 400)))
        // Unnamed group with plausible text-input dimensions (w >= 80, 20 <= h <= 260) is probed.
        #expect(AXSearch.shouldProbeGroupEditable(subrole: "", title: "", label: "", frame: CGRect(x: 0, y: 0, width: 300, height: 44)))
        // Giant Electron layout containers & tiny unnamed divs skip isSettable IPC completely.
        #expect(!AXSearch.shouldProbeGroupEditable(subrole: "", title: "", label: "", frame: CGRect(x: 0, y: 0, width: 1200, height: 800)))
        #expect(!AXSearch.shouldProbeGroupEditable(subrole: "", title: "", label: "", frame: CGRect(x: 0, y: 0, width: 40, height: 14)))
        // Named non-editable groups skip isSettable IPC.
        #expect(!AXSearch.shouldProbeGroupEditable(subrole: "", title: "Sidebar", label: "", frame: CGRect(x: 0, y: 0, width: 240, height: 80)))

        // Actions probe: requires bounded frame (<=600x240) AND non-empty title or label.
        #expect(AXSearch.shouldProbeGroupActions(title: "Send", label: "", frame: CGRect(x: 0, y: 0, width: 120, height: 36)))
        #expect(AXSearch.shouldProbeGroupActions(title: "", label: "Close banner", frame: CGRect(x: 0, y: 0, width: 40, height: 40)))
        #expect(!AXSearch.shouldProbeGroupActions(title: "", label: "", frame: CGRect(x: 0, y: 0, width: 120, height: 36)))
        #expect(!AXSearch.shouldProbeGroupActions(title: "Huge panel", label: "", frame: CGRect(x: 0, y: 0, width: 700, height: 100)))
        #expect(!AXSearch.shouldProbeGroupActions(title: "Tall panel", label: "", frame: CGRect(x: 0, y: 0, width: 200, height: 300)))
    }

    @Test func browserBundleDetectionCoversChromiumAndNonChromiumBrowsers() {
        for bid in ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser",
                    "company.thebrowser.dia", "com.brave.Browser", "com.microsoft.edgemac",
                    "org.mozilla.firefox", "app.zen-browser.zen"] {
            #expect(AXNode.isBrowserBundle(bid), "\(bid)")
        }
        #expect(!AXNode.isBrowserBundle("com.apple.finder"))
        #expect(!AXNode.isBrowserBundle("com.atebits.Tweetie2"))
        #expect(!AXNode.isBrowserBundle(nil))
    }
}
