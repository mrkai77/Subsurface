//
//  ContactLayoutTests.swift
//  SubsurfaceTests
//
//  Created by Kai Azim on 2026-12-20.
//

@testable import Subsurface
import Testing

struct ContactLayoutTests {
    @Test("MTContact mirrors MultitouchSupport's 96-byte record layout")
    func recordLayout() {
        #expect(MemoryLayout<MTContact>.stride == MTContact.recordStride)
        #expect(MemoryLayout<MTContact>.offset(of: \.timestamp) == 8)
        #expect(MemoryLayout<MTContact>.offset(of: \.id) == 16)
        #expect(MemoryLayout<MTContact>.offset(of: \.normalizedVector) == 32)
        #expect(MemoryLayout<MTContact>.offset(of: \.totalCapacitance) == 48)
        #expect(MemoryLayout<MTContact>.offset(of: \.angle) == 56)
        #expect(MemoryLayout<MTContact>.offset(of: \.absoluteVector) == 68)
        #expect(MemoryLayout<MTContact>.offset(of: \.density) == 92)
    }

    @Test("Real contacts, including ones slightly past the edge, look plausible")
    func plausibleContacts() {
        #expect(ContactFactory.contact(x: 0.5, y: 0.5).hasPlausibleLayout)
        #expect(ContactFactory.contact(x: -0.1, y: 1.1).hasPlausibleLayout)
    }

    @Test("Out-of-range positions are rejected")
    func outOfRangePosition() {
        #expect(!ContactFactory.contact(x: 1e9, y: 0.5).hasPlausibleLayout)
        #expect(!ContactFactory.contact(x: .nan, y: 0.5).hasPlausibleLayout)
    }

    @Test("An unknown state value is rejected")
    func unknownState() {
        var bytes = withUnsafeBytes(of: ContactFactory.contact(x: 0.5, y: 0.5)) { Array($0) }
        bytes.withUnsafeMutableBytes { $0.storeBytes(of: Int32(99), toByteOffset: 20, as: Int32.self) }
        let contact = bytes.withUnsafeBytes { $0.loadUnaligned(as: MTContact.self) }
        #expect(!contact.hasPlausibleLayout)
    }
}
