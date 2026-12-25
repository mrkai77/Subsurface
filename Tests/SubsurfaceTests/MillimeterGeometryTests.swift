//
//  MillimeterGeometryTests.swift
//  SubsurfaceTests
//

import CoreGraphics
@testable import Subsurface
import Testing

struct MillimeterGeometryTests {
    /// A non-square surface, so normalized and physical distances disagree.
    private let wideSurface = CGSize(width: 200, height: 100)

    private func threeFingers(dx: Float = 0, dy: Float = 0, timestamp: Double = 0) -> [MTContact] {
        ContactFactory.fingers(
            [(x: 0.4 + dx, y: 0.5 + dy), (x: 0.5 + dx, y: 0.5 + dy), (x: 0.6 + dx, y: 0.5 + dy)],
            timestamp: timestamp
        )
    }

    @Test("Contact filter measures in millimetres on a non-square surface")
    func filterMeasuresMillimetres() throws {
        let horizontal = ContactFactory.twoFingers(p1: (x: 0.2, y: 0.5), p2: (x: 0.3, y: 0.5))
        let vertical = ContactFactory.twoFingers(p1: (x: 0.5, y: 0.2), p2: (x: 0.5, y: 0.3))
        #expect(try abs(#require(SubsurfaceContactFilter.interFingerDistance(between: horizontal, in: wideSurface)) - 20) < 0.001)
        #expect(try abs(#require(SubsurfaceContactFilter.interFingerDistance(between: vertical, in: wideSurface)) - 10) < 0.001)

        let spread = ContactFactory.twoFingers(p1: (x: 0.2, y: 0.4), p2: (x: 0.8, y: 0.6))
        let centroid = SubsurfaceContactFilter.centroid(of: spread, in: wideSurface)
        #expect(abs(centroid.x - 100) < 0.001)
        #expect(abs(centroid.y - 50) < 0.001)

        // 20 mm right and 20 mm up is a physical 45°, even though it's 0.1 by 0.2 normalized
        let diagonal = ContactFactory.twoFingers(p1: (x: 0.2, y: 0.2), p2: (x: 0.3, y: 0.4))
        #expect(try abs(#require(SubsurfaceContactFilter.interFingerAngle(of: diagonal, in: wideSurface)) - .pi / 4) < 0.001)

        let position = SubsurfaceContactFilter.position(of: ContactFactory.contact(x: 0.25, y: 0.5), in: wideSurface)
        #expect(abs(position.x - 50) < 0.001)
        #expect(abs(position.y - 50) < 0.001)
    }

    @Test("Swipe needs the same physical travel on both axes")
    func swipeThresholdIsIsotropic() {
        for (dx, dy, expectBegan) in [
            (Float(0.0145), Float(0), false), // 2.9 mm right
            (0.0155, 0, true), // 3.1 mm right
            (0, 0.029, false), // 2.9 mm up
            (0, 0.031, true) // 3.1 mm up
        ] {
            let recognizer = SubsurfaceGestureRecognizer(fingerCount: 3)
            recognizer.surfaceSize = wideSurface
            recognizer.minimumSwipeSettleTime = 0
            _ = recognizer.process(contacts: threeFingers())
            let result = recognizer.process(contacts: threeFingers(dx: dx, dy: dy))
            #expect((result?.phase == .began) == expectBegan, "dx \(dx) dy \(dy) gave \(String(describing: result))")
        }
    }

    @Test("A physical 45° swipe reports an angle of π/4")
    func swipeAngleIsPhysical() {
        let recognizer = SubsurfaceGestureRecognizer(fingerCount: 3)
        recognizer.surfaceSize = wideSurface
        recognizer.minimumSwipeSettleTime = 0
        _ = recognizer.process(contacts: threeFingers())

        // 10 mm right and 10 mm up
        let result = recognizer.process(contacts: threeFingers(dx: 0.05, dy: 0.1))
        if case let .swipe(swipe) = result {
            #expect(abs(swipe.angle - .pi / 4) < 0.01)
            #expect(abs(swipe.distance - 10 * 2.0.squareRoot()) < 0.01)
        } else {
            Issue.record("Expected swipe, got \(String(describing: result))")
        }
    }

    @Test("Default thresholds match macOS for the finger count")
    func defaultThresholds() {
        #expect(SubsurfaceGestureRecognizer.defaultMinimumSwipeDistance(fingerCount: 2) == 1.5)
        #expect(SubsurfaceGestureRecognizer.defaultMinimumSwipeDistance(fingerCount: 3) == 3)
        #expect(SubsurfaceGestureRecognizer.defaultMinimumSwipeDistance(fingerCount: 4) == 3)
        #expect(SubsurfaceGestureRecognizer.defaultMinimumSwipeSettleTime(fingerCount: 2) == 0.020)
        #expect(SubsurfaceGestureRecognizer.defaultMinimumSwipeSettleTime(fingerCount: 3) == 0.028)
        #expect(SubsurfaceGestureRecognizer.defaultMinimumSwipeSettleTime(fingerCount: 4) == 0.044)

        let recognizer = SubsurfaceGestureRecognizer(fingerCount: 4)
        #expect(recognizer.minimumSwipeDistance == 3)
        #expect(recognizer.minimumSwipeSettleTime == 0.044)
        #expect(recognizer.minimumMagnificationDistance == 5)
        #expect(recognizer.minimumRotation == 0.15)
        #expect(recognizer.surfaceSize == SubsurfaceDevice.fallbackSurfaceSize)
    }

    @Test("Swipe waits for the settle time, measured in contact-frame time")
    func swipeWaitsForSettleTime() {
        let recognizer = SubsurfaceGestureRecognizer(fingerCount: 3)
        recognizer.surfaceSize = CGSize(width: 100, height: 100)
        _ = recognizer.process(contacts: threeFingers(timestamp: 10))

        // 10 mm of travel is well past the threshold, but the fingers have only been down 24 ms
        for (step, timestamp) in [0.008, 0.016, 0.024].enumerated() {
            let result = recognizer.process(contacts: threeFingers(dx: 0.1, timestamp: 10 + timestamp))
            #expect(result?.phase == .determining, "frame \(step + 1)")
        }

        let result = recognizer.process(contacts: threeFingers(dx: 0.1, timestamp: 10.032))
        #expect(result?.phase == .began)
    }

    @Test("Magnify isn't delayed by the swipe settle time")
    func magnifyIgnoresSettleTime() {
        let recognizer = SubsurfaceGestureRecognizer(fingerCount: 2)
        recognizer.surfaceSize = CGSize(width: 100, height: 100)
        _ = recognizer.process(contacts: ContactFactory.fingers([(x: 0.45, y: 0.5), (x: 0.55, y: 0.5)], timestamp: 1))

        let result = recognizer.process(contacts: ContactFactory.fingers([(x: 0.4, y: 0.5), (x: 0.6, y: 0.5)], timestamp: 1.008))
        if case let .magnify(magnify) = result {
            #expect(magnify.phase == .began)
        } else {
            Issue.record("Expected magnify, got \(String(describing: result))")
        }
    }

    @Test("Magnify threshold is 5 mm")
    func magnifyThreshold() {
        for (half, expectBegan) in [(Float(0.0245), false), (0.0255, true)] {
            let recognizer = ContactFactory.recognizer(fingerCount: 2)
            _ = recognizer.process(contacts: ContactFactory.twoFingers(p1: (x: 0.45, y: 0.5), p2: (x: 0.55, y: 0.5)))
            let result = recognizer.process(contacts: ContactFactory.twoFingers(p1: (x: 0.45 - half, y: 0.5), p2: (x: 0.55 + half, y: 0.5)))
            #expect((result?.phase == .began) == expectBegan, "spread change \(half * 200) mm")
        }
    }

    @Test("Frames tagged with a device's surface size are measured on that surface")
    func deviceSurfaceSizeIsUsed() async {
        let recognizer = SubsurfaceGestureRecognizer(fingerCount: 3)
        recognizer.minimumSwipeSettleTime = 0
        let surface = wideSurface
        let source = ObjectIdentifier(NSObjectSource.shared)

        let frames = AsyncStream<[MTContact]> { continuation in
            continuation.yield(threeFingers())
            continuation.yield(threeFingers(dx: 0.05)) // 10 mm on a 200 mm wide surface
            continuation.finish()
        }

        var distance: CGFloat?
        for await event in recognizer.events(from: frames, frame: { contacts in (source, contacts, surface) }) {
            if case let .swipe(swipe) = event, swipe.phase == .began {
                distance = swipe.distance
                break
            }
        }
        #expect(distance.map { abs($0 - 10) < 0.01 } == true)
    }

    @Test("Raw contact streams are measured on the recognizer's surface size")
    func rawStreamUsesSurfaceSize() async {
        let recognizer = SubsurfaceGestureRecognizer(fingerCount: 3)
        recognizer.minimumSwipeSettleTime = 0
        recognizer.surfaceSize = wideSurface

        let frames = AsyncStream<[MTContact]> { continuation in
            continuation.yield(threeFingers())
            continuation.yield(threeFingers(dy: 0.1)) // 10 mm on a 100 mm tall surface
            continuation.finish()
        }

        var distance: CGFloat?
        for await event in recognizer.events(from: frames) {
            if case let .swipe(swipe) = event, swipe.phase == .began {
                distance = swipe.distance
                break
            }
        }
        #expect(distance.map { abs($0 - 10) < 0.01 } == true)
    }
}

/// A stable object to stand in for a device's identity.
private final class NSObjectSource: Sendable {
    static let shared = NSObjectSource()
}
