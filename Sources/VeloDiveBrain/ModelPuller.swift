// Downloads an Ollama model the user clicked (POST /api/pull, streamed progress).

import Foundation
import VeloDiveShared

final class ModelPuller: ModelPulling {
    func pull(tag: String, baseURL: String,
              progress: @escaping (String, Double) -> Void,
              completion: @escaping (Result<Void, Error>) -> Void) -> Cancellable {
        guard let url = Loopback.url(baseURL, "/api/pull"),
              !tag.trimmingCharacters(in: .whitespaces).isEmpty else {
            DispatchQueue.main.async { completion(.failure(VeloDiveError("Bad model name or Ollama address."))) }
            return CancelToken()
        }
        // Per-layer sizes: the overall fraction is the sum of what arrived over the sum of sizes.
        var totals: [String: Double] = [:]
        var done: [String: Double] = [:]
        var lastReport: Double = 0
        var succeeded = false
        let req = Loopback.request(url, method: "POST", json: ["model": tag, "stream": true], timeout: 300)
        // The registry can be slow to start; a big layer can pause between chunks.
        let timeouts = StreamingRequest.Timeouts(connect: 2, firstByte: 120, idle: 180)

        let request = StreamingRequest(
            request: req, timeouts: timeouts, label: "pull",
            onLine: { line in
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                    return .proceed
                }
                if let e = obj["error"] as? String { return .fail(.server(e)) }
                let status = (obj["status"] as? String) ?? ""
                if let digest = obj["digest"] as? String {
                    if let t = (obj["total"] as? NSNumber)?.doubleValue, t > 0 { totals[digest] = t }
                    if let c = (obj["completed"] as? NSNumber)?.doubleValue { done[digest] = c }
                }
                let total = totals.values.reduce(0, +)
                let got = done.values.reduce(0, +)
                let fraction = total > 0 ? min(1, got / total) : 0
                if status == "success" { succeeded = true }
                let now = nowMillis()
                // At most ~10 updates a second, plus every status change.
                if now - lastReport > 100 || status == "success" || obj["digest"] == nil {
                    lastReport = now
                    let text = ModelPuller.plainStatus(status, got: got, total: total)
                    DispatchQueue.main.async { progress(text, status == "success" ? 1 : fraction) }
                }
                return status == "success" ? .finish : .proceed
            },
            onComplete: { failure in
                DispatchQueue.main.async {
                    if let f = failure {
                        var msg = f.message(server: .ollama, baseURL: baseURL, model: tag)
                        if case .server(let text) = f, text.contains("file does not exist") || text.contains("manifest") {
                            msg = "Ollama couldn't find a model called \(tag)."
                        }
                        completion(.failure(VeloDiveError(msg)))
                    } else if succeeded {
                        completion(.success(()))
                    } else {
                        completion(.failure(VeloDiveError("The download of \(tag) stopped before it finished.")))
                    }
                }
            })
        request.start()
        return request
    }

    static func plainStatus(_ status: String, got: Double, total: Double) -> String {
        if status.hasPrefix("pulling manifest") { return "Starting download" }
        if status.hasPrefix("pulling") || status.hasPrefix("downloading") {
            guard total > 0 else { return "Downloading" }
            let gb = { (b: Double) in String(format: "%.1f GB", b / 1_000_000_000) }
            return "Downloading \(gb(got)) of \(gb(total))"
        }
        if status.hasPrefix("verifying") { return "Checking the download" }
        if status.hasPrefix("writing") { return "Saving" }
        if status == "success" { return "Ready" }
        return status.isEmpty ? "Downloading" : status.prefix(1).uppercased() + status.dropFirst()
    }
}
