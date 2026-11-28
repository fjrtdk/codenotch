import Foundation

/// The `magpie` command-line tool, asked for `accounts --json`.
///
/// Magpie's gateway serves models on `http://127.0.0.1:3425/v1` but has no
/// usage endpoint, so the CLI is where the quota lives. This app holds no
/// Magpie credential at all: the CLI reads its own state and prints JSON.
enum MagpieCLI {
    static let arguments = ["accounts", "--json"]

    /// A run takes 30–60 s on a real install with ~35 accounts (Magpie
    /// 0.1.4984), so the ceiling is generous; it only exists so a wedged
    /// process cannot pin a thread forever.
    static let timeout: TimeInterval = 150

    /// `defaults write com.vinz.codenotch magpieCLIPath /path/to/magpie`
    static let pathDefaultsKey = "magpieCLIPath"

    private static let systemPaths = [
        "/opt/homebrew/bin/magpie",
        "/usr/local/bin/magpie",
        "/usr/bin/magpie"
    ]

    /// Nil means magpie is not installed anywhere it is looked for, and the
    /// caller treats Magpie as absent.
    ///
    /// Finder launches the app with `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, so
    /// Homebrew's directories are named explicitly. A configured path — the
    /// `MAGPIE_CLI_PATH` environment variable, then the `magpieCLIPath`
    /// default — wins, and when it names nothing runnable the answer is nil
    /// rather than some other binary than the one the user pointed at.
    static func locateBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        configuredPath: String? = UserDefaults.standard.string(forKey: pathDefaultsKey),
        fileManager: FileManager = .default
    ) -> URL? {
        let override = [environment["MAGPIE_CLI_PATH"], configuredPath]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if let override {
            let expanded = (override as NSString).expandingTildeInPath
            return isRunnable(expanded, fileManager: fileManager) ? URL(fileURLWithPath: expanded) : nil
        }

        let home = environment["HOME"].map { URL(fileURLWithPath: $0) }
            ?? fileManager.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/bin/magpie"),
            home.appendingPathComponent(".cargo/bin/magpie"),
            home.appendingPathComponent(".bun/bin/magpie"),
            home.appendingPathComponent(".npm-global/bin/magpie")
        ] + systemPaths.map { URL(fileURLWithPath: $0) }
        if let found = candidates.first(where: { isRunnable($0.path, fileManager: fileManager) }) {
            return found
        }

        guard let pathVar = environment["PATH"], !pathVar.isEmpty else { return nil }
        for raw in pathVar.split(separator: ":", omittingEmptySubsequences: true) {
            let directory = (String(raw) as NSString).expandingTildeInPath
            // Absolute only: a relative entry would run whatever sits in cwd.
            guard directory.hasPrefix("/") else { continue }
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("magpie")
            if isRunnable(candidate.path, fileManager: fileManager) { return candidate }
        }
        return nil
    }

    static func isRunnable(_ path: String, fileManager: FileManager = .default) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0") else { return false }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              fileManager.isExecutableFile(atPath: path)
        else { return false }
        return true
    }

    /// `run` on a GCD thread, so the 30–60 s wait never blocks the main
    /// thread or a Swift-concurrency worker.
    static func runAsync(binary: URL, timeout: TimeInterval = timeout) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try run(binary: binary, timeout: timeout) })
            }
        }
    }

    /// Runs `magpie accounts --json` and returns its stdout. Stderr is drained
    /// and discarded: it carries plugin log noise, never the JSON.
    static func run(binary: URL, arguments: [String] = arguments,
                    timeout: TimeInterval = timeout) throws -> Data {
        var environment = ProcessInfo.processInfo.environment
        // A script-installed CLI (`#!/usr/bin/env node`) needs its interpreter
        // on PATH, and a Finder-launched app's PATH has none of them.
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", binary.deletingLastPathComponent().path]
        environment["PATH"] = (extra + [environment["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        environment["NO_COLOR"] = "1"
        environment["TERM"] = "dumb"

        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let collected = Buffer()
        let collectedErrors = Buffer()
        // Drained as they fill: an unread pipe blocks the CLI once full.
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { collected.append(chunk) }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { collectedErrors.append(chunk) }
        }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let pid = process.processIdentifier
        let grouped = setpgid(pid, pid) == 0

        if exited.wait(timeout: .now() + timeout) != .success {
            if grouped { _ = killpg(pid, SIGKILL) }
            _ = kill(pid, SIGKILL)
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
            Log.usage.debug("magpie accounts --json timed out")
            throw UsageProviderError.timedOut
        }
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        collected.append(drainNonBlocking(output.fileHandleForReading))

        guard process.terminationStatus == 0 else {
            Log.usage.debug("magpie accounts --json exited \(process.terminationStatus, privacy: .public)")
            throw UsageProviderError.apiError(L10n.t("magpie accounts --json failed"))
        }
        let data = collected.value
        guard !data.isEmpty else { throw UsageProviderError.badResponse(status: 0) }
        return data
    }

    /// Leftover bytes after exit. `availableData` would block while a child
    /// still holds the write end; a non-blocking read cannot.
    private static func drainNonBlocking(_ handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { return Data() }
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return data
    }

    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = Data()
        func append(_ chunk: Data) { lock.lock(); stored.append(chunk); lock.unlock() }
        var value: Data { lock.lock(); defer { lock.unlock() }; return stored }
    }
}
