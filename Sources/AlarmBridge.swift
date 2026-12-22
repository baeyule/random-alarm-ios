import Foundation
import SwiftUI
import AlarmKit
import ActivityKit
import AppIntents
import AVFoundation
import WebKit

struct RAMeta: AlarmMetadata {
    var label: String = ""
}

struct RAConfig: Codable {
    struct Item: Codable {
        var id: String
        var time: String
        var days: [Int]?
        var on: Bool?
        var label: String?
        var since: Double?
    }
    struct Song: Codable {
        var id: String
        var name: String
        var url: String
    }
    var master: Bool?
    var snoozeMin: Int?
    var alarms: [Item]?
    var songs: [Song]?
}

/// Turns the web app's alarms into real system alarms (AlarmKit), each with a random song as its sound.
@MainActor
final class AlarmBridge {
    static let shared = AlarmBridge()
    weak var web: WKWebView?

    private let manager = AlarmManager.shared
    private let defaults = UserDefaults.standard
    private var applying = false
    private var again = false
    private let gold = Color(red: 0.89, green: 0.71, blue: 0.58)

    private var soundsDir: URL {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let dir = lib.appendingPathComponent("Sounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func soundName(_ id: String) -> String {
        "ra-" + id.filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".caf"
    }

    var config: RAConfig? {
        guard let s = defaults.string(forKey: "config"), let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RAConfig.self, from: d)
    }

    func receive(_ json: String) {
        guard let d = json.data(using: .utf8), (try? JSONDecoder().decode(RAConfig.self, from: d)) != nil else { return }
        if defaults.string(forKey: "config") == json { return }
        defaults.set(json, forKey: "config")
        Task { await apply() }
    }

    // MARK: permission

    func authorized() async -> Bool {
        switch manager.authorizationState {
        case .authorized: return true
        case .denied: return false
        case .notDetermined:
            let state = try? await manager.requestAuthorization()
            return state == .authorized
        @unknown default: return false
        }
    }

    func report() {
        let ok = manager.authorizationState != .denied
        let ready = (config?.songs ?? []).filter { FileManager.default.fileExists(atPath: soundsDir.appendingPathComponent(soundName($0.id)).path) }.count
        web?.evaluateJavaScript("window.raNativeInfo && window.raNativeInfo({authorized: \(ok), songsReady: \(ready)})")
    }

    // MARK: songs -> short alarm sounds (system alarm sounds are clips, so each song becomes a 29-second highlight)

    private func prepareSounds(_ songs: [RAConfig.Song]) async {
        let fm = FileManager.default
        var keep = Set<String>()
        for s in songs {
            let name = soundName(s.id)
            keep.insert(name)
            let dst = soundsDir.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) { continue }
            guard let url = URL(string: s.url) else { continue }
            do {
                let (tmp, resp) = try await URLSession.shared.download(from: url)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }
                let src = tmp.deletingPathExtension().appendingPathExtension((s.url as NSString).pathExtension.isEmpty ? "mp3" : (s.url as NSString).pathExtension)
                try? fm.removeItem(at: src)
                try fm.moveItem(at: tmp, to: src)
                try Self.makeClip(from: src, to: dst)
                try? fm.removeItem(at: src)
            } catch {
                try? fm.removeItem(at: dst)
            }
        }
        if let files = try? fm.contentsOfDirectory(atPath: soundsDir.path) {
            for f in files where f.hasPrefix("ra-") && !keep.contains(f) && f != "ra-test.caf" {
                try? fm.removeItem(at: soundsDir.appendingPathComponent(f))
            }
        }
    }

    nonisolated static func makeClip(from src: URL, to dst: URL) throws {
        let input = try AVAudioFile(forReading: src)
        let format = input.processingFormat
        let rate = format.sampleRate
        let total = input.length
        let clip = AVAudioFramePosition(29 * rate)
        var start = min(AVAudioFramePosition(Double(total) * 0.25), AVAudioFramePosition(45 * rate))
        if start + clip > total { start = max(0, total - clip) }
        input.framePosition = start
        let count = AVAudioFrameCount(min(clip, total - start))
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw NSError(domain: "clip", code: 1)
        }
        try input.read(into: buffer, frameCount: count)
        if let data = buffer.floatChannelData {
            let n = Int(buffer.frameLength), ramp = min(n / 4, Int(rate * 1.5))
            for ch in 0..<Int(format.channelCount) {
                for i in 0..<ramp {
                    let g = Float(i) / Float(ramp)
                    data[ch][i] *= g
                    data[ch][n - 1 - i] *= g
                }
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        try? FileManager.default.removeItem(at: dst)
        let out = try AVAudioFile(forWriting: dst, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try out.write(from: buffer)
    }

    // MARK: scheduling

    private func readySounds() -> [(name: String, title: String)] {
        (config?.songs ?? []).compactMap { s in
            let n = soundName(s.id)
            return FileManager.default.fileExists(atPath: soundsDir.appendingPathComponent(n).path) ? (n, s.name) : nil
        }
    }

    private func occurrences(_ cfg: RAConfig, days: Int = 14, limit: Int = 50) -> [(Date, String, String)] {
        guard cfg.master ?? true else { return [] }
        let cal = Calendar.current, now = Date()
        var out: [(Date, String, String)] = []
        for a in cfg.alarms ?? [] where a.on ?? true {
            let parts = a.time.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2 else { continue }
            let since = Date(timeIntervalSince1970: (a.since ?? 0) / 1000)
            let wd = a.days ?? []
            for i in 0..<days {
                guard let day = cal.date(byAdding: .day, value: i, to: now),
                      let t = cal.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: day) else { continue }
                if t <= now || t <= since { continue }
                if wd.isEmpty { out.append((t, a.id, a.label ?? "")); break }
                if wd.contains(cal.component(.weekday, from: t) - 1) { out.append((t, a.id, a.label ?? "")) }
            }
        }
        return Array(out.sorted { $0.0 < $1.0 }.prefix(limit))
    }

    private func configuration(at date: Date, label: String, sound: (name: String, title: String)?, snoozeID: String) -> AlarmManager.AlarmConfiguration<RAMeta> {
        let title = [label.isEmpty ? "랜덤 알람" : label, sound?.title ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let stop = AlarmButton(text: "끄기", textColor: .black, systemImageName: "stop.fill")
        let snooze = AlarmButton(text: "다시", textColor: .white, systemImageName: "repeat")
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: title), stopButton: stop, secondaryButton: snooze, secondaryButtonBehavior: .custom)
        let attrs = AlarmAttributes<RAMeta>(presentation: AlarmPresentation(alert: alert), metadata: RAMeta(label: label), tintColor: gold)
        let snd: AlertConfiguration.AlertSound = sound.map { .named($0.name) } ?? .default
        return .alarm(schedule: .fixed(date), attributes: attrs, secondaryIntent: SnoozeIntent(label: label), sound: snd)
    }

    private var recent: [String] {
        get { defaults.stringArray(forKey: "recent") ?? [] }
        set { defaults.set(Array(newValue.prefix(20)), forKey: "recent") }
    }

    private func pick(_ pool: [(name: String, title: String)]) -> (name: String, title: String)? {
        guard !pool.isEmpty else { return nil }
        let avoid = Set(recent.prefix(pool.count / 2))
        let fresh = pool.filter { !avoid.contains($0.name) }
        let s = (fresh.isEmpty ? pool : fresh).randomElement()!
        recent = [s.name] + recent.filter { $0 != s.name }
        return s
    }

    func apply() async {
        if applying { again = true; return }
        applying = true
        defer { applying = false; if again { again = false; Task { await apply() } } }
        guard let cfg = config else { return }
        await prepareSounds(cfg.songs ?? [])
        guard await authorized() else { report(); return }
        let snoozeIDs = Set(defaults.stringArray(forKey: "snoozeIDs") ?? [])
        if let existing = try? manager.alarms {
            for a in existing where !snoozeIDs.contains(a.id.uuidString) { try? manager.cancel(id: a.id) }
        }
        let pool = readySounds()
        for (date, _, label) in occurrences(cfg) {
            let id = UUID()
            _ = try? await manager.schedule(id: id, configuration: configuration(at: date, label: label, sound: pick(pool), snoozeID: id.uuidString))
        }
        report()
    }

    func scheduleSnooze(label: String) async {
        let minutes = max(1, min(60, config?.snoozeMin ?? 5))
        let id = UUID()
        let at = Date().addingTimeInterval(TimeInterval(minutes * 60))
        _ = try? await manager.schedule(id: id, configuration: configuration(at: at, label: label, sound: pick(readySounds()), snoozeID: id.uuidString))
        defaults.set(Array(((defaults.stringArray(forKey: "snoozeIDs") ?? []) + [id.uuidString]).suffix(10)), forKey: "snoozeIDs")
    }

    func scheduleTest() async {
        guard await authorized() else { report(); return }
        let id = UUID()
        _ = try? await manager.schedule(id: id, configuration: configuration(at: Date().addingTimeInterval(5), label: "미리보기", sound: pick(readySounds()), snoozeID: id.uuidString))
    }
}

/// "다시" button on the alarm: rings again after the snooze time, with another random song.
struct SnoozeIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "다시 울리기"
    static var openAppWhenRun: Bool = false

    @Parameter(title: "이름")
    var label: String

    init() { label = "" }
    init(label: String) { self.label = label }

    func perform() async throws -> some IntentResult {
        await AlarmBridge.shared.scheduleSnooze(label: label)
        return .result()
    }
}
