// Files that do something when they are opened: run code, install, change the system's settings, or lead
// somewhere else. One list for everyone who opens files, so that none of them forgets a kind (23 Dec 2026).
//   - ShellGuard: a run line never opens these;
//   - FileJob and Safety: ask before one the person didn't click is opened, and about the carriers too.

import Foundation

public enum RunsCode {
    /// Opening one of these runs something, installs something or changes the Mac.
    public static let endings: Set<String> = [
        "app", "command", "tool", "terminal", "sh", "zsh", "bash", "fish", "csh", "ksh",
        "py", "pyw", "rb", "pl", "php", "js", "jar", "jnlp",
        "scpt", "scptd", "applescript", "workflow", "action", "shortcut", "osax",
        "pkg", "mpkg", "mobileconfig", "configprofile", "prefpane", "saver", "qlgenerator", "kext", "plugin", "bundle", "dylib",
        "webloc", "inetloc", "fileloc", "afploc", "ftploc", "url",
    ]

    /// Not run by opening them, but they often carry something that is: disk images, and Office files with macros.
    public static let carriers: Set<String> = ["dmg", "iso", "sparseimage", "sparsebundle", "xip", "docm", "dotm", "xlsm", "xltm", "xlsb", "xlam", "pptm", "potm", "ppsm"]

    /// By the name it has and by the file it leads to ("Invoice.pdf" may be a link to a script).
    public static func runs(path: String) -> Bool { any(path, endings) }
    public static func mayRun(path: String) -> Bool { any(path, endings.union(carriers)) }

    private static func any(_ path: String, _ list: Set<String>) -> Bool {
        var real = (path as NSString).resolvingSymlinksInPath
        // A Finder alias leads to another file as well (never mounts a disk to find it).
        if let led = try? URL(resolvingAliasFileAt: URL(fileURLWithPath: real), options: [.withoutUI, .withoutMounting]) {
            real = (led.path as NSString).resolvingSymlinksInPath
        }
        return [path, real].contains { list.contains(($0 as NSString).pathExtension.lowercased()) } || isProgram(real)
    }

    /// A program or script without an ending: the Finder runs it in Terminal.
    private static func isProgram(_ path: String) -> Bool {
        var folder: ObjCBool = false
        return (path as NSString).pathExtension.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &folder)
            && !folder.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }
}
