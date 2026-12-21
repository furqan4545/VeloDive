// Code-signature checks for libraries VeloDive loads with dlopen from outside its own bundle (the voice pack), the
// way the updater checks a new version (VeloDiveApp/Updates/Updater.swift, CodeSignatureCheck), cut down for one
// library file. Before the voice engine is loaded, each of its libraries must have a valid signature (strict, every
// architecture, no network) that meets the policy for this process:
//
//   this process is signed by a team    the same team (an Apple-issued certificate); when this process is signed
//                                       with Developer ID (every released copy), Developer ID as well
//   this process has no team (ad hoc)   the team the pack is pinned to (VoicePackPin.team)
//
// The hardened runtime's library validation enforces the team again when the file is mapped; this check also runs in
// builds without it (developer builds) and says why a library is refused instead of a bare dlopen error.

import Foundation
import Security

public enum LibraryTrust {
    /// Who signed a piece of code, as its signature says.
    public struct Signer: Equatable {
        public var teamID: String?
        public var isAdHoc: Bool
        public var isDeveloperID: Bool
    }

    /// What a library must be signed with: `team` nil accepts any valid signature (ad hoc included).
    public struct Policy: Equatable {
        public var team: String?
        public var developerID: Bool
        public init(team: String?, developerID: Bool) { self.team = team; self.developerID = developerID }
    }

    /// Apple's markers on a Developer ID Application certificate and on its intermediate.
    static let developerIDLeaf = "1.2.840.113635.100.6.1.13"
    static let developerIDIntermediate = "1.2.840.113635.100.6.2.6"

    /// This process's own signature (read once).
    public static let running: Signer = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let own = code else { return Signer(teamID: nil, isAdHoc: false, isDeveloperID: false) }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(own, [], &staticCode) == errSecSuccess, let onDisk = staticCode else {
            return Signer(teamID: nil, isAdHoc: false, isDeveloperID: false)
        }
        return signer(onDisk)
    }()

    public static func signer(of url: URL) -> Signer {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let onDisk = code else {
            return Signer(teamID: nil, isAdHoc: false, isDeveloperID: false)
        }
        return signer(onDisk)
    }

    private static func signer(_ code: SecStaticCode) -> Signer {
        var dictionary: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &dictionary) == errSecSuccess,
              let info = dictionary as? [String: Any] else { return Signer(teamID: nil, isAdHoc: false, isDeveloperID: false) }
        let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        let team = (info[kSecCodeInfoTeamIdentifier as String] as? String).flatMap { $0.isEmpty || $0 == "not set" ? nil : $0 }
        return Signer(teamID: team, isAdHoc: flags & SecCodeSignatureFlags.adhoc.rawValue != 0,
                      isDeveloperID: leaf.map { has($0, extension: developerIDLeaf) } ?? false)
    }

    static func has(_ certificate: SecCertificate, extension oid: String) -> Bool {
        (SecCertificateCopyValues(certificate, [oid] as CFArray, nil) as? [String: Any])?[oid] != nil
    }

    /// The policy for libraries from outside this app's bundle: this process's team (and Developer ID when it has
    /// it), or `fallbackTeam` when this process has none.
    public static func policy(fallbackTeam: String?) -> Policy {
        if let t = running.teamID { return Policy(team: t, developerID: running.isDeveloperID) }
        return Policy(team: fallbackTeam.flatMap { $0.isEmpty ? nil : $0 }, developerID: false)
    }

    static func isTeamID(_ t: String) -> Bool {
        t.count == 10 && t.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789").contains($0) }
    }

    /// Nil when `library` may be loaded under `policy`, else why not, in a sentence.
    public static func refusal(_ library: URL, policy: Policy) -> String? {
        let name = library.lastPathComponent
        // A real file of this user (or root), that nobody else can change: signatures don't cover file modes.
        var info = stat()
        guard lstat(library.path, &info) == 0 else { return "\(name) is missing." }
        guard info.st_mode & S_IFMT == S_IFREG else { return "\(name) isn't a plain file." }
        guard info.st_uid == getuid() || info.st_uid == 0 else { return "\(name) belongs to another user." }
        guard info.st_mode & 0o022 == 0 else { return "\(name) can be changed by other users." }

        var requirement: SecRequirement?
        if let team = policy.team {
            guard isTeamID(team) else { return "The team \(team) can't be checked." }
            var text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
            if policy.developerID {
                text += " and certificate 1[field.\(developerIDIntermediate)] exists and certificate leaf[field.\(developerIDLeaf)] exists"
            }
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
                return "VeloDive couldn't prepare the signature check for \(name)."
            }
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(library as CFURL, [], &code) == errSecSuccess, let onDisk = code else {
            return "\(name)'s signature can't be read."
        }
        var flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures) | UInt32(kSecCSStrictValidate))
        flags.insert(.noNetworkAccess)
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(onDisk, flags, requirement, &error)
        error?.release()
        guard status == errSecSuccess else {
            if status == errSecCSUnsigned { return "\(name) isn't signed." }
            if status == errSecCSReqFailed {
                let s = signer(of: library)
                let by = s.teamID.map { "team \($0)\(s.isDeveloperID ? " with Developer ID" : "")" } ?? (s.isAdHoc ? "no developer (ad hoc)" : "an unknown developer")
                let want = policy.team.map { "team \($0)\(policy.developerID ? " with Developer ID" : "")" } ?? "anyone"
                return "\(name) is signed by \(by), not by \(want)."
            }
            return "\(name)'s signature isn't valid (error \(status))."
        }
        return nil
    }
}
