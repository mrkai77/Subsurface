//
//  DeviceKindTests.swift
//  SubsurfaceTests
//
//  Created by Kai Azim on 2026-12-20.
//

import IOKit.hid
@testable import Subsurface
import Testing

struct DeviceKindTests {
    @Test("Unknown families reporting a HID touchscreen usage are touchscreens")
    func touchscreenUsageFallback() {
        #expect(SubsurfaceDevice.Kind(familyID: 999, isBuiltIn: true, primaryUsagePage: kHIDPage_Digitizer, primaryUsage: kHIDUsage_Dig_TouchScreen) == .touchscreen)
        #expect(SubsurfaceDevice.Kind(familyID: 999, isBuiltIn: false, primaryUsagePage: kHIDPage_GenericDesktop, primaryUsage: kHIDUsage_GD_Mouse) == .other)
        #expect(SubsurfaceDevice.Kind(familyID: nil, isBuiltIn: false) == .other)
    }

    @Test("Known families ignore the HID usage")
    func knownFamilies() {
        #expect(SubsurfaceDevice.Kind(familyID: 137, isBuiltIn: true, primaryUsagePage: kHIDPage_Digitizer, primaryUsage: kHIDUsage_Dig_TouchScreen) == .trackpad)
        #expect(SubsurfaceDevice.Kind(familyID: 2, isBuiltIn: true) == .touchscreen)
    }
}
