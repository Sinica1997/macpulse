import Foundation

@main
struct HardwareSensorsTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
    }

    static func main() {
        check(MemoryLayout<SMCKeyData>.size == 80, "SMC kernel ABI must be exactly 80 bytes")
        let modern = BatteryMetrics.reading(registry: [
            "CurrentCapacity": 80, "MaxCapacity": 100,
            "AppleRawCurrentCapacity": 4085, "AppleRawMaxCapacity": 5340,
            "DesignCapacity": 6075, "CycleCount": 141, "Temperature": 3069,
            "ExternalConnected": true, "IsCharging": false
        ], source: nil)
        check(modern["percentage"] as? Double == 80, "Apple Silicon normalized capacity is a percentage")
        check(modern["max_capacity"] as? Double == 5340, "raw maximum is used for mAh")
        check(abs((modern["health"] as? Double ?? 0) - 87.9012345679) < 0.00001, "health uses raw full/design capacity")
        check(modern["cycles"] as? Int == 141, "cycles survive parsing")
        check(modern["temperature"] as? Double == 30.69, "temperature is Celsius, not raw centidegrees")
        let legacy = BatteryMetrics.reading(registry: ["CurrentCapacity": 2000, "MaxCapacity": 4000, "DesignCapacity": 5000], source: nil)
        check(legacy["percentage"] as? Double == 50, "Intel physical capacities support percentage")
        check(legacy["health"] as? Double == 80, "Intel max capacity supports health")
        let unknown = BatteryMetrics.reading(registry: ["CurrentCapacity": 0, "MaxCapacity": 0, "Temperature": 0], source: nil)
        check(unknown["health"] == nil && unknown["percentage"] == nil && unknown["temperature"] == nil,
              "unknown values are omitted rather than fabricated as zero")
        let normalizedOnly = BatteryMetrics.reading(registry: ["CurrentCapacity": 80, "MaxCapacity": 100, "DesignCapacity": 6075], source: nil)
        check(normalizedOnly["health"] == nil && normalizedOnly["max_capacity"] == nil,
              "percentage max is never divided by mAh design capacity")
        let badDuration = BatteryMetrics.reading(registry: [:], source: ["Time to Empty": 65535])
        check(badDuration["time_remaining"] == nil, "unknown duration sentinel is omitted")

        let clean = SensorsReading(temperatures: [
            .init(key: "CPU", celsius: 54), .init(key: "SSD", celsius: .nan), .init(key: "GPU", celsius: .infinity)
        ], fans: [
            .init(index: 0, rpm: 0, minRpm: 1200, maxRpm: 6000),
            .init(index: 1, rpm: -1, minRpm: nil, maxRpm: nil),
            .init(index: 2, rpm: .infinity, minRpm: nil, maxRpm: nil),
            .init(index: 3, rpm: 50000, minRpm: nil, maxRpm: nil)
        ]).sanitized()
        check(clean.temperatures.count == 1, "NaN and infinity cannot poison JSON")
        check(clean.fans.count == 1 && clean.fans[0].rpm == 0, "a stopped fan is real; garbage fan values are omitted")
        var temperatures = [SensorsReading.Temperature(key: "CPU", celsius: 40), .init(key: "SSD", celsius: 35)]
        DirectSensorsReader.place((cpu: 52, gpu: nil), into: &temperatures)
        check(temperatures.first?.celsius == 52 && temperatures.count == 2, "SMC core temperature replaces HID fallback")
        let m4 = SMCCoreKeys.chip(fromBrand: "Apple M4 Pro")!
        check(SMCCoreKeys.keys(for: m4)?.gpu.contains("Tg1U") == true, "M4 Pro has its own GPU keys")
        check(SMCCoreKeys.chip(fromBrand: "Intel Core i7") == nil, "Intel does not use Apple Silicon core keys")
        check(SMCCoreKeys.isPlausible(0) == false && SMCCoreKeys.isPlausible(55), "power-gated cores are omitted")
        print("Hardware sensor parsing tests passed")
    }
}
