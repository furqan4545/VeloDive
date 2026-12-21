// Bring your own listening model (21 Dec 2026, the user: "for the stt model allow user to bring
// their own model as well"), from the setup window's listening step and Settings › Listening:
//
//   - A file on this Mac (Choose File…): a GGUF or whisper.cpp .bin. It's checked like a scan,
//     then linked (or copied, across disks) into VeloDive's Models folder, so later scans find
//     it, and used.
//   - A Hugging Face link to one file: huggingface.co/<user>/<repo>/blob|resolve/<rev>/<file>,
//     or the same with hf.co. VeloDive asks Hugging Face for the file's size first (downloads
//     are checked against it), then downloads it like a catalog model, and uses it.
//
// Problems are said in plain words in store.customSpeechNote.

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    private static let speechFileTypes = ["gguf", "bin"]

    /// Choose File…: an open panel for one model file.
    func chooseSpeechModelFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Listening Model"
        panel.message = "Pick a GGUF or whisper.cpp (.bin) speech model file."
        panel.prompt = "Use This Model"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedFileTypes = VeloDiveAppController.speechFileTypes
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.addSpeechModelFile(url)
        }
    }

    func addSpeechModelFile(_ url: URL) {
        store.customSpeechNote = nil
        store.customSpeechBusy = true
        let scanner = deps.speechScanner
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            guard scanner.describe(fileAt: url.path) != nil else {
                DispatchQueue.main.async { [weak self] in
                    self?.store.customSpeechBusy = false
                    self?.store.customSpeechNote = "\(url.lastPathComponent) isn't a speech model VeloDive can run. Pick a .gguf or whisper.cpp .bin file."
                }
                return
            }
            // Into the Models folder, so it's still found after a restart: a hard link when it's on
            // the same disk (no extra space), else a copy.
            let dest = Paths.models.appendingPathComponent(url.lastPathComponent)
            var problem: String?
            if url.standardizedFileURL != dest.standardizedFileURL, !fm.fileExists(atPath: dest.path) {
                do { try fm.linkItem(at: url, to: dest) } catch {
                    do { try fm.copyItem(at: url, to: dest) } catch { problem = "Couldn't add it: \(error.localizedDescription)" }
                }
            }
            let info = problem == nil ? scanner.describe(fileAt: dest.path) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.store.customSpeechBusy = false
                guard let m = info else {
                    self.store.customSpeechNote = problem ?? "Couldn't read the model after adding it."
                    return
                }
                self.store.speechModels = [m] + self.store.speechModels.filter { $0.id != m.id }
                Log.info("listening model added: \(m.name)", "speech")
                if m.runnable {
                    self.useSpeechModel(m)
                } else {
                    self.store.customSpeechNote = m.note ?? "VeloDive's speech engine can't run this model on this Mac."
                }
            }
        }
    }

    /// A pasted Hugging Face link to one model file, as the URL to download, or nil.
    static func huggingFaceFileURL(_ raw: String) -> URL? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("hf.co/") || t.hasPrefix("huggingface.co/") { t = "https://" + t }
        t = t.replacingOccurrences(of: "://hf.co/", with: "://huggingface.co/")
        guard var c = URLComponents(string: t), c.host == "huggingface.co" else { return nil }
        var parts = c.path.split(separator: "/").map(String.init)
        // user / repo / (blob|resolve) / revision / file…
        guard parts.count >= 5, ["blob", "resolve"].contains(parts[2]) else { return nil }
        parts[2] = "resolve"
        guard let last = parts.last, speechFileTypes.contains((last as NSString).pathExtension.lowercased()) else { return nil }
        c.path = "/" + parts.joined(separator: "/")
        c.query = nil
        return c.url
    }

    func downloadSpeechModel(from link: String) {
        store.customSpeechNote = nil
        guard store.download == nil else { return }
        guard let url = VeloDiveAppController.huggingFaceFileURL(link) else {
            store.customSpeechNote = "Paste a Hugging Face link to one .gguf or .bin file, like huggingface.co/user/repo/blob/main/model.gguf."
            return
        }
        store.customSpeechBusy = true
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { [weak self] _, response, error in
            let http = response as? HTTPURLResponse
            let size = http?.expectedContentLength ?? -1
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.store.customSpeechBusy = false
                guard error == nil, let h = http, (200..<300).contains(h.statusCode), size > 0 else {
                    let why = error.map { $0.localizedDescription }
                        ?? (http.map { $0.statusCode == 401 || $0.statusCode == 403 ? "that model needs a Hugging Face sign-in" : "Hugging Face answered \($0.statusCode)" }
                            ?? "no answer")
                    self.store.customSpeechNote = "Couldn't find that file: \(why)."
                    return
                }
                let file = url.lastPathComponent
                let option = SpeechDownloadOption(id: "custom:\(file)", name: file, family: VeloDiveAppController.family(of: file),
                                                  url: url, fileName: file, sizeBytes: size, sha256: nil,
                                                  blurb: "From Hugging Face", recommended: false)
                self.startDownload(option)
            }
        }.resume()
    }

    private static func family(of file: String) -> String {
        let f = file.lowercased()
        for k in ["whisper", "parakeet", "moonshine", "canary", "cohere"] where f.contains(k) { return k }
        return "custom"
    }
}
