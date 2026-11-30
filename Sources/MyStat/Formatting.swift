import Foundation

// Shared by the SwiftUI dashboard and the terminal view, so both show a reading
// the same way and the terminal tests can build without SwiftUI.
func percent(_ value: Double?) -> String { value.map { String(format: "%.0f%%", $0) } ?? "—" }
func watts(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "—" }
func temperature(_ value: Double?) -> String { value.map { String(format: "%.0f°", $0) } ?? "—" }
func gigabytes(_ value: Double) -> String { String(format: "%.1f GB", value / 1_073_741_824) }
