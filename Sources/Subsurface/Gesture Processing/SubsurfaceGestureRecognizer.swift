//
//  SubsurfaceGestureRecognizer.swift
//  Subsurface
//
//  Created by Kai Azim on 2026-04-05.
//

import CoreGraphics
import Foundation
import Scribe

/// Gesture kinds that a ``SubsurfaceGestureRecognizer`` can resolve.
public struct SubsurfaceGestureTypes: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Directional swipe gestures.
    public static let swipe = SubsurfaceGestureTypes(rawValue: 1 << 0)

    /// Magnification gestures.
    public static let magnify = SubsurfaceGestureTypes(rawValue: 1 << 1)

    /// Rotation gestures.
    public static let rotation = SubsurfaceGestureTypes(rawValue: 1 << 2)

    /// All supported gesture kinds.
    public static let all: SubsurfaceGestureTypes = [.swipe, .magnify, .rotation]
}

/// A combined gesture recognizer that disambiguates between swipe, magnify, and rotation gestures.
///
/// Consumes raw `[MTContact]` frames and emits typed ``SubsurfaceGestureEvent``s via an `AsyncStream`.
/// Supports any finger count (default 2). The first gesture type to exceed its threshold wins
/// and locks the recognizer for the remainder of the gesture.
///
/// Priority order: magnify -> rotation -> swipe.
///
/// Usage with a monitor (all devices):
/// ```swift
/// let monitor = SubsurfaceMonitor()
/// let recognizer = SubsurfaceGestureRecognizer(fingerCount: 2)
/// monitor.start()
///
/// for await event in recognizer.events(from: monitor) {
///     switch event {
///     case .swipe(let swipe): ...
///     case .magnify(let magnify): ...
///     case .rotation(let rotation): ...
///     }
/// }
/// ```
///
/// Usage with a single device:
/// ```swift
/// let device = SubsurfaceDevice.defaultDevice!
/// let recognizer = SubsurfaceGestureRecognizer(fingerCount: 2)
/// device.start()
///
/// for await event in recognizer.events(from: device) {
///     // ...
/// }
/// ```
///
/// Pass `recognizedGestureTypes` to restrict disambiguation to the gesture
/// kinds your app supports.
///
/// When fed from a monitor, each touch sequence is bound to the first device that
/// reports contacts, and frames from other devices are ignored until that device
/// reports zero contacts.
@Loggable
public final class SubsurfaceGestureRecognizer: @unchecked Sendable {
    /// The required number of fingers for this gesture (after palm rejection).
    public var requiredFingerCount: Int

    /// Whether a resolved gesture must keep the original finger count to continue.
    ///
    /// When enabled, resolved gestures end as soon as the active finger count differs
    /// from ``requiredFingerCount``. When disabled, resolved gestures keep tracking as
    /// long as at least two fingers remain active.
    public var requiresExactFingerCountToContinue: Bool

    /// Whether a gesture may activate after the active finger count decreases.
    ///
    /// When enabled, a recognizer configured for two fingers cannot activate from
    /// a three-finger touch after one finger is lifted. The next gesture must begin
    /// with the required finger count already present. Defaults to `true`.
    public var disallowActivationFromFingerCountDecrease: Bool

    /// Gesture kinds that this recognizer is allowed to resolve.
    public var recognizedGestureTypes: SubsurfaceGestureTypes

    /// Minimum centroid travel in millimetres to trigger a swipe gesture.
    ///
    /// Defaults to macOS's own threshold for the finger count passed at initialization;
    /// see ``defaultMinimumSwipeDistance(fingerCount:)``. Changing ``requiredFingerCount`` later doesn't recompute it.
    public var minimumSwipeDistance: CGFloat

    /// How long, in seconds of contact-frame time, the required fingers must be down before a swipe can begin.
    ///
    /// Defaults to macOS's own delay for the finger count passed at initialization;
    /// see ``defaultMinimumSwipeSettleTime(fingerCount:)``; changing ``requiredFingerCount`` later doesn't recompute it.
    /// Magnify and rotation aren't delayed.
    public var minimumSwipeSettleTime: TimeInterval

    /// Minimum inter-finger distance change in millimetres to trigger a magnify gesture.
    public var minimumMagnificationDistance: CGFloat = 5

    /// Minimum inter-finger angle change (radians) to trigger a rotation gesture.
    public var minimumRotation: CGFloat = 0.15

    /// The touch surface's physical size in millimetres, used to measure contacts that don't come from a device.
    ///
    /// Frames from a ``SubsurfaceMonitor`` or ``SubsurfaceDevice`` are measured on that device's own surface
    /// when it reports one.
    public var surfaceSize: CGSize = SubsurfaceDevice.fallbackSurfaceSize

    /// Duration of inactivity before the gesture is automatically ended.
    public var inactivityTimeout: Duration = .milliseconds(250)

    private var phase: SubsurfaceGesturePhase = .possible
    private var gestureKind: GestureKind?

    private var originCentroid: CGPoint?
    private var originDistance: CGFloat?
    private var originAngle: CGFloat?
    private var originTimestamp: Double?

    private var lastCentroid: CGPoint?
    private var lastDistance: CGFloat?
    private var lastAngle: CGFloat?
    private var lastEventTime: TimeInterval?
    private var previousActiveFingerCount = 0
    private var fingerCountDecreasedInCurrentTouchSequence = false

    /// The device the current touch sequence is bound to, when fed from a monitor
    private var boundSource: ObjectIdentifier?

    /// The surface size reported by the device feeding the current frames, if any
    private var boundSurfaceSize: CGSize?

    private var activeSurfaceSize: CGSize {
        boundSurfaceSize ?? surfaceSize
    }

    /// When the current gesture times out. Checked by one long-lived timer task per event stream.
    private var inactivityDeadline: ContinuousClock.Instant?

    /// Serializes frame handling with the inactivity timer, which run on separate tasks
    private let processingLock = NSLock()

    private var continuation: AsyncStream<SubsurfaceGestureEvent>.Continuation?

    private enum GestureKind {
        case swipe
        case magnify
        case rotation
    }

    public init(
        fingerCount: Int = 2,
        recognizedGestureTypes: SubsurfaceGestureTypes = .all,
        requiresExactFingerCountToContinue: Bool = false,
        disallowActivationFromFingerCountDecrease: Bool = true
    ) {
        self.requiredFingerCount = fingerCount
        self.recognizedGestureTypes = recognizedGestureTypes
        self.requiresExactFingerCountToContinue = requiresExactFingerCountToContinue
        self.disallowActivationFromFingerCountDecrease = disallowActivationFromFingerCountDecrease
        self.minimumSwipeDistance = Self.defaultMinimumSwipeDistance(fingerCount: fingerCount)
        self.minimumSwipeSettleTime = Self.defaultMinimumSwipeSettleTime(fingerCount: fingerCount)
    }

    /// macOS starts two-finger scrolls after about 1.5 mm and three- and four-finger swipes after about 3 mm.
    public static func defaultMinimumSwipeDistance(fingerCount: Int) -> CGFloat {
        fingerCount <= 2 ? 1.5 : 3
    }

    /// macOS waits 3, 4 and 6 frames at 125 Hz after two, three and four or more fingers settle.
    public static func defaultMinimumSwipeSettleTime(fingerCount: Int) -> TimeInterval {
        switch fingerCount {
        case ...2: 0.020
        case 3: 0.028
        default: 0.044
        }
    }

    /// Creates an `AsyncStream` of gesture events from a ``SubsurfaceMonitor``.
    ///
    /// Each touch sequence is bound to the first device that reports contacts; frames
    /// from other devices are ignored until that device reports zero contacts (which the
    /// monitor also emits when a device is removed or rebuilt).
    public func events(from monitor: SubsurfaceMonitor) -> AsyncStream<SubsurfaceGestureEvent> {
        events(from: monitor.contacts()) { device, contacts in
            (ObjectIdentifier(device), contacts, device.surfaceSize)
        }
    }

    /// Creates an `AsyncStream` of gesture events from a ``SubsurfaceDevice``.
    ///
    /// Convenience for monitoring a single device directly.
    public func events(from device: SubsurfaceDevice) -> AsyncStream<SubsurfaceGestureEvent> {
        let surfaceSize = device.surfaceSize
        return events(from: device.contactFrames()) { contacts in (nil, contacts, surfaceSize) }
    }

    /// Creates an `AsyncStream` of gesture events by processing a raw contact stream.
    ///
    /// The recognizer handles palm filtering, finger count validation, gesture disambiguation,
    /// and inactivity timeouts internally.
    public func events(from contactStream: AsyncStream<[MTContact]>) -> AsyncStream<SubsurfaceGestureEvent> {
        events(from: contactStream) { contacts in (nil, contacts, nil) }
    }

    /// Shared event pipeline. `frame` maps each element to its source device (`nil` for a
    /// single-source stream, which skips device binding), contacts, and the source's surface
    /// size in millimetres (`nil` to use ``surfaceSize``).
    func events<Element: Sendable>(
        from frames: AsyncStream<Element>,
        frame: @escaping @Sendable (Element) -> (source: ObjectIdentifier?, contacts: [MTContact], surfaceSize: CGSize?)
    ) -> AsyncStream<SubsurfaceGestureEvent> {
        AsyncStream { continuation in
            self.continuation = continuation

            // Wakes the timer when a deadline is armed while it is idle
            let (timerWakeups, timerWakeupContinuation) = AsyncStream<()>.makeStream(bufferingPolicy: .bufferingNewest(1))

            // Don't inherit a low caller priority, which throttles recognition when the system is busy
            let timerTask = Task(priority: .userInitiated) { [weak self] in
                var wakeups = timerWakeups.makeAsyncIterator()
                while !Task.isCancelled {
                    guard let self else { return }
                    guard let deadline = processingLock.withLock({ inactivityDeadline }) else {
                        guard await wakeups.next() != nil else { return }
                        continue
                    }

                    try? await Task.sleep(until: deadline, clock: .continuous)

                    if let event = expireIfNeeded() {
                        continuation.yield(event)
                    }
                }
            }

            let task = Task(priority: .userInitiated) { [weak self] in
                for await element in frames {
                    guard let self, !Task.isCancelled else { break }
                    let (source, contacts, surfaceSize) = frame(element)
                    guard let result = handle(contacts: contacts, from: source, surfaceSize: surfaceSize) else { continue }

                    if result.armedDeadline {
                        timerWakeupContinuation.yield()
                    }
                    if let event = result.event {
                        continuation.yield(event)
                    }
                }

                timerTask.cancel()
                timerWakeupContinuation.finish()

                // Stream ended, so finalize if mid-gesture
                if let self {
                    let event: SubsurfaceGestureEvent? = processingLock.withLock {
                        defer {
                            resetState()
                            boundSource = nil
                            boundSurfaceSize = nil
                            inactivityDeadline = nil
                        }
                        guard phase == .began || phase == .changed || phase == .determining else { return nil }
                        return makeEndEvent(reason: .cancelled, activeFingerCount: previousActiveFingerCount)
                    }
                    if let event {
                        continuation.yield(event)
                    }
                }

                continuation.finish()
            }

            continuation.onTermination = { [weak self] _ in
                task.cancel()
                timerTask.cancel()
                timerWakeupContinuation.finish()
                guard let self else { return }
                processingLock.withLock {
                    resetState()
                    boundSource = nil
                    boundSurfaceSize = nil
                    inactivityDeadline = nil
                }
            }
        }
    }

    /// Applies device binding and processes a frame, refreshing the inactivity deadline.
    /// Returns `nil` when the frame is ignored.
    private func handle(
        contacts: [MTContact],
        from source: ObjectIdentifier?,
        surfaceSize: CGSize?
    ) -> (event: SubsurfaceGestureEvent?, armedDeadline: Bool)? {
        processingLock.withLock {
            if let source {
                let activeCount = SubsurfaceContactFilter.activeTouches(
                    from: SubsurfaceContactFilter.removePalms(from: contacts)
                ).count

                if let boundSource {
                    guard boundSource == source else { return nil }
                } else {
                    // Nothing to track until a device reports contacts
                    guard activeCount > 0 else { return nil }
                    boundSource = source
                }

                if activeCount == 0 {
                    boundSource = nil
                    boundSurfaceSize = nil
                }
            }

            // Accepted frames all come from the bound device, so its size measures the whole sequence
            boundSurfaceSize = surfaceSize

            let armedDeadline = inactivityDeadline == nil
            inactivityDeadline = .now + inactivityTimeout

            return (process(contacts: contacts), armedDeadline)
        }
    }

    /// Ends the current gesture if its inactivity deadline has passed.
    private func expireIfNeeded() -> SubsurfaceGestureEvent? {
        processingLock.withLock {
            guard let deadline = inactivityDeadline, deadline <= .now else { return nil }

            inactivityDeadline = nil
            boundSource = nil
            boundSurfaceSize = nil

            var event: SubsurfaceGestureEvent?
            if phase == .began || phase == .changed || phase == .determining {
                event = makeEndEvent(reason: .timedOut, activeFingerCount: previousActiveFingerCount)
            }

            resetState()
            return event
        }
    }

    /// Process a single frame of contacts. Returns a gesture event if one should be emitted.
    ///
    /// Once a gesture kind is locked, the default behavior keeps the gesture alive as
    /// long as at least 2 fingers remain on the surface, regardless of the originally-
    /// required count. Set ``requiresExactFingerCountToContinue`` to `true` to
    /// require the exact finger count for the whole gesture.
    public func process(contacts: [MTContact]) -> SubsurfaceGestureEvent? {
        let filtered = SubsurfaceContactFilter.activeTouches(
            from: SubsurfaceContactFilter.removePalms(from: contacts)
        )
        let count = filtered.count

        if count == 0 {
            previousActiveFingerCount = 0
            fingerCountDecreasedInCurrentTouchSequence = false
        } else {
            if count < previousActiveFingerCount {
                fingerCountDecreasedInCurrentTouchSequence = true
            }
            previousActiveFingerCount = count
        }

        if gestureKind != nil {
            guard shouldContinueResolvedGesture(activeFingerCount: count) else {
                let reason: SubsurfaceGestureEvent.GestureEndReason = if count < 2 {
                    .lifted
                } else {
                    .fingerCountChanged(count > requiredFingerCount ? .increased : .decreased)
                }
                let event = makeEndEvent(reason: reason, activeFingerCount: count)
                resetState()
                return event
            }
            return emitTracked(filtered: filtered, phase: .changed, count: count)
        }

        guard count == requiredFingerCount else {
            if phase == .determining {
                let event: SubsurfaceGestureEvent = count < requiredFingerCount
                    ? .unresolvedEnded(.lifted)
                    : .unresolvedEnded(.cancelled)
                resetState()
                return event
            }
            return nil
        }

        if disallowActivationFromFingerCountDecrease,
           fingerCountDecreasedInCurrentTouchSequence {
            return nil
        }

        let surfaceSize = activeSurfaceSize
        let centroid = SubsurfaceContactFilter.centroid(of: filtered, in: surfaceSize)
        let distance = SubsurfaceContactFilter.maxInterFingerDistance(of: filtered, in: surfaceSize)
        let angle = SubsurfaceContactFilter.interFingerAngle(of: filtered, in: surfaceSize) ?? 0
        let frameTimestamp = filtered.first?.timestamp ?? 0
        let now = Date.timeIntervalSinceReferenceDate

        guard let originCentroid, let originDistance, let originAngle else {
            originCentroid = centroid
            originDistance = distance
            originAngle = angle
            originTimestamp = frameTimestamp
            lastCentroid = centroid
            lastDistance = distance
            lastAngle = angle
            lastEventTime = now
            phase = .determining
            return .determining(centroid: centroid, fingerCount: count)
        }

        // Disambiguation priority: magnify, rotation, then swipe.
        let distanceDelta = distance - originDistance
        let angleDelta = angleDifference(from: originAngle, to: angle)
        let translation = hypot(centroid.x - originCentroid.x, centroid.y - originCentroid.y)

        if recognizedGestureTypes.contains(.magnify), abs(distanceDelta) > minimumMagnificationDistance {
            gestureKind = .magnify
        } else if recognizedGestureTypes.contains(.rotation), abs(angleDelta) > minimumRotation {
            gestureKind = .rotation
        } else if recognizedGestureTypes.contains(.swipe),
                  translation > minimumSwipeDistance,
                  frameTimestamp - (originTimestamp ?? frameTimestamp) >= minimumSwipeSettleTime {
            gestureKind = .swipe
        } else {
            lastCentroid = centroid
            lastDistance = distance
            lastAngle = angle
            lastEventTime = now
            return .determining(centroid: centroid, fingerCount: count)
        }

        phase = .began
        let event = makeEvent(
            phase: .began,
            centroid: centroid,
            distance: distance,
            angle: angle,
            now: now,
            fingerCount: count
        )
        lastCentroid = centroid
        lastDistance = distance
        lastAngle = angle
        lastEventTime = now
        return event
    }

    private func shouldContinueResolvedGesture(activeFingerCount count: Int) -> Bool {
        if requiresExactFingerCountToContinue {
            return count == requiredFingerCount
        }

        return count >= 2
    }

    /// Emits a `.changed` (or `.ended`/`.cancelled`) event for an already-locked gesture.
    private func emitTracked(
        filtered: [MTContact],
        phase newPhase: SubsurfaceGesturePhase,
        count: Int
    ) -> SubsurfaceGestureEvent? {
        let surfaceSize = activeSurfaceSize
        let centroid = SubsurfaceContactFilter.centroid(of: filtered, in: surfaceSize)
        let distance = SubsurfaceContactFilter.maxInterFingerDistance(of: filtered, in: surfaceSize)
        let angle = SubsurfaceContactFilter.interFingerAngle(of: filtered, in: surfaceSize) ?? 0
        let now = Date.timeIntervalSinceReferenceDate

        phase = newPhase
        let event = makeEvent(
            phase: newPhase,
            centroid: centroid,
            distance: distance,
            angle: angle,
            now: now,
            fingerCount: count
        )
        lastCentroid = centroid
        lastDistance = distance
        lastAngle = angle
        lastEventTime = now
        return event
    }

    /// Reset the recognizer to its initial state.
    public func reset() {
        processingLock.withLock {
            if phase == .began || phase == .changed || phase == .determining {
                continuation?.yield(makeEndEvent(reason: .cancelled, activeFingerCount: previousActiveFingerCount))
            }
            resetState()
            boundSource = nil
            boundSurfaceSize = nil
            inactivityDeadline = nil
        }
    }

    private func makeEvent(
        phase: SubsurfaceGesturePhase,
        centroid: CGPoint,
        distance: CGFloat,
        angle: CGFloat,
        now: TimeInterval,
        fingerCount: Int
    ) -> SubsurfaceGestureEvent? {
        guard let originCentroid, let originDistance, let originAngle else { return nil }

        let timeDelta = now - (lastEventTime ?? now)

        switch gestureKind {
        case .swipe:
            let translation = CGPoint(
                x: centroid.x - originCentroid.x,
                y: centroid.y - originCentroid.y
            )
            // Positions are in y-up millimetres, so atan2(dy, dx) is the physical angle and matches the rotation convention
            // (positive = counterclockwise from +x).
            let swipeAngle = atan2(translation.y, translation.x)
            let swipeDistance = hypot(translation.x, translation.y)

            let velocity: CGPoint = if timeDelta > 0, let lastCentroid {
                CGPoint(
                    x: (centroid.x - lastCentroid.x) / timeDelta,
                    y: (centroid.y - lastCentroid.y) / timeDelta
                )
            } else {
                .zero
            }

            return .swipe(SubsurfaceGestureEvent.SwipeEvent(
                phase: phase,
                translation: translation,
                velocity: velocity,
                centroid: centroid,
                angle: swipeAngle,
                distance: swipeDistance,
                fingerCount: fingerCount
            ))

        case .magnify:
            let velocity: CGFloat = if timeDelta > 0, let lastDistance {
                (distance - lastDistance) / timeDelta
            } else {
                0
            }

            return .magnify(SubsurfaceGestureEvent.MagnifyEvent(
                phase: phase,
                distance: distance,
                originDistance: originDistance,
                velocity: velocity,
                centroid: centroid,
                fingerCount: fingerCount
            ))

        case .rotation:
            let rotation = angleDifference(from: originAngle, to: angle)

            let velocity: CGFloat
            if timeDelta > 0, let lastAngle {
                let lastRotation = angleDifference(from: originAngle, to: lastAngle)
                velocity = (rotation - lastRotation) / timeDelta
            } else {
                velocity = 0
            }

            return .rotation(SubsurfaceGestureEvent.RotationEvent(
                phase: phase,
                rotation: rotation,
                velocity: velocity,
                centroid: centroid,
                fingerCount: fingerCount
            ))

        case nil:
            return nil
        }
    }

    /// Makes the event that ends the current gesture, which is `.unresolvedEnded` when no
    /// gesture kind has been resolved.
    private func makeEndEvent(
        reason: SubsurfaceGestureEvent.GestureEndReason,
        activeFingerCount: Int
    ) -> SubsurfaceGestureEvent {
        guard gestureKind != nil,
              let lastCentroid, let lastDistance, let lastAngle,
              let event = makeEvent(
                  phase: .ended(reason),
                  centroid: lastCentroid,
                  distance: lastDistance,
                  angle: lastAngle,
                  now: Date.timeIntervalSinceReferenceDate,
                  fingerCount: activeFingerCount
              )
        else {
            return .unresolvedEnded(reason)
        }
        return event
    }

    private func resetState() {
        phase = .possible
        gestureKind = nil
        originCentroid = nil
        originDistance = nil
        originAngle = nil
        originTimestamp = nil
        lastCentroid = nil
        lastDistance = nil
        lastAngle = nil
        lastEventTime = nil
    }

    /// Computes the shortest signed angular difference between two angles.
    private func angleDifference(from a: CGFloat, to b: CGFloat) -> CGFloat {
        var diff = b - a
        while diff > .pi {
            diff -= 2 * .pi
        }
        while diff < -.pi {
            diff += 2 * .pi
        }
        return diff
    }
}
