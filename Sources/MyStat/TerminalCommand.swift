import Foundation

// The optional `mystat` shell command behind the menu's Install Terminal
// Command item. It is a two-line script rather than a symlink, so the app
// never has to guess from its own name whether it was launched as the
// terminal view. It goes in ~/.local/bin, which needs no administrator rights,
// so installing it stays within the no-privileged-helper rule.
enum TerminalCommand {
    // Identifies a script this app wrote, so it never replaces or deletes a
    // `mystat` that belongs to something else.
    static let marker = "# Installed by MyStat. Remove it from MyStat's menu."

    enum State: Equatable {
        case missing
        case current       // ours, and it runs this copy of the app
        case stale         // ours, but it runs a copy that has moved or been replaced
        case foreign       // something else is already called mystat
    }

    enum Failure: LocalizedError {
        case foreign(URL)
        var errorDescription: String? {
            switch self {
            case .foreign(let url): return "\(url.path) already exists and was not installed by MyStat, so it was left alone."
            }
        }
    }

    static func defaultURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".local/bin/mystat")
    }

    static func script(executable: String) -> String {
        // Single-quote the path so spaces and shell characters in a folder
        // name survive; a quote in the path closes, escapes and reopens.
        let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "#!/bin/sh\n\(marker)\nexec \(quoted) --tui \"$@\"\n"
    }

    static func state(at url: URL, executable: String) -> State {
        // A dangling symlink is still something that is not ours.
        guard (try? url.checkResourceIsReachable()) == true || (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil else {
            return .missing
        }
        guard let contents = try? String(contentsOf: url, encoding: .utf8), contents.contains(marker) else { return .foreign }
        return contents == script(executable: executable) ? .current : .stale
    }

    static func install(executable: String, at url: URL) throws {
        if state(at: url, executable: executable) == .foreign { throw Failure.foreign(url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try script(executable: executable).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    static func remove(at url: URL, executable: String) throws {
        switch state(at: url, executable: executable) {
        case .missing: return
        case .foreign: throw Failure.foreign(url)
        case .current, .stale: try FileManager.default.removeItem(at: url)
        }
    }

    // A GUI app inherits launchd's PATH, not the shell's, so it cannot tell
    // whether ~/.local/bin is on the user's PATH. Look for it in the usual
    // profiles instead; a miss only adds a hint to the confirmation.
    static func profileMentionsDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        [".zshrc", ".zprofile", ".zshenv", ".bash_profile", ".bashrc", ".profile", ".config/fish/config.fish"].contains { name in
            (try? String(contentsOf: home.appendingPathComponent(name), encoding: .utf8))?.contains(".local/bin") == true
        }
    }
}
