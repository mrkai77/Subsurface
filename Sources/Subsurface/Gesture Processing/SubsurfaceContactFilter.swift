//
//  SubsurfaceContactFilter.swift
//  Subsurface
//
//  Created by Kai Azim on 2026-04-05.
//

import CoreGraphics

/// Utility functions for filtering and analyzing multitouch contacts.
public enum SubsurfaceContactFilter {
    /// Removes palm contacts, keeping only identified finger touches.
    ///
    /// A contact is considered a palm if either ``MTContact/finger`` or ``MTContact/hand`` is `nil`.
    ///
    /// - Parameter contacts: The raw contacts to filter.
    /// - Returns: Contacts where both `finger` and `hand` are non-nil.
    public static func removePalms(from contacts: [MTContact]) -> [MTContact] {
        contacts.filter { $0.finger != nil && $0.hand != nil }
    }

    /// Returns contacts that are actively touching the trackpad surface.
    ///
    /// Filters to contacts in the ``MTContactState/touching`` or ``MTContactState/making`` state.
    ///
    /// - Parameter contacts: The raw contacts to filter.
    /// - Returns: Contacts with an active touch state.
    public static func activeTouches(from contacts: [MTContact]) -> [MTContact] {
        contacts.filter { $0.contactState == .touching || $0.contactState == .making }
    }

    /// Converts a contact's normalized position to millimetres on a surface of the given size.
    ///
    /// The origin is the surface's bottom-left corner, matching MultitouchSupport's y-up coordinates.
    ///
    /// - Parameters:
    ///   - contact: The contact to convert.
    ///   - surfaceSize: The touch surface's physical size in millimetres.
    /// - Returns: The contact's position in millimetres.
    public static func position(of contact: MTContact, in surfaceSize: CGSize) -> CGPoint {
        CGPoint(
            x: CGFloat(contact.normalizedVector.position.x) * surfaceSize.width,
            y: CGFloat(contact.normalizedVector.position.y) * surfaceSize.height
        )
    }

    /// Computes the centroid (average position) of the given contacts, in millimetres.
    ///
    /// - Parameters:
    ///   - contacts: The contacts to average.
    ///   - surfaceSize: The touch surface's physical size in millimetres.
    /// - Returns: The average position, or `.zero` if `contacts` is empty.
    public static func centroid(of contacts: [MTContact], in surfaceSize: CGSize) -> CGPoint {
        guard !contacts.isEmpty else { return .zero }

        let sum = contacts.reduce(into: CGPoint.zero) { result, contact in
            let point = position(of: contact, in: surfaceSize)
            result.x += point.x
            result.y += point.y
        }

        return CGPoint(
            x: sum.x / CGFloat(contacts.count),
            y: sum.y / CGFloat(contacts.count)
        )
    }

    /// Computes the euclidean distance between exactly two contacts, in millimetres.
    ///
    /// - Parameters:
    ///   - contacts: Exactly two contacts.
    ///   - surfaceSize: The touch surface's physical size in millimetres.
    /// - Returns: The distance between them, or `nil` if the count is not exactly 2.
    public static func interFingerDistance(between contacts: [MTContact], in surfaceSize: CGSize) -> CGFloat? {
        guard contacts.count == 2 else { return nil }
        return distance(between: contacts[0], and: contacts[1], in: surfaceSize)
    }

    /// Computes the maximum pairwise distance between any two contacts, in millimetres.
    ///
    /// Supports any number of fingers (N >= 2).
    ///
    /// - Parameters:
    ///   - contacts: The contacts to measure.
    ///   - surfaceSize: The touch surface's physical size in millimetres.
    /// - Returns: The largest distance between any pair, or `0` if fewer than 2 contacts.
    public static func maxInterFingerDistance(of contacts: [MTContact], in surfaceSize: CGSize) -> CGFloat {
        guard let (a, b) = farthestPair(of: contacts, in: surfaceSize) else { return 0 }
        return distance(between: a, and: b, in: surfaceSize)
    }

    /// Returns the pair of contacts that are physically farthest apart.
    ///
    /// - Parameters:
    ///   - contacts: The contacts to search.
    ///   - surfaceSize: The touch surface's physical size in millimetres.
    /// - Returns: The two farthest contacts, or `nil` if fewer than 2.
    static func farthestPair(of contacts: [MTContact], in surfaceSize: CGSize) -> (MTContact, MTContact)? {
        guard contacts.count >= 2 else { return nil }

        var maxDistance: CGFloat = -1
        var bestPair: (MTContact, MTContact)?

        for i in 0 ..< contacts.count {
            for j in (i + 1) ..< contacts.count {
                let distance = distance(between: contacts[i], and: contacts[j], in: surfaceSize)
                if distance > maxDistance {
                    maxDistance = distance
                    bestPair = (contacts[i], contacts[j])
                }
            }
        }

        return bestPair
    }

    /// Computes the angle of the line between the two physically farthest-apart contacts.
    ///
    /// For N > 2 contacts, the two farthest apart are used as the reference pair.
    ///
    /// - Parameters:
    ///   - contacts: The contacts to measure.
    ///   - surfaceSize: The touch surface's physical size in millimetres.
    /// - Returns: The angle in radians, or `nil` if fewer than 2 contacts.
    public static func interFingerAngle(of contacts: [MTContact], in surfaceSize: CGSize) -> CGFloat? {
        guard let (a, b) = farthestPair(of: contacts, in: surfaceSize) else { return nil }

        let p1 = position(of: a, in: surfaceSize)
        let p2 = position(of: b, in: surfaceSize)
        return atan2(p2.y - p1.y, p2.x - p1.x)
    }

    private static func distance(between a: MTContact, and b: MTContact, in surfaceSize: CGSize) -> CGFloat {
        let p1 = position(of: a, in: surfaceSize)
        let p2 = position(of: b, in: surfaceSize)
        return hypot(p2.x - p1.x, p2.y - p1.y)
    }
}
