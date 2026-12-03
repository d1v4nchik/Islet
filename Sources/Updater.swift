// Keeps Islet up to date from its GitHub releases.
//
// Every few hours it checks the latest release. A newer version is downloaded in the background and only accepted if it
// was signed with the maintainer's key (the private half never leaves the maintainer's Mac, so nobody else can push an
// update). It's then installed on its own at a quiet moment (panel closed, no heads-up, nothing starting soon, and you
// away from the keyboard for a bit) and Islet restarts in about a second. "Check for Updates…" in the right-click menu
// does it right away. Publishing is ./release.sh.

import AppKit
import CryptoKit

@MainActor
final class Updater {
    struct Release: Sendable {
        let version: String
        let zip: URL
        let sig: URL
        let page: URL?
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case downloading(String)
        case ready(String)
        case failed(String)
    }

    nonisolated static let repo = Bundle.main.object(forInfoDictionaryKey: "IsletUpdateRepo") as? String ?? ""
    nonisolated static let publicKey = Bundle.main.object(forInfoDictionaryKey: "IsletUpdateKey") as? String ?? ""
    nonisolated static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private(set) var state: State = .idle
    var enabled: Bool { !Self.repo.isEmpty && !Self.publicKey.isEmpty }
    /// True when a restart would go unnoticed. Set by the app.
    var isQuietMoment: () -> Bool = { false }

    private var staged: URL?            // a verified new Islet.app, waiting for a quiet moment
    private var releasePage: URL?
    private var timer: Timer?
    private var lastCheck = Date.distantPast

    func start() {
        guard enabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            MainActor.assumeIsolated { self?.check() }
        }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        if staged != nil {
            if isQuietMoment() { installNow() }
        } else if Date().timeIntervalSince(lastCheck) > 6 * 3600 {
            check()
        }
    }

    /// `manual`: from the menu, so it reports back and installs as soon as the download is ready.
    func check(manual: Bool = false) {
        guard enabled else { return }
        if staged != nil {
            if manual { installNow() }
            return
        }
        switch state {
        case .checking, .downloading: return
        default: break
        }
        lastCheck = Date()
        state = .checking
        Task {
            do {
                guard let r = try await Self.latest() else {
                    state = .upToDate
                    if manual { Self.tell("Islet is up to date", "You have the newest version, \(Self.current).") }
                    return
                }
                state = .downloading(r.version)
                releasePage = r.page
                staged = try await Self.download(r)
                state = .ready(r.version)
                if manual || isQuietMoment() { installNow() }
            } catch {
                state = .failed(error.localizedDescription)
                if manual { Self.tell("Couldn't update Islet", error.localizedDescription) }
            }
        }
    }

    /// Puts the downloaded version in place of this one and restarts.
    func installNow() {
        guard let fresh = staged else { return }
        do {
            let placed = try Self.place(fresh, at: Bundle.main.bundleURL)
            Self.relaunch(placed)
        } catch {
            staged = nil
            state = .failed(error.localizedDescription)
            Self.tell("Couldn't install the update", error.localizedDescription + " You can download it from the release page instead.")
            if let page = releasePage { NSWorkspace.shared.open(page) }
        }
    }

    // MARK: Finding and downloading

    /// Pretends to be `version` and runs the real check and download (no install): `--update-dry-run 1.0.0`.
    static func dryRun(from version: String) async throws -> String {
        guard let r = try await latest(current: version) else { return "No newer release than \(version)." }
        let app = try await download(r)
        return "Would update \(version) → \(r.version): downloaded and verified \(app.path)"
    }

    private static func latest(current: String = current) async throws -> Release? {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            throw fail("GitHub didn't say what the latest version is.")
        }
        let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        let assets = json["assets"] as? [[String: Any]] ?? []
        func asset(_ suffix: String) -> URL? {
            assets.first { ($0["name"] as? String)?.hasSuffix(suffix) == true }
                .flatMap { $0["browser_download_url"] as? String }.flatMap(URL.init(string:))
        }
        guard newer(version, than: current), let zip = asset(".zip"), let sig = asset(".zip.sig") else { return nil }
        return Release(version: version, zip: zip, sig: sig, page: (json["html_url"] as? String).flatMap(URL.init(string:)))
    }

    private static func download(_ r: Release) async throws -> URL {
        let (zip, _) = try await URLSession.shared.data(from: r.zip)
        let (sig, _) = try await URLSession.shared.data(from: r.sig)
        let signature = String(decoding: sig, as: UTF8.self)
        return try await Task.detached { try prepare(zip: zip, signature: signature, expecting: r.version) }.value
    }

    /// "1.10" is newer than "1.9".
    nonisolated static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    // MARK: The parts that matter for safety (also run by `--apply-update`, without the internet)

    /// Checks the signature, unpacks the app and makes sure it really is Islet. Returns the new Islet.app.
    nonisolated static func prepare(zip: Data, signature: String, expecting version: String? = nil) throws -> URL {
        guard let keyData = Data(base64Encoded: publicKey),
              let sig = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              key.isValidSignature(sig, for: zip) else {
            throw fail("This update isn't signed with Islet's key, so it wasn't installed.")
        }
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("app.islet.calendar/Update", isDirectory: true)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("Islet.zip")
        try zip.write(to: file)
        guard run("/usr/bin/ditto", ["-x", "-k", file.path, dir.path]) else { throw fail("The update couldn't be unpacked.") }
        try? fm.removeItem(at: file)
        let fresh = dir.appendingPathComponent("Islet.app")
        guard let bundle = Bundle(url: fresh), bundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              run("/usr/bin/codesign", ["--verify", "--strict", fresh.path]) else {
            throw fail("The download didn't contain a working copy of Islet.")
        }
        if let version, (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) != version {
            throw fail("The download didn't match the version GitHub announced.")
        }
        return fresh
    }

    /// Replaces the app at `here` with `fresh`: the whole app if its folder can be changed, otherwise just its insides.
    nonisolated static func place(_ fresh: URL, at here: URL) throws -> URL {
        let fm = FileManager.default
        guard !here.path.contains("/AppTranslocation/"),
              fm.fileExists(atPath: here.appendingPathComponent("Contents/Info.plist").path) else {
            throw fail("Islet is running from a temporary copy (straight from the download), so it can't update itself.")
        }
        if fm.isWritableFile(atPath: here.deletingLastPathComponent().path) {
            let old = here.deletingLastPathComponent().appendingPathComponent(".Islet (previous).app")
            try? fm.removeItem(at: old)
            try fm.moveItem(at: here, to: old)
            do { try fm.copyItem(at: fresh, to: here) } catch { try? fm.moveItem(at: old, to: here); throw error }
            try? fm.removeItem(at: old)
        } else if fm.isWritableFile(atPath: here.appendingPathComponent("Contents").path) {
            let contents = here.appendingPathComponent("Contents"), old = here.appendingPathComponent(".Contents (previous)")
            try? fm.removeItem(at: old)
            try fm.moveItem(at: contents, to: old)
            do { try fm.copyItem(at: fresh.appendingPathComponent("Contents"), to: contents) } catch {
                try? fm.moveItem(at: old, to: contents)
                throw error
            }
            try? fm.removeItem(at: old)
        } else {
            throw fail("macOS doesn't let Islet change its own folder.")
        }
        try? fm.removeItem(at: fresh.deletingLastPathComponent())
        return here
    }

    private static func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", app.path]
        try? p.run()
        NSApp.terminate(nil)
    }

    private static func tell(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    nonisolated private static func run(_ tool: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    nonisolated private static func fail(_ msg: String) -> NSError {
        NSError(domain: "Islet", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: The maintainer's side: signing key and signatures (used by release.sh)

    /// Makes the signing key pair: the private half stays in `dir` (only you can read it); returns the public half.
    nonisolated static func makeKey(in dir: String) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = (dir as NSString).appendingPathComponent("update-key")
        guard !fm.fileExists(atPath: file) else { throw fail("A key already exists at \(file); keep using it.") }
        let key = Curve25519.Signing.PrivateKey()
        fm.createFile(atPath: file, contents: Data(key.rawRepresentation.base64EncodedString().utf8),
                      attributes: [.posixPermissions: 0o600])
        return key.publicKey.rawRepresentation.base64EncodedString()
    }

    nonisolated static func sign(_ file: String, keyFile: String) throws -> String {
        let raw = try String(contentsOfFile: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let d = Data(base64Encoded: raw) else { throw fail("Unreadable key at \(keyFile)") }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: d)
        return try key.signature(for: Data(contentsOf: URL(fileURLWithPath: file))).base64EncodedString()
    }
}
