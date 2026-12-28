@testable import Talos
import AppKit

@MainActor
func checkGestures() throws {
    typealias Swipe = TrackpadGestureRecognizer.Swipe
    var recognizer = TrackpadGestureRecognizer()
    func check(_ x: Double, _ y: Double, phase: NSEvent.Phase = [],
               enabled: Bool = true, option: Bool = true, expected: Swipe? = nil) throws {
        let result = recognizer.handle(deltaX: x, deltaY: y, phase: phase, enabled: enabled,
                                       requireOption: true, modifiers: option ? [.option] : [])
        guard result == expected else { throw AgentSmoke.Failure("Unexpected gesture at \(x), \(y), phase \(phase)") }
    }
    try check(-30, 6, phase: .began)
    try check(-13, 2, phase: .changed)
    try check(0, 0, phase: .ended, expected: .swipeLeft)
    try check(0, -42, expected: .swipeUp)
    try check(42, 10, expected: .swipeRight)
    try check(-1, 22)
    try check(-2, 20, expected: .swipeDown)
    try check(44, 43, phase: .ended)
    try check(41, 0, phase: .began)
    try check(2, 1, phase: .cancelled)
    try check(2, 1, phase: .ended)
    try check(41, 0)
    try check(100, 0, enabled: false)
    try check(2, 0)
    try check(100, 0, option: false)
    try check(41, 0, phase: .ended)
    guard recognizer.accumulatedX == 0, recognizer.accumulatedY == 0,
          GestureAction.allCases.allSatisfy({ !$0.title.isEmpty && GestureAction(rawValue: $0.id) == $0 }) else {
        throw AgentSmoke.Failure("Gesture reset or action identity failure")
    }
    print("PASS gesture direction, thresholds, cancellation, modifiers and reset")
}
