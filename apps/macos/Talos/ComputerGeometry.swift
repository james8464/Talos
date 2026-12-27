import Foundation

/// Quartz desktop points have a top-left origin; AppKit screens use bottom-left.
/// Match a display before converting, including displays left/above the primary.
enum ComputerGeometry {
    static func localPoint(_ point: CGPoint, quartzBounds: CGRect) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite, quartzBounds.width > 0, quartzBounds.height > 0,
              quartzBounds.contains(point) else { return nil }
        return CGPoint(x: point.x - quartzBounds.minX, y: point.y - quartzBounds.minY)
    }
    static func captureBounds(region: CGRect?, display: CGRect) -> CGRect? {
        let bounds = region ?? display
        guard !bounds.isNull, !bounds.isInfinite, bounds.width > 0, bounds.height > 0,
              display.contains(bounds) else { return nil }
        return bounds
    }

    static func dragPoints(from start: CGPoint, to end: CGPoint, steps: Int) -> [CGPoint] {
        let count = max(1, steps)
        return (1...count).map { step in
            let fraction = CGFloat(step) / CGFloat(count)
            return CGPoint(x: start.x + (end.x - start.x) * fraction,
                           y: start.y + (end.y - start.y) * fraction)
        }
    }

    static func desktopPoint(pixel: CGPoint, imageSize: CGSize, quartzBounds: CGRect) -> CGPoint? {
        guard imageSize.width > 0, imageSize.height > 0,
              let local = localPoint(pixel, quartzBounds: CGRect(origin: .zero, size: imageSize)) else { return nil }
        return CGPoint(x: quartzBounds.minX + local.x * quartzBounds.width / imageSize.width,
                       y: quartzBounds.minY + local.y * quartzBounds.height / imageSize.height)
    }
}
