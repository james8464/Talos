import AppKit
import QuartzCore

/// One pass-through panel per target display, owned only while an approved
/// computer action is active. No cursor hiding, input interception, or timers
/// survive dismissal. Capture tools hide the panels before taking screenshots.
@MainActor
final class ComputerActivityController {
    static let shared = ComputerActivityController()
    private var panel: NSPanel?
    private var generation: UUID?
    private var dismissal: Task<Void, Never>?

    private struct Capture {
        let id: UUID
        let displayBounds: CGRect
        let bounds: CGRect
        let pixels: CGSize
        let time = ContinuousClock.now
    }

    private var captures: [Capture] = []

    func registerCapture(displayBounds: CGRect, bounds: CGRect, pixels: CGSize) -> UUID {
        let id = UUID()
        captures.append(Capture(id: id, displayBounds: displayBounds, bounds: bounds, pixels: pixels))
        if captures.count > 12 { captures.removeFirst(captures.count - 12) }
        return id
    }

    func desktopPoint(for pixel: CGPoint, captureID: UUID) -> CGPoint? {
        guard let capture = captures.first(where: { $0.id == captureID }),
              ContinuousClock.now - capture.time < .seconds(120),
              NSScreen.screens.contains(where: { Self.bounds(for: $0) == capture.displayBounds }) else { return nil }
        return ComputerGeometry.desktopPoint(pixel: pixel, imageSize: capture.pixels, quartzBounds: capture.bounds)
    }

    func begin(action: String, point: CGPoint? = nil) -> UUID {
        dismissal?.cancel()
        let token = UUID()
        generation = token
        let screen = point.flatMap { point in NSScreen.screens.first { screen in
            guard let bounds = Self.bounds(for: screen) else { return false }
            return bounds.contains(point)
        } } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return token }
        let bounds = Self.bounds(for: screen) ?? CGRect(origin: .zero, size: screen.frame.size)
        let local = point.flatMap { ComputerGeometry.localPoint($0, quartzBounds: bounds) }
        if panel?.screen != screen { panel?.close(); panel = nil }
        let overlay = panel ?? NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        overlay.setFrame(screen.frame, display: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.hidesOnDeactivate = false
        overlay.level = .statusBar
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        overlay.isExcludedFromWindowsMenu = true
        let view = overlay.contentView as? ComputerActivityOverlay
            ?? ComputerActivityOverlay(frame: CGRect(origin: .zero, size: screen.frame.size))
        if overlay.contentView !== view { overlay.contentView = view }
        view.showAction(at: local, clicked: action == "click", preview: action == "preview")
        panel = overlay
        overlay.orderFrontRegardless()
        return token
    }
    func moveIndicator(to point: CGPoint) {
        guard let screen = panel?.screen, let bounds = Self.bounds(for: screen),
              let local = ComputerGeometry.localPoint(point, quartzBounds: bounds),
              let overlay = panel?.contentView as? ComputerActivityOverlay else { return }
        overlay.movePointer(to: local)
    }

    func preview() {
        guard let screen = NSScreen.main, let bounds = Self.bounds(for: screen) else { return }
        let token = begin(action: "preview", point: CGPoint(x: bounds.midX, y: bounds.midY))
        dismissal = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            guard let self, self.generation == token else { return }
            self.hide()
        }
    }

    func end(_ token: UUID) {
        guard generation == token else { return }
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
            guard let self, self.generation == token else { return }
            self.hide()
        }
    }
    func hide() {
        dismissal?.cancel(); dismissal = nil
        generation = nil
        panel?.orderOut(nil)
        panel?.close(); panel = nil
    }
    static func bounds(for screen: NSScreen) -> CGRect? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return CGDisplayBounds(number.uint32Value)
    }
}

@MainActor
private final class ComputerActivityOverlay: NSView {
    private let halo = CAShapeLayer()
    private let edge = CAGradientLayer()
    private let edgeMask = CAShapeLayer()
    private let pointer = CALayer()
    private let plate = NSVisualEffectView()
    private let label = NSTextField(labelWithString: "")
    private var observation: NSObjectProtocol?
    override var isFlipped: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true

        halo.fillColor = NSColor.clear.cgColor
        halo.lineWidth = 8
        halo.shadowRadius = 13
        halo.shadowOffset = .zero
        edge.mask = edgeMask
        edgeMask.fillColor = NSColor.clear.cgColor
        edgeMask.strokeColor = NSColor.white.cgColor
        edgeMask.lineWidth = 2
        layer?.addSublayer(halo)
        layer?.addSublayer(edge)
        layer?.addSublayer(pointer)

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        plate.material = .hudWindow
        plate.state = .active
        plate.wantsLayer = true
        plate.layer?.cornerRadius = 14
        plate.layer?.masksToBounds = true
        plate.addSubview(label)
        addSubview(plate)
        setAccessibilityElement(false)
        observation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAppearance() }
        }

        updateAppearance()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = CGPath(roundedRect: bounds.insetBy(dx: 5, dy: 5), cornerWidth: 17, cornerHeight: 17, transform: nil)
        halo.frame = bounds
        halo.path = path
        halo.shadowPath = path.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 0)
        edge.frame = bounds
        edgeMask.frame = edge.bounds
        edgeMask.path = path
        plate.frame = CGRect(x: floor((bounds.width - label.frame.width - 26) / 2),
                             y: 12, width: label.frame.width + 26, height: 28)
        label.setFrameOrigin(CGPoint(x: 13, y: 6))
        CATransaction.commit()
    }

    func showAction(at point: CGPoint?, clicked: Bool, preview: Bool) {
        label.stringValue = preview ? String(localized: "Computer activity preview") : String(localized: "Talos is controlling this screen")
        label.sizeToFit()
        needsLayout = true
        pointer.sublayers?.forEach { $0.removeFromSuperlayer() }
        if let point {
            movePointer(to: point)
            let arrow = CGMutablePath()
            arrow.move(to: CGPoint(x: 0, y: 0))
            arrow.addLine(to: CGPoint(x: 2, y: 19))
            arrow.addLine(to: CGPoint(x: 6.6, y: 14.6))
            arrow.addLine(to: CGPoint(x: 10.1, y: 21.1))
            arrow.addLine(to: CGPoint(x: 13.2, y: 19.4))
            arrow.addLine(to: CGPoint(x: 9.6, y: 13))
            arrow.addLine(to: CGPoint(x: 16, y: 12.3))
            arrow.closeSubpath()

            if clicked {
                let pulse = CAShapeLayer()
                pulse.path = CGPath(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18), transform: nil)
                pulse.fillColor = NSColor.clear.cgColor
                pulse.strokeColor = NSColor.controlAccentColor.cgColor
                pulse.lineWidth = 1.25
                pointer.addSublayer(pulse)
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    let scale = CABasicAnimation(keyPath: "transform.scale")
                    scale.fromValue = 0.65
                    scale.toValue = 1.55
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0.9
                    fade.toValue = 0
                    let animation = CAAnimationGroup()
                    animation.animations = [scale, fade]
                    animation.duration = 0.42
                    animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    pulse.opacity = 0
                    pulse.add(animation, forKey: "click")
                }
            }

            let cursor = CAShapeLayer()
            cursor.path = arrow
            cursor.fillColor = NSColor(srgbRed: 0.10, green: 0.14, blue: 0.12, alpha: 1).cgColor
            cursor.strokeColor = NSColor.white.cgColor
            cursor.lineWidth = 1.5
            cursor.lineJoin = .round
            cursor.shadowColor = NSColor.black.cgColor
            cursor.shadowOpacity = 0.42
            cursor.shadowOffset = CGSize(width: 0, height: 1.5)
            cursor.shadowRadius = 2
            pointer.addSublayer(cursor)
        }
    }

    func movePointer(to point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pointer.position = point
        CATransaction.commit()
    }

    required init?(coder _: NSCoder) { nil }
    private func updateAppearance() {
        let workspace = NSWorkspace.shared
        let mint = NSColor(srgbRed: 0.64, green: 0.96, blue: 0.81, alpha: 1)
        let jade = NSColor(srgbRed: 0.16, green: 0.70, blue: 0.55, alpha: 1)
        let ice = NSColor(srgbRed: 0.51, green: 0.83, blue: 0.95, alpha: 1)
        edge.startPoint = CGPoint(x: 0, y: 0.22)
        edge.endPoint = CGPoint(x: 1, y: 0.82)
        edge.colors = workspace.accessibilityDisplayShouldReduceTransparency
            ? [mint.cgColor, mint.cgColor]
            : [jade.cgColor, mint.cgColor, ice.cgColor, jade.cgColor]
        edge.locations = workspace.accessibilityDisplayShouldReduceTransparency ? [0, 1] : [0, 0.28, 0.72, 1]
        halo.strokeColor = jade.withAlphaComponent(0.24).cgColor
        halo.shadowColor = mint.cgColor
        halo.shadowOpacity = 0.62
        halo.isHidden = workspace.accessibilityDisplayShouldReduceTransparency
        halo.removeAnimation(forKey: "breath")
        edge.removeAnimation(forKey: "drift")
        guard !workspace.accessibilityDisplayShouldReduceMotion,
              !workspace.accessibilityDisplayShouldReduceTransparency else { return }

        let drift = CABasicAnimation(keyPath: "locations")
        drift.fromValue = [0, 0.28, 0.72, 1]
        drift.toValue = [0, 0.47, 0.88, 1]
        drift.duration = 2.25
        drift.autoreverses = true
        drift.repeatCount = .infinity
        drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        edge.add(drift, forKey: "drift")

        let breath = CABasicAnimation(keyPath: "opacity")
        breath.fromValue = 0.62
        breath.toValue = 1
        breath.duration = 1.8
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        halo.add(breath, forKey: "breath")
    }
    deinit { if let observation { NSWorkspace.shared.notificationCenter.removeObserver(observation) } }
}
