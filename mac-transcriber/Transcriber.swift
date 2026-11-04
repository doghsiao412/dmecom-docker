// DMECOM transcript helper: asks the NAS for calls, transcribes them on this Mac
// with Apple's on-device speech recognition (zh-TW), and sends the text back.
import AVFoundation
import Foundation
import Speech

struct Config: Codable { var url: String; var token: String; var worker: String? }
struct Item: Codable { let day: String; let key: String; let version: String; let seconds: Double? }
struct Claim: Codable { let items: [Item] }
struct Segment: Codable { let start: Double; let end: Double; let text: String }

enum HelperError: LocalizedError {
    case http(Int, String), noModel(String)
    var errorDescription: String? {
        switch self {
        case .http(let code, let body): return "NAS 回應 \(code)：\(body)"
        case .noModel(let why): return "沒有可用的中文語音模型：\(why)"
        }
    }
}

let localeID = "zh-TW"
let engine = "apple-speech-analyzer-zh-TW"

func log(_ text: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("[\(f.string(from: Date()))] \(text)"); fflush(stdout)
}

final class NAS {
    let base: URL, token: String, worker: String
    init(_ c: Config) {
        base = URL(string: c.url.hasSuffix("/") ? String(c.url.dropLast()) : c.url)!
        token = c.token
        worker = c.worker ?? Host.current().localizedName ?? "Mac"
    }
    func post<T: Decodable>(_ path: String, _ body: [String: Any], as: T.Type) async throws -> T {
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        var payload = body; payload["worker"] = worker
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw HelperError.http(code, String(decoding: data, as: UTF8.self)) }
        return try JSONDecoder().decode(T.self, from: data)
    }
    func claim() async throws -> [Item] { try await post("api/transcriber/claim", ["limit": 5], as: Claim.self).items }
    func audio(_ item: Item) async throws -> URL {
        var c = URLComponents(url: base.appendingPathComponent("recording/play"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "date", value: item.day), URLQueryItem(name: "key", value: item.key)]
        let (tmp, resp) = try await URLSession.shared.download(for: URLRequest(url: c.url!, timeoutInterval: 300))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw HelperError.http(code, "下載錄音失敗") }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("dmecom-\(item.key).wav")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }
    func send(_ item: Item, segments: [Segment]) async throws {
        let segs = segments.map { ["start": $0.start, "end": $0.end, "text": $0.text] as [String: Any] }
        struct OK: Codable { let ok: Bool }
        _ = try await post("api/transcriber/result", ["day": item.day, "key": item.key, "version": item.version, "engine": engine, "segments": segs], as: OK.self)
    }
    func fail(_ item: Item, _ error: String) async throws {
        struct OK: Codable { let ok: Bool }
        _ = try await post("api/transcriber/result", ["day": item.day, "key": item.key, "version": item.version, "error": error], as: OK.self)
    }
}

func makeTranscriber() -> SpeechTranscriber {
    SpeechTranscriber(locale: Locale(identifier: localeID), transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
}

func ensureModel() async throws {
    let supported = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
    guard supported.contains(localeID) else { throw HelperError.noModel("這台 Mac 不支援 \(localeID)") }
    let installed = await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) }
    if installed.contains(localeID) { return }
    log("下載中文語音模型…")
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [makeTranscriber()]) {
        try await request.downloadAndInstall()
    }
    log("語音模型已安裝")
}

func transcribe(_ url: URL) async throws -> [Segment] {
    let transcriber = makeTranscriber()
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let file = try AVAudioFile(forReading: url)
    let collect = Task { () -> [Segment] in
        var out: [Segment] = []
        for try await r in transcriber.results {
            let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            let start = r.range.start.seconds, end = r.range.end.seconds
            out.append(Segment(start: start.isFinite ? max(0, start) : 0, end: end.isFinite ? max(0, end) : 0, text: text))
        }
        return out
    }
    try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
    return try await collect.value
}

func loadConfig() throws -> Config {
    let path = CommandLine.arguments.dropFirst().first { !$0.hasPrefix("--") }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/dmecom-transcriber/config.json").path
    return try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
}

@main
struct Main {
    static func main() async {
        let config: Config
        do { config = try loadConfig() } catch { log("讀不到設定檔：\(error.localizedDescription)"); exit(2) }
        let nas = NAS(config)
        let checkOnly = CommandLine.arguments.contains("--check")
        do { try await ensureModel() } catch { log(error.localizedDescription); exit(3) }
        if checkOnly {
            do {
                struct Probe: Codable { let items: [Item] }
                _ = try await nas.post("api/transcriber/claim", ["limit": 1, "peek": true], as: Probe.self)
                log("已連上 NAS（\(nas.base.absoluteString)），語音模型就緒")
                exit(0)
            } catch { log("連不上 NAS：\(error.localizedDescription)"); exit(4) }
        }
        log("小幫手啟動：\(nas.worker) → \(nas.base.absoluteString)")
        var wait: UInt64 = 30
        var activity: NSObjectProtocol?
        while true {
            do {
                let items = try await nas.claim()
                if items.isEmpty {
                    // Queue is empty: let the Mac follow its own sleep settings again.
                    if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
                    try await Task.sleep(nanoseconds: 60_000_000_000); continue
                }
                // Stay awake while there is a backlog.
                if activity == nil { activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "轉換通話逐字稿") }
                for item in items {
                    let started = Date()
                    let file: URL
                    do { file = try await nas.audio(item) }
                    catch HelperError.http(let code, _) where code == 404 || code == 400 {
                        log("NAS 找不到音檔 \(item.day) \(item.key)")
                        try await nas.fail(item, "NAS 找不到這筆錄音的音檔"); continue
                    }
                    let segments: [Segment]
                    do { segments = try await transcribe(file) }
                    catch {
                        try? FileManager.default.removeItem(at: file)
                        log("轉換失敗 \(item.day) \(item.key)：\(error.localizedDescription)")
                        try await nas.fail(item, error.localizedDescription); continue
                    }
                    try? FileManager.default.removeItem(at: file)
                    do { try await nas.send(item, segments: segments) }
                    catch HelperError.http(let code, let body) where code == 400 {
                        log("NAS 拒收 \(item.day) \(item.key)：\(body)")
                        try await nas.fail(item, "NAS 拒收逐字稿：\(body)"); continue
                    }
                    log(String(format: "完成 %@ %@：%.0f 秒錄音，%d 段，耗時 %.1f 秒", item.day, item.key, item.seconds ?? 0, segments.count, Date().timeIntervalSince(started)))
                }
                wait = 30
            } catch {
                log("暫停 \(wait) 秒後重試：\(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                wait = min(wait * 2, 600)
            }
        }
    }
}
