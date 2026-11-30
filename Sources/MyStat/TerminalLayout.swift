import Foundation

// The terminal view's screen as plain data: rows of styled text. Keeping
// ncurses out of this file lets the tests check the layout at any width.
enum TerminalStyle: Equatable { case normal, muted, bold, cpu, memory, gpu, warning }
struct TerminalSegment: Equatable {
    let text: String
    let style: TerminalStyle
    init(_ text: String, _ style: TerminalStyle = .normal) { self.text = text; self.style = style }
}
typealias TerminalLine = [TerminalSegment]

// Where the readings on screen came from, shown in the header so a reader
// knows whether they match the menu bar.
enum TerminalSource: Equatable {
    case app
    case local(reason: String)
}

enum TerminalLayout {
    static let sparkGlyphs: [Character] = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]

    // Whole cells only: an eighth-block edge next to the empty pattern reads
    // as a different value at small sizes.
    static func bar(_ value: Double?, width: Int) -> (filled: String, empty: String) {
        guard width > 0 else { return ("", "") }
        guard let value, value.isFinite else { return ("", String(repeating: "░", count: width)) }
        let filled = Int((min(100, max(0, value)) / 100 * Double(width)).rounded())
        return (String(repeating: "█", count: filled), String(repeating: "░", count: width - filled))
    }

    // The most recent samples, newest on the right, padded on the left so the
    // trace grows in from the right edge like the dashboard's charts.
    static func sparkline(_ values: [Double], width: Int) -> String {
        guard width > 0 else { return "" }
        let recent = values.suffix(width).map { value -> Character in
            guard value.isFinite else { return " " }
            let level = Int((min(100, max(0, value)) / 100 * 8).rounded())
            // A busy-but-small reading should still leave a mark.
            return sparkGlyphs[value > 0 ? max(1, level) : 0]
        }
        return String(repeating: " ", count: width - recent.count) + String(recent)
    }

    // Cut a line to the terminal width so ncurses never wraps it onto the
    // next row. Every glyph used here is one column wide.
    static func truncate(_ line: TerminalLine, width: Int) -> TerminalLine {
        var remaining = max(0, width)
        var result: TerminalLine = []
        for segment in line where remaining > 0 {
            let text = String(segment.text.prefix(remaining))
            remaining -= text.count
            if !text.isEmpty { result.append(TerminalSegment(text, segment.style)) }
        }
        return result
    }

    static func lines(_ s: Snapshot, source: TerminalSource, width: Int) -> [TerminalLine] {
        let m = s.metrics
        var rows: [TerminalLine] = []

        let status: TerminalLine
        switch source {
        case .app:
            status = [TerminalSegment("● LIVE", .gpu), TerminalSegment(String(format: " · from MyStat · %g s", s.interval), .muted)]
        case .local(let reason):
            status = [TerminalSegment("● LIVE", .gpu), TerminalSegment(" · \(reason)" + String(format: " · %g s", s.interval), .muted)]
        }
        let title: TerminalLine = [
            TerminalSegment(" MyStat", .bold),
            TerminalSegment("  " + s.chip + " · " + gigabytes(m.memory.total).replacingOccurrences(of: ".0", with: ""), .muted),
        ]
        let titleWidth = title.reduce(0) { $0 + $1.text.count }
        let statusWidth = status.reduce(0) { $0 + $1.text.count }
        if titleWidth + statusWidth + 2 <= width {
            rows.append(title + [TerminalSegment(String(repeating: " ", count: width - titleWidth - statusWidth - 1))] + status)
        } else {
            rows.append(title)
            rows.append([TerminalSegment(" ")] + status)
        }
        rows.append([])

        // Bar and trace share what is left after the label and value columns.
        let room = max(0, width - 14)
        let barWidth = min(30, room / 3)
        let sparkWidth = min(60, max(0, room - barWidth - 1))
        func meter(_ label: String, _ value: Double?, _ history: [Double], _ style: TerminalStyle, _ note: String = "") -> TerminalLine {
            let bar = bar(value, width: barWidth)
            var line: TerminalLine = [
                TerminalSegment(" " + label.padding(toLength: 6, withPad: " ", startingAt: 0), .bold),
                TerminalSegment(percent(value).leftPadded(to: 4) + " ", style),
                TerminalSegment(bar.filled, style), TerminalSegment(bar.empty, .muted),
                TerminalSegment(" "), TerminalSegment(sparkline(history, width: sparkWidth), style),
            ]
            if !note.isEmpty { line.append(TerminalSegment(" " + note, .muted)) }
            return line
        }
        rows.append(meter("CPU", m.cpu, s.cpuHistory, .cpu))
        rows.append(meter("MEM", m.memory.pressurePercent, s.memoryHistory, .memory))
        rows.append(meter("GPU", m.gpu, s.gpuHistory, .gpu))
        rows.append([])

        // Per-core cells laid out in as many columns as fit.
        rows.append([TerminalSegment(" Cores ", .bold), TerminalSegment(s.coreDescription, .muted)])
        if m.cores.isEmpty {
            rows.append([TerminalSegment(" Waiting for a second sample…", .muted)])
        } else {
            let cell = 20
            let columns = max(1, (width - 1) / cell)
            for start in stride(from: 0, to: m.cores.count, by: columns) {
                var line: TerminalLine = [TerminalSegment(" ")]
                for core in m.cores[start..<min(start + columns, m.cores.count)] {
                    let bar = bar(core.usage, width: 10)
                    line += [
                        TerminalSegment(String(format: "%02d ", core.id + 1), .muted),
                        TerminalSegment(bar.filled, .cpu), TerminalSegment(bar.empty, .muted),
                        TerminalSegment(percent(core.usage).leftPadded(to: 5) + "  "),
                    ]
                }
                rows.append(line)
            }
        }
        rows.append([])

        func detail(_ label: String, _ parts: [String], _ style: TerminalStyle = .normal) -> TerminalLine {
            [TerminalSegment(" " + label.padding(toLength: 9, withPad: " ", startingAt: 0), .bold),
             TerminalSegment(parts.joined(separator: " · "), style)]
        }
        let mem = m.memory
        rows.append(detail("Memory", [
            "\(percent(mem.percent)) used",
            "\(gigabytes(mem.used)) of \(gigabytes(mem.total))",
            "pressure \(percent(mem.pressurePercent)) \(mem.pressure)",
        ], mem.pressure == "Critical" || mem.pressure == "Elevated" ? .warning : .normal))
        rows.append(detail("", ["App \(gigabytes(mem.app))", "Wired \(gigabytes(mem.wired))", "Compressed \(gigabytes(mem.compressed))"]))
        rows.append(detail("", ["Cached \(gigabytes(mem.cached))", "Swap \(gigabytes(mem.swapUsed)) of \(gigabytes(mem.swapTotal))"]))
        var gpu = ["Renderer \(percent(m.renderer))", "Tiler \(percent(m.tiler))"]
        if let memory = m.gpuMemory { gpu.append("Memory \(gigabytes(memory))") }
        if let cores = s.gpuCores { gpu.append("\(cores) cores") }
        rows.append(detail("GPU", gpu))
        var thermal = ["CPU \(temperature(m.cpuTemperature))", "GPU \(temperature(m.gpuTemperature))", m.thermalState]
        if !m.fans.isEmpty { thermal.append(m.fans.map { String(format: "%.0f", $0) }.joined(separator: " / ") + " rpm") }
        rows.append(detail("Thermal", thermal, m.thermalState == "High" || m.thermalState == "Critical" ? .warning : .normal))
        rows.append(detail("Power", [
            "CPU \(watts(m.cpuPower))", "GPU \(watts(m.gpuPower))", "ANE \(watts(m.anePower))",
            "DRAM \(watts(m.dramPower))",
            m.systemPower == nil && m.chipPower != nil ? "Chip total \(watts(m.chipPower)) W" : "System \(watts(m.systemPower)) W",
        ]))
        if let level = m.batteryPercent {
            rows.append(detail("Battery", [percent(level), m.charging ? "Charging" : m.onAC ? "Plugged in" : "On battery", "\(watts(m.batteryPower)) W"]))
        }
        rows.append([TerminalSegment(" " + m.powerSource, .muted)])
        return rows.map { truncate($0, width: width) }
    }

    static func footer(width: Int) -> TerminalLine {
        truncate([TerminalSegment(" q", .bold), TerminalSegment(" quit", .muted)], width: width)
    }
}

extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: " ", count: length - count) + self
    }
}
