// Downloading the voice pack, the engine behind "Only Listen to My Voice" (VeloDiveShared/VoicePack.swift), with the
// updater's own transport and checks (Updater.swift), so it gets the same care as an update:
//
//   download  over HTTPS with an ephemeral session (no cookies or cache, HTTPS-only redirects, at most 5: GitHub sends
//             release files from its own download host), capped at the pinned length; Cancel stops it
//   verify    the exact pinned length, the pinned SHA-256, and an Ed25519 signature made with the update key (one of
//             Info.plist's VDUpdatePublicKey keys), before anything is unpacked
//   unpack    with ditto into a staging folder next to the pack's own: one folder "VoicePack" holding exactly the three
//             files, plain files of this user that nobody else can change
//   check     both libraries' code signatures (LibraryTrust: strict, this process's team, Developer ID when this copy
//             has it) and the speaker model's pinned SHA-256
//   install   the folder is renamed into ~/Library/Application Support/VeloDive/VoicePack/<version> in one step (an
//             older folder of the same number is moved aside first), other packs' folders are removed
//
// Calls block: they run on a background queue (VoicePackSetup.swift) or in the debug checks below.

import CryptoKit
import Foundation
import VeloDiveShared

enum VoicePackInstaller {
    /// http://localhost addresses (a test pack) only in debug builds.
    static var allowsLoopback: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// The keys the pack's signature must be made with: VDUpdatePublicKey, or a debug test pin's own key.
    static func keys(for info: VoicePackInfo, bundle: Bundle = .main) -> [Curve25519.Signing.PublicKey] {
        #if DEBUG
        if let test = info.testPublicKeys { return UpdateArchiveCheck.publicKeys(base64: test) }
        #endif
        return UpdateArchiveCheck.publicKeys(base64: bundle.infoDictionary?["VDUpdatePublicKey"] as? String)
    }

    /// Why this copy can't download the pack, or nil when it can.
    static func unavailableReason(_ info: VoicePackInfo, keys: [Curve25519.Signing.PublicKey]) -> String? {
        guard info.isPinned, let url = info.url else {
            return "The voice engine isn't available for this copy of VeloDive yet. Download the latest VeloDive from its releases page on GitHub."
        }
        guard !keys.isEmpty else {
            return "This copy of VeloDive was built without its update key, so it can't check the voice engine's download."
        }
        guard UpdateTransport.isAllowed(url, loopbackHTTP: allowsLoopback) else {
            return "This copy of VeloDive has a voice engine address that isn't secure (\(url.absoluteString))."
        }
        return nil
    }

    /// Downloads, verifies and installs `info`; returns the installed folder. `progress` gets the bytes received on the
    /// transfer's queue (about once per percent); `verifying` is called once the download is complete.
    static func install(_ info: VoicePackInfo, keys: [Curve25519.Signing.PublicKey], userAgent: String,
                        cancellation: TransferCancellation, progress: @escaping (Int64) -> Void,
                        verifying: () -> Void) throws -> URL {
        if let why = unavailableReason(info, keys: keys) { throw UpdateError.notAvailable(why) }
        guard let url = info.url else { throw UpdateError.notAvailable("The voice engine has no address.") }
        let fm = FileManager.default
        let root = VoicePack.root
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw UpdateError.cannotInstall("VeloDive couldn't make its voice engine folder (\(error.localizedDescription)).")
        }
        let zip = root.appendingPathComponent(".download-\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: zip) }
        let length = Int64(info.length)
        try UpdateTransport.download(url, to: zip, length: info.length,
                                     loopbackHTTP: allowsLoopback && UpdateTransport.isLoopback(url), userAgent: userAgent,
                                     resourceTimeout: 30 * 60, cancellation: cancellation) { fraction in
            progress(Int64((fraction * Double(length)).rounded()))
        }
        if cancellation.isCancelled { throw UpdateError.canceled }
        verifying()
        try verify(zip, info, keys: keys)
        return try installVerified(zip, info, policy: LibraryTrust.policy(fallbackTeam: info.team), root: root)
    }

    /// The ZIP's length, checksum and signature, as pinned.
    static func verify(_ zip: URL, _ info: VoicePackInfo, keys: [Curve25519.Signing.PublicKey]) throws {
        try UpdateArchiveCheck.checkLength(of: zip, expected: info.length)
        try UpdateArchiveCheck.checkChecksum(of: zip, expected: info.sha256)
        guard let signature = info.signature else { throw UpdateError.badSignature }
        try UpdateArchiveCheck.checkSignature(of: zip, signature: signature, keys: keys)
    }

    /// Unpacks a verified ZIP, checks what it holds and puts it in place: root/<version>.
    static func installVerified(_ zip: URL, _ info: VoicePackInfo, policy: LibraryTrust.Policy, root: URL) throws -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let result: ProcessResult
        do {
            result = try ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, staging.path])
        } catch {
            throw UpdateError.badArchive("ditto couldn’t run (\(error.localizedDescription))")
        }
        guard result.status == 0 else {
            throw UpdateError.badArchive("it couldn’t be unpacked (\(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))")
        }
        let top = (try? fm.contentsOfDirectory(atPath: staging.path)) ?? []
        guard top == [VoicePack.zipFolder] else { throw UpdateError.badArchive("it should hold one folder, \(VoicePack.zipFolder)") }
        let folder = staging.appendingPathComponent(VoicePack.zipFolder, isDirectory: true)
        let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else { throw UpdateError.badArchive("its folder isn’t a folder") }
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        guard names == VoicePack.files.sorted() else {
            throw UpdateError.badArchive("it should hold \(VoicePack.files.joined(separator: ", ")) and nothing else")
        }
        try UpdateInstaller.securePermissions(of: folder)
        for name in names {
            var st = stat()
            guard lstat(folder.appendingPathComponent(name).path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
                throw UpdateError.badArchive("\(name) isn’t a plain file")
            }
        }
        for name in [VoicePack.runtimeName, VoicePack.libraryName] {
            if let why = LibraryTrust.refusal(folder.appendingPathComponent(name), policy: policy) {
                throw UpdateError.badCodeSignature(why)
            }
        }
        guard try UpdateArchiveCheck.sha256(of: folder.appendingPathComponent(VoicePack.modelName)) == info.modelSHA256 else {
            throw UpdateError.badArchive("its speaker model isn’t the one this copy of VeloDive expects")
        }
        do {
            try (info.sha256 + "\n").write(to: folder.appendingPathComponent(VoicePack.marker), atomically: true, encoding: .utf8)
        } catch {
            throw UpdateError.cannotInstall("VeloDive couldn't finish installing the voice engine (\(error.localizedDescription)).")
        }
        let destination = root.appendingPathComponent(String(info.version), isDirectory: true)
        if fm.fileExists(atPath: destination.path) {
            let aside = root.appendingPathComponent(".old-\(UUID().uuidString)", isDirectory: true)
            do { try fm.moveItem(at: destination, to: aside) } catch {
                throw UpdateError.cannotInstall("VeloDive couldn't replace the old voice engine (\(error.localizedDescription)).")
            }
            try? fm.removeItem(at: aside)
        }
        do { try fm.moveItem(at: folder, to: destination) } catch {
            throw UpdateError.cannotInstall("VeloDive couldn't put the voice engine in place (\(error.localizedDescription)).")
        }
        // Other packs' folders and what an interrupted run left behind.
        for item in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where item != String(info.version) {
            if Int(item) != nil || item.hasPrefix(".old-") || item.hasPrefix(".staging-") {
                try? fm.removeItem(at: root.appendingPathComponent(item))
            }
        }
        return destination
    }

    /// The error, in words for the My Voice card.
    static func describe(_ error: Error) -> String {
        guard let e = error as? UpdateError else { return error.localizedDescription }
        switch e {
        case .unreachable: return "VeloDive couldn't reach GitHub. \(Updater.checkConnection)"
        case .network(let message): return "The download stopped (\(message))."
        case .server(let code): return "GitHub answered with an error (HTTP \(code))."
        case .tooLarge, .wrongLength, .wrongChecksum, .badSignature:
            return "The download isn't the voice engine this copy of VeloDive expects, so it wasn't installed."
        case .badArchive(let what): return "The voice engine couldn't be installed: \(what)."
        case .badCodeSignature(let what): return "The voice engine wasn't installed: \(what)"
        case .canceled: return "The download was canceled."
        default: return e.localizedDescription
        }
    }
}

#if DEBUG
/// Debug builds only: `VeloDive --check-voice-pack <zip>` (scripts/make-voice-pack.sh's check of the pack it made) and
/// `VeloDive --install-voice-pack` (download, verify and install the pack this build is pinned to, as the My Voice card
/// does). `load` loads the engine from a folder and makes one voiceprint (main.swift passes VeloDiveSpeech's).
///
/// --check-voice-pack reads what installed copies trust from the environment, never from the pack:
///   VD_PACK_PIN            the pin file make-voice-pack.sh wrote (what the app will be pinned to)
///   VD_PACK_PUBLIC_KEY     the update keys installed copies trust (base64, separated by spaces)
///   VD_PACK_TEAM           the team the libraries must be signed by
///   VD_PACK_DEVELOPER_ID=1 with Developer ID, as a released copy requires
public enum VoicePackCheck {
    public typealias Loader = (_ folder: URL, _ pack: VoicePackInfo, _ policy: LibraryTrust.Policy) -> (dimensions: Int, problem: String?)

    public static func check(zip path: String, load: Loader) -> (passed: Bool, report: String) {
        let c = UpdateReleaseCheck.Checker()
        let env = ProcessInfo.processInfo.environment
        let info = env["VD_PACK_PIN"].flatMap { VoicePack.pin(file: URL(fileURLWithPath: $0)) }
        let keys = UpdateArchiveCheck.publicKeys(base64: env["VD_PACK_PUBLIC_KEY"])
        let team = env["VD_PACK_TEAM"] ?? ""
        c.check("VD_PACK_PIN is a pin file", info != nil)
        c.check("VD_PACK_PUBLIC_KEY holds the keys installed copies trust", !keys.isEmpty)
        c.check("VD_PACK_TEAM is a team", team.count == 10)
        c.check("a pack is given", !path.isEmpty)
        if let info = info, !keys.isEmpty, team.count == 10, !path.isEmpty {
            c.check("the pin is complete (version, address, length, SHA-256, signature, model SHA-256)", info.isPinned)
            c.check("the pin names team \(team)", info.team == team, info.team)
            if let url = info.url {
                let name = "VeloDive-VoicePack-\(info.version).zip"
                c.check("the address is the release voicepack-\(info.version)'s own asset",
                        url.scheme == "https" && url.host == "github.com" && url.path.hasSuffix("/releases/download/voicepack-\(info.version)/\(name)"),
                        url.absoluteString)
            }
            let zip = URL(fileURLWithPath: path)
            let verified = UpdateReleaseCheck.error { try VoicePackInstaller.verify(zip, info, keys: keys) }
            c.check("length, checksum and signature of \(zip.lastPathComponent)", verified == nil, verified?.localizedDescription ?? "")
            if verified == nil {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("VeloDive voice pack check \(UUID().uuidString.prefix(8))")
                defer { try? FileManager.default.removeItem(at: root) }
                let policy = LibraryTrust.Policy(team: team, developerID: env["VD_PACK_DEVELOPER_ID"] == "1")
                do {
                    let folder = try VoicePackInstaller.installVerified(zip, info, policy: policy, root: root)
                    c.check("it unpacks to exactly \(VoicePack.files.joined(separator: ", ")), libraries signed by team \(team)\(policy.developerID ? " with Developer ID" : ""), model as pinned", true)
                    let loaded = load(folder, info, policy)
                    c.check("the engine loads from the installed folder and makes a voiceprint", loaded.dimensions > 0, loaded.problem ?? "")
                    if loaded.dimensions > 0 { c.notes.append("voiceprint: \(loaded.dimensions) numbers") }
                } catch {
                    c.check("it installs", false, VoicePackInstaller.describe(error))
                }
            }
        }
        let report = c.report("voice pack check")
        return (report.hasPrefix("PASS"), report)
    }

    /// Downloads, verifies and installs the pinned pack (VELODIVE_VOICE_PACK_PIN / _URL / _ROOT apply), then `ready`
    /// loads it the way the app does and makes one voiceprint.
    public static func installNow(ready: () -> (dimensions: Int, problem: String?)) -> (passed: Bool, report: String) {
        let c = UpdateReleaseCheck.Checker()
        let info = VoicePack.current
        let keys = VoicePackInstaller.keys(for: info)
        c.notes.append("pack \(info.version): \(info.url?.absoluteString ?? "no address"), \(info.length) bytes, into \(VoicePack.root.path)")
        c.notes.append("this process: team \(LibraryTrust.running.teamID ?? "none")\(LibraryTrust.running.isDeveloperID ? ", Developer ID" : "")")
        let started = Date()
        var last = -1
        do {
            let folder = try VoicePackInstaller.install(info, keys: keys, userAgent: "VeloDive/check", cancellation: TransferCancellation(),
                                                        progress: { received in
                let pct = info.length > 0 ? Int(received * 100 / Int64(info.length)) : 0
                if pct / 10 != last / 10 { last = pct; print("  downloading: \(received) of \(info.length) bytes (\(pct)%)") }
            }, verifying: { print("  verifying…") })
            c.check("downloaded, verified and installed in \(String(format: "%.1f", Date().timeIntervalSince(started))) s", true)
            c.check("installed at \(folder.path)", VoicePack.installedFolder(info) == folder)
            let loaded = ready()
            c.check("the app's voice matcher loads it and makes a voiceprint", loaded.dimensions > 0, loaded.problem ?? "")
            if loaded.dimensions > 0 { c.notes.append("voiceprint: \(loaded.dimensions) numbers") }
        } catch {
            c.check("download, verify and install", false, VoicePackInstaller.describe(error))
        }
        let report = c.report("voice pack install")
        return (report.hasPrefix("PASS"), report)
    }
}
#endif
