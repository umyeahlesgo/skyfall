import CoreGraphics
import Foundation

/// Cheap change detection for screen frames: a dense 256 x 160 luma sample
/// grid per frame (one point every ~5 px of a 1280 px frame); a frame counts
/// as changed when any point moves by more than `threshold`. Returns the
/// changed region in frame pixels. Pure, unit tested.
///
/// The grid used to be 32 x 20 with four points per cell, which missed small
/// changes such as a few typed characters or a label update. ScreenCaptureKit
/// then stops delivering frames for the idle screen, so the brain planned and
/// verified on a frame from before the action until something else moved.
public struct FrameGate {
    public static let cols = 256, rows = 160
    public var threshold: Int
    public private(set) var last: [UInt8]?
    private var scratch: [UInt8] = []
    private var cachedXs: [Int] = []
    private var cachedWidth = 0

    public init(threshold: Int = 6) { self.threshold = threshold }

    /// Sample a luma grid from 32-bit BGRA (or RGBA) pixels.
    public static func grid(bytes: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: cols * rows)
        let p = bytes.assumingMemoryBound(to: UInt8.self)
        // Sample at cell centers so a cell's point is not always its first pixel.
        let xs = (0..<cols).map { min(width - 1, ($0 * width + width / 2) / cols) * 4 }
        for r in 0..<rows {
            let row = p + min(height - 1, (r * height + height / 2) / rows) * bytesPerRow
            for c in 0..<cols {
                let o = xs[c]
                out[r * cols + c] = UInt8((Int(row[o]) * 29 + Int(row[o + 1]) * 150 + Int(row[o + 2]) * 77) >> 8)
            }
        }
        return out
    }

    /// Zero-allocation sample + diff directly from 32-bit BGRA/RGBA pixels,
    /// reusing `scratch` and `cachedXs` across frames.
    public mutating func feed(bytes: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> [Int]? {
        guard width > 0, height > 0 else { return nil }
        let total = Self.cols * Self.rows
        if scratch.count != total { scratch = [UInt8](repeating: 0, count: total) }
        if cachedWidth != width || cachedXs.count != Self.cols {
            cachedWidth = width
            cachedXs = (0..<Self.cols).map { min(width - 1, ($0 * width + width / 2) / Self.cols) * 4 }
        }
        let p = bytes.assumingMemoryBound(to: UInt8.self)
        let cols = Self.cols
        let rows = Self.rows
        scratch.withUnsafeMutableBufferPointer { dst in
            cachedXs.withUnsafeBufferPointer { xs in
                for r in 0..<rows {
                    let row = p + min(height - 1, (r * height + height / 2) / rows) * bytesPerRow
                    let base = r * cols
                    for c in 0..<cols {
                        let o = xs[c]
                        dst[base + c] = UInt8((Int(row[o]) * 29 + Int(row[o + 1]) * 150 + Int(row[o + 2]) * 77) >> 8)
                    }
                }
            }
        }
        guard var prev = last, prev.count == total else {
            last = scratch
            return [0, 0, width, height]
        }
        var minC = Int.max, minR = Int.max, maxC = -1, maxR = -1
        for i in 0..<total where abs(Int(scratch[i]) - Int(prev[i])) > threshold {
            let r = i / cols, c = i % cols
            minC = min(minC, c); maxC = max(maxC, c); minR = min(minR, r); maxR = max(maxR, r)
        }
        guard maxC >= 0 else { return nil }
        // Release the second reference before swapping so neither buffer triggers CoW.
        last = nil
        swap(&prev, &scratch)
        last = prev
        let cw = Double(width) / Double(cols), rh = Double(height) / Double(rows)
        let x = Int(Double(minC) * cw), y = Int(Double(minR) * rh)
        return [x, y, Int(Double(maxC + 1) * cw) - x, Int(Double(maxR + 1) * rh) - y]
    }

    /// Feed a grid; returns nil when unchanged, else the changed rect
    /// `[x, y, w, h]` in a `width` x `height` frame.
    public mutating func feed(_ grid: [UInt8], width: Int, height: Int) -> [Int]? {
        guard let prev = last, prev.count == grid.count else {
            last = grid
            return [0, 0, width, height]
        }
        var minC = Int.max, minR = Int.max, maxC = -1, maxR = -1
        for i in 0..<grid.count where abs(Int(grid[i]) - Int(prev[i])) > threshold {
            let r = i / Self.cols, c = i % Self.cols
            minC = min(minC, c); maxC = max(maxC, c); minR = min(minR, r); maxR = max(maxR, r)
        }
        guard maxC >= 0 else { return nil }
        // Keep the baseline until a change is reported so successive small
        // updates can accumulate instead of disappearing into heartbeats.
        last = grid
        let cw = Double(width) / Double(Self.cols), rh = Double(height) / Double(Self.rows)
        let x = Int(Double(minC) * cw), y = Int(Double(minR) * rh)
        return [x, y, Int(Double(maxC + 1) * cw) - x, Int(Double(maxR + 1) * rh) - y]
    }

    public mutating func reset() { last = nil }
}
