import CoreGraphics
import Foundation
import Testing
@testable import FreefallCore

@Suite struct NotchGeometryTests {
    // 14-inch / 16-inch MacBook Pro screen (1512 x 982 pt, 38 pt menu bar with 180 pt hardware notch)
    static let mbpMainHeight: CGFloat = 982
    static let mbpNotched = NotchGeometry.ScreenMetrics(
        displayID: 1,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 944),
        auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 666, height: 38),
        auxiliaryTopRight: CGRect(x: 846, y: 944, width: 666, height: 38),
        quartzFrame: CGRect(x: 0, y: 0, width: 1512, height: 982)
    )

    // External 2560 x 1440 monitor positioned to the right of the MBP (no notch, 24 pt menu bar)
    static let externalMonitor = NotchGeometry.ScreenMetrics(
        displayID: 2,
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1416),
        auxiliaryTopLeft: nil,
        auxiliaryTopRight: nil,
        quartzFrame: CGRect(x: 1512, y: -458, width: 2560, height: 1440)
    )

    // External monitor in a full-screen Space (menu bar hidden: visibleFrame.maxY == frame.maxY)
    static let externalFullScreen = NotchGeometry.ScreenMetrics(
        displayID: 2,
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        auxiliaryTopLeft: nil,
        auxiliaryTopRight: nil,
        quartzFrame: CGRect(x: 1512, y: -458, width: 2560, height: 1440)
    )

    @Test func notchedMacBookDocksFlushAtTopEdgeCenteredOnHardwareNotch() {
        let notch = NotchGeometry.notchRect(
            leftArea: Self.mbpNotched.auxiliaryTopLeft,
            rightArea: Self.mbpNotched.auxiliaryTopRight
        )
        #expect(notch == CGRect(x: 666, y: 944, width: 180, height: 38))

        let p = NotchGeometry.placement(
            for: Self.mbpNotched,
            contentSize: CGSize(width: 340, height: 38),
            mainDisplayHeight: Self.mbpMainHeight
        )
        #expect(p.presentation == .notched)
        #expect(p.topInset == 0)
        #expect(p.notchWidth == 180)
        #expect(p.notchHeight == 38)
        // Flush with top of screen in AppKit (maxY == 982) and Quartz (minY == 0)
        #expect(p.panelFrameAppKit.maxY == 982)
        #expect(p.panelFrameQuartz.minY == 0)
        // Centered on hardware notch midX (756)
        #expect(abs(p.panelFrameAppKit.midX - 756) <= 1)
    }

    @Test func externalMonitorUsesFloatingCapsuleBelowMenuBarAndInFullScreen() {
        let windowed = NotchGeometry.placement(
            for: Self.externalMonitor,
            contentSize: CGSize(width: 260, height: 34),
            mainDisplayHeight: Self.mbpMainHeight,
            floatingGap: 8
        )
        #expect(windowed.presentation == .floatingCapsule)
        #expect(windowed.notchRectAppKit == nil)
        #expect(windowed.notchWidth == 0)
        // 24 pt menu bar + 8 pt floating gap = 32 pt below top edge
        #expect(windowed.panelFrameAppKit.maxY == 1408)
        #expect(windowed.topInset == 32)
        #expect(abs(windowed.panelFrameAppKit.midX - Self.externalMonitor.frame.midX) <= 1)

        // Full-screen Space: menu bar hidden, sits floatingGap below screen top edge
        let full = NotchGeometry.placement(
            for: Self.externalFullScreen,
            contentSize: CGSize(width: 260, height: 34),
            mainDisplayHeight: Self.mbpMainHeight,
            floatingGap: 8
        )
        #expect(Self.externalFullScreen.isMenuBarHidden)
        #expect(full.presentation == .floatingCapsule)
        #expect(full.panelFrameAppKit.maxY == 1432)
        #expect(full.topInset == 8)
    }

    @Test func appKitAndQuartzCoordinateConversionRoundTrips() {
        let original = CGRect(x: 500, y: 900, width: 320, height: 42)
        let quartz = NotchGeometry.appKitToQuartz(original, mainDisplayHeight: 982)
        #expect(quartz == CGRect(x: 500, y: 40, width: 320, height: 42))
        let back = NotchGeometry.quartzToAppKit(quartz, mainDisplayHeight: 982)
        #expect(back == original)
    }

    @Test func activeDisplayTrackerEnforces350msHysteresis() {
        let screens = [Self.mbpNotched, Self.externalMonitor]
        var tracker = NotchGeometry.ActiveDisplayTracker()

        // First sample locks immediately onto MBP display (id 1).
        #expect(tracker.update(pointerQuartz: CGPoint(x: 400, y: 400), screens: screens, now: 10.0) == 1)

        // Cross onto external display (id 2): stays on display 1 for < 350 ms.
        #expect(tracker.update(pointerQuartz: CGPoint(x: 2000, y: 200), screens: screens, now: 10.10) == 1)
        #expect(tracker.update(pointerQuartz: CGPoint(x: 2000, y: 200), screens: screens, now: 10.30) == 1)

        // Cross back to display 1 before 350 ms: cancels pending switch.
        #expect(tracker.update(pointerQuartz: CGPoint(x: 400, y: 400), screens: screens, now: 10.40) == 1)

        // Cross to display 2 again and dwell >= 350 ms: switches to display 2.
        #expect(tracker.update(pointerQuartz: CGPoint(x: 2000, y: 200), screens: screens, now: 11.00) == 1)
        #expect(tracker.update(pointerQuartz: CGPoint(x: 2000, y: 200), screens: screens, now: 11.34) == 1)
        #expect(tracker.update(pointerQuartz: CGPoint(x: 2000, y: 200), screens: screens, now: 11.36) == 2)

        // Disconnecting display 2 switches immediately to remaining display 1.
        #expect(tracker.update(pointerQuartz: CGPoint(x: 400, y: 400), screens: [Self.mbpNotched], now: 11.40) == 1)
    }

    @Test func allowLiveOverrideFlagAndDisclosureRecipients() {
        #expect(!BrainLaunch.Voice(local: true).serveArguments.contains("--allow-live-override"))
        #expect(BrainLaunch.Voice(local: true, allowLiveOverride: true).serveArguments
                == ["--stt", "whisper-local", "--allow-live-override"])

        // Default voiceLocal excludes Live provider's company; opt-in allowLiveOverride includes it.
        #expect(Disclosure.recipients(provider: "Anthropic", liveProvider: "gemini-live:gemini-4-live",
                                      openAIKey: false, voiceLocal: true) == ["Anthropic"])
        #expect(Disclosure.recipients(provider: "Anthropic", liveProvider: "gemini-live:gemini-4-live",
                                      openAIKey: false, voiceLocal: true, allowLiveOverride: true)
                == ["Anthropic", "Google"])
    }
}
