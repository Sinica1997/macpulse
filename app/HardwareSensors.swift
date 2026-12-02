// Read-only hardware metrics for MacPulse.
// Adapted from elpofigisto/pulse-sensors, commit eabc53670e473ff8aa7ec1ffa8d71d9165046af3.
// Copyright (c) 2026 Poteam Lab Ltd. SMC key tables: Copyright (c) 2019 Serhiy Mytrovtsiy.
// MIT licenses are reproduced in THIRD_PARTY_NOTICES.txt at the repository root and shipped with the App.
// IOHID temperature symbols are private APIs, resolved dynamically; unavailable readings are omitted.
import Foundation
import IOKit
import IOKit.ps

struct SensorsReading: Equatable {
    struct Temperature: Equatable {
        let key: String
        let celsius: Double
    }

    struct Fan: Equatable {
        let index: Int
        let rpm: Double
        let minRpm: Double?
        let maxRpm: Double?
    }

    var temperatures: [Temperature] = []
    var fans: [Fan] = []

    /// Only finite, plausible numbers. JSON can't carry NaN or ∞ (the encoder
    /// throws, and one bad fan float would lose the whole reply), and a fan
    /// slot the SMC answers with garbage is better left out than drawn.
    /// Applied where a reading is made (`DirectSensorsReader`) and again where
    /// it is received.
    func sanitized() -> SensorsReading {
        // No Mac fan comes near 20,000 rpm: above that the slot decoded
        // garbage (and the helper's `Int(rpm)` would trap on a huge one).
        func plausible(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value >= 0, value < 20_000 else { return nil }
            return value
        }
        return SensorsReading(
            temperatures: temperatures.filter { $0.celsius.isFinite && $0.celsius > -50 && $0.celsius < 200 },
            fans: fans.compactMap { fan in
                plausible(fan.rpm).map {
                    Fan(index: fan.index, rpm: $0, minRpm: plausible(fan.minRpm), maxRpm: plausible(fan.maxRpm))
                }
            }
        )
    }
}


/// Reads temperatures (°C) and fan RPM from the SMC (`AppleSMC`) via IOKit.
///
/// Used by the Pulse Sensors helper and the Setapp build (`DirectSensorsReader`
/// in `SensorsDirect/`), not by the App Store build: the App Sandbox has no
/// rule for `AppleSMCClient`, so there `IOServiceOpen` fails with
/// `kIOReturnNotPermitted` (verified on 3.0 (122): "deny iokit-open-user-client
/// AppleSMCClient"). The Setapp build is sandboxed too and opens it through
/// the `AppleSMCClient` user-client exception in its entitlements.
///
/// On Apple Silicon this is the source for **fans** and for the CPU and GPU
/// core temperatures (`readCoreTemperatures`, keys per chip from
/// `SMCCoreKeys`, since they are renamed with every generation);
/// `HIDTemperatures` gives the SSD and battery. The temperature candidates
/// below are the Intel fallback. The set of available keys varies wildly, so
/// we probe and return only what reads back — empty arrays when nothing is
/// available. We never fabricate zeros.
///
/// Returns `SensorsReading` values with stable English keys; Pulse localizes
/// them (`SensorsSource.metrics(from:)`), since the helper has no strings.
final class SensorsMonitor {
    private var connection: io_connect_t = 0
    private var lastOpenAttempt: Date?
    /// A transient `IOServiceOpen` failure (e.g. brief SMC contention at boot)
    /// shouldn't permanently disable sensors for the whole app session — retry
    /// occasionally instead of giving up forever after the first failure.
    private let reopenCooldown: TimeInterval = 30
    /// Set once the sandbox refuses the SMC. That answer is final for the
    /// process; retrying every cooldown only logged the same violation.
    private var sandboxDenied = false
    /// `kIOReturnNotPermitted` — a function-like macro Swift doesn't import.
    private static let notPermitted = IOReturn(bitPattern: 0xE00002E2)

    func read() -> SensorsReading {
        SensorsReading(temperatures: readTemperatures(), fans: readFans())
    }

    deinit {
        if connection != 0 {
            IOServiceClose(connection)
        }
    }

    // MARK: - Connection

    private func openIfNeeded() -> Bool {
        if connection != 0 { return true }
        if sandboxDenied { return false }
        if let lastOpenAttempt, Date().timeIntervalSince(lastOpenAttempt) < reopenCooldown {
            return false   // don't hammer a closed/blocked SMC every poll
        }
        lastOpenAttempt = Date()

        // AppleSMC's struct method takes exactly 80 bytes. Swift packed this
        // struct into 76 before `SMCKeyInfoData` got its explicit pad, and
        // every read (fans included) failed without a word.
        guard MemoryLayout<SMCKeyData>.size == 80 else {
            assertionFailure("SMCKeyData is \(MemoryLayout<SMCKeyData>.size) bytes, AppleSMC expects 80")
            sandboxDenied = true
            return false
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else {
            return false
        }
        defer { IOObjectRelease(service) }

        let result = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard result == kIOReturnSuccess else {
            connection = 0
            if result == Self.notPermitted { sandboxDenied = true }
            return false
        }
        return true
    }

    // MARK: - Temperatures

    // (SMC key, stable sensor key). Mix of Intel and older Apple Silicon
    // candidates; unavailable keys are skipped silently. The sensor key is
    // English and never shown as is — see `SensorsReading`.
    private static let temperatureCandidates: [(String, String)] = [
        ("TC0P", "CPU"),
        ("TC0D", "CPU Die"),
        ("TC0E", "CPU"),
        ("Tp09", "CPU"),       // Apple Silicon P-core (varies)
        ("Tp0T", "CPU"),
        ("TG0P", "GPU"),
        ("TG0D", "GPU"),
        ("Tg05", "GPU"),       // Apple Silicon GPU (varies)
        ("TM0P", "Memory"),
        ("TA0P", "Ambient"),
        ("TB0T", "Battery"),
        ("Ts0P", "Enclosure"),
    ]

    func readTemperatures() -> [SensorsReading.Temperature] {
        guard openIfNeeded() else { return [] }
        var seenKeys = Set<String>()
        var temps: [SensorsReading.Temperature] = []
        for (smcKey, key) in Self.temperatureCandidates {
            guard let celsius = readTemperatureKey(smcKey), celsius > 0, celsius < 130 else { continue }
            // Avoid duplicates from multiple matching SMC keys.
            guard !seenKeys.contains(key) else { continue }
            seenKeys.insert(key)
            temps.append(SensorsReading.Temperature(key: key, celsius: celsius))
        }
        return temps
    }

    private func readTemperatureKey(_ key: String) -> Double? {
        guard let val = readKey(key) else { return nil }
        return decodeNumber(val)
    }

    // MARK: - Apple silicon cores

    /// One SMC key with its size and type, read once at discovery so each
    /// poll costs one call per key instead of two.
    private struct CachedKey {
        let code: UInt32
        let size: UInt32
        let type: String
    }

    /// The SMC keys behind the CPU and GPU readings on Apple silicon. `nil`
    /// until the first read resolves them; empty arrays on a Mac where none
    /// answer (then the HID reading stands).
    private var coreKeys: (cpu: [CachedKey], gpu: [CachedKey])?

    /// Mean °C of the CPU core sensors and of the GPU's, from the SMC. `nil`
    /// for a group with no sensor answering in range.
    ///
    /// The same "average CPU / GPU" Stats and iStat Menus show. The HID
    /// `PMU tdie` spots `HIDTemperatures` averages lag well under them — M2,
    /// 05.11.2026, after 18 s on all cores: die mean 49°, core mean 58°.
    ///
    /// Which keys: `SMCCoreKeys`, the exact per-chip set for M1 … M6 and the
    /// A18 Pro, with the family-prefix rule for a chip newer than the table.
    func readCoreTemperatures() -> (cpu: Double?, gpu: Double?) {
        #if arch(arm64)
        guard openIfNeeded() else { return (nil, nil) }
        if coreKeys == nil { coreKeys = resolveCoreKeys(for: SMCCoreKeys.current) }
        guard let keys = coreKeys else { return (nil, nil) }
        return (meanReading(keys.cpu), meanReading(keys.gpu))
        #else
        // Intel's SMC has its own names (`TC0P`…, `readTemperatures`), and a
        // lowercase `Tp` there is not a core.
        return (nil, nil)
        #endif
    }

    /// The table's keys that exist on this Mac, once per process. A group the
    /// table leaves empty — an unknown chip, or a variant none of its keys
    /// answer on — is found by the prefix walk instead, so a new Mac still
    /// gets a CPU reading the day it ships.
    private func resolveCoreKeys(for chip: SMCCoreKeys.Chip?) -> (cpu: [CachedKey], gpu: [CachedKey]) {
        let table = chip.flatMap(SMCCoreKeys.keys(for:))
        var cpu = table.map { cachedKeys($0.cpu) } ?? []
        var gpu = table.map { cachedKeys($0.gpu) } ?? []

        if cpu.isEmpty || gpu.isEmpty {
            let walked = walkCoreKeys()
            if cpu.isEmpty { cpu = walked.cpu }
            if gpu.isEmpty { gpu = walked.gpu }
        }
        return (cpu, gpu)
    }

    /// The named keys that exist here as temperatures. One info call each.
    private func cachedKeys(_ names: [String]) -> [CachedKey] {
        names.compactMap { name in
            let code = Self.fourCharCode(name)
            guard let info = keyInfo(code), Self.isTemperatureType(info.type) else { return nil }
            return CachedKey(code: code, size: info.size, type: info.type)
        }
    }

    /// One pass over every key (~1,800 on M2) for the two families' prefixes.
    /// Only for a chip the table can't name.
    private func walkCoreKeys() -> (cpu: [CachedKey], gpu: [CachedKey]) {
        var cpu: [CachedKey] = []
        var gpu: [CachedKey] = []
        guard let total = readKey("#KEY").flatMap(decodeNumber), total > 0 else { return ([], []) }
        for index in 0..<UInt32(min(total, 10_000)) {
            guard let code = keyCode(at: index) else { continue }
            guard let group = SMCCoreKeys.group(forKey: Self.typeString(code)),
                  let info = keyInfo(code), Self.isTemperatureType(info.type) else { continue }
            let key = CachedKey(code: code, size: info.size, type: info.type)
            switch group {
            case .cpu: cpu.append(key)
            case .gpu: gpu.append(key)
            }
        }
        return (cpu, gpu)
    }

    private static func isTemperatureType(_ type: String) -> Bool {
        type == "flt " || type == "sp78"
    }

    private func meanReading(_ keys: [CachedKey]) -> Double? {
        let values = keys.compactMap(readCached).filter(SMCCoreKeys.isPlausible)
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    private func keyCode(at index: UInt32) -> UInt32? {
        var input = SMCKeyData()
        input.data8 = UInt8(Self.kSMCGetKeyFromIndex)
        input.data32 = index
        var output = SMCKeyData()
        guard call(input: &input, output: &output) == kIOReturnSuccess, output.result == 0 else { return nil }
        return output.key
    }

    private func keyInfo(_ code: UInt32) -> (size: UInt32, type: String)? {
        var input = SMCKeyData()
        input.key = code
        input.data8 = UInt8(Self.kSMCGetKeyInfo)
        var output = SMCKeyData()
        guard call(input: &input, output: &output) == kIOReturnSuccess, output.result == 0,
              output.keyInfo.dataSize > 0, output.keyInfo.dataSize <= 32 else { return nil }
        return (output.keyInfo.dataSize, Self.typeString(output.keyInfo.dataType))
    }

    private func readCached(_ key: CachedKey) -> Double? {
        var input = SMCKeyData()
        input.key = key.code
        input.keyInfo.dataSize = key.size
        input.data8 = UInt8(Self.kSMCReadKey)
        var output = SMCKeyData()
        guard call(input: &input, output: &output) == kIOReturnSuccess, output.result == 0 else { return nil }
        return decodeNumber(KeyValue(dataType: key.type,
                                     bytes: Self.bytesArray(output.bytes, count: Int(key.size))))
    }

    // MARK: - Power

    /// Power keys resolved once per process; a key this Mac doesn't answer is
    /// simply absent from the map.
    private var powerKeys: [String: CachedKey]?

    /// Whole-machine power in watts (`PSTR`, "system total"): what the Mac
    /// draws from the adapter and battery together, read live by the SMC.
    /// 0.8–30 W on an M1 Pro, 19.11.2026. `nil` where the key is missing.
    func readSystemPower() -> Double? {
        readPowerKey("PSTR") { $0 >= 0 && $0 < 2_000 }
    }

    /// The DC input from the power adapter, live: watts (`PDTR`), volts
    /// (`VD0R`) and amps (`ID0R`). The battery registry's `PowerTelemetryData`
    /// carries the same figures but refreshes only every half minute or so.
    func readAdapterInput() -> (power: Double?, voltage: Double?, current: Double?) {
        (readPowerKey("PDTR") { $0 >= 0 && $0 < 1_000 },
         readPowerKey("VD0R") { $0 >= 0 && $0 < 60 },
         readPowerKey("ID0R") { $0 >= 0 && $0 < 20 })
    }

    private func readPowerKey(_ name: String, plausible: (Double) -> Bool) -> Double? {
        guard openIfNeeded() else { return nil }
        if powerKeys == nil {
            var keys: [String: CachedKey] = [:]
            for key in ["PSTR", "PDTR", "VD0R", "ID0R"] {
                let code = Self.fourCharCode(key)
                if let info = keyInfo(code) { keys[key] = CachedKey(code: code, size: info.size, type: info.type) }
            }
            powerKeys = keys
        }
        guard let key = powerKeys?[name], let value = readCached(key), value.isFinite, plausible(value) else { return nil }
        return value
    }

    // MARK: - Fans

    func readFans() -> [SensorsReading.Fan] {
        guard openIfNeeded() else { return [] }
        guard let fnum = readKey("FNum"), let count = decodeNumber(fnum), count > 0 else {
            return []
        }
        var fans: [SensorsReading.Fan] = []
        for i in 0..<Int(min(count, 16)) {
            guard let actual = readKey("F\(i)Ac"), let rpm = decodeNumber(actual) else { continue }
            let minRpm = readKey("F\(i)Mn").flatMap(decodeNumber)
            let maxRpm = readKey("F\(i)Mx").flatMap(decodeNumber)
            fans.append(SensorsReading.Fan(
                index: i,
                rpm: rpm,
                minRpm: minRpm,
                maxRpm: maxRpm
            ))
        }
        return fans
    }

    // MARK: - SMC protocol

    private struct KeyValue {
        let dataType: String
        let bytes: [UInt8]
    }

    /// Reads a raw SMC key: first fetches its type/size, then its bytes.
    private func readKey(_ key: String) -> KeyValue? {
        let keyCode = Self.fourCharCode(key)

        // 1. Key info (size + type)
        var input = SMCKeyData()
        input.key = keyCode
        input.data8 = UInt8(Self.kSMCGetKeyInfo)
        var output = SMCKeyData()
        guard call(input: &input, output: &output) == kIOReturnSuccess, output.result == 0 else {
            return nil
        }
        let dataSize = output.keyInfo.dataSize
        let typeCode = output.keyInfo.dataType
        guard dataSize > 0, dataSize <= 32 else { return nil }

        // 2. Read value
        var readInput = SMCKeyData()
        readInput.key = keyCode
        readInput.keyInfo.dataSize = dataSize
        readInput.data8 = UInt8(Self.kSMCReadKey)
        var readOutput = SMCKeyData()
        guard call(input: &readInput, output: &readOutput) == kIOReturnSuccess, readOutput.result == 0 else {
            return nil
        }

        let bytes = Self.bytesArray(readOutput.bytes, count: Int(dataSize))
        return KeyValue(dataType: Self.typeString(typeCode), bytes: bytes)
    }

    private func call(input: inout SMCKeyData, output: inout SMCKeyData) -> kern_return_t {
        let inputSize = MemoryLayout<SMCKeyData>.stride
        var outputSize = MemoryLayout<SMCKeyData>.stride
        return IOConnectCallStructMethod(
            connection,
            UInt32(Self.kSMCHandleYPCEvent),
            &input, inputSize,
            &output, &outputSize
        )
    }

    /// Decodes the common SMC numeric types into a Double.
    private func decodeNumber(_ kv: KeyValue) -> Double? {
        let b = kv.bytes
        switch kv.dataType {
        case "sp78" where b.count >= 2:
            // Signed fixed-point: high byte integer, low byte /256.
            let raw = Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))
            return Double(raw) / 256.0
        case "fpe2" where b.count >= 2:
            // Unsigned fixed-point used for fan RPM: value / 4.
            let raw = UInt16(b[0]) << 8 | UInt16(b[1])
            return Double(raw) / 4.0
        case "flt " where b.count >= 4:
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            return Double(Float(bitPattern: bits))
        case "ui8 " where b.count >= 1:
            return Double(b[0])
        case "ui16" where b.count >= 2:
            return Double(UInt16(b[0]) << 8 | UInt16(b[1]))
        case "ui32" where b.count >= 4:
            return Double(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
        default:
            return nil
        }
    }

    // MARK: - Helpers

    private static let kSMCHandleYPCEvent = 2
    private static let kSMCReadKey = 5
    private static let kSMCGetKeyFromIndex = 8
    private static let kSMCGetKeyInfo = 9

    static func fourCharCode(_ str: String) -> UInt32 {
        var result: UInt32 = 0
        for byte in str.utf8.prefix(4) {
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private static func typeString(_ code: UInt32) -> String {
        let bytes = [
            UInt8((code >> 24) & 0xff),
            UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff),
            UInt8(code & 0xff),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }

    private static func bytesArray(_ tuple: SMCBytes, count: Int) -> [UInt8] {
        var arr = [UInt8](repeating: 0, count: 32)
        withUnsafeBytes(of: tuple) { raw in
            for i in 0..<min(32, count) { arr[i] = raw[i] }
        }
        return Array(arr.prefix(count))
    }
}

// MARK: - SMC C structures

/// 32-byte buffer the SMC returns key data in.
typealias SMCBytes = (
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
)

struct SMCVersion {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

struct SMCPLimitData {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}

struct SMCKeyInfoData {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
    /// C pads this struct to 12 bytes; Swift lays the next field out right
    /// after the 9 bytes of *size*, not the stride. Without the explicit pad
    /// every field after `keyInfo` sat 3 bytes early, `SMCKeyData` was 76
    /// bytes instead of the kernel's 80, and every read failed.
    var padding: (UInt8, UInt8, UInt8) = (0, 0, 0)
}

struct SMCKeyData {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var pLimitData = SMCPLimitData()
    var keyInfo = SMCKeyInfoData()
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = (
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0
    )
}


/// Reads temperatures from the IOHID event system — the source that works on
/// every Apple Silicon generation. The SMC's temperature keys are renamed with
/// each chip (M1 `Tp01`, M3 `Tf04`…), while the HID services keep the same
/// names: `PMU tdie<n>` (spots on the SoC die), `NAND CH0 temp` (SSD),
/// `gas gauge battery`, and on the M1 family `pACC`/`eACC`/`GPU MTR Temp
/// Sensor<n>` (the clusters). Intel Macs expose none of these; there the SMC
/// candidates in `SensorsMonitor` take over.
///
/// **Private API** (`IOHIDEventSystemClient…`, `IOHIDServiceClientCopyEvent`,
/// `IOHIDEventGetFloatValue` are exported by IOKit but absent from the SDK
/// headers). That is why this file lives in `SensorsDirect/`, compiled into
/// the Setapp build and the Pulse Sensors helper only — never into the App
/// Store target (guideline 2.5.1). Unlike the SMC it works inside the App
/// Sandbox (verified macOS 27, M3 Pro: 45 readable services).
///
/// Symbols are resolved with `dlsym` into `@convention(c)` types so the C
/// calling convention is exact; a missing symbol makes `read()` return `[]`.
///
/// Not thread-safe: callers serialize (the engine's `sensorsInflight` flag,
/// the helper's serial queue).
final class HIDTemperatures {
    private typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatchingFn = @convention(c) (CFTypeRef, CFDictionary) -> Int32
    private typealias CopyServicesFn = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias GetFloatFn = @convention(c) (CFTypeRef, Int32) -> Double

    private struct Functions {
        let copyServices: CopyServicesFn
        let copyProperty: CopyPropertyFn
        let copyEvent: CopyEventFn
        let getFloat: GetFloatFn
    }

    /// `kIOHIDEventTypeTemperature`, and its level field (`type << 16`).
    private static let temperatureEvent: Int64 = 15
    private static let temperatureField = Int32(15 << 16)
    /// The vendor page/usage the temperature services publish under.
    private static let usagePage = 0xff00
    private static let usage = 5

    private var functions: Functions?
    private var client: CFTypeRef?
    private var didSetUp = false

    /// Which spot a service is, from its name. `nil` for the ones nobody
    /// reads: `PMU tdev` (board-side), `PMU tcal` (calibration), `PMU2 …`
    /// (the second PMU's copies) and the rest have no name a user would
    /// recognise.
    private enum Spot {
        case die, cpuCluster, gpuCluster, ssd, battery

        init?(name: String) {
            if name.hasPrefix("PMU tdie") {
                self = .die
            } else if name.hasPrefix("pACC MTR Temp") || name.hasPrefix("eACC MTR Temp") {
                self = .cpuCluster
            } else if name.hasPrefix("GPU MTR Temp") {
                self = .gpuCluster
            } else if name.hasPrefix("NAND") {
                self = .ssd
            } else if name.hasPrefix("gas gauge battery") {
                self = .battery
            } else {
                return nil
            }
        }

        var isCoreReading: Bool { self == .die || self == .cpuCluster || self == .gpuCluster }
    }

    /// - Parameter coreReadings: `false` when the caller already has the CPU
    ///   and GPU from the SMC. Each event costs ~1 ms, so only the services a
    ///   reading uses are asked: M2, 05.11.2026, a read went from ~56 ms to
    ///   ~12 ms with the die spots and ~3 ms without them.
    func read(coreReadings: Bool = true) -> [SensorsReading.Temperature] {
        setUpIfNeeded()
        guard let functions, let client,
              let services = functions.copyServices(client)?.takeRetainedValue() as? [CFTypeRef]
        else { return [] }

        var dies: [Double] = []
        var cpuClusters: [Double] = []
        var gpuClusters: [Double] = []
        var ssd: [Double] = []
        var battery: [Double] = []
        for service in services {
            // The name first: it is cheap, and the event is not.
            guard let name = functions.copyProperty(service, "Product" as CFString)?
                    .takeRetainedValue() as? String,
                  let spot = Spot(name: name),
                  coreReadings || !spot.isCoreReading,
                  let event = functions.copyEvent(service, Self.temperatureEvent, 0, 0)?
                    .takeRetainedValue()
            else { continue }
            let celsius = functions.getFloat(event, Self.temperatureField)
            // A sensor that isn't wired reads 0 or garbage; never pass it on.
            guard celsius > 1, celsius < 130 else { continue }

            switch spot {
            case .die: dies.append(celsius)
            case .cpuCluster: cpuClusters.append(celsius)
            case .gpuCluster: gpuClusters.append(celsius)
            case .ssd: ssd.append(celsius)
            case .battery: battery.append(celsius)
            }
        }

        var temps: [SensorsReading.Temperature] = []
        // The M1 family publishes its CPU clusters (`pACC`/`eACC MTR`) and GPU
        // (`GPU MTR`) here — the readings Stats and macmon take over HID.
        // Later chips publish only the die spots, and their mean stands in:
        // what "CPU temperature" means on a chip whose CPU and GPU share one
        // die. It lags the cores under load (see `SMCCoreKeys`), which is why
        // the SMC's cores replace it wherever the SMC answers. A mean, not the
        // hottest spot: that one jumps several degrees between reads.
        if let cpu = Self.mean(cpuClusters) ?? Self.mean(dies) { temps.append(.init(key: "CPU", celsius: cpu)) }
        if let gpu = Self.mean(gpuClusters) { temps.append(.init(key: "GPU", celsius: gpu)) }
        if let drive = ssd.max() { temps.append(.init(key: "SSD", celsius: drive)) }
        if let cells = Self.mean(battery) { temps.append(.init(key: "Battery", celsius: cells)) }
        return temps
    }

    private static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    // MARK: - Setup

    private func setUpIfNeeded() {
        guard !didSetUp else { return }
        didSetUp = true

        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create: CreateFn = Self.symbol(handle, "IOHIDEventSystemClientCreate"),
              let setMatching: SetMatchingFn = Self.symbol(handle, "IOHIDEventSystemClientSetMatching"),
              let copyServices: CopyServicesFn = Self.symbol(handle, "IOHIDEventSystemClientCopyServices"),
              let copyProperty: CopyPropertyFn = Self.symbol(handle, "IOHIDServiceClientCopyProperty"),
              let copyEvent: CopyEventFn = Self.symbol(handle, "IOHIDServiceClientCopyEvent"),
              let getFloat: GetFloatFn = Self.symbol(handle, "IOHIDEventGetFloatValue"),
              let client = create(kCFAllocatorDefault)?.takeRetainedValue()
        else {
            return
        }

        let matching = ["PrimaryUsagePage": Self.usagePage, "PrimaryUsage": Self.usage] as CFDictionary
        _ = setMatching(client, matching)

        self.client = client
        self.functions = Functions(copyServices: copyServices, copyProperty: copyProperty,
                                   copyEvent: copyEvent, getFloat: getFloat)
    }

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String) -> T? {
        guard let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}


/// Which SMC keys are the CPU and GPU core sensors on each Apple silicon chip.
///
/// Apple renames these with every generation: M2's P-cores are `Tp01`, `Tp05`…,
/// M3's are `Tf04`, `Tf09`…, M5's start at `Tp00`. Worse, a family prefix holds
/// more than cores — on M2 every core key sits in a triplet whose first member
/// reads a few degrees under the core (`Tp00`/`Tp01`/`Tp02`) — so "every `Tp`
/// key" is an approximation, not the reading. The table below is the exact
/// per-generation set, taken from Stats (github.com/exelban/stats,
/// `Modules/Sensors/values.swift`, MIT) through pulse-sensors
/// `Sensors/SMCCoreKeys.swift` at eabc53670e473ff8aa7ec1ffa8d71d9165046af3.
/// That upstream file is included here as the `SMCCoreKeys` enum. The notices
/// are in THIRD_PARTY_NOTICES.txt at the repository root and copied into every
/// bundle that compiles this file. The lists are checked by upstream users
/// on every chip and are what iStat-style "average CPU" readings mean. Measured
/// here on M2, 05.11.2026: table mean 57.5°, every-prefix mean 56.1°, HID die
/// mean 49.4° after 18 s on all cores.
///
/// A key a variant lacks simply doesn't answer (an M3 Pro has no `Tf4E`), so one
/// list serves a generation. The one split Stats makes within a generation is
/// kept: M4's GPU keys differ between the base chip and Pro/Max.
///
/// A chip this table doesn't know (a generation newer than it, or a brand
/// string that doesn't parse) falls back to `group(forKey:)`, the family-prefix
/// rule — close, as measured above, and better than nothing on launch day.
///
/// Pure data, Foundation only: compiled into the helper, the Setapp build and
/// the tests, never into the App Store target (which has no SMC to ask).
enum SMCCoreKeys {

    // MARK: Chip

    struct Chip: Equatable {
        enum Family: Equatable {
            /// M1, M2, … by generation number.
            case m(Int)
            /// The A18 Pro in the MacBook (2026).
            case a18Pro
        }

        enum Tier: Equatable { case base, pro, max, ultra }

        let family: Family
        let tier: Tier
    }

    /// Parses `machdep.cpu.brand_string`: "Apple M2", "Apple M3 Pro",
    /// "Apple M4 Max", "Apple M2 Ultra", "Apple M2 (Virtual)", "Apple A18 Pro".
    /// `nil` for Intel and for anything unrecognised.
    static func chip(fromBrand brand: String) -> Chip? {
        let words = brand.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        guard words.first == "apple" else { return nil }

        let tier: Chip.Tier
        if words.contains("ultra") {
            tier = .ultra
        } else if words.contains("max") {
            tier = .max
        } else if words.contains("pro") {
            tier = .pro
        } else {
            tier = .base
        }

        if words.contains("a18"), tier == .pro {
            return Chip(family: .a18Pro, tier: .pro)
        }
        for word in words where word.count >= 2 && word.hasPrefix("m") {
            if let generation = Int(word.dropFirst()), generation > 0 {
                return Chip(family: .m(generation), tier: tier)
            }
        }
        return nil
    }

    /// This Mac's chip, or `nil` on Intel / an unknown name.
    static var current: Chip? {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return nil }
        return chip(fromBrand: String(cString: bytes))
    }

    // MARK: Table

    struct Keys: Equatable {
        let cpu: [String]
        let gpu: [String]
    }

    /// The exact core keys for a known chip, `nil` for one newer than the table.
    static func keys(for chip: Chip) -> Keys? {
        switch chip.family {
        case .m(1):
            return Keys(
                // E-cores Tp09 Tp0T, P-cores Tp01…Tp0b.
                cpu: ["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"],
                gpu: ["Tg05", "Tg0D", "Tg0L", "Tg0T"]
            )
        case .m(2):
            return Keys(
                // E-cores Tp1h Tp1t Tp1p Tp1l (Pro/Max), P-cores Tp01…Tp0j.
                cpu: ["Tp1h", "Tp1t", "Tp1p", "Tp1l",
                      "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"],
                gpu: ["Tg0f", "Tg0j"]
            )
        case .m(3):
            return Keys(
                // E-cores Te…, P-cores Tf0…/Tf4…; the GPU moved to Tf1…/Tf2….
                cpu: ["Te05", "Te0L", "Te0P", "Te0S",
                      "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
                      "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"],
                gpu: ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"]
            )
        case .m(4):
            let tierGPU = chip.tier == .base ? ["Tg0G", "Tg0H"] : ["Tg1U", "Tg1k"]
            return Keys(
                cpu: ["Te05", "Te0S", "Te09", "Te0H",
                      "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"],
                gpu: tierGPU + ["Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]
            )
        case .m(5):
            return Keys(
                // "Super" cores Tp00…Tp0K, performance cores Tp0O…Tp0y.
                cpu: ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K",
                      "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d",
                      "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"],
                gpu: ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"]
            )
        case .m(6):
            return Keys(
                cpu: ["Tp0j", "Tp0g", "Tp09", "Tp07",
                      "Tp0m", "Tp0L", "Tp0I", "Tp0d", "Tp0E", "Tp0G", "Tp0b", "Tp05",
                      "Te07", "Te08", "Te09", "Te0c", "Te0h", "Te0i"],
                gpu: ["Tg1e", "Tg0d", "Tg0c", "Tg0b", "Tg1c", "Tg1d",
                      "Tg07", "Tg1f", "Tg09", "Tg0a", "Tg1g", "Tg1h"]
            )
        case .a18Pro:
            return Keys(
                cpu: ["Te05", "Te0S", "Tp05", "Tp0D"],
                gpu: ["Tg05", "Tg0D", "Tg0L", "Tg0e"]
            )
        case .m:
            return nil
        }
    }

    // MARK: Fallback

    enum Group: Equatable { case cpu, gpu }

    /// The family-prefix rule for a chip the table doesn't know: CPU `Tp…`
    /// (P-cores) and `Te…` (E-cores), GPU `Tg…`, and M3's `Tf0…`/`Tf4…` CPU,
    /// `Tf1…`/`Tf2…` GPU. Over-inclusive by design (see the type comment).
    static func group(forKey key: String) -> Group? {
        if key.hasPrefix("Tp") || key.hasPrefix("Te") || key.hasPrefix("Tf0") || key.hasPrefix("Tf4") { return .cpu }
        if key.hasPrefix("Tg") || key.hasPrefix("Tf1") || key.hasPrefix("Tf2") { return .gpu }
        return nil
    }

    /// A reading a core sensor can actually give. A power-gated cluster reads
    /// 0, and Stats saw M2 keys drop to single digits; both are left out of the
    /// mean rather than dragging it down.
    static func isPlausible(_ celsius: Double) -> Bool {
        celsius >= 10 && celsius < 130
    }
}


/// Reads the sensors in-process. Apple Silicon: CPU and GPU from the SMC's
/// core sensors, SSD and battery from IOHID, the HID die mean as the CPU
/// fallback where the SMC can't be opened (the sandboxed Setapp build). Intel:
/// the SMC candidates. Fans from the SMC everywhere.
///
/// Compiled into the Setapp build (which reads its own sensors) and the Pulse
/// Sensors helper (which reads them for the App Store build). Never into the
/// App Store target — `HIDTemperatures` is private API.
///
/// Not thread-safe: callers serialize (hence `@unchecked Sendable` — it is
/// handed to one serial queue, never shared between two).
final class DirectSensorsReader: @unchecked Sendable {
    private let hid = HIDTemperatures()
    private let smc = SensorsMonitor()

    func read() -> SensorsReading {
        // The cores themselves, where the SMC answers: the HID die spots lag
        // the cores' mean by ~8° under load (M2), so a "CPU" from them
        // disagreed with every other monitor on the Mac. The SMC wins for the
        // GPU too, where HID has one (the M1 family's `GPU MTR`). With both
        // from the SMC, HID is asked for the SSD and battery alone.
        let cores = smc.readCoreTemperatures()
        var temperatures = hid.read(coreReadings: cores.cpu == nil || cores.gpu == nil)
        Self.place(cores, into: &temperatures)

        if temperatures.isEmpty {
            temperatures = smc.readTemperatures()
        }
        return SensorsReading(temperatures: temperatures, fans: smc.readFans()).sanitized()
    }

    /// Whole-machine watts from the SMC; see `SensorsMonitor.readSystemPower`.
    func readSystemPower() -> Double? { smc.readSystemPower() }

    /// Live adapter input from the SMC; see `SensorsMonitor.readAdapterInput`.
    func readAdapterInput() -> (power: Double?, voltage: Double?, current: Double?) { smc.readAdapterInput() }

    /// CPU first, GPU second, then whatever HID gave (SSD, battery). A core
    /// reading replaces HID's for its key; a missing one leaves HID's alone.
    static func place(_ cores: (cpu: Double?, gpu: Double?),
                      into temperatures: inout [SensorsReading.Temperature]) {
        func reading(_ key: String, _ core: Double?) -> SensorsReading.Temperature? {
            core.map { .init(key: key, celsius: $0) } ?? temperatures.first { $0.key == key }
        }
        let cpu = reading("CPU", cores.cpu)
        let gpu = reading("GPU", cores.gpu)
        temperatures = [cpu, gpu].compactMap { $0 }
            + temperatures.filter { $0.key != "CPU" && $0.key != "GPU" }
    }
}

/// Kept separate from registry access so capacity units and unknown values can be tested.
enum BatteryMetrics {
    static func number(_ values: [String: Any], _ key: String) -> Double? {
        guard let n = values[key] as? NSNumber else { return nil }
        let value = n.doubleValue
        return value.isFinite ? value : nil
    }

    static func reading(registry: [String: Any], source: [String: Any]?) -> [String: Any] {
        var result: [String: Any] = ["present": true]
        let data = registry["BatteryData"] as? [String: Any] ?? [:]
        let power = source ?? [:]
        let current = number(power, kIOPSCurrentCapacityKey) ?? number(registry, "CurrentCapacity")
        let maximum = number(power, kIOPSMaxCapacityKey) ?? number(registry, "MaxCapacity")
        if let current, let maximum, maximum > 0, current >= 0, current <= maximum * 1.1 {
            result["percentage"] = min(100, current / maximum * 100)
        }
        // MaxCapacity is a percentage on Apple Silicon; the raw/nominal fields are mAh.
        // Newer macOS releases only publish the raw fields inside BatteryData, so look there too.
        // Health prefers NominalChargeCapacity (closest to System Settings' figure), then the raw maximum.
        let rawMax = number(registry, "NominalChargeCapacity") ?? number(data, "NominalChargeCapacity")
            ?? number(registry, "AppleRawMaxCapacity") ?? number(data, "AppleRawMaxCapacity") ?? number(data, "FullChargeCapacity")
        let fullCapacity = rawMax ?? number(registry, "MaxCapacity").flatMap { $0 > 100 ? $0 : nil }
        let design = number(registry, "DesignCapacity") ?? number(data, "DesignCapacity")
        if let fullCapacity, fullCapacity > 0 { result["max_capacity"] = fullCapacity }
        if let design, design > 0 { result["design_capacity"] = design }
        if let rawCurrent = number(registry, "AppleRawCurrentCapacity") ?? number(data, "AppleRawCurrentCapacity"), rawCurrent >= 0 {
            result["current_capacity"] = rawCurrent
        } else if let current, let maximum, maximum > 100, current >= 0 {
            result["current_capacity"] = current
        }
        if let percent = number(registry, "MaximumCapacityPercent") ?? number(data, "MaximumCapacityPercent"), percent > 0, percent <= 150 {
            result["health"] = percent
        } else if let fullCapacity, let design, fullCapacity > 0, design > 0, fullCapacity / design <= 1.5 {
            result["health"] = fullCapacity / design * 100
        }
        if let cycles = number(registry, "CycleCount") ?? number(data, "CycleCount"), cycles >= 0, cycles < 100_000 {
            result["cycles"] = Int(cycles)
        }
        if let charging = (power[kIOPSIsChargingKey] ?? registry["IsCharging"]) as? Bool { result["charging"] = charging }
        if let state = power[kIOPSPowerSourceStateKey] as? String {
            result["power_source"] = state == kIOPSACPowerValue ? "ac" : state == kIOPSBatteryPowerValue ? "battery" : state
        } else if let external = registry["ExternalConnected"] as? Bool { result["power_source"] = external ? "ac" : "battery" }
        // AppleSmartBattery's temperature is in hundredths of a Celsius degree.
        if let raw = number(registry, "Temperature") ?? number(data, "Temperature"), raw > 100, raw / 100 > 0, raw / 100 < 100 { result["temperature"] = raw / 100 }
        if let condition = power["BatteryHealth"] as? String { result["condition"] = condition }
        if let failure = number(registry, "PermanentFailureStatus"), failure > 0 { result["condition"] = "Service Recommended" }
        let charging = result["charging"] as? Bool ?? false
        let remainingKey = charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
        // IOPS gives minutes; 0, -1 and 65535 are unknown/estimating, not a real duration.
        if let minutes = number(power, remainingKey), minutes > 0, minutes < 65535 { result["time_remaining"] = minutes * 60 }
        electrical(registry: registry, data: data, power: power, into: &result)
        return result
    }

    /// A signed registry integer. `Amperage` is negative while discharging, and
    /// some releases publish it as the unsigned 64-bit pattern (1.8e19), so
    /// read the bits as Int64 rather than going through Double.
    static func signed(_ values: [String: Any], _ key: String) -> Double? {
        guard let n = values[key] as? NSNumber else { return nil }
        return Double(n.int64Value)
    }

    /// Volts, amps and the adapter: what the battery is doing right now.
    /// Keys: `voltage` (V), `amperage` (mA, + charging / − discharging),
    /// `external_connected`, `fully_charged`, `charge_paused` (on AC, not full,
    /// not charging: optimized charging or a charge limit), `adapter_watts`
    /// (rating), and `input_power` / `input_voltage` / `input_current`
    /// (W / V / A from `PowerTelemetryData`, refreshed only every ~30 s).
    static func electrical(registry: [String: Any], data: [String: Any], power: [String: Any], into result: inout [String: Any]) {
        if let mv = number(registry, "Voltage") ?? number(registry, "AppleRawBatteryVoltage") ?? number(data, "Voltage"),
           mv > 1_000, mv < 40_000 {
            result["voltage"] = mv / 1000
        }
        if let ma = signed(registry, "InstantAmperage").flatMap({ $0 != 0 ? $0 : nil }) ?? signed(registry, "Amperage") ?? signed(data, "Amperage"),
           abs(ma) < 30_000 {
            result["amperage"] = ma
        }
        let external = (registry["ExternalConnected"] as? Bool) ?? (result["power_source"] as? String).map { $0 == "ac" }
        if let external { result["external_connected"] = external }
        let full = (registry["FullyCharged"] as? Bool) ?? (power[kIOPSIsChargedKey] as? Bool) ?? false
        result["fully_charged"] = full
        let charger = registry["ChargerData"] as? [String: Any] ?? [:]
        let charging = result["charging"] as? Bool ?? false
        if external == true, !charging, !full {
            // NotChargingReason is a bit field Apple doesn't document; any bit set
            // while on AC means the charger is holding (optimized charging, limit, heat).
            result["charge_paused"] = (number(charger, "NotChargingReason") ?? 1) != 0
        }
        if let adapter = registry["AdapterDetails"] as? [String: Any] {
            if let watts = number(adapter, "Watts"), watts > 0, watts < 1_000 { result["adapter_watts"] = watts }
            if let name = adapter["Name"] as? String, !name.isEmpty { result["adapter_name"] = name }
        }
        if external == true, let telemetry = registry["PowerTelemetryData"] as? [String: Any] {
            if let mw = number(telemetry, "SystemPowerIn"), mw >= 0, mw < 1_000_000 { result["input_power"] = mw / 1000 }
            if let mv = number(telemetry, "SystemVoltageIn"), mv >= 0, mv < 60_000 { result["input_voltage"] = mv / 1000 }
            if let ma = number(telemetry, "SystemCurrentIn"), ma >= 0, ma < 20_000 { result["input_current"] = ma / 1000 }
        }
    }
}

/// Called from mpmon's single sampling thread. Hardware reads are cached for five seconds.
final class HardwareMetrics {
    private let reader = DirectSensorsReader()
    private var sensorsAt = Date.distantPast
    private var batteryAt = Date.distantPast
    private var sensorsCache: [String: Any] = [:]
    private var batteryCache: [String: Any] = [:]

    func sensors(at now: Date = Date()) -> [String: Any] {
        if now.timeIntervalSince(sensorsAt) < 5 { return sensorsCache }
        sensorsAt = now
        let reading = reader.read()
        var result: [String: Any] = [
            "available": !reading.temperatures.isEmpty || !reading.fans.isEmpty,
            "temperatures": reading.temperatures.map { temperature -> [String: Any] in
                let group = Self.group(temperature.key)
                return ["name": temperature.key, "group": group, "celsius": temperature.celsius]
            },
            "fans": reading.fans.map { fan -> [String: Any] in
                var values: [String: Any] = ["name": "Fan \(fan.index + 1)", "rpm": fan.rpm]
                if let min = fan.minRpm { values["min_rpm"] = min }
                if let max = fan.maxRpm, max > 0 { values["max_rpm"] = max }
                return values
            }
        ]
        for group in ["cpu", "gpu", "ssd", "battery"] {
            let values = reading.temperatures.filter { Self.group($0.key) == group }.map(\.celsius)
            if !values.isEmpty { result[group] = values.reduce(0, +) / Double(values.count) }
        }
        if reading.temperatures.isEmpty {
            result["reason"] = "此机型或当前系统未提供可读取的温度传感器。"
        }
        if reading.fans.isEmpty { result["fan_reason"] = "未检测到可读取的风扇；无风扇机型不会显示转速。" }
        sensorsCache = result
        return result
    }

    func battery(at now: Date = Date()) -> [String: Any] {
        if now.timeIntervalSince(batteryAt) < 5 { return batteryCache }
        batteryAt = now
        var source: [String: Any]?
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for item in list {
                guard let values = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                      values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
                source = values
                break
            }
        }
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        var registry: [String: Any] = [:]
        if entry != 0 {
            defer { IOObjectRelease(entry) }
            var properties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == kIOReturnSuccess {
                registry = properties?.takeRetainedValue() as? [String: Any] ?? [:]
            }
        }
        guard source != nil || !registry.isEmpty else {
            batteryCache = ["present": false, "reason": "未检测到内置电池。"]
            return batteryCache
        }
        if let installed = registry["BatteryInstalled"] as? Bool, !installed, source == nil {
            batteryCache = ["present": false, "reason": "未检测到内置电池。"]
            return batteryCache
        }
        batteryCache = BatteryMetrics.reading(registry: registry, source: source)
        if let celsius = sensorsCache["battery"] as? Double { batteryCache["temperature"] = celsius }
        return batteryCache
    }

    /// Whole-machine watts, read live (one SMC call; not cached).
    func systemPower() -> Double? { reader.readSystemPower() }

    /// Live adapter input (W / V / A) from the SMC; not cached.
    func adapterInput() -> (power: Double?, voltage: Double?, current: Double?) { reader.readAdapterInput() }

    private static func group(_ key: String) -> String {
        if key.hasPrefix("CPU") { return "cpu" }
        if key.hasPrefix("GPU") { return "gpu" }
        if key == "SSD" { return "ssd" }
        if key == "Battery" { return "battery" }
        return key.lowercased().replacingOccurrences(of: " ", with: "_")
    }
}
