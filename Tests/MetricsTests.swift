import Foundation
import Darwin

@main
struct MetricsTests {
    static func hostReferences(_ host: mach_port_t) -> mach_port_urefs_t {
        var count: mach_port_urefs_t = 0
        precondition(mach_port_get_refs(mach_task_self_, host, MACH_PORT_RIGHT_SEND, &count) == KERN_SUCCESS)
        return count
    }

    static func main() {
        var power = Metrics()
        precondition(power.chipPower == nil, "No counters means no chip total")
        power.cpuPower = 4.5; power.gpuPower = 2; power.anePower = 0.5; power.dramPower = 9
        precondition(power.chipPower == 7, "Chip total is CPU + GPU + Neural Engine, without DRAM")
        power.anePower = nil
        precondition(power.chipPower == nil, "A partial sum would understate the chip")
        // Issue 40: a Mac17,15 showed 86 °C at idle because static Tf16 beat the live Tp cores.
        let studio: [String: Double] = [
            "Tp00": 27.1, "Tp04": 28.6, "Tp0C": 26.4, "Ts00": 28.9, "Ts0P": 26.2,
            "Tf06": 82.82812, "Tf16": 85.96875, "Tf56": 80.84375, "Tf66": 85.10938, "Tg0X": 28.6
        ]
        let studioKeys = cpuTemperatureKeys(studio.keys.sorted())
        precondition(studioKeys == ["Tp00", "Tp04", "Tp0C"], "Only Tp/Te die sensors count when present")
        precondition(studioKeys.compactMap { studio[$0] }.max() == 28.6, "A static Tf limit became the CPU temperature")
        precondition(cpuTemperatureKeys(["Te05", "Tp01", "Tf04", "Ts0P"]) == ["Te05", "Tp01"],
                     "Efficiency-core Te sensors stay in the CPU set")
        precondition(cpuTemperatureKeys(["Tf04", "Tf0A", "Tf16", "Tf65", "Ts0P", "Tg0X"]) == ["Tf04", "Tf0A", "Ts0P"],
                     "Without Tp/Te, fall back to Tf/Ts minus the static Tf?5/Tf?6 limits")
        precondition(cpuTemperatureKeys(["Tg0X", "TB0T"]).isEmpty, "No CPU sensors means an unavailable reading")
        let missing = BatteryReadings(properties: [:])
        precondition(!missing.onAC && !missing.charging)
        precondition(missing.percent == nil && missing.power == nil && missing.systemPower == nil)

        for current in [NSNumber(value: -2000), NSNumber(value: UInt64(bitPattern: -2000)), NSNumber(value: 2000)] {
            let battery = BatteryReadings(properties: [
                "ExternalConnected": true, "IsCharging": false, "CurrentCapacity": 73,
                "Voltage": 12000, "InstantAmperage": current,
                "PowerTelemetryData": ["SystemLoad": 34500]
            ])
            precondition(battery.onAC && !battery.charging && battery.percent == 73)
            precondition(battery.power == 24 && battery.systemPower == 34.5,
                         "Signed or unsigned-encoded current changed battery watts")
        }
        let zero = BatteryReadings(properties: [
            "Voltage": 12000, "InstantAmperage": 0, "PowerTelemetryData": ["SystemLoad": 0]
        ])
        precondition(zero.power == 0 && zero.systemPower == nil,
                     "Zero battery draw is valid; zero system load is unavailable")
        for value in [Double.nan, Double.infinity, -1000, 500001] {
            let battery = BatteryReadings(properties: ["PowerTelemetryData": ["SystemLoad": value]])
            precondition(battery.systemPower == nil, "Invalid system power must remain unavailable")
        }
        for value in [-1, 101, Double.nan] {
            precondition(BatteryReadings(properties: ["CurrentCapacity": value]).percent == nil,
                         "Out-of-range charge level must remain unavailable")
        }
        precondition(batterySymbol(percent: 23, charging: false) == "battery.25percent")
        precondition(batterySymbol(percent: 12, charging: false) == "battery.0percent")
        precondition(batterySymbol(percent: 88, charging: false) == "battery.100percent")
        precondition(batterySymbol(percent: 40, charging: true) == "battery.100percent.bolt")
        let excessive = BatteryReadings(properties: ["Voltage": 12000, "InstantAmperage": 1000000])
        precondition(excessive.power == nil)
        let malformed = BatteryReadings(properties: [
            "Voltage": "unknown", "InstantAmperage": 2000,
            "PowerTelemetryData": ["SystemLoad": "unknown"]
        ])
        precondition(malformed.power == nil && malformed.systemPower == nil)

        weak var unusedProperty: NSData?
        let extracted = autoreleasepool {
            let data = NSMutableData(length: 65536)!
            unusedProperty = data
            return BatteryReadings(properties: ["UnusedDiagnosticData": data, "CurrentCapacity": 50])
        }
        precondition(extracted.percent == 50 && unusedProperty == nil,
                     "Typed battery cache retained an unrelated registry object")

        // Exercise real Mach ownership, including repeated samples and reader resets.
        // Available sensor values are not asserted: this is not accuracy validation.
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        for _ in 0..<3 {
            var ownedReferences: mach_port_urefs_t = 0
            autoreleasepool {
                let reader = MetricsReader()
                // System frameworks may acquire their own process-wide rights on
                // first use. Check stability after initialization, then our release.
                _ = reader.sample()
                ownedReferences = hostReferences(host)
                for _ in 0..<8 {
                    _ = reader.sample()
                    precondition(hostReferences(host) == ownedReferences,
                                 "Sampling leaked a host port reference")
                }
                withExtendedLifetime(reader) {}
            }
            precondition(hostReferences(host) == ownedReferences - 1,
                         "Releasing a reader leaked its host port reference")
        }
        print("PASS: CPU temperature sensor selection, battery decoding, charge-level symbols, unavailable/invalid values, registry object release, and stable Mach host ownership across sampling/reset.")
    }
}
