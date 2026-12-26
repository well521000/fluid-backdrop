import Foundation
import SwiftUI

// MARK: - Lyric model

struct LyricWord: Identifiable {
    let id = UUID()
    let start: Double      // seconds
    let duration: Double
    let text: String
}

struct LyricLine: Identifiable {
    let id = UUID()
    let start: Double
    let duration: Double
    let words: [LyricWord]
    var translation: String?
    var text: String { words.map(\.text).joined() }
    var end: Double { start + duration }
}

// MARK: - NetEase lyric fetch + parse (yrc word-by-word, lrc fallback)

enum NetEaseLyrics {
    static func fetch(songId: Int) async -> [LyricLine] {
        let urlString = "https://music.163.com/api/song/lyric/v1?cp=false&lv=0&tv=0&rv=0&kv=0&yv=-1&ytv=-1&yrv=-1&id=\(songId)"
        guard let url = URL(string: urlString) else { return [] }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [] }
        func track(_ key: String) -> String? {
            guard let dict = json[key] as? [String: Any],
                  let lyric = dict["lyric"] as? String, !lyric.isEmpty else { return nil }
            return lyric
        }
        var lines: [LyricLine]
        if let yrc = track("yrc") {
            lines = parseYRC(yrc)
        } else if let lrc = track("lrc") {
            lines = parseLRC(lrc)
        } else {
            return []
        }
        if let tlyric = track("ytlrc") ?? track("tlyric") {
            let translations = parseLRC(tlyric)
            for i in lines.indices {
                if let match = translations.min(by: {
                    abs($0.start - lines[i].start) < abs($1.start - lines[i].start)
                }), abs(match.start - lines[i].start) < 0.5 {
                    lines[i].translation = match.text
                }
            }
        }
        return lines.sorted { $0.start < $1.start }
    }

    static func parseYRC(_ raw: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        let lineRegex = try! NSRegularExpression(
            pattern: #"^\[(\d+),(\d+)\](.*)$"#)
        let wordRegex = try! NSRegularExpression(
            pattern: #"\((\d+),(\d+),\d+\)([^(]*)"#)
        for rawLine in raw.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("{") { continue }  // credit metadata
            let ns = line as NSString
            guard let m = lineRegex.firstMatch(
                in: line, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges == 4 else { continue }
            let startMs = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let durMs = Double(ns.substring(with: m.range(at: 2))) ?? 0
            let rest = ns.substring(with: m.range(at: 3))
            let restNS = rest as NSString
            var words: [LyricWord] = []
            for wm in wordRegex.matches(
                in: rest, range: NSRange(location: 0, length: restNS.length)) {
                let wStart = (Double(restNS.substring(with: wm.range(at: 1))) ?? 0) / 1000
                let wDur = max((Double(restNS.substring(with: wm.range(at: 2))) ?? 0) / 1000, 0.001)
                let text = restNS.substring(with: wm.range(at: 3))
                if !text.isEmpty {
                    words.append(LyricWord(start: wStart, duration: wDur, text: text))
                }
            }
            if !words.isEmpty {
                lines.append(LyricLine(start: startMs / 1000,
                                       duration: max(durMs / 1000, 0.1),
                                       words: words))
            }
        }
        return lines
    }

    static func parseLRC(_ raw: String) -> [LyricLine] {
        var entries: [(Double, String)] = []
        let regex = try! NSRegularExpression(
            pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#)
        for rawLine in raw.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("{") { continue }
            let ns = line as NSString
            let matches = regex.matches(
                in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let text = ns.substring(from: last.range.location + last.range.length)
                .trimmingCharacters(in: .whitespaces)
            for m in matches {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
                var frac = 0.0
                if m.range(at: 3).location != NSNotFound {
                    var digits = ns.substring(with: m.range(at: 3))
                    while digits.count < 3 { digits += "0" }
                    frac = (Double(digits) ?? 0) / 1000
                }
                entries.append((min * 60 + sec + frac, text))
            }
        }
        entries.sort { $0.0 < $1.0 }
        var lines: [LyricLine] = []
        for (i, entry) in entries.enumerated() where !entry.1.isEmpty {
            let next = i + 1 < entries.count ? entries[i + 1].0 : entry.0 + 4
            let duration = max(next - entry.0, 0.5)
            // Pseudo word timing: split evenly across characters.
            let chars = Array(entry.1)
            let per = duration / Double(max(chars.count, 1))
            let words = chars.enumerated().map { j, ch in
                LyricWord(start: entry.0 + Double(j) * per,
                          duration: per, text: String(ch))
            }
            lines.append(LyricLine(start: entry.0, duration: duration, words: words))
        }
        return lines
    }
}

// MARK: - Lyrics page (MelismaKit parameters)

struct LyricsPage: View {
    let lines: [LyricLine]
    let songName: String?
    @ObservedObject var player: MusicPlayer
    @State private var browsing = false
    @State private var browseTask: Task<Void, Never>?

    private var currentIndex: Int {
        let t = player.currentTime - 0.100  // built-in calibration
        var idx = 0
        for (i, line) in lines.enumerated() where line.start <= t { idx = i }
        return lines.isEmpty ? -1 : idx
    }

    var body: some View {
        GeometryReader { geo in
            let fontSize: CGFloat = geo.size.width <= 500 ? 30
                : (geo.size.width <= 900 ? 36 : 44)
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: geo.size.height * 0.32)
                        if lines.isEmpty {
                            Text(songName == nil ? "先去搜索页点一首歌" : "暂无歌词")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.5))
                                .padding(.horizontal, 20)
                        }
                        ForEach(Array(lines.enumerated()), id: \.element.id) { i, line in
                            lyricRow(line: line, index: i, fontSize: fontSize)
                                .id(i)
                                .onTapGesture { player.seek(to: line.start) }
                        }
                        Color.clear.frame(height: geo.size.height * 0.6)
                    }
                }
                .mask(
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: geo.size.height * 0.08)
                        Color.black
                        LinearGradient(colors: [.black, .clear],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: geo.size.height * 0.14)
                    }
                )
                .simultaneousGesture(DragGesture().onChanged { _ in
                    browsing = true
                    browseTask?.cancel()
                }.onEnded { _ in
                    browseTask = Task {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if !Task.isCancelled { browsing = false }
                    }
                })
                .onChange(of: currentIndex) { _, idx in
                    guard idx >= 0, !browsing else { return }
                    withAnimation(.spring(response: 0.55, dampingFraction: 0.85)) {
                        proxy.scrollTo(idx, anchor: UnitPoint(x: 0.5, y: 0.32))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func lyricRow(line: LyricLine, index: Int, fontSize: CGFloat) -> some View {
        let distance = index - currentIndex
        let isCurrent = distance == 0
        let blur: CGFloat = (browsing || isCurrent) ? 0
            : (distance < 0 ? 4.5 : min(4.5, 1.25 + 1.25 * CGFloat(distance)))
        VStack(alignment: .leading, spacing: 0) {
            if isCurrent {
                TimelineView(.animation) { _ in
                    wordSweep(line: line, fontSize: fontSize)
                }
            } else {
                Text(line.text)
                    .font(.system(size: fontSize, weight: .heavy))
                    .foregroundStyle(.white.opacity(0.36))
            }
            if let translation = line.translation, !translation.isEmpty {
                Text(translation)
                    .font(.system(size: max(8, fontSize * 0.55)))
                    .foregroundStyle(.white.opacity(isCurrent ? 0.85 : 0.37))
            }
        }
        .lineSpacing(fontSize * 0.42)
        .padding(.vertical, fontSize * 0.4)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(0.8 * (isCurrent ? 1.0 : (browsing ? 0.85 : 0.8)))
        .blur(radius: blur)
        .scaleEffect(isCurrent || !player.isPlaying ? 1.0 : 0.98,
                     anchor: .leading)
        .offset(y: rowOffset(distance: distance))
        .animation(.spring(response: 0.55, dampingFraction: 0.85)
            .delay(staggerDelay(distance: distance)),
                   value: currentIndex)
        .animation(.easeInOut(duration: 0.42), value: isCurrent)
    }

    /// Multi-line stagger: rows farther from focus lag and travel more.
    private func staggerDelay(distance: Int) -> Double {
        var delay = 0.07
        var step = 0.05
        for _ in 0..<abs(distance) { delay += step; step /= 1.05 }
        return delay
    }

    private func rowOffset(distance: Int) -> CGFloat {
        // Displacement grows with distance, capped; sign follows side.
        let magnitude = min(CGFloat(abs(distance)) * 6, 24)
        return distance == 0 ? 0 : (distance > 0 ? magnitude : -magnitude) * 0.35
    }

    /// Word-by-word karaoke sweep with feathered edge.
    private func wordSweep(line: LyricLine, fontSize: CGFloat) -> some View {
        let t = player.currentTime - 0.100
        // Cursor position as fraction of line width, interpolated
        // through word timings weighted by character count.
        let totalChars = max(line.words.reduce(0) { $0 + $1.text.count }, 1)
        var doneChars = 0.0
        for word in line.words {
            let p = min(max((t - word.start) / word.duration, 0), 1)
            doneChars += Double(word.text.count) * p
        }
        let fraction = doneChars / Double(totalChars)
        // Feather width 1.42em relative to typical line width.
        let feather = 0.18
        return ZStack(alignment: .leading) {
            Text(line.text)
                .foregroundStyle(.white.opacity(0.343))
            Text(line.text)
                .foregroundStyle(.white)
                .mask(
                    GeometryReader { geo in
                        LinearGradient(
                            stops: [
                                .init(color: .black,
                                      location: max(fraction - feather / 2, 0)),
                                .init(color: .clear,
                                      location: min(fraction + feather / 2, 1)),
                            ],
                            startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width)
                    }
                )
        }
        .font(.system(size: fontSize, weight: .heavy))
    }
}
