import Foundation
import JavaScriptCore
import AVFoundation
import Accelerate
import CryptoKit
import CommonCrypto
import UIKit

// MARK: - Song model

struct Song: Identifiable, Equatable {
    let id: Int
    let name: String
    let singer: String
    let albumName: String
    let albumId: Int
    let coverURL: URL          // always present (filtered)
    let durationMs: Int
    let qualitys: [String]     // 128k / 320k / flac / flac24bit

    var interval: String {
        let s = durationMs / 1000
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// LX musicInfo (legacy format scripts expect).
    var musicInfo: [String: Any] {
        [
            "name": name, "singer": singer, "source": "wy",
            "songmid": id, "interval": interval,
            "albumName": albumName, "albumId": albumId,
            "img": coverURL.absoluteString, "typeUrl": [String: Any](),
            "types": qualitys.map { ["type": $0, "size": NSNull()] as [String: Any] },
            "_types": Dictionary(uniqueKeysWithValues:
                qualitys.map { ($0, ["size": NSNull()] as [String: Any]) }),
        ]
    }
}

// MARK: - NetEase search (official web API, no cookie needed)

enum NetEase {
    private static func request(_ urlString: String) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    static func suggest(_ keyword: String) async -> [String] {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let json = try? await request(
            "https://music.163.com/api/search/suggest/keyword?s=\(q)"),
              let result = json["result"] as? [String: Any],
              let matches = result["allMatch"] as? [[String: Any]] else { return [] }
        return matches.compactMap { $0["keyword"] as? String }
    }

    static func search(_ keyword: String, limit: Int = 30) async throws -> [Song] {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let json = try await request(
            "https://music.163.com/api/cloudsearch/pc?s=\(q)&type=1&limit=\(limit)&offset=0")
        guard let result = json["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]] else { return [] }
        return songs.compactMap { s in
            guard let id = s["id"] as? Int,
                  let name = s["name"] as? String,
                  let al = s["al"] as? [String: Any],
                  var pic = al["picUrl"] as? String, !pic.isEmpty else { return nil }
            if pic.hasPrefix("http://") { pic = "https://" + pic.dropFirst(7) }
            guard let cover = URL(string: pic) else { return nil }
            let singer = (s["ar"] as? [[String: Any]] ?? [])
                .compactMap { $0["name"] as? String }.joined(separator: "、")
            var qualitys: [String] = []
            if s["l"] is [String: Any] { qualitys.append("128k") }
            if s["h"] is [String: Any] { qualitys.append("320k") }
            if s["sq"] is [String: Any] { qualitys.append("flac") }
            if s["hr"] is [String: Any] { qualitys.append("flac24bit") }
            if qualitys.isEmpty { qualitys = ["128k"] }
            return Song(id: id, name: name, singer: singer,
                        albumName: al["name"] as? String ?? "",
                        albumId: al["id"] as? Int ?? 0,
                        coverURL: cover,
                        durationMs: s["dt"] as? Int ?? 0,
                        qualitys: qualitys)
        }
    }
}

// MARK: - LX custom source host (JavaScriptCore)

final class LXSource {
    let name: String
    private let context = JSContext()!
    private let queue = DispatchQueue(label: "lx.source")
    private var requestHandler: JSValue?
    private(set) var sources: [String: [String]] = [:]  // source -> qualitys
    private(set) var initError: String?

    init?(script: String) {
        // Parse metadata block; script must start with /**
        guard script.hasPrefix("/**") else { return nil }
        func meta(_ key: String) -> String? {
            for line in script.prefix(2000).split(separator: "\n") {
                let t = line.trimmingCharacters(in: CharacterSet(charactersIn: " *"))
                if t.hasPrefix("@\(key) ") {
                    return String(t.dropFirst(key.count + 2))
                        .trimmingCharacters(in: .whitespaces)
                }
            }
            return nil
        }
        name = meta("name") ?? "未命名音源"
        let info: [String: Any] = [
            "name": name,
            "description": meta("description") ?? "",
            "version": meta("version") ?? "",
            "author": meta("author") ?? "",
            "homepage": meta("homepage") ?? "",
            "rawScript": script,
        ]
        setupContext(info: info)
        var error: String?
        context.exceptionHandler = { _, exc in
            error = exc?.toString() ?? "unknown JS error"
        }
        queue.sync { _ = context.evaluateScript(script) }
        if sources.isEmpty {
            initError = error ?? "脚本未发送 inited"
            return nil
        }
    }

    private func setupContext(info: [String: Any]) {
        let lx = JSValue(newObjectIn: context)!
        lx.setValue(["request": "request", "inited": "inited",
                     "updateAlert": "updateAlert"], forProperty: "EVENT_NAMES")
        lx.setValue("2.0.0", forProperty: "version")
        lx.setValue("mobile", forProperty: "env")
        lx.setValue(info, forProperty: "currentScriptInfo")

        // lx.on
        let onBlock: @convention(block) (String, JSValue) -> JSValue = { [weak self] event, handler in
            if event == "request" { self?.requestHandler = handler }
            return JSValue(undefinedIn: self?.context)
        }
        lx.setValue(onBlock, forProperty: "on")

        // lx.send
        let sendBlock: @convention(block) (String, JSValue) -> JSValue = { [weak self] event, data in
            guard let self else { return JSValue(undefinedIn: nil) }
            if event == "inited",
               let dict = data.toDictionary(),
               let srcs = dict["sources"] as? [String: [String: Any]] {
                for (key, value) in srcs
                where ["kw", "kg", "tx", "wy", "mg", "local"].contains(key) {
                    let qualitys = (value["qualitys"] as? [String] ?? [])
                        .filter { ["128k", "320k", "flac", "flac24bit"].contains($0) }
                    self.sources[key] = qualitys
                }
            }
            return self.resolvedPromise()
        }
        lx.setValue(sendBlock, forProperty: "send")

        // lx.request
        let requestBlock: @convention(block) (String, JSValue, JSValue) -> JSValue = {
            [weak self] urlString, options, callback in
            guard let self else { return JSValue(undefinedIn: nil) }
            var cancelled = false
            let task = self.makeRequest(urlString: urlString, options: options) {
                err, resp, body in
                self.queue.async {
                    if !cancelled {
                        callback.call(withArguments: [err, resp, body])
                    }
                }
            }
            task.resume()
            let cancel: @convention(block) () -> Void = { cancelled = true; task.cancel() }
            return JSValue(object: cancel, in: self.context)
        }
        lx.setValue(requestBlock, forProperty: "request")

        lx.setValue(makeUtils(), forProperty: "utils")
        context.setObject(lx, forKeyedSubscript: "lx" as NSString)
        _ = context.evaluateScript("globalThis.lx = lx")

        // console + timers + atob/btoa
        let console = JSValue(newObjectIn: context)!
        for level in ["log", "info", "warn", "error"] {
            let block: @convention(block) (JSValue) -> Void = { v in
                NSLog("[LX] %@", v.toString() ?? "")
            }
            console.setValue(block, forProperty: level)
        }
        context.setObject(console, forKeyedSubscript: "console" as NSString)
        installTimers()
        _ = context.evaluateScript("""
        globalThis.atob = s => Buffer.from(s, 'base64').toString('binary');
        globalThis.btoa = s => Buffer.from(s, 'binary').toString('base64');
        """)
    }

    private func resolvedPromise() -> JSValue {
        context.evaluateScript("Promise.resolve()")
    }

    private var timers: [Int: DispatchWorkItem] = [:]
    private var timerSeq = 0
    private func installTimers() {
        let setTimeout: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, ms in
            guard let self else { return 0 }
            self.timerSeq += 1
            let id = self.timerSeq
            let item = DispatchWorkItem { fn.call(withArguments: []) }
            self.timers[id] = item
            self.queue.asyncAfter(deadline: .now() + ms / 1000, execute: item)
            return id
        }
        let clearTimeout: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers[id]?.cancel(); self?.timers[id] = nil
        }
        context.setObject(setTimeout, forKeyedSubscript: "setTimeout" as NSString)
        context.setObject(clearTimeout, forKeyedSubscript: "clearTimeout" as NSString)
        context.setObject(setTimeout, forKeyedSubscript: "setInterval" as NSString)
        context.setObject(clearTimeout, forKeyedSubscript: "clearInterval" as NSString)
    }

    private func makeRequest(urlString: String, options: JSValue,
                             done: @escaping (Any, Any, Any) -> Void)
        -> URLSessionDataTask {
        var req = URLRequest(url: URL(string: urlString) ?? URL(string: "https://invalid")!)
        let opts = options.isUndefined || options.isNull
            ? [:] : (options.toDictionary() ?? [:])
        req.httpMethod = (opts["method"] as? String ?? "get").uppercased()
        if let headers = opts["headers"] as? [String: Any] {
            for (k, v) in headers { req.setValue("\(v)", forHTTPHeaderField: k) }
        }
        if let body = opts["body"] {
            if let dict = body as? [String: Any] {
                let ct = req.value(forHTTPHeaderField: "Content-Type") ?? ""
                if ct.contains("json") {
                    req.httpBody = try? JSONSerialization.data(withJSONObject: dict)
                } else {
                    req.httpBody = dict.map {
                        "\($0.key)=\("\($0.value)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
                    }.joined(separator: "&").data(using: .utf8)
                    if ct.isEmpty {
                        req.setValue("application/x-www-form-urlencoded",
                                     forHTTPHeaderField: "Content-Type")
                    }
                }
            } else if let str = body as? String {
                req.httpBody = str.data(using: .utf8)
            }
        }
        if let form = opts["form"] as? [String: Any] {
            req.httpBody = form.map {
                "\($0.key)=\("\($0.value)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
            }.joined(separator: "&").data(using: .utf8)
            req.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        }
        if let timeout = opts["timeout"] as? Double {
            req.timeoutInterval = min(timeout / 1000, 60)
        }
        return URLSession.shared.dataTask(with: req) { data, response, error in
            if let error {
                done(error.localizedDescription, NSNull(), NSNull())
                return
            }
            let http = response as? HTTPURLResponse
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let body: Any = (try? JSONSerialization.jsonObject(
                with: Data(text.utf8))) ?? text
            let resp: [String: Any] = [
                "statusCode": http?.statusCode ?? 0,
                "statusMessage": HTTPURLResponse.localizedString(
                    forStatusCode: http?.statusCode ?? 0),
                "headers": http?.allHeaderFields as? [String: Any] ?? [:],
                "body": body,
            ]
            done(NSNull(), resp, body)
        }
    }

    private func makeUtils() -> JSValue {
        let utils = JSValue(newObjectIn: context)!
        let crypto = JSValue(newObjectIn: context)!
        let md5: @convention(block) (String) -> String = { str in
            Insecure.MD5.hash(data: Data(str.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        crypto.setValue(md5, forProperty: "md5")
        let randomBytes: @convention(block) (Int) -> [UInt8] = { size in
            (0..<size).map { _ in UInt8.random(in: 0...255) }
        }
        crypto.setValue(randomBytes, forProperty: "randomBytes")
        let aes: @convention(block) (JSValue, String, JSValue, JSValue) -> [UInt8] = {
            buf, mode, key, iv in
            let data = Self.bytes(from: buf)
            let keyBytes = Self.bytes(from: key)
            let ivBytes = Self.bytes(from: iv)
            let ecb = mode.contains("ecb")
            var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
            var outLen = 0
            let status = CCCrypt(
                CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                CCOptions(ecb ? kCCOptionECBMode : kCCOptionPKCS7Padding),
                keyBytes, keyBytes.count,
                ecb ? nil : ivBytes,
                data, data.count, &out, out.count, &outLen)
            return status == kCCSuccess ? Array(out.prefix(outLen)) : []
        }
        crypto.setValue(aes, forProperty: "aesEncrypt")
        let rsa: @convention(block) (JSValue, String) -> [UInt8] = { buf, pem in
            Self.rsaEncrypt(data: Self.bytes(from: buf), pem: pem)
        }
        crypto.setValue(rsa, forProperty: "rsaEncrypt")
        utils.setValue(crypto, forProperty: "crypto")

        let buffer = JSValue(newObjectIn: context)!
        let from: @convention(block) (JSValue, JSValue) -> [UInt8] = { value, enc in
            if value.isArray { return Self.bytes(from: value) }
            let str = value.toString() ?? ""
            switch enc.toString() {
            case "hex":
                var bytes: [UInt8] = []
                var idx = str.startIndex
                while idx < str.endIndex {
                    let next = str.index(idx, offsetBy: 2, limitedBy: str.endIndex)
                        ?? str.endIndex
                    bytes.append(UInt8(str[idx..<next], radix: 16) ?? 0)
                    idx = next
                }
                return bytes
            case "base64":
                return [UInt8](Data(base64Encoded: str) ?? Data())
            default:
                return [UInt8](str.utf8)
            }
        }
        buffer.setValue(from, forProperty: "from")
        let bufToString: @convention(block) (JSValue, String) -> String = { buf, format in
            let bytes = Self.bytes(from: buf)
            switch format {
            case "hex": return bytes.map { String(format: "%02x", $0) }.joined()
            case "base64": return Data(bytes).base64EncodedString()
            default: return String(bytes: bytes, encoding: .utf8) ?? ""
            }
        }
        buffer.setValue(bufToString, forProperty: "bufToString")
        utils.setValue(buffer, forProperty: "buffer")

        let zlib = JSValue(newObjectIn: context)!
        let inflate: @convention(block) (JSValue) -> JSValue = { [weak self] buf in
            guard let self else { return JSValue(undefinedIn: nil) }
            let data = Data(Self.bytes(from: buf))
            let out = (try? (data as NSData).decompressed(using: .zlib)) as Data?
            let bytes = out.map { [UInt8]($0) } ?? []
            let promise = self.context.evaluateScript(
                "Promise.resolve(arguments[0])")
            return promise?.call(withArguments: [bytes]) ?? self.resolvedPromise()
        }
        zlib.setValue(inflate, forProperty: "inflate")
        utils.setValue(zlib, forProperty: "zlib")
        return utils
    }

    private static func bytes(from value: JSValue) -> [UInt8] {
        if let array = value.toArray() {
            return array.map { UInt8(truncatingIfNeeded: ($0 as? NSNumber)?.intValue ?? 0) }
        }
        return [UInt8]((value.toString() ?? "").utf8)
    }

    private static func rsaEncrypt(data: [UInt8], pem: String) -> [UInt8] {
        let b64 = pem.components(separatedBy: "\n")
            .filter { !$0.contains("-----") }.joined()
        guard let keyData = Data(base64Encoded: b64),
              let key = SecKeyCreateWithData(
                keyData as CFData,
                [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                 kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary,
                nil) else { return [] }
        var padded = [UInt8](repeating: 0, count: max(128 - data.count, 0)) + data
        if padded.count > 128 { padded = Array(padded.suffix(128)) }
        var out = [UInt8](repeating: 0, count: 128)
        var outLen = out.count
        let status = SecKeyEncrypt(key, .sigRaw, padded, padded.count, &out, &outLen)
        return status == errSecSuccess ? Array(out.prefix(outLen)) : []
    }

    /// Ask the script for a playback URL.
    func musicURL(song: Song, quality: String) async throws -> URL {
        guard let handler = requestHandler else {
            throw NSError(domain: "LX", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "音源未就绪"])
        }
        let payload: [String: Any] = [
            "source": "wy", "action": "musicUrl",
            "info": ["type": quality, "musicInfo": song.musicInfo],
        ]
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard let promise = handler.call(withArguments: [payload]),
                      promise.hasProperty("then") else {
                    cont.resume(throwing: NSError(
                        domain: "LX", code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "脚本未返回 Promise"]))
                    return
                }
                var done = false
                let onOK: @convention(block) (JSValue) -> Void = { value in
                    guard !done else { return }; done = true
                    if let str = value.toString(), let url = URL(string: str),
                       str.hasPrefix("http") {
                        cont.resume(returning: url)
                    } else {
                        cont.resume(throwing: NSError(
                            domain: "LX", code: 3,
                            userInfo: [NSLocalizedDescriptionKey: "脚本返回的链接无效"]))
                    }
                }
                let onErr: @convention(block) (JSValue) -> Void = { value in
                    guard !done else { return }; done = true
                    cont.resume(throwing: NSError(
                        domain: "LX", code: 4,
                        userInfo: [NSLocalizedDescriptionKey:
                            value.toString() ?? "取链失败"]))
                }
                _ = promise.invokeMethod("then", withArguments: [onOK, onErr])
                self.queue.asyncAfter(deadline: .now() + 20) {
                    if !done {
                        done = true
                        cont.resume(throwing: NSError(
                            domain: "LX", code: 5,
                            userInfo: [NSLocalizedDescriptionKey: "取链超时"]))
                    }
                }
            }
        }
    }
}

// MARK: - Player with real audio metering (FFT bands)

@MainActor
final class MusicPlayer: ObservableObject {
    @Published var currentSong: Song?
    @Published var isPlaying = false
    @Published var levels = BackdropAudioLevels.zero
    @Published var statusMessage: String?
    @Published var currentTime: Double = 0

    private var player: AVPlayer?
    private var levelTimer: Timer?
    private let meter = AudioMeter()
    private var timeObserver: Any?

    func play(song: Song, url: URL) {
        let item = AVPlayerItem(url: url)
        meter.attach(to: item)
        if player == nil {
            player = AVPlayer(playerItem: item)
        } else {
            player?.replaceCurrentItem(with: item)
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player?.play()
        currentTime = 0
        if timeObserver == nil {
            timeObserver = player?.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.05, preferredTimescale: 600),
                queue: .main) { [weak self] time in
                Task { @MainActor in self?.currentTime = time.seconds }
            }
        }
        currentSong = song
        isPlaying = true
        startMetering()
    }

    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
    }

    func toggle() {
        guard let player else { return }
        if isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
    }

    private func startMetering() {
        levelTimer?.invalidate()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30,
                                          repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isPlaying {
                    self.levels = self.meter.levels
                } else {
                    // Decay instead of snapping to zero (pause jitter).
                    let d = 0.85
                    self.levels = BackdropAudioLevels(
                        bass: self.levels.bass * d,
                        lowMid: self.levels.lowMid * d,
                        midHigh: self.levels.midHigh * d,
                        presence: self.levels.presence * d)
                }
            }
        }
    }
}

/// MTAudioProcessingTap + FFT band energies.
final class AudioMeter {
    private(set) var levels = BackdropAudioLevels.zero
    private var tap: MTAudioProcessingTap?

    func attach(to item: AVPlayerItem) {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, clientInfo, tapStorageOut in tapStorageOut.pointee = clientInfo },
            finalize: { _ in },
            prepare: { _, _, _ in },
            unprepare: { _ in },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
                let meter = Unmanaged<AudioMeter>.fromOpaque(
                    MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                meter.process(bufferList: bufferListInOut,
                              frames: Int(numberFramesOut.pointee))
            })
        var newTap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &newTap)
        guard status == noErr, let newTap else { return }
        tap = newTap
        let params = AVMutableAudioMixInputParameters(track: nil)
        params.audioTapProcessor = newTap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
    }

    private func process(bufferList: UnsafeMutablePointer<AudioBufferList>,
                         frames: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let buffer = abl.first, let data = buffer.mData else { return }
        let count = min(frames, Int(buffer.mDataByteSize) / 4)
        guard count >= 512 else { return }
        let samples = data.bindMemory(to: Float.self, capacity: count)
        let n = 1024
        var windowed = [Float](repeating: 0, count: n)
        let take = min(n, count)
        for i in 0..<take { windowed[i] = samples[i] }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        vDSP_vmul(windowed, 1, window, 1, &windowed, 1, vDSP_Length(n))
        guard let setup = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2)) else { return }
        defer { vDSP_destroy_fftsetup(setup) }
        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!,
                                            imagp: ip.baseAddress!)
                windowed.withUnsafeBufferPointer { wp in
                    wp.baseAddress!.withMemoryRebound(
                        to: DSPComplex.self, capacity: n / 2) { cp in
                        vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, 10, FFTDirection(kFFTDirection_Forward))
                var mags = [Float](repeating: 0, count: n / 2)
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(n / 2))
                // 44.1kHz, bin width ~43Hz: bass <250, lowMid <2k,
                // midHigh <6k, presence above.
                func band(_ lo: Int, _ hi: Int) -> Double {
                    let slice = mags[lo..<min(hi, mags.count)]
                    guard !slice.isEmpty else { return 0 }
                    let avg = slice.reduce(0, +) / Float(slice.count)
                    return min(max(Double(log10(avg + 1) / 3.5), 0), 1)
                }
                levels = BackdropAudioLevels(
                    bass: band(1, 6), lowMid: band(6, 46),
                    midHigh: band(46, 140), presence: band(140, 400))
            }
        }
    }
}
