import Foundation
import Darwin

@main
struct TerminalTests {
    static func sample(cores: Int) -> Snapshot {
        var m = Metrics()
        m.cpu = 37; m.gpu = 12; m.memory.pressurePercent = 24; m.memory.pressure = "Normal"
        m.memory.total = 48 * 1_073_741_824; m.memory.app = 12 * 1_073_741_824
        m.cores = (0..<cores).map { CoreLoad(id: $0, usage: Double($0 * 5 % 101)) }
        m.batteryPercent = 80; m.fans = [1200, 1180]
        return Snapshot(metrics: m, cpuHistory: Array(repeating: 50, count: 60), memoryHistory: [10, 20],
                        gpuHistory: [], interval: 2, chip: "Apple M5 Pro", coreDescription: "6 Super · 12 Performance", gpuCores: 20)
    }

    static func width(_ line: TerminalLine) -> Int { line.reduce(0) { $0 + $1.text.count } }

    static func main() {
        // Bars and traces stay inside their cells for any reading, including
        // missing, out-of-range, and non-finite ones.
        precondition(TerminalLayout.bar(50, width: 10) == ("█████", "░░░░░"))
        precondition(TerminalLayout.bar(nil, width: 4) == ("", "░░░░"))
        precondition(TerminalLayout.bar(250, width: 4).filled.count == 4)
        precondition(TerminalLayout.bar(-5, width: 4).empty.count == 4)
        precondition(TerminalLayout.bar(.nan, width: 3).empty.count == 3)
        precondition(TerminalLayout.sparkline([0, 1, 100], width: 5) == "   ▁█", "Small loads should still leave a mark")
        precondition(TerminalLayout.sparkline(Array(repeating: 50, count: 90), width: 8).count == 8)
        precondition(TerminalLayout.sparkline([.infinity], width: 2) == "  ")

        let cut = TerminalLayout.truncate([TerminalSegment("abc"), TerminalSegment("def", .cpu)], width: 4)
        precondition(cut == [TerminalSegment("abc"), TerminalSegment("d", .cpu)])

        // No line may be wider than the terminal, or ncurses wraps it and the
        // rows below shift.
        for cores in [0, 8, 18, 32] {
            for columns in [40, 64, 80, 120, 200] {
                let lines = TerminalLayout.lines(sample(cores: cores), source: .local(reason: "MyStat paused, sampling here"), width: columns)
                precondition(lines.allSatisfy { width($0) <= columns }, "\(cores) cores overflow \(columns) columns")
            }
        }
        // The default terminal shows everything for an 18-core Mac.
        let standard = TerminalLayout.lines(sample(cores: 18), source: .app, width: 80)
        precondition(standard.count <= 23, "80x24 no longer fits the dashboard: \(standard.count) rows")
        let text = standard.map { $0.map(\.text).joined() }.joined(separator: "\n")
        for expected in ["from MyStat", "Apple M5 Pro · 48 GB", "18 ", "Battery", "1200 / 1180 rpm", "20 cores"] {
            precondition(text.contains(expected), "Missing \(expected)")
        }
        let none = sample(cores: 0)
        precondition(TerminalLayout.lines(none, source: .app, width: 80).contains { $0.contains { $0.text.contains("Waiting") } })
        var noBattery = sample(cores: 4); noBattery.metrics.batteryPercent = nil
        precondition(!TerminalLayout.lines(noBattery, source: .app, width: 80).contains { $0.contains { $0.text.contains("Battery") } })

        // A Mac without whole-Mac power shows the chip total instead, labelled as such.
        var studio = sample(cores: 4)
        studio.metrics.cpuPower = 10; studio.metrics.gpuPower = 5; studio.metrics.anePower = 1
        func joined(_ s: Snapshot) -> String { TerminalLayout.lines(s, source: .app, width: 120).map { $0.map(\.text).joined() }.joined() }
        precondition(joined(studio).contains("Chip total 16.0 W") && !joined(studio).contains("System"))
        studio.metrics.systemPower = 30
        precondition(joined(studio).contains("System 30.0 W") && !joined(studio).contains("Chip total"))

        // The socket path is per user and short enough for sockaddr_un.
        guard let path = snapshotSocketPath() else { preconditionFailure("No socket path") }
        precondition(path.hasSuffix("io.github.ballardcm.MyStat.sock") && path.utf8.count < 104)

        // Round trip through a real socket, on a private path so a running app is untouched.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mystat-tests-\(getpid())")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s.sock").path
        precondition(fetchSnapshot(path: socket) == nil, "A missing app should mean local sampling")

        // A file left behind by a crashed app must not block the next launch.
        FileManager.default.createFile(atPath: socket, contents: Data())
        let providers = DispatchQueue(label: "providers")
        let served = sample(cores: 18)
        let server = SnapshotServer(path: socket, providerQueue: providers) { try? JSONEncoder().encode(served) }
        precondition(server.start(), "Server did not replace a stale socket file")
        var info = stat()
        precondition(stat(socket, &info) == 0 && info.st_mode & 0o777 == 0o600, "Socket should be private to its user")
        for _ in 0..<3 {
            guard let received = fetchSnapshot(path: socket) else { preconditionFailure("No snapshot from the server") }
            precondition(received.metrics.cores.count == 18 && received.cpuHistory.count == 60 && received.chip == "Apple M5 Pro")
            precondition(received.metrics.timestamp == served.metrics.timestamp)
        }
        server.stop()
        precondition(access(socket, F_OK) != 0, "Stopping should remove the socket")
        precondition(fetchSnapshot(path: socket) == nil)

        // Another snapshot format is ignored rather than misread.
        var future = served; future.format = Snapshot.currentFormat + 1
        let other = SnapshotServer(path: socket, providerQueue: providers) { try? JSONEncoder().encode(future) }
        precondition(other.start())
        precondition(fetchSnapshot(path: socket) == nil)
        // A provider with nothing to send closes the connection, and the client gives up.
        other.stop()
        let silent = SnapshotServer(path: socket, providerQueue: providers) { nil }
        precondition(silent.start())
        precondition(fetchSnapshot(path: socket) == nil)
        silent.stop()
        // The terminal command: install, recognise, update after a move, remove,
        // and never touch a mystat that belongs to something else.
        let home = directory.appendingPathComponent("home")
        let command = TerminalCommand.defaultURL(home: home)
        let app = "/Users/x/My Apps/It's MyStat.app/Contents/MacOS/MyStat"
        precondition(TerminalCommand.state(at: command, executable: app) == .missing)
        try! TerminalCommand.install(executable: app, at: command)
        precondition(TerminalCommand.state(at: command, executable: app) == .current)
        var mode = stat()
        precondition(stat(command.path, &mode) == 0 && mode.st_mode & 0o777 == 0o755)
        precondition(TerminalCommand.state(at: command, executable: "/Applications/MyStat.app/Contents/MacOS/MyStat") == .stale)
        try! TerminalCommand.install(executable: "/Applications/MyStat.app/Contents/MacOS/MyStat", at: command)
        precondition(TerminalCommand.state(at: command, executable: "/Applications/MyStat.app/Contents/MacOS/MyStat") == .current)
        try! TerminalCommand.remove(at: command, executable: app)
        precondition(TerminalCommand.state(at: command, executable: app) == .missing)
        try! TerminalCommand.remove(at: command, executable: app)

        // The script really runs the path it names, quotes and all, with the
        // caller's arguments after --tui.
        let fakeApp = directory.appendingPathComponent("It's a \"fake\" $app").path
        try! "#!/bin/sh\nprintf '%s|' \"$@\"\n".write(toFile: fakeApp, atomically: true, encoding: .utf8)
        chmod(fakeApp, 0o755)
        try! TerminalCommand.install(executable: fakeApp, at: command)
        let run = Process(); run.executableURL = command; run.arguments = ["--interval", "5 s"]
        let pipe = Pipe(); run.standardOutput = pipe
        try! run.run(); run.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        precondition(output == "--tui|--interval|5 s|", "Script ran with \(output ?? "nothing")")
        try! TerminalCommand.remove(at: command, executable: fakeApp)

        try! "#!/bin/sh\necho someone else's\n".write(to: command, atomically: true, encoding: .utf8)
        precondition(TerminalCommand.state(at: command, executable: app) == .foreign)
        do { try TerminalCommand.install(executable: app, at: command); preconditionFailure("Overwrote a foreign mystat") } catch {}
        do { try TerminalCommand.remove(at: command, executable: app); preconditionFailure("Removed a foreign mystat") } catch {}
        precondition((try? String(contentsOf: command, encoding: .utf8))?.contains("someone else") == true)
        try! FileManager.default.removeItem(at: command)
        try! FileManager.default.createSymbolicLink(atPath: command.path, withDestinationPath: "/nonexistent/mystat")
        precondition(TerminalCommand.state(at: command, executable: app) == .foreign, "A dangling link is not ours to replace")

        let profileHome = directory.appendingPathComponent("profile-home")
        try! FileManager.default.createDirectory(at: profileHome, withIntermediateDirectories: true)
        precondition(!TerminalCommand.profileMentionsDirectory(home: profileHome))
        try! "export PATH=\"$HOME/.local/bin:$PATH\"\n".write(to: profileHome.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        precondition(TerminalCommand.profileMentionsDirectory(home: profileHome))
        print("Terminal tests passed")
    }
}
