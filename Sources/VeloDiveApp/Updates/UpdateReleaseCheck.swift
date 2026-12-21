#if DEBUG
// `VeloDive --check-update-release <folder>` (debug builds only): scripts/release.sh's last check of a release it made,
// read with the updater's own code the way an installed copy will read it. The folder is flat, as the GitHub release
// is: appcast.json, appcast.json.sig, VeloDive-<version>-<build>.zip and VeloDive.dmg.
//
// What installed copies trust comes from the environment, never from the new release itself:
//   VD_RELEASE_PUBLIC_KEY        their update keys (base64, separated by spaces)
//   VD_RELEASE_FEED_URL          their feed address (VDUpdateFeedURL)
//   VD_RELEASE_TEAM              their team (empty: a dry run without a signing identity)
//   VD_RELEASE_DEVELOPER_ID=1    they are Developer ID copies: also notarization and Gatekeeper, with the network
//   VD_RELEASE_ALLOW_ADHOC=1     a dry run signed ad hoc: only the local test mode's signature check
//   VD_RELEASE_INSTALLED_BUILD   the build they have (the published release's; default 0)

import CryptoKit
import Foundation

public enum UpdateReleaseCheck {
    /// Collects named checks into a report that starts with PASS or FAIL.
    final class Checker {
        private(set) var total = 0
        private(set) var failures: [String] = []
        var notes: [String] = []

        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            total += 1
            if !ok { failures.append(detail().isEmpty ? name : "\(name): \(detail())") }
        }

        func report(_ title: String) -> String {
            var lines = ["\(failures.isEmpty ? "PASS" : "FAIL") \(title): \(total - failures.count)/\(total) checks passed"]
            lines += failures.map { "  ✗ \($0)" }
            lines += notes.map { "  · \($0)" }
            return lines.joined(separator: "\n")
        }
    }

    static let bundleID = "com.velodive.mac"

    static func error(_ body: () throws -> Void) -> UpdateError? {
        do { try body(); return nil } catch let e as UpdateError { return e } catch { return .network("other: \(error)") }
    }

    /// Runs the check on `folder` with what installed copies trust from the environment; the report starts with PASS
    /// or FAIL.
    public static func run(folder path: String) -> (passed: Bool, report: String) {
        let c = Checker()
        let env = ProcessInfo.processInfo.environment
        let keys = UpdateArchiveCheck.publicKeys(base64: env["VD_RELEASE_PUBLIC_KEY"])
        let feed = URL(string: env["VD_RELEASE_FEED_URL"] ?? "")
        c.check("VD_RELEASE_PUBLIC_KEY holds the keys installed copies trust", !keys.isEmpty)
        c.check("VD_RELEASE_FEED_URL is the feed installed copies read", feed?.scheme == "https")
        c.check("a release folder is given", !path.isEmpty)
        if let feedURL = feed, feedURL.scheme == "https", !keys.isEmpty, !path.isEmpty {
            let developerID = env["VD_RELEASE_DEVELOPER_ID"] == "1"
            let installed = env["VD_RELEASE_INSTALLED_BUILD"].flatMap { $0.isEmpty ? nil : $0 } ?? "0"
            check(folder: URL(fileURLWithPath: path, isDirectory: true), feedURL: feedURL, keys: keys,
                  team: env["VD_RELEASE_TEAM"].flatMap { $0.isEmpty ? nil : $0 }, developerID: developerID,
                  allowAdHoc: env["VD_RELEASE_ALLOW_ADHOC"] == "1", installedBuild: installed, c)
        }
        let report = c.report("update release check")
        return (report.hasPrefix("PASS"), report)
    }

    /// The feed's address must be a GitHub "latest release" asset: https://github.com/<owner>/<repo>/releases/latest/
    /// download/appcast.json. Returns "<owner>/<repo>".
    static func repository(of feedURL: URL) -> String? {
        let parts = feedURL.path.split(separator: "/").map(String.init)
        guard feedURL.host?.lowercased() == "github.com", parts.count == 6, parts[2] == "releases", parts[3] == "latest",
              parts[4] == "download", parts[5] == "appcast.json" else { return nil }
        return "\(parts[0])/\(parts[1])"
    }

    static func check(folder: URL, feedURL: URL, keys: [Curve25519.Signing.PublicKey], team: String?, developerID: Bool,
                      allowAdHoc: Bool, installedBuild: String, _ c: Checker) {
        guard let repo = repository(of: feedURL) else {
            c.check("the feed is a GitHub release asset (https://github.com/<owner>/<repo>/releases/latest/download/appcast.json)",
                    false, feedURL.absoluteString)
            return
        }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("appcast.json")) else {
            c.check("appcast.json is there", false, folder.path)
            return
        }
        let signature = (try? Data(contentsOf: folder.appendingPathComponent("appcast.json.sig"))) ?? Data()
        let signed = error { try UpdateFeed.checkSignature(of: data, signatureFile: signature, keys: keys) }
        c.check("the feed’s signature (appcast.json.sig) is made with a key installed copies trust", signed == nil,
                signed?.localizedDescription ?? "")
        guard signed == nil else { return }
        let parsed = Result { try UpdateFeed.parse(data, feedURL: feedURL) }
        guard case .success(let item) = parsed else {
            c.check("the feed reads", false, String(describing: parsed))
            return
        }
        c.check("the feed reads: VeloDive \(item.version) (build \(item.build)), \(item.length) bytes", true)

        // Addresses: the ZIP of this very release (its tag, never "latest", so an older feed never points at a newer
        // file), and the release's own page for the notes.
        let name = "VeloDive-\(item.version)-\(item.build).zip"
        let zipURL = "https://github.com/\(repo)/releases/download/v\(item.version)/\(name)"
        c.check("the ZIP’s address is this release’s own asset, \(zipURL)", item.url.absoluteString == zipURL, item.url.absoluteString)
        if let notes = item.releaseNotesURL {
            let page = "https://github.com/\(repo)/releases/tag/v\(item.version)"
            c.check("the release notes link is the release’s page, \(page)", notes.absoluteString == page, notes.absoluteString)
        }
        c.check("VeloDive.dmg is there", FileManager.default.fileExists(atPath: folder.appendingPathComponent("VeloDive.dmg").path))

        let local = folder.appendingPathComponent(name)
        let verified = error { try UpdateArchiveCheck.verify(local, item: item, keys: keys) }
        c.check("length, checksum and signature of \(name)", verified == nil, verified?.localizedDescription ?? "")
        guard verified == nil else { return }

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("VeloDive release check \(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            let app = try UpdateInstaller.expand(local, into: scratch)
            let system = ProcessInfo.processInfo.operatingSystemVersion
            try UpdateInstaller.checkInfo(of: app, item: item, bundleID: bundleID, installedBuild: installedBuild, system: system)
            c.check("it unpacks to VeloDive.app, version and build as the feed says, above the installed build \(installedBuild)",
                    app.lastPathComponent == "VeloDive.app", app.lastPathComponent)
            let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
            // The new copy must be able to update again: the same feed, and keys of its own.
            c.check("the new app reads the same feed (VDUpdateFeedURL)", info["VDUpdateFeedURL"] as? String == feedURL.absoluteString,
                    info["VDUpdateFeedURL"] as? String ?? "missing")
            c.check("the new app trusts update keys (VDUpdatePublicKey)",
                    !UpdateArchiveCheck.publicKeys(base64: info["VDUpdatePublicKey"] as? String).isEmpty)
            if let minimum = item.minimumSystemVersion, let appMinimum = info["LSMinimumSystemVersion"] as? String {
                c.check("the feed’s minimum macOS (\(minimum)) isn’t below the app’s own (\(appMinimum))",
                        !UpdateVersion.isNewer(appMinimum, than: minimum))
            }

            let signer = CodeSigner.of(app)
            if team == nil && allowAdHoc {
                // A dry run on a Mac without a signing identity: the local test mode's check.
                let e = error { try CodeSignatureCheck.verify(app: app, bundleID: bundleID, running: .unsigned, localTestMode: true, network: false) }
                c.check("its ad-hoc signature is valid (a dry run without a signing identity)", e == nil, e?.localizedDescription ?? "")
                c.notes.append("ad hoc: a real release is signed with Developer ID")
                return
            }
            // The team comes from what installed copies trust, never from the new app itself, which would prove nothing.
            c.check("the team installed copies trust is given (VD_RELEASE_TEAM)", team != nil)
            c.check("the app is signed by a team (not ad hoc)", signer.teamID != nil && !signer.isAdHoc, String(describing: signer))
            if let trusted = team {
                let running = CodeSigner(identifier: bundleID, teamID: trusted, isAdHoc: false, isDeveloperID: developerID)
                let e = error { try CodeSignatureCheck.verify(app: app, bundleID: bundleID, running: running, localTestMode: false, network: developerID) }
                c.check("its code signature passes the check of an installed \(developerID ? "Developer ID" : "development") copy of team \(trusted)",
                        e == nil, e?.localizedDescription ?? "")
                if !developerID { c.notes.append("a development signature: a real release is also checked for Developer ID, notarization and Gatekeeper") }
            }
        } catch {
            c.check("it unpacks and its Info.plist matches", false, error.localizedDescription)
        }
    }
}
#endif
