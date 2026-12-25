//
//  SubsurfaceGestureEvent.swift
//  Subsurface
//
//  Created by Kai Azim on 2026-04-05.
//

import CoreGraphics

/// A gesture event emitted by a ``SubsurfaceGestureRecognizer``.
public enum SubsurfaceGestureEvent: Sendable {
    /// Correct finger count detected, but gesture type not yet determined. The centroid is in millimetres from the surface's bottom-left corner.
    case determining(centroid: CGPoint, fingerCount: Int)
    /// Touches ended before the recognizer resolved a concrete gesture kind.
    case unresolvedEnded(GestureEndReason)
    /// A directional swipe gesture was detected.
    case swipe(SwipeEvent)
    /// A magnify gesture was detected.
    case magnify(MagnifyEvent)
    /// A rotation gesture was detected.
    case rotation(RotationEvent)

    /// Why a gesture ended.
    public enum GestureEndReason: Sendable, Equatable {
        case lifted
        case fingerCountChanged(FingerCountChange)
        case timedOut
        case cancelled
    }

    public enum FingerCountChange: Sendable, Equatable {
        case increased
        case decreased
    }

    /// The gesture phase of this event.
    public var phase: SubsurfaceGesturePhase {
        switch self {
        case .determining: .determining
        case let .unresolvedEnded(reason):
            switch reason {
            case .lifted, .timedOut, .fingerCountChanged:
                .ended(reason)
            case .cancelled:
                .cancelled
            }
        case let .swipe(event): event.phase
        case let .magnify(event): event.phase
        case let .rotation(event): event.phase
        }
    }

    /// A directional swipe gesture event.
    public struct SwipeEvent: Sendable {
        /// The current phase of this gesture.
        public let phase: SubsurfaceGesturePhase

        /// Translation from the gesture's origin point, in millimetres.
        public let translation: CGPoint

        /// Estimated velocity of the centroid, in millimetres per second.
        public let velocity: CGPoint

        /// Average position of all active fingers, in millimetres from the surface's bottom-left corner.
        public let centroid: CGPoint

        /// Physical angle from the gesture origin, in radians. MT uses y-up coordinates,
        /// so 0 points right, pi/2 up, and -pi/2 down. Positive is counterclockwise,
        /// matching the rotation event convention.
        public let angle: CGFloat

        /// Euclidean distance from the gesture origin, in millimetres.
        public let distance: CGFloat

        /// Number of active fingers in this gesture.
        public let fingerCount: Int
    }

    /// A magnify gesture event.
    public struct MagnifyEvent: Sendable {
        /// The current phase of this gesture.
        public let phase: SubsurfaceGesturePhase

        /// Current inter-finger distance, in millimetres.
        public let distance: CGFloat

        /// Inter-finger distance captured when the gesture's finger count settled, in millimetres.
        /// Constant for the duration of one gesture stroke.
        public let originDistance: CGFloat

        /// Rate of inter-finger distance change, in millimetres per second.
        public let velocity: CGFloat

        /// Midpoint between fingers, in millimetres from the surface's bottom-left corner.
        public let centroid: CGPoint

        /// Number of active fingers in this gesture.
        public let fingerCount: Int
    }

    /// A rotation gesture event.
    public struct RotationEvent: Sendable {
        /// The current phase of this gesture.
        public let phase: SubsurfaceGesturePhase

        /// Rotation from the initial inter-finger angle, in radians.
        ///
        /// Positive values indicate counterclockwise rotation, and negative values indicate clockwise rotation.
        public let rotation: CGFloat

        /// Rate of rotation change, in radians per second.
        public let velocity: CGFloat

        /// Midpoint between the reference fingers, in millimetres from the surface's bottom-left corner.
        public let centroid: CGPoint

        /// Number of active fingers in this gesture.
        public let fingerCount: Int
    }
}
