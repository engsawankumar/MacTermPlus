import Citadel
import Foundation
import NIOCore

/// A file system that can run shell commands where its files are (SFTP and root mode over SSH, and this Mac).
/// FTP can't run commands, so archive actions aren't offered there.
protocol ShellRunner: AnyObject, Sendable {
    /// Runs a `sh` script; returns its exit code and combined output.
    func runShell(_ script: String) async throws -> (code: Int32, output: String)
}

enum ArchiveFormat: String, CaseIterable, Identifiable {
    case zip, tarGz, tar
    var id: String { rawValue }
    var ext: String {
        switch self { case .zip: return "zip"; case .tarGz: return "tar.gz"; case .tar: return "tar" }
    }
    var menuTitle: String {
        switch self {
        case .zip: return "ZIP Archive (.zip)"
        case .tarGz: return "Compressed Tar (.tar.gz)"
        case .tar: return "Tar Archive (.tar)"
        }
    }
}

enum ArchiveError: LocalizedError {
    case missingTool(String)
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .missingTool(let t):
            return "“\(t)” isn’t installed there. Install it (for example: sudo apt install \(t), or sudo dnf install \(t)) or choose another format."
        case .failed(let m): return m
        }
    }
}

/// Builds the zip / unzip / tar / untar commands. Every name is quoted, options end with `--`,
/// and extracting never overwrites files that already exist.
enum Archive {
    static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static let marker = "__MTP_EXIT:"

    /// Wraps a script so stderr is captured and the exit code is printed last (works through sudo too).
    static func wrapped(_ script: String) -> String {
        "{ \(script) ; } 2>&1; echo \"\(marker)$?\""
    }

    static func parse(_ raw: String) -> (code: Int32, output: String) {
        guard let r = raw.range(of: marker, options: .backwards) else { return (1, raw) }
        let code = Int32(raw[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1
        return (code, String(raw[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func need(_ tool: String) -> String {
        "command -v \(tool) >/dev/null 2>&1 || { echo 'MTP_MISSING:\(tool)'; exit 127; }"
    }

    // MARK: Names

    static let archiveSuffixes = [".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tbz", ".tar.xz", ".txz", ".tar.zst", ".tar", ".zip", ".gz"]

    static func isArchive(_ name: String) -> Bool { suffix(of: name) != nil }

    static func suffix(of name: String) -> String? {
        let low = name.lowercased()
        return archiveSuffixes.first { low.hasSuffix($0) && low.count > $0.count }
    }

    /// "site.tar.gz" → "site".
    static func stem(_ name: String) -> String {
        guard let s = suffix(of: name) else { return name }
        return String(name.dropLast(s.count))
    }

    /// A name not already used in the folder: "name.zip", "name 2.zip", …
    static func freeName(_ base: String, ext: String, taken: Set<String>) -> String {
        let dot = ext.isEmpty ? "" : "." + ext
        if !taken.contains(base + dot) { return base + dot }
        var n = 2
        while taken.contains("\(base) \(n)\(dot)") { n += 1 }
        return "\(base) \(n)\(dot)"
    }

    // MARK: Scripts

    static func compressScript(dir: String, names: [String], archive: String, format: ArchiveFormat) -> String {
        let list = names.map(q).joined(separator: " ")
        let out = q(join(dir, archive))
        switch format {
        case .zip:   return "\(need("zip")); cd \(q(dir)) && zip -r -q -y \(out) -- \(list)"
        case .tarGz: return "\(need("tar")); cd \(q(dir)) && tar -czf \(out) -- \(list)"
        case .tar:   return "\(need("tar")); cd \(q(dir)) && tar -cf \(out) -- \(list)"
        }
    }

    /// Extracts into `dest` (created if needed). Existing files are kept, never overwritten.
    static func extractScript(archive: String, dest: String) -> String {
        let a = q(archive), d = q(dest)
        let low = archive.lowercased()
        let body: String
        if low.hasSuffix(".zip") {
            body = "\(need("unzip")); unzip -n -q \(a)"
        } else if low.hasSuffix(".gz") && !low.hasSuffix(".tar.gz") {
            // A single gzip'd file (e.g. dump.sql.gz → dump.sql).
            let plain = String((archive as NSString).lastPathComponent.dropLast(3))
            let out = q(plain)
            body = "\(need("gzip")); if [ -e \(out) ]; then echo \(q(plain + " already exists.")); exit 1; fi; gzip -dc -- \(a) > \(out) || { rm -f -- \(out); exit 1; }"
        } else {
            // GNU tar 1.27+ keeps existing files quietly with --skip-old-files; BSD and older GNU tar use -k.
            body = "\(need("tar")); if tar --help 2>&1 | grep -q -- --skip-old-files; then tar --skip-old-files -xf \(a); else tar -k -xf \(a); fi"
        }
        // If it fails, remove the folder again when it was created for nothing (rmdir only removes empty folders).
        return "[ -r \(a) ] || { echo 'Can’t read the archive.'; exit 1; }; mkdir -p \(d) && cd \(d) && ( \(body) ) || { s=$?; cd /; rmdir \(d) 2>/dev/null; exit $s; }"
    }

    static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    /// Runs a script and turns a failure into a readable error.
    static func run(_ script: String, on runner: ShellRunner) async throws {
        let (code, out) = try await runner.runShell(script)
        guard code != 0 else { return }
        if let r = out.range(of: "MTP_MISSING:") {
            throw ArchiveError.missingTool(String(out[r.upperBound...].prefix { !$0.isWhitespace }))
        }
        let msg = out.split(separator: "\n").suffix(4).joined(separator: "\n")
        throw ArchiveError.failed(msg.isEmpty ? "The command failed (exit code \(code))." : msg)
    }
}

// MARK: - Runners

extension SFTPFileSystem: ShellRunner {
    func runShell(_ script: String) async throws -> (code: Int32, output: String) {
        let client = try await connectionForCommands()
        var out = Data()
        try await SSHConnection.ignoringRemoteClose {
            try await client.withExec("LC_ALL=C sh -c " + Archive.q(Archive.wrapped(script))) { inbound, _ in
                for try await chunk in inbound {
                    switch chunk {
                    case .stdout(let b), .stderr(let b): out.append(contentsOf: b.readableBytesView)
                    }
                }
            }
        }
        return Archive.parse(String(decoding: out, as: UTF8.self))
    }
}

extension SudoFileSystem: ShellRunner {
    func runShell(_ script: String) async throws -> (code: Int32, output: String) {
        Archive.parse(String(decoding: try await runAsRoot("sh -c " + Archive.q(Archive.wrapped(script))), as: UTF8.self))
    }
}

/// This Mac (the local pane).
final class LocalShell: ShellRunner {
    static let shared = LocalShell()
    func runShell(_ script: String) async throws -> (code: Int32, output: String) {
        try await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", Archive.wrapped(script)]
            p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin", "LC_ALL": "C"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return Archive.parse(String(decoding: data, as: UTF8.self))
        }.value
    }
}
