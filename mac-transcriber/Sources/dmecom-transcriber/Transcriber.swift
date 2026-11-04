// DMECOM transcript helper: asks the NAS for calls, transcribes them on this Mac
// with Apple's on-device speech recognition (zh-TW), guesses who spoke when with
// FluidAudio's offline diarizer, and sends the labelled text back.
import AVFoundation
import FluidAudio
import Foundation
import Speech

struct Config: Codable { var url: String; var token: String; var worker: String? }
struct Item: Codable { let day: String; let key: String; let version: String; let seconds: Double? }
struct Claim: Codable { let items: [Item] }
struct Segment: Codable { let start: Double; let end: Double; let text: String; var speaker: String? }
struct Word { let start: Double; let end: Double; let text: String }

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
// Bump when the output changes, so the NAS re-offers older transcripts.
let engine = "apple-speech-zh-TW+fluidaudio-diar-1"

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
    func claim() async throws -> [Item] { try await post("api/transcriber/claim", ["limit": 5, "engine": engine], as: Claim.self).items }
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
        let segs = segments.map { seg -> [String: Any] in
            var d: [String: Any] = ["start": seg.start, "end": seg.end, "text": seg.text]
            if let s = seg.speaker { d["speaker"] = s }
            return d
        }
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

/// Recognized words with their own time ranges.
func recognize(_ url: URL) async throws -> [Word] {
    let transcriber = makeTranscriber()
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let file = try AVAudioFile(forReading: url)
    let collect = Task { () -> [Word] in
        var out: [Word] = []
        for try await r in transcriber.results {
            for run in r.text.runs {
                let text = String(r.text[run.range].characters)
                if let range = run.audioTimeRange, range.start.seconds.isFinite, range.end.seconds.isFinite {
                    out.append(Word(start: max(0, range.start.seconds), end: max(0, range.end.seconds), text: text))
                } else if let last = out.popLast() {
                    // Punctuation and spaces carry no time range: keep them with the previous word.
                    out.append(Word(start: last.start, end: last.end, text: last.text + text))
                } else if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    out.append(Word(start: r.range.start.seconds, end: r.range.start.seconds, text: text))
                }
            }
        }
        return out
    }
    try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
    return try await collect.value
}

final class Diarizer {
    private var manager: OfflineDiarizerManager?
    func prepare() async throws {
        if manager != nil { return }
        var config = OfflineDiarizerConfig()
        config.clustering.maxSpeakers = 3
        let m = OfflineDiarizerManager(config: config)
        try await m.prepareModels()
        manager = m
    }
    /// (start, end, speaker id) turns, or nil when diarization is unavailable.
    func turns(_ url: URL) async -> [(Double, Double, String)]? {
        do {
            try await prepare()
            guard let m = manager else { return nil }
            return try await m.process(url).segments.map { (Double($0.startTimeSeconds), Double($0.endTimeSeconds), $0.speakerId) }
        } catch {
            log("說話者分離失敗，這通只存文字：\(error.localizedDescription)")
            return nil
        }
    }
}

let sentenceEnd: Set<Character> = ["。", "？", "！", "，", "?", "!", ","]

/// Group words into lines: a new line when the speaker changes, or after ~20 s at a pause mark.
func lines(_ words: [Word], _ turns: [(Double, Double, String)]?) -> [Segment] {
    func speaker(_ w: Word) -> String? {
        guard let turns, !turns.isEmpty else { return nil }
        let mid = (w.start + w.end) / 2
        if let t = turns.first(where: { $0.0 <= mid && mid <= $0.1 }) { return t.2 }
        return turns.min(by: { min(abs($0.0 - mid), abs($0.1 - mid)) < min(abs($1.0 - mid), abs($1.1 - mid)) })?.2
    }
    var out: [Segment] = []
    var text = "", start = 0.0, end = 0.0, current: String? = nil
    func flush() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { out.append(Segment(start: start, end: end, text: t, speaker: current)) }
        text = ""
    }
    for w in words {
        let s = speaker(w)
        if text.isEmpty { start = w.start; current = s }
        else if s != current || (end - start > 20 && text.last.map { sentenceEnd.contains($0) } == true) {
            flush(); start = w.start; current = s
        }
        text += w.text; end = max(end, w.end)
    }
    flush()
    // Friendly labels in order of first appearance: A, B, C. The recorder's own
    // opening announcement ("歡迎來電…") is labelled separately when it stands alone.
    var names: [String: String] = [:]
    for i in out.indices {
        guard let id = out[i].speaker else { continue }
        if i == 0 && out[i].text.contains("歡迎來電") && out[i].end < 12 && out.count > 1 { out[i].speaker = "宣告"; continue }
        if names[id] == nil { names[id] = String(UnicodeScalar(UInt8(65 + min(names.count, 25)))) }
        out[i].speaker = names[id]
    }
    return out
}

func transcribe(_ url: URL, diarizer: Diarizer) async throws -> [Segment] {
    let words = try await recognize(url)
    if words.isEmpty { return [] }
    return lines(words, await diarizer.turns(url))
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
        let diarizer = Diarizer()
        do { try await diarizer.prepare() } catch { log("說話者分離模型載入失敗，先只轉文字：\(error.localizedDescription)") }
        if checkOnly {
            do {
                struct Probe: Codable { let items: [Item] }
                _ = try await nas.post("api/transcriber/claim", ["limit": 1, "peek": true], as: Probe.self)
                log("已連上 NAS（\(nas.base.absoluteString)），語音與說話者模型就緒")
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
                    do { segments = try await transcribe(file, diarizer: diarizer) }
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
