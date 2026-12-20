import CoreGraphics
import Foundation
import Testing
@testable import FreefallCore

@Suite struct ReplyPlacementTests {
    // 14" MacBook Pro (1512 x 982 pt): 38 pt notched menu bar, 70 pt bottom Dock.
    static let mainHeight: CGFloat = 982
    static let mbpBottomDock = NotchGeometry.ScreenMetrics(
        displayID: 1,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 874),
        auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 666, height: 38),
        auxiliaryTopRight: CGRect(x: 846, y: 944, width: 666, height: 38),
        quartzFrame: CGRect(x: 0, y: 0, width: 1512, height: 982)
    )

    // Left-side Dock (64 pt wide) + 38 pt menu bar.
    static let mbpLeftDock = NotchGeometry.ScreenMetrics(
        displayID: 10,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 64, y: 0, width: 1448, height: 944),
        quartzFrame: CGRect(x: 0, y: 0, width: 1512, height: 982)
    )

    // Right-side Dock (68 pt wide) + 38 pt menu bar.
    static let mbpRightDock = NotchGeometry.ScreenMetrics(
        displayID: 11,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1444, height: 944),
        quartzFrame: CGRect(x: 0, y: 0, width: 1512, height: 982)
    )

    // External 2560 x 1440 monitor positioned to the right of MBP (24 pt menu bar, 60 pt bottom Dock).
    static let externalRight = NotchGeometry.ScreenMetrics(
        displayID: 2,
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 60, width: 2560, height: 1356),
        quartzFrame: CGRect(x: 1512, y: -458, width: 2560, height: 1440)
    )

    @Test func visibleFrameClearsMenuBarNotchAndBottomLeftRightDockWith16ptInset() {
        // Bottom Dock (70 pt) + Menu Bar/Notch (38 pt): visible Quartz is y = 38...912
        let bottomSafe = ReplyPlacement.safeRect(for: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight)
        #expect(bottomSafe == CGRect(x: 16, y: 54, width: 1480, height: 842))
        #expect(bottomSafe.minY == CGFloat(38 + 16))
        #expect(bottomSafe.maxY == CGFloat(982 - 70 - 16))

        // Left Dock (64 pt): safe minX clears 64 + 16 = 80
        let leftSafe = ReplyPlacement.safeRect(for: Self.mbpLeftDock, mainDisplayHeight: Self.mainHeight)
        #expect(leftSafe.minX == 80.0)
        #expect(leftSafe.maxX == CGFloat(1512 - 16))

        // Right Dock (68 pt): safe maxX clears 1512 - 68 - 16 = 1428
        let rightSafe = ReplyPlacement.safeRect(for: Self.mbpRightDock, mainDisplayHeight: Self.mainHeight)
        #expect(rightSafe.minX == 16.0)
        #expect(rightSafe.maxX == CGFloat(1512 - 68 - 16))
    }

    @Test func browserFrontmostRaisesTopSafeEdgeBy96ptBelowVisibleTop() {
        let nonBrowser = ReplyPlacement.safeRect(
            for: Self.mbpBottomDock,
            mainDisplayHeight: Self.mainHeight,
            frontmostIsBrowser: false
        )
        let browser = ReplyPlacement.safeRect(
            for: Self.mbpBottomDock,
            mainDisplayHeight: Self.mainHeight,
            frontmostIsBrowser: true
        )
        #expect(browser.minY == nonBrowser.minY + 96)
        #expect(browser.maxY == nonBrowser.maxY)
        #expect(browser.minX == nonBrowser.minX)
        #expect(browser.maxX == nonBrowser.maxX)

        // When bottomRight is blocked and Chrome is frontmost, topRight sits >= 96pt below visibleFrame top
        let cardSize = CGSize(width: 320, height: 110)
        let blockBottomRight = ReplyPlacement.actionBuffer(around: CGPoint(x: 1400, y: 860))
        let placed = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock,
            mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize,
            frontmostIsBrowser: true,
            avoidRects: [blockBottomRight]
        )
        #expect(placed.corner == .topRight)
        #expect(placed.frameQuartz.minY == CGFloat(38 + 16 + 96))

        // Browser bundle ID detection
        #expect(ReplyPlacement.isBrowser(bundleID: "com.google.Chrome"))
        #expect(ReplyPlacement.isBrowser(bundleID: "com.apple.Safari"))
        #expect(ReplyPlacement.isBrowser(bundleID: "company.thebrowser.Browser"))
        #expect(!ReplyPlacement.isBrowser(bundleID: "com.apple.Notes"))
        #expect(!ReplyPlacement.isBrowser(bundleID: nil))
    }

    @Test func fourCornerPriorityAndInwardGrowthPreventOffScreenClipping() {
        let cardSize = CGSize(width: 300, height: 100)
        let safe = ReplyPlacement.safeRect(for: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight)

        // 1. Default -> bottomRight, flush to safe maxX / maxY
        let p1 = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight, cardSize: cardSize
        )
        #expect(p1.corner == .bottomRight)
        #expect(p1.frameQuartz.maxX == safe.maxX)
        #expect(p1.frameQuartz.maxY == safe.maxY)

        // Short reply vs tall/wide reply at bottomRight grows strictly INWARD (right & bottom edges stay flush!)
        let shortReply = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: CGSize(width: 190, height: 54)
        )
        let longReply = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: CGSize(width: 380, height: 240),
            currentCorner: shortReply.corner
        )
        #expect(shortReply.frameQuartz.maxX == safe.maxX)
        #expect(shortReply.frameQuartz.maxY == safe.maxY)
        #expect(longReply.frameQuartz.maxX == safe.maxX)
        #expect(longReply.frameQuartz.maxY == safe.maxY)
        #expect(longReply.frameQuartz.minX < shortReply.frameQuartz.minX)
        #expect(longReply.frameQuartz.minY < shortReply.frameQuartz.minY)

        // 2. Block bottomRight -> topRight
        let brBlocker = ReplyPlacement.actionBuffer(around: CGPoint(x: safe.maxX - 40, y: safe.maxY - 40))
        let p2 = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize, avoidRects: [brBlocker]
        )
        #expect(p2.corner == .topRight)

        // 3. Block bottomRight + topRight -> bottomLeft
        let trBlocker = ReplyPlacement.actionBuffer(around: CGPoint(x: safe.maxX - 40, y: safe.minY + 40))
        let p3 = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize, avoidRects: [brBlocker, trBlocker]
        )
        #expect(p3.corner == .bottomLeft)

        // 4. Block bottomRight + topRight + bottomLeft -> topLeft
        let blBlocker = ReplyPlacement.actionBuffer(around: CGPoint(x: safe.minX + 40, y: safe.maxY - 40))
        let p4 = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize, avoidRects: [brBlocker, trBlocker, blBlocker]
        )
        #expect(p4.corner == .topLeft)
        #expect(p4.frameQuartz.minX == safe.minX)
        #expect(p4.frameQuartz.minY == safe.minY)
    }

    @Test func intersectionOnlyHysteresisPreventsJitterAndMovesOnlyOnOverlapOrBoundsViolation() {
        let cardSize = CGSize(width: 300, height: 100)
        let safe = ReplyPlacement.safeRect(for: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight)

        // Start at topRight (e.g. previously displaced from bottomRight)
        let topRightOrigin = ReplyPlacement.cornerRect(for: .topRight, cardSize: cardSize, in: safe).origin

        // Even when bottomRight is now free, card STAYS at topRight because currentOrigin is safe & non-overlapping!
        let stable = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize, frontmostIsBrowser: false,
            avoidRects: [], currentOrigin: topRightOrigin
        )
        #expect(stable.origin == topRightOrigin)
        #expect(stable.corner == .topRight)

        // Unrelated action in the center of the screen does NOT disturb currentOrigin
        let centerAction = ReplyPlacement.actionBuffer(around: CGPoint(x: 750, y: 480))
        let stillStable = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize, avoidRects: [centerAction], currentOrigin: topRightOrigin
        )
        #expect(stillStable.origin == topRightOrigin)

        // An avoidRect intersecting topRight immediately moves it cleanly to bottomRight
        let hitTopRight = ReplyPlacement.actionBuffer(around: CGPoint(x: topRightOrigin.x + 80, y: topRightOrigin.y + 30))
        let moved = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize, avoidRects: [hitTopRight], currentOrigin: topRightOrigin
        )
        #expect(moved.corner == .bottomRight)

        // Switching frontmost to browser invalidates old non-browser topRightOrigin (now above safe.minY) -> re-places cleanly
        let browserShifted = ReplyPlacement.autoPlace(
            screen: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight,
            cardSize: cardSize, frontmostIsBrowser: true,
            avoidRects: [], currentOrigin: topRightOrigin
        )
        #expect(browserShifted.frameQuartz.minY >= safe.minY + 96)
    }

    @Test func dragClampingAnd24ptMagneticCornerSnapAndCrossDisplayPins() throws {
        let cardSize = CGSize(width: 320, height: 120)
        let safeMain = ReplyPlacement.safeRect(for: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight)

        // 1. Out-of-bounds drag past bottom-right into Dock clamps strictly inside safe bounds and snaps to bottomRight
        let wayOffScreen = CGRect(x: 1450, y: 950, width: cardSize.width, height: cardSize.height)
        let clampedSnap = ReplyPlacement.clampAndSnap(
            droppedRect: wayOffScreen, on: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight
        )
        #expect(clampedSnap.snappedCorner == .bottomRight)
        #expect(clampedSnap.pin.corner == .bottomRight)
        #expect(clampedSnap.pin.displayID == Self.mbpBottomDock.displayID)
        #expect(clampedSnap.frameQuartz.maxX == safeMain.maxX)
        #expect(clampedSnap.frameQuartz.maxY == safeMain.maxY)

        // 2. Drop 15 pt inside topLeft corner (hypot(15, 15) = 21.2 <= 24) -> magnetically snaps to topLeft
        let nearTopLeft = CGRect(x: safeMain.minX + 15, y: safeMain.minY + 15, width: cardSize.width, height: cardSize.height)
        let tlSnap = ReplyPlacement.clampAndSnap(
            droppedRect: nearTopLeft, on: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight
        )
        #expect(tlSnap.snappedCorner == .topLeft)
        #expect(tlSnap.origin == CGPoint(x: safeMain.minX, y: safeMain.minY))

        // 3. Drop 60 pt away from any corner -> stays free-floated (corner == nil) with normalized coordinates
        let midDrop = CGRect(x: safeMain.minX + 260, y: safeMain.minY + 220, width: cardSize.width, height: cardSize.height)
        let freePin = ReplyPlacement.clampAndSnap(
            droppedRect: midDrop, on: Self.mbpBottomDock, mainDisplayHeight: Self.mainHeight
        )
        #expect(freePin.snappedCorner == nil)
        #expect(freePin.pin.corner == nil)
        #expect(freePin.origin == midDrop.origin)

        // 4. Cross-display pin on external monitor + JSON encode/decode round-trip
        let safeExt = ReplyPlacement.safeRect(for: Self.externalRight, mainDisplayHeight: Self.mainHeight)
        let extNearBR = CGRect(
            x: safeExt.maxX - cardSize.width - 10,
            y: safeExt.maxY - cardSize.height - 10,
            width: cardSize.width, height: cardSize.height
        )
        let extSnap = ReplyPlacement.clampAndSnap(
            droppedRect: extNearBR, on: Self.externalRight, mainDisplayHeight: Self.mainHeight
        )
        #expect(extSnap.pin.displayID == Self.externalRight.displayID)
        #expect(extSnap.snappedCorner == .bottomRight)

        let encoded = try #require(ReplyPlacement.encodePins([
            Self.mbpBottomDock.displayID: freePin.pin,
            Self.externalRight.displayID: extSnap.pin,
        ]))
        let decoded = ReplyPlacement.decodePins(encoded)
        #expect(decoded[Self.mbpBottomDock.displayID] == freePin.pin)
        #expect(decoded[Self.externalRight.displayID] == extSnap.pin)

        // Resolving pinned corner with a taller card keeps bottom-right flush on external display
        let taller = ReplyPlacement.resolvePin(
            extSnap.pin, on: Self.externalRight, mainDisplayHeight: Self.mainHeight,
            cardSize: CGSize(width: 380, height: 260)
        )
        #expect(taller.frameQuartz.maxX == safeExt.maxX)
        #expect(taller.frameQuartz.maxY == safeExt.maxY)
        #expect(taller.frameAppKit == NotchGeometry.quartzToAppKit(taller.frameQuartz, mainDisplayHeight: Self.mainHeight))
    }
}
