//
//  SubsurfaceDevice.swift
//  Subsurface
//
//  Created by Kai Azim on 2026-01-31.
//

import CoreGraphics
import Foundation
import IOKit
import os
import Scribe

/// Represents a multitouch device (trackpad)
@Loggable
public final class SubsurfaceDevice: @unchecked Sendable {
    private let deviceRef: MTDeviceRef

    struct ContactState {
        var stream: AsyncStream<[MTContact]>?
        var continuation: AsyncStream<[MTContact]>.Continuation?
        /// Synchronous frame consumer used by ``SubsurfaceMonitor``. Called while the
        /// lock is held so that frames and the final zero-contact frame stay ordered.
        var handler: (@Sendable ([MTContact]) -> ())?
        var isCallbackRegistered = false
        /// Whether the last delivered frame had no contacts, so repeated empty frames can be dropped
        var lastFrameWasEmpty = true
        /// Cleared once a frame arrives whose records don't look like `MTContact`s
        var isLayoutRecognized = true
    }

    /// Lock guarding the contact stream pair. The C frame callback fires on a
    /// framework thread, while register/unregister can run on any caller thread.
    let contactState = OSAllocatedUnfairLock<ContactState>(initialState: .init())

    struct PathEventState {
        var stream: AsyncStream<MTPathEvent>?
        var continuation: AsyncStream<MTPathEvent>.Continuation?
    }

    /// Lock for the path-callback stream pair, mirroring `contactState`.
    let pathState = OSAllocatedUnfairLock<PathEventState>(initialState: .init())

    /// No longer used. ``SubsurfaceMonitor`` rebuilds all of its devices after wake and
    /// session changes, which also re-registers callbacks (a plain stop/start does not).
    @available(*, deprecated, message: "Wake handling is done by SubsurfaceMonitor, which fully rebuilds its devices")
    public var autoRestartOnWake: Bool = true

    /// The kind of hardware this device is, resolved once from its family ID
    public let kind: Kind

    /// Broad hardware category of a multitouch device
    public enum Kind: Sendable, Equatable, CustomStringConvertible {
        /// A built-in or Magic Trackpad
        case trackpad
        /// A Magic Mouse (family 112/113)
        case magicMouse
        /// A built-in touchscreen, such as the 14" PROLED M5 MacBook Pro's display
        ///
        /// Touchscreens enumerate as multitouch devices and start normally, but deliver no contact,
        /// path or image frames. MultitouchSupport doesn't process their touches: they report a
        /// placeholder 1×1 sensor grid and hand processing to a separate sensing framework
        /// (`SensingAlgsKiwi_AP` on the PROLED M5 MacBook Pro), which emits HID touchscreen events instead.
        case touchscreen
        /// Anything else, including the Touch Bar and unknown family IDs (which may be newer trackpads)
        case other

        /// Magic Trackpad, Magic Trackpad 2, Magic Trackpad 3
        static let magicTrackpadFamilies: Set<Int> = [128, 129, 130]

        init(familyID: Int?, isBuiltIn: Bool, primaryUsagePage: Int? = nil, primaryUsage: Int? = nil) {
            switch familyID {
            // Built-in trackpads:
            // 98, 99, 100: older MacBooks
            // 101: Retina MacBook Pro
            // 102: Retina MacBook with Force Touch trackpad (2015)
            // 103: Retina MacBook Pro 13" with Force Touch trackpad (2015)
            // 104: MacBook variant
            // 105: Intel MacBook Pro with Touch Bar
            // 108: 14" M1 MacBook Pro
            // 109: M4 MacBook Pro
            // 137: 14" M5 PROLED MacBook Pro
            case 98, 99, 100, 101, 102, 103, 104, 105, 108, 109, 137:
                self = .trackpad
            case let familyID? where Self.magicTrackpadFamilies.contains(familyID):
                self = .trackpad
            // The built-in trackpad of the Apple silicon MacBook Pro with Touch Bar reports 113, like a Magic Mouse
            case 113 where isBuiltIn:
                self = .trackpad
            case 112, 113:
                self = .magicMouse
            // Touchscreen of the 14" PROLED M5 MacBook Pro (product "Kiwi"). Its touches don't come
            // through MultitouchSupport; see `touchscreen`
            case 2 where isBuiltIn:
                self = .touchscreen
            // Unknown families that identify as a HID touchscreen are classified as one, so a new
            // touchscreen family isn't mistaken for a trackpad that never sends frames
            case _ where primaryUsagePage == kHIDPage_Digitizer && primaryUsage == kHIDUsage_Dig_TouchScreen:
                self = .touchscreen
            default:
                self = .other
            }
        }

        public var description: String {
            switch self {
            case .trackpad: "Trackpad"
            case .magicMouse: "Magic Mouse"
            case .touchscreen: "Touchscreen"
            case .other: "Other"
            }
        }
    }

    private init(deviceRef: MTDeviceRef) {
        self.deviceRef = deviceRef

        let isBuiltIn = MTDeviceIsBuiltIn?(deviceRef) ?? false
        let service = MTDeviceGetService?(deviceRef) ?? IO_OBJECT_NULL
        var familyID: Int32 = 0
        let resolvedFamilyID: Int? = if let MTDeviceGetFamilyID, MTDeviceGetFamilyID(deviceRef, &familyID) == noErr {
            Int(familyID)
        } else {
            nil
        }
        self.kind = Kind(
            familyID: resolvedFamilyID,
            isBuiltIn: isBuiltIn,
            primaryUsagePage: Self.registryProperty("PrimaryUsagePage", of: service) as? Int,
            primaryUsage: Self.registryProperty("PrimaryUsage", of: service) as? Int
        )
        self.productName = Self.registryProperty("Product", of: service) as? String

        var deviceID: UInt64 = 0
        if let MTDeviceGetDeviceID, MTDeviceGetDeviceID(deviceRef, &deviceID) == noErr {
            self.deviceID = deviceID
        } else {
            self.deviceID = nil
        }

        var surfaceWidth: Int32 = 0
        var surfaceHeight: Int32 = 0
        self.surfaceSize = if let MTDeviceGetSensorSurfaceDimensions,
                              MTDeviceGetSensorSurfaceDimensions(deviceRef, &surfaceWidth, &surfaceHeight) == noErr,
                              surfaceWidth > 0, surfaceHeight > 0 {
            CGSize(width: CGFloat(surfaceWidth) / 100, height: CGFloat(surfaceHeight) / 100)
        } else {
            nil
        }
    }

    // MARK: - Static Properties

    /// Check if multitouch support is available on the system
    public static var isAvailable: Bool {
        guard let MTDeviceIsAvailable else {
            Log.warn("Failed to load MTDeviceIsAvailable", category: logCategory)
            return false
        }

        return MTDeviceIsAvailable()
    }

    /// Get the default multitouch device (usually the built-in trackpad)
    public static var defaultDevice: SubsurfaceDevice? {
        guard let MTDeviceCreateDefault else {
            Log.warn("Failed to load MTDeviceCreateDefault", category: logCategory)
            return nil
        }

        guard let deviceRef = MTDeviceCreateDefault() else {
            Log.warn("Failed to create default device with MTDeviceCreateDefault", category: Self.logCategory)
            return nil
        }

        return SubsurfaceDevice(deviceRef: deviceRef)
    }

    /// Get all available multitouch devices
    public static var allDevices: [SubsurfaceDevice] {
        guard let MTDeviceCreateList else {
            Log.warn("Failed to load MTDeviceCreateList", category: logCategory)
            return []
        }

        guard let deviceList = MTDeviceCreateList()?.takeRetainedValue() else {
            Log.warn("Failed to load available devices with MTDeviceCreateList", category: Self.logCategory)
            return []
        }

        let count = CFArrayGetCount(deviceList)
        var devices: [MTDeviceRef] = []
        devices.reserveCapacity(count)

        for i in 0 ..< count {
            let raw = CFArrayGetValueAtIndex(deviceList, i) // UnsafeRawPointer!
            guard let raw else { continue }

            // The element itself is the MTDeviceRef pointer value.
            let deviceRef = UnsafeMutableRawPointer(mutating: raw)

            // We will manually release the device ref in the deinit
            _ = Unmanaged<CFTypeRef>.fromOpaque(deviceRef).retain()

            devices.append(deviceRef)
        }

        return devices.map { SubsurfaceDevice(deviceRef: $0) }
    }

    /// Get the current absolute time from the multitouch framework
    public static var currentAbsoluteTime: Double {
        guard let MTAbsoluteTimeGetCurrent else {
            Log.warn("Failed to load MTAbsoluteTimeGetCurrent", category: logCategory)
            return 0
        }

        return MTAbsoluteTimeGetCurrent()
    }

    // MARK: - Initializers

    /// Create a device from a device ID
    public convenience init?(deviceID: UInt64) {
        guard let MTDeviceCreateFromDeviceID else {
            Log.warn("Failed to load MTDeviceCreateFromDeviceID", category: Self.logCategory)
            return nil
        }

        guard let deviceRef = MTDeviceCreateFromDeviceID(deviceID) else {
            return nil
        }

        self.init(deviceRef: deviceRef)
    }

    /// Create a device from an IOKit service
    public convenience init?(service: io_service_t) {
        guard let MTDeviceCreateFromService else {
            Log.warn("Failed to load MTDeviceCreateFromService", category: Self.logCategory)
            return nil
        }

        guard let deviceRef = MTDeviceCreateFromService(service) else {
            return nil
        }

        self.init(deviceRef: deviceRef)
    }

    deinit {
        if isRunning {
            stop()
        }
        MTDeviceRelease?(deviceRef)
    }

    // MARK: - Device Control

    /// Starts the device and begins collecting touch data.
    ///
    /// Register callbacks (e.g. ``contactFrames()``) before calling this, so no frames are missed.
    /// - Returns: `true` if the device started successfully, `false` otherwise
    @discardableResult
    public func start() -> Bool {
        guard let MTDeviceStart else {
            log.warn("Failed to load MTDeviceStart")
            return false
        }

        let error = MTDeviceStart(deviceRef, MTRunMode.verbose.rawValue)
        if error != noErr {
            log.error("Error starting device: \(error)")
            return false
        }
        return true
    }

    /// Stops the device and stops collecting touch data.
    ///
    /// Contact consumers receive a final zero-contact frame before their stream finishes.
    /// - Returns: `true` if the device stopped successfully, `false` otherwise
    @discardableResult
    public func stop() -> Bool {
        removeContactFrameCallback()
        removePathCallback()
        return MTDeviceStop?(deviceRef) == noErr
    }

    // MARK: - Device Status

    /// Checks if this device is running (is be changed when `start()`/`stop()` is called)
    public var isRunning: Bool {
        guard let MTDeviceIsRunning else {
            log.warn("Failed to load MTDeviceIsRunning")
            return false
        }
        return MTDeviceIsRunning(deviceRef)
    }

    /// Determines if a device is built-in (e.g. a MacBook trackpad)
    public var isBuiltIn: Bool {
        guard let MTDeviceIsBuiltIn else {
            log.warn("Failed to load MTDeviceIsBuiltIn")
            return false
        }
        return MTDeviceIsBuiltIn(deviceRef)
    }

    /// Indicates whether the device has an opaque surface
    /// Maybe differentiates Magic Trackpads from older resistive trackpads?
    public var isOpaqueSurface: Bool {
        guard let MTDeviceIsOpaqueSurface else {
            log.warn("Failed to load MTDeviceIsOpaqueSurface")
            return false
        }
        return MTDeviceIsOpaqueSurface(deviceRef)
    }

    /// Checks if this device's driver is responsive (basically a ping)
    public var isAlive: Bool {
        guard let MTDeviceIsAlive else {
            log.warn("Failed to load MTDeviceIsAlive")
            return false
        }
        return MTDeviceIsAlive(deviceRef)
    }

    /// Indicates whether the device is a HID multitouch device, rather than e.g. SPI or I2C
    public var isHIDDevice: Bool {
        guard let MTDeviceIsMTHIDDevice else {
            log.warn("Failed to load MTDeviceIsMTHIDDevice")
            return true
        }
        return MTDeviceIsMTHIDDevice(deviceRef)
    }

    /// Indicates whether the device supports Force Touch
    public var supportsForce: Bool {
        guard let MTDeviceSupportsForce else {
            log.warn("Failed to load MTDeviceSupportsForce")
            return false
        }
        return MTDeviceSupportsForce(deviceRef)
    }

    /// Indicates whether the device supports haptic actuation
    public var supportsActuation: Bool {
        guard let MTDeviceSupportsActuation else {
            log.warn("Failed to load MTDeviceSupportsActuation")
            return false
        }
        return MTDeviceSupportsActuation(deviceRef)
    }

    /// Controls whether system haptic actuations are enabled for this device
    public var isSystemActuationsEnabled: Bool {
        get {
            guard let MTActuatorGetSystemActuationsEnabled else {
                log.warn("Failed to load MTActuatorGetSystemActuationsEnabled")
                return true
            }
            guard let actuatorRef else { return false }
            return MTActuatorGetSystemActuationsEnabled(actuatorRef)
        }
        set {
            guard let MTActuatorSetSystemActuationsEnabled else {
                log.warn("Failed to load MTActuatorSetSystemActuationsEnabled")
                return
            }
            guard let actuatorRef else { return }
            _ = MTActuatorSetSystemActuationsEnabled(actuatorRef, newValue)
        }
    }

    /// The device's actuator, owned by the device (Get rule), or `nil` if it has none
    private var actuatorRef: MTActuatorRef? {
        guard let MTDeviceGetMTActuator else {
            log.warn("Failed to load MTDeviceGetMTActuator")
            return nil
        }
        return MTDeviceGetMTActuator(deviceRef)
    }

    /// Indicates whether the device driver is ready and fully initialized
    public var isDriverReady: Bool {
        guard let MTDeviceDriverIsReady else {
            log.warn("Failed to load MTDeviceDriverIsReady")
            return false
        }
        return MTDeviceDriverIsReady(deviceRef)
    }

    /// Indicates whether the device supports power control (turning on/off)
    public var supportsPowerControl: Bool {
        guard let MTDevicePowerControlSupported else {
            log.warn("Failed to load MTDevicePowerControlSupported")
            return false
        }
        return MTDevicePowerControlSupported(deviceRef)
    }

    // MARK: - Device Information

    /// The IOKit service identifier for this device
    public var service: io_service_t? {
        guard let MTDeviceGetService else {
            log.warn("Failed to load MTDeviceGetService")
            return nil
        }
        return MTDeviceGetService(deviceRef)
    }

    /// Surface dimensions in hundredths of a millimeter (0.01mm units, or 10 micrometers)
    /// - To convert to millimeters: divide by 100
    /// - To convert to centimeters: divide by 1000
    /// - Example: width=12480 means 124.8mm or 12.48cm
    public var sensorSurfaceDimensions: (width: Int, height: Int)? {
        guard let MTDeviceGetSensorSurfaceDimensions else {
            log.warn("Failed to load MTDeviceGetSensorSurfaceDimensions")
            return nil
        }

        var width: Int32 = 0
        var height: Int32 = 0
        guard MTDeviceGetSensorSurfaceDimensions(deviceRef, &width, &height) == noErr else {
            return nil
        }
        return (Int(width), Int(height))
    }

    /// The sensor grid dimensions in rows and columns
    public var sensorDimensions: (rows: Int, columns: Int)? {
        guard let MTDeviceGetSensorDimensions else {
            log.warn("Failed to load MTDeviceGetSensorDimensions")
            return nil
        }

        var rows: Int32 = 0
        var cols: Int32 = 0
        guard MTDeviceGetSensorDimensions(deviceRef, &rows, &cols) == noErr else {
            return nil
        }
        return (Int(rows), Int(cols))
    }

    /// The device family identifier (used to determine device type/model)
    public var familyID: Int? {
        guard let MTDeviceGetFamilyID else {
            log.warn("Failed to load MTDeviceGetFamilyID")
            return nil
        }

        var familyID: Int32 = 0
        guard MTDeviceGetFamilyID(deviceRef, &familyID) == noErr else {
            return nil
        }
        return Int(familyID)
    }

    /// The unique device identifier, resolved once so it stays readable after the device is removed
    public let deviceID: UInt64?

    /// The touch surface's physical size in millimetres, resolved once, or `nil` when the device doesn't report it
    public let surfaceSize: CGSize?

    /// The surface size assumed when a device doesn't report one: a built-in MacBook Pro trackpad, in millimetres
    public static let fallbackSurfaceSize = CGSize(width: 119.6, height: 72.0)

    /// The device's firmware version
    public var version: Int? {
        guard let MTDeviceGetVersion else {
            log.warn("Failed to load MTDeviceGetVersion")
            return nil
        }

        var version: Int32 = 0
        guard MTDeviceGetVersion(deviceRef, &version) == noErr else {
            return nil
        }
        return Int(version)
    }

    /// The driver type identifier for this device
    public var driverType: Int? {
        guard let MTDeviceGetDriverType else {
            log.warn("Failed to load MTDeviceGetDriverType")
            return nil
        }

        var driverType: Int32 = 0
        guard MTDeviceGetDriverType(deviceRef, &driverType) == noErr else {
            return nil
        }
        return Int(driverType)
    }

    /// The transport method (likely maps to methods such as USB, Bluetooth, built-in etc.)
    public var transportMethod: Int? {
        guard let MTDeviceGetTransportMethod else {
            log.warn("Failed to load MTDeviceGetTransportMethod")
            return nil
        }

        var transportMethod: Int32 = 0
        guard MTDeviceGetTransportMethod(deviceRef, &transportMethod) == noErr else {
            return nil
        }
        return Int(transportMethod)
    }

    /// The device serial number
    public var serialNumber: String? {
        guard let MTDeviceGetSerialNumber else {
            log.warn("Failed to load MTDeviceGetSerialNumber")
            return nil
        }

        var serialNumber: CFString?
        guard MTDeviceGetSerialNumber(deviceRef, &serialNumber) == noErr,
              let serial = serialNumber else {
            return nil
        }
        return serial as String
    }

    // MARK: - IORegistry

    /// The raw IORegistry product name, resolved once so it stays readable after the device is removed.
    ///
    /// Useful for identifying a device, but not for display: built-in devices report names like
    /// "Apple Internal Keyboard / Trackpad" or internal codenames like "Kiwi". Use `name` instead.
    public let productName: String?

    /// The IORegistry transport, such as "USB", "Bluetooth" or "FIFO" (built-in)
    public var transport: String? {
        registryProperty("Transport") as? String
    }

    /// The user's trackpad gesture settings from the IORegistry, read live so they follow System Settings
    public var multitouchPreferences: [String: Any]? {
        registryProperty("MultitouchPreferences") as? [String: Any]
    }

    /// Looks up `key` on this device's IORegistry service, then on its ancestors
    public func registryProperty(_ key: String) -> Any? {
        Self.registryProperty(key, of: service ?? IO_OBJECT_NULL)
    }

    private static func registryProperty(_ key: String, of service: io_service_t) -> Any? {
        guard service != IO_OBJECT_NULL else { return nil }
        return IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            key as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        )
    }

    /// Thanks  to https://github.com/KrishKrosh/OpenMultitouchSupport
    public var name: String {
        let familyString = familyID.map(String.init) ?? "nil"
        switch kind {
        case .magicMouse:
            return "Magic Mouse"
        case .trackpad:
            return Kind.magicTrackpadFamilies.contains(familyID ?? 0) ? "Magic Trackpad" : "MacBook Trackpad"
        case .touchscreen:
            return familyID == 2 ? "MacBook Pro Display" : "\(productName ?? "Touchscreen") (familyID: \(familyString))"
        case .other:
            break
        }

        switch familyID {
        case 176:
            // Touch Bar of the Apple silicon MacBook Pro
            return "Touch Bar"

        default:
            // Touch Bar is very wide and narrow (>1000 width, <100 height)
            if let surfaceDimensions = sensorSurfaceDimensions,
               surfaceDimensions.width > 1000, surfaceDimensions.height < 100 {
                return "Unknown Touch Bar (familyID: \(familyString))"
            }

            // The product name may be a codename, so keep the family ID alongside it for debugging
            return "\(productName ?? "Unknown Device") (familyID: \(familyString))"
        }
    }

    // MARK: - Force Touch & Click Control

    /// Controls whether system Force Touch responses are enabled for this device
    public var isSystemForceResponseEnabled: Bool {
        get {
            guard let MTDeviceGetSystemForceResponseEnabled else {
                log.warn("Failed to load MTDeviceGetSystemForceResponseEnabled")
                return false
            }
            return MTDeviceGetSystemForceResponseEnabled(deviceRef)
        }
        set {
            guard let MTDeviceSetSystemForceResponseEnabled else {
                log.warn("Failed to load MTDeviceSetSystemForceResponseEnabled")
                return
            }
            MTDeviceSetSystemForceResponseEnabled(deviceRef, newValue)
        }
    }

    /// Indicates whether the device supports silent clicking (haptic feedback without mechanical click)
    public var supportsSilentClick: Bool {
        guard let MTDeviceSupportsSilentClick else {
            log.warn("Failed to load MTDeviceSupportsSilentClick")
            return false
        }

        var supported = false
        return MTDeviceSupportsSilentClick(deviceRef, &supported) == noErr && supported
    }

    // MARK: - Power Control

    /// Controls whether the device power is enabled
    public var isPowerEnabled: Bool {
        get {
            guard let MTDevicePowerGetEnabled else {
                log.warn("Failed to load MTDevicePowerGetEnabled")
                return false
            }

            var enabled = false
            MTDevicePowerGetEnabled(deviceRef, &enabled)
            return enabled
        }
        set {
            guard let MTDevicePowerSetEnabled else {
                log.warn("Failed to load MTDevicePowerSetEnabled")
                return
            }
            _ = MTDevicePowerSetEnabled(deviceRef, newValue)
        }
    }

    // MARK: - Callbacks

    /// Create an async stream of contact frame events.
    ///
    /// When the device is stopped, the stream receives a final zero-contact frame and then finishes.
    public func contactFrames() -> AsyncStream<[MTContact]> {
        if let existing = contactState.withLock({ $0.stream }) {
            return existing
        }

        // Use buffering policy that keeps only the newest value to prevent event queue buildup
        let stream = AsyncStream<[MTContact]>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            contactState.withLock { state in
                state.continuation = continuation
            }

            continuation.onTermination = { [weak self] _ in
                self?.contactState.withLock { $0.continuation = nil }
            }
        }

        contactState.withLock { $0.stream = stream }
        registerContactFrameCallbackIfNeeded()

        return stream
    }

    /// Indicates whether this device's contact records match `MTContact`, which a macOS update could break
    public var isContactLayoutRecognized: Bool {
        contactState.withLock { $0.isLayoutRecognized }
    }

    /// Delivers every contact frame synchronously to `handler`, in order, followed by a
    /// zero-contact frame when the device is stopped. Used by ``SubsurfaceMonitor``.
    @discardableResult
    func setContactHandler(_ handler: @escaping @Sendable ([MTContact]) -> ()) -> Bool {
        contactState.withLock { $0.handler = handler }
        return registerContactFrameCallbackIfNeeded()
    }

    @discardableResult
    private func registerContactFrameCallbackIfNeeded() -> Bool {
        guard let MTRegisterContactFrameCallbackWithRefcon else {
            log.warn("Failed to load MTRegisterContactFrameCallbackWithRefcon")
            return false
        }

        return contactState.withLock { state in
            guard !state.isCallbackRegistered else { return true }

            let refcon = Unmanaged.passUnretained(self).toOpaque()
            state.isCallbackRegistered = MTRegisterContactFrameCallbackWithRefcon(deviceRef, contactFrameCallback, refcon)

            if state.isCallbackRegistered {
                log.debug("Registered contact frame callback")
            } else {
                log.error("Failed to register contact frame callback")
            }
            return state.isCallbackRegistered
        }
    }

    /// Create an async stream of per-path events. Path callbacks fire per
    /// finger-path transition (start / change / end), so use this when you care
    /// about individual finger lifecycles rather than the full frame each tick.
    public func paths() -> AsyncStream<MTPathEvent> {
        if let existing = pathState.withLock({ $0.stream }) {
            return existing
        }

        let stream = AsyncStream<MTPathEvent>(bufferingPolicy: .bufferingNewest(32)) { continuation in
            pathState.withLock { state in
                state.continuation = continuation
            }

            continuation.onTermination = { [weak self] _ in
                self?.pathState.withLock { $0.continuation = nil }
            }
        }

        pathState.withLock { $0.stream = stream }

        guard let MTRegisterPathCallbackWithRefcon else {
            log.warn("Failed to load MTRegisterPathCallbackWithRefcon")
            return stream
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let success = MTRegisterPathCallbackWithRefcon(deviceRef, pathEventCallback, refcon)

        if success {
            log.debug("Registered path callback")
        } else {
            log.error("Failed to register path callback")
        }

        return stream
    }

    /// Tear down the path callback registration.
    public func removePathCallback() {
        let continuation = pathState.withLock { state -> AsyncStream<MTPathEvent>.Continuation? in
            guard state.stream != nil else { return nil }
            let c = state.continuation
            state.continuation = nil
            state.stream = nil
            return c
        }
        guard continuation != nil else { return }
        continuation?.finish()

        guard let MTUnregisterPathCallbackWithRefcon else {
            log.warn("Failed to load MTUnregisterPathCallbackWithRefcon")
            return
        }
        _ = MTUnregisterPathCallbackWithRefcon(deviceRef, pathEventCallback)
        log.debug("Unregistered path callback")
    }

    /// Remove contact frame callback.
    ///
    /// Consumers receive a final zero-contact frame, so any per-device finger state resets.
    public func removeContactFrameCallback() {
        let removed = contactState.withLock { state -> (
            continuation: AsyncStream<[MTContact]>.Continuation?,
            handler: (@Sendable ([MTContact]) -> ())?
        )? in
            guard state.isCallbackRegistered || state.stream != nil || state.handler != nil else { return nil }
            let removed = (state.continuation, state.handler)
            state.continuation = nil
            state.stream = nil
            state.handler = nil
            state.isCallbackRegistered = false
            state.lastFrameWasEmpty = true
            return removed
        }
        guard let removed else { return }

        // The frame callback no longer delivers anything once the state above is cleared,
        // so this zero-contact frame is guaranteed to be the last one consumers see.
        removed.handler?([])
        removed.continuation?.yield([])
        removed.continuation?.finish()

        guard let MTUnregisterContactFrameCallback else {
            log.warn("Failed to load MTUnregisterContactFrameCallback")
            return
        }

        // The framework matches callbacks by function-pointer, so we have to pass the
        // original back. nil leaves it registered and firing into freed memory.
        let callback = unsafeBitCast(contactFrameCallback, to: MTContactCallbackFunction.self)
        MTUnregisterContactFrameCallback(deviceRef, callback)
        log.debug("Unregistered contact frame callback")
    }

    // MARK: - Haptics

    /// The haptic actuator for this device, if available
    public var actuator: SubsurfaceActuator? {
        guard let MTDeviceGetMTActuator else {
            log.warn("Failed to load MTDeviceGetMTActuator")
            return nil
        }

        guard let actuatorRef = MTDeviceGetMTActuator(deviceRef) else {
            return nil
        }

        return SubsurfaceActuator(actuatorRef: actuatorRef)
    }
}

extension SubsurfaceDevice: CustomStringConvertible {
    public var description: String {
        "MultitouchDevice(isRunning: \(isRunning), familyID: \(familyID ?? -1), version: \(version ?? -1))"
    }
}

// MARK: - C Frame Callback

let contactFrameCallback: MTFrameCallbackFunctionWithRefcon = { _, dataPtr, numTouches, _, _, refcon in
    let device = Unmanaged<SubsurfaceDevice>.fromOpaque(refcon).takeUnretainedValue()

    let touches = UnsafeBufferPointer(
        start: dataPtr.assumingMemoryBound(to: MTContact.self),
        count: Int(numTouches)
    )
    let touchesCopy = Array(touches)

    let layoutBecameUnrecognized = device.contactState.withLock { state -> Bool in
        if touchesCopy.isEmpty, state.lastFrameWasEmpty { return false }
        state.lastFrameWasEmpty = touchesCopy.isEmpty

        var layoutBecameUnrecognized = false
        if state.isLayoutRecognized, !touchesCopy.allSatisfy(\.hasPlausibleLayout) {
            state.isLayoutRecognized = false
            layoutBecameUnrecognized = true
        }

        state.handler?(touchesCopy)
        _ = state.continuation?.yield(touchesCopy)
        return layoutBecameUnrecognized
    }

    if layoutBecameUnrecognized {
        device.log.error("Contact records from \(device.name) don't match MTContact's layout")
    }
}

// MARK: - C Path Callback

let pathEventCallback: MTPathCallbackFunctionWithRefcon = { _, pathID, stage, touchPtr, refcon in
    let device = Unmanaged<SubsurfaceDevice>.fromOpaque(refcon).takeUnretainedValue()
    let contact = touchPtr.assumingMemoryBound(to: MTContact.self).pointee
    let event = MTPathEvent(
        pathID: Int(pathID),
        stage: MTContactState(rawValue: stage) ?? .outOfRange,
        contact: contact
    )
    device.pathState.withLock { state in
        _ = state.continuation?.yield(event)
    }
}
