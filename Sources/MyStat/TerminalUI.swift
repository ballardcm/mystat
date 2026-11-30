import Foundation
import Darwin
import Darwin.ncurses

// `MyStat --tui`: the dashboard's readings in a terminal. While the menu-bar
// app runs, this asks it for its latest sample, so the two agree and the Mac
// is not sampled twice; otherwise, or while the app is paused, it samples on
// its own at the app's chosen interval.
@MainActor
enum TerminalUI {
    // ncurses defines these as function-like macros, which Swift does not import.
    private static let bold: Int32 = 1 << (13 + 8)
    private static func colorPair(_ n: Int32) -> Int32 { n << 8 }

    static func usage() -> String {
        """
        usage: MyStat --tui [--interval SECONDS] [--local]
          --interval SECONDS  sampling interval when sampling locally (default: the app's setting)
          --local             always sample here, even while the MyStat app is running
        """
    }

    static func run(arguments: [String]) -> Int32 {
        var interval = UserDefaults.standard.object(forKey: "interval") as? Double ?? 2
        var forceLocal = false
        var index = arguments.startIndex
        while index < arguments.endIndex {
            switch arguments[index] {
            case "--tui": break
            case "--local": forceLocal = true
            case "--interval":
                index += 1
                guard index < arguments.endIndex, let value = Double(arguments[index]), value >= 0.5, value <= 60 else {
                    fputs("--interval needs a number of seconds from 0.5 to 60.\n\(usage())\n", stderr); return 2
                }
                interval = value
            case "-h", "--help": print(usage()); return 0
            default: fputs("Unknown option \(arguments[index]).\n\(usage())\n", stderr); return 2
            }
            index += 1
        }
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            fputs("MyStat --tui needs an interactive terminal. Use --diagnose for a one-off JSON sample.\n", stderr)
            return 1
        }

        setlocale(LC_ALL, "")
        initscr()
        defer { endwin() }
        // Raw mode delivers Control-C as a key, so the terminal is always restored.
        raw(); noecho(); keypad(stdscr, true); curs_set(0)
        set_escdelay(25)
        timeout(100)
        setUpColors()

        let socketPath = forceLocal ? nil : snapshotSocketPath()
        var reader: MetricsReader?
        var hardware: HardwareInfo?
        var shown: Snapshot?
        var source = TerminalSource.local(reason: "sampling here")
        var nextPoll = 0.0, nextLocal = 0.0
        var redraw = true

        while true {
            let key = getch()
            if key == Int32(UInt8(ascii: "q")) || key == Int32(UInt8(ascii: "Q")) || key == 27 || key == 3 { break }
            if key == KEY_RESIZE { redraw = true }

            let now = ProcessInfo.processInfo.systemUptime
            var fromApp = false
            var appPaused = false
            if let socketPath, now >= nextPoll {
                // Poll faster than the app samples, so each new sample shows
                // promptly instead of aliasing against the app's timer.
                nextPoll = now + 0.5
                if let snapshot = fetchSnapshot(path: socketPath) {
                    appPaused = snapshot.paused
                    if !snapshot.paused {
                        fromApp = true
                        if shown?.metrics.timestamp != snapshot.metrics.timestamp || source != .app {
                            shown = snapshot; source = .app; redraw = true
                        }
                        // Stale tick counters would average CPU across the gap.
                        reader = nil
                        nextLocal = 0
                    }
                }
            } else if source == .app {
                fromApp = true
            }

            if !fromApp && now >= nextLocal {
                nextLocal = now + interval
                if reader == nil { reader = MetricsReader() }
                if hardware == nil { hardware = HardwareInfo() }
                let metrics = reader!.sample()
                var snapshot = shown ?? Snapshot(metrics: metrics)
                snapshot.metrics = metrics
                snapshot.interval = interval
                snapshot.paused = false
                snapshot.chip = hardware!.chip
                snapshot.coreDescription = hardware!.coreDescription
                snapshot.gpuCores = hardware!.gpuCores
                // Continue the app's histories, if any, so the traces don't reset.
                func append(_ value: Double?, to history: inout [Double]) {
                    if let value { history.append(value); if history.count > 60 { history.removeFirst(history.count - 60) } }
                }
                append(metrics.cpu, to: &snapshot.cpuHistory)
                append(metrics.memory.pressurePercent, to: &snapshot.memoryHistory)
                append(metrics.gpu, to: &snapshot.gpuHistory)
                shown = snapshot
                source = .local(reason: appPaused ? "MyStat paused, sampling here" : "sampling here")
                redraw = true
            }

            if redraw, let shown {
                draw(shown, source: source)
                redraw = false
            }
        }
        return 0
    }

    private static func setUpColors() {
        guard has_colors() else { return }
        start_color()
        use_default_colors()
        // ANSI palette numbers, so the colors follow the terminal's theme.
        // Bright blue and magenta stay legible on dark backgrounds; with only
        // eight colors, memory and muted text fall back to the default color
        // rather than plain magenta or dim.
        let wide = COLORS >= 16
        init_pair(1, Int16(wide ? 12 : COLOR_CYAN), -1)
        init_pair(2, Int16(wide ? 13 : -1), -1)
        init_pair(3, Int16(wide ? 14 : COLOR_GREEN), -1)
        init_pair(4, Int16(wide ? 8 : -1), -1)
        init_pair(5, Int16(wide ? 11 : COLOR_YELLOW), -1)
    }

    private static func attribute(_ style: TerminalStyle) -> Int32 {
        guard has_colors() else { return style == .bold || style == .warning ? bold : 0 }
        switch style {
        case .normal: return 0
        case .bold: return bold
        case .cpu: return colorPair(1)
        case .memory: return colorPair(2)
        case .gpu: return colorPair(3)
        case .muted: return colorPair(4)
        case .warning: return colorPair(5) | bold
        }
    }

    private static func draw(_ snapshot: Snapshot, source: TerminalSource) {
        erase()
        let width = Int(COLS), height = Int(LINES)
        func put(_ line: TerminalLine, row: Int) {
            move(Int32(row), 0)
            for segment in line {
                attrset(attribute(segment.style))
                var text = segment.text.unicodeScalars.map { wchar_t(bitPattern: $0.value) }
                text.append(0)
                _ = ms_addwstr(text)
            }
        }
        if width < 40 || height < 8 {
            put(TerminalLayout.truncate([TerminalSegment("Enlarge the terminal for MyStat. q quits.")], width: width - 1), row: 0)
        } else {
            for (row, line) in TerminalLayout.lines(snapshot, source: source, width: width).prefix(height - 1).enumerated() {
                put(line, row: row)
            }
            // Leave the bottom-right cell empty: writing it scrolls some terminals.
            put(TerminalLayout.footer(width: width - 1), row: height - 1)
        }
        attrset(0)
        refresh()
    }
}
