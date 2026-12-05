import Darwin
import Foundation

/// A private wakeup channel for the shell's line editor. The PTY never receives
/// synthetic keystrokes, even if a foreground job starts while the picker is open.
final class PromptHandoff: Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("seance-prompt-" + UUID().uuidString)
    var pipe: String { directory.appendingPathComponent("wake").path }

    init?() {
        guard mkdir(directory.path, 0o700) == 0 else { return nil }
        guard mkfifo(pipe, 0o600) == 0 else {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func request(directory cwd: URL) async -> Bool {
        let fd = open(pipe, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { return false }
        let token = UUID().uuidString
        let request = directory.appendingPathComponent(token)
        let claimed = request.appendingPathExtension("claimed")
        defer {
            try? FileManager.default.removeItem(at: request)
            try? FileManager.default.removeItem(at: claimed)
        }
        do { try Data((cwd.path + "\0").utf8).write(to: request, options: .atomic) }
        catch { return false }
        let message = token + "\n"
        guard message.withCString({ write(fd, $0, message.utf8.count) }) == message.utf8.count else { return false }
        for _ in 0..<20 {
            if access(claimed.path, F_OK) == 0 { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        // Unlink competes atomically with the editor's rename. A delayed wakeup
        // cannot claim a request that has already fallen back to a sibling tab.
        if unlink(request.path) == 0 { return false }
        return access(claimed.path, F_OK) == 0
    }
}
