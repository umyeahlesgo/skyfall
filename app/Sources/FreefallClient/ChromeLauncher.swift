import AppKit
import Darwin
import Foundation
import FreefallCore

/// Launches a dedicated, isolated Google Chrome instance bound strictly to loopback
/// CDP (`127.0.0.1:<port>`) with its own `~/.freefall-chrome` profile (`0700`) and
/// background-throttling disabled so Freefall can drive and capture it invisibly.
public enum ChromeLauncher {
    public static let defaultPort = CDPBridge.defaultPort
    public static let chromeExecutablePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    public enum LaunchError: Error, LocalizedError, Equatable {
        case chromeNotFound(String)
        case invalidPort(Int)
        case profileCreationFailed(String)
        case launchFailed(String)

        public var errorDescription: String? {
            switch self {
            case .chromeNotFound(let path):
                return "Google Chrome not found at \(path)"
            case .invalidPort(let port):
                return "Invalid remote debugging port: \(port)"
            case .profileCreationFailed(let detail):
                return "Could not prepare Freefall Chrome profile: \(detail)"
            case .launchFailed(let detail):
                return "Failed to launch Freefall Chrome: \(detail)"
            }
        }
    }

    public static var profileDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".freefall-chrome", isDirectory: true)
    }

    /// Build the hardened launch arguments for the dedicated Freefall Chrome instance.
    public static func arguments(port: Int = defaultPort, profileDir: URL = profileDirectory) -> [String] {
        [
            "--user-data-dir=\(profileDir.path)",
            "--remote-debugging-address=127.0.0.1",
            "--remote-debugging-port=\(port)",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-backgrounding-occluded-windows",
            "--disable-renderer-backgrounding",
            "--disable-background-timer-throttling",
        ]
    }

    /// True when a loopback CDP endpoint responds on `127.0.0.1:<port>`.
    public static func isRunning(port: Int = defaultPort, transport: CDPTransport = URLSessionCDPTransport()) -> Bool {
        guard (1...65535).contains(port) else { return false }
        if transport.browserWebSocketURL(port: port) != nil { return true }
        if let targets = transport.listTargets(port: port, timeout: 0.2), !targets.isEmpty { return true }
        return false
    }

    /// Locate the running Chromium PID that owns the loopback listening socket on `port`.
    public static func findRunningPID(port: Int = defaultPort) -> pid_t? {
        guard (1...65535).contains(port) else { return nil }
        for app in NSWorkspace.shared.runningApplications where AXNode.isChromiumBundle(app.bundleIdentifier) {
            let pid = app.processIdentifier
            if pid > 0, CDPBridge.processOwnsListeningPort(pid: pid, port: port) {
                return pid
            }
        }
        return nil
    }

    /// Verify `dir` is a real non-symlink directory owned by the current user,
    /// creating it with mode `0700` if missing, and setting permissions to `0700`.
    static func prepareProfileDirectory(_ dir: URL) throws {
        var path = dir.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        guard !path.isEmpty else {
            throw LaunchError.profileCreationFailed("empty profile path")
        }
        let me = getuid()

        func validateStat(_ st: stat) throws {
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                throw LaunchError.profileCreationFailed("profile path is a symbolic link")
            }
            if mode != S_IFDIR {
                throw LaunchError.profileCreationFailed("profile path is not a directory")
            }
            if st.st_uid != me {
                throw LaunchError.profileCreationFailed("profile directory is not owned by current user")
            }
        }

        var st = stat()
        if lstat(path, &st) == 0 {
            try validateStat(st)
        } else {
            let err = errno
            guard err == ENOENT else {
                throw LaunchError.profileCreationFailed(String(cString: strerror(err)))
            }
            let parent = dir.deletingLastPathComponent()
            if !parent.path.isEmpty && parent.path != "/" {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            if mkdir(path, 0o700) != 0 && errno != EEXIST {
                throw LaunchError.profileCreationFailed(String(cString: strerror(errno)))
            }
        }

        var post = stat()
        guard lstat(path, &post) == 0 else {
            throw LaunchError.profileCreationFailed(String(cString: strerror(errno)))
        }
        try validateStat(post)

        // Open with O_NOFOLLOW | O_DIRECTORY and verify owner again before fchmod(0700).
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw LaunchError.profileCreationFailed(String(cString: strerror(errno)))
        }
        defer { Darwin.close(fd) }
        var fdStat = stat()
        guard fstat(fd, &fdStat) == 0 else {
            throw LaunchError.profileCreationFailed(String(cString: strerror(errno)))
        }
        try validateStat(fdStat)
        guard fchmod(fd, 0o700) == 0 else {
            throw LaunchError.profileCreationFailed(String(cString: strerror(errno)))
        }
    }

    /// Create `~/.freefall-chrome` (`0700`) and spawn dedicated Freefall Chrome.
    /// Returns the launched process identifier.
    @discardableResult
    public static func launch(port: Int = defaultPort,
                              profileDir: URL? = nil,
                              chromePath: String = chromeExecutablePath) throws -> pid_t
    {
        guard (1...65535).contains(port) else { throw LaunchError.invalidPort(port) }
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: chromePath) else {
            throw LaunchError.chromeNotFound(chromePath)
        }
        let dir = profileDir ?? profileDirectory
        do {
            try prepareProfileDirectory(dir)
        } catch let e as LaunchError {
            throw e
        } catch {
            throw LaunchError.profileCreationFailed(error.localizedDescription)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: chromePath)
        proc.arguments = arguments(port: port, profileDir: dir)
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            throw LaunchError.launchFailed(error.localizedDescription)
        }
        return proc.processIdentifier
    }
}
