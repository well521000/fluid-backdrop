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

// MARK: - Lyrics page (per-row spring tracks)

/// One row's spring state: absolute y, velocity, pending stagger delay.
private struct RowSpring {
    var y: CGFloat
    var velocity: CGFloat = 0
    var target: CGFloat
    var delay: Double = 0
    var scale: CGFloat = 0.98
    var scaleVelocity: CGFloat = 0
    var scaleTarget: CGFloat = 0.98
}

/// Drives every row on its own spring track with a display link.
/// Pauses itself once everything settles and playback is stopped.
@MainActor
private final class LyricSpringEngine: ObservableObject {
    @Published private(set) var rows: [RowSpring] = []
    private var link: CADisplayLink?
    private var lastTime: CFTimeInterval = 0
    var playing = false

    func configure(targets: [CGFloat], focus: Int, viewportHeight: CGFloat,
                   scales: [CGFloat], immediate: Bool = false) {
        if rows.count != targets.count {
            // Entrance: start below the viewport, staggered by distance.
            rows = targets.enumerated().map { i, target in
                RowSpring(y: viewportHeight * 2, target: target,
                          delay: min(0.28, Double(abs(i - focus)) * 0.04),
                          scale: 0.94, scaleTarget: scales[i])
            }
        } else {
            for i in targets.indices {
                if abs(rows[i].target - targets[i]) > 0.5 {
                    rows[i].target = targets[i]
                    rows[i].delay = immediate ? 0 : Self.staggerDelay(distance: i - focus)
                }
                rows[i].scaleTarget = scales[i]
            }
        }
        start()
    }

    static func staggerDelay(distance: Int) -> Double {
        if distance < 0 { return min(0.01 * Double(abs(distance)), 0.02) }
        if distance == 0 { return 0.07 }
        var delay = 0.07
        var step = 0.05
        for _ in 0..<distance { delay += step; step /= 1.05 }
        return delay
    }

    func start() {
        guard link == nil else { return }
        lastTime = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func step() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTime, 0), 0.05)
        lastTime = now
        guard dt > 0 else { return }
        // Spring: mass 0.9, stiffness 90, damping 14.26.
        let mass = 0.9, stiffness = 90.0, damping = 14.26
        var settled = true
        for i in rows.indices {
            if rows[i].delay > 0 {
                rows[i].delay -= dt
                settled = false
                continue
            }
            // Two substeps keep the stiff spring stable at 60 Hz.
            for _ in 0..<2 {
                let h = dt / 2
                let force = -stiffness * Double(rows[i].y - rows[i].target)
                    - damping * Double(rows[i].velocity)
                rows[i].velocity += CGFloat(force / mass * h)
                rows[i].y += rows[i].velocity * CGFloat(h)
                let sForce = -stiffness * Double(rows[i].scale - rows[i].scaleTarget)
                    - damping * Double(rows[i].scaleVelocity)
                rows[i].scaleVelocity += CGFloat(sForce / mass * h)
                rows[i].scale += rows[i].scaleVelocity * CGFloat(h)
            }
            if abs(rows[i].y - rows[i].target) > 0.05
                || abs(rows[i].velocity) > 0.5
                || abs(rows[i].scale - rows[i].scaleTarget) > 0.001 {
                settled = false
            }
        }
        objectWillChange.send()
        if settled && !playing { stop() }
    }
}

/// Wrapping layout for word views (each word keeps its own transform).
private struct WordFlowLayout: Layout {
    var lineHeight: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews,
                      cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, rows = 1
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                rows += 1
                x = 0
            }
            x += size.width
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth,
                      height: CGFloat(rows) * lineHeight)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight
            }
            subview.place(at: CGPoint(x: x, y: y + (lineHeight - size.height) / 2),
                          proposal: ProposedViewSize(size))
            x += size.width
        }
    }
}

struct LyricsPage: View {
    let lines: [LyricLine]
    let songName: String?
    @ObservedObject var player: MusicPlayer
    @StateObject private var engine = LyricSpringEngine()
    @State private var browsing = false
    @State private var browseOffset: CGFloat = 0
    @State private var lastDrag: CGFloat = 0
    @State private var browseTask: Task<Void, Never>?

    private var focusIndex: Int {
        guard !lines.isEmpty else { return -1 }
        let t = player.currentTime + 0.6  // display lead-in
        var idx = 0
        for (i, line) in lines.enumerated() where line.start <= t { idx = i }
        return idx
    }

    private func groupHeight(_ line: LyricLine, fontSize: CGFloat) -> CGFloat {
        let hasTranslation = !(line.translation ?? "").isEmpty
        return fontSize * (hasTranslation ? 3.051 : 2.27)
    }

    var body: some View {
        GeometryReader { geo in
            let fontSize: CGFloat = geo.size.width <= 500 ? 30
                : (geo.size.width < 900 ? 36 : 44)
            let focus = focusIndex
            let heights = lines.map { groupHeight($0, fontSize: fontSize) }
            let prefix: [CGFloat] = heights.reduce(into: []) { acc, h in
                acc.append((acc.last ?? 0) + (acc.isEmpty ? 0 : heights[acc.count - 1]))
            }
            let focusPrefix = focus >= 0 && prefix.indices.contains(focus)
                ? prefix[focus] : 0
            let origin = geo.size.height * 0.32 - 64 - focusPrefix - browseOffset
            let targets = prefix.map { origin + $0 }
            let scales: [CGFloat] = lines.indices.map {
                ($0 == focus || !player.isPlaying) ? 1.0 : 0.98
            }

            ZStack(alignment: .topLeading) {
                if lines.isEmpty {
                    Text(songName == nil ? "先去搜索页点一首歌" : "暂无歌词")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                        .padding(.horizontal, 20)
                        .offset(y: geo.size.height * 0.32)
                }
                ForEach(Array(lines.enumerated()), id: \.element.id) { i, line in
                    if engine.rows.indices.contains(i) {
                        lyricRow(line: line, index: i, focus: focus,
                                 fontSize: fontSize, width: geo.size.width)
                            .frame(width: geo.size.width,
                                   height: heights[i], alignment: .topLeading)
                            .scaleEffect(engine.rows[i].scale, anchor: .leading)
                            .offset(y: engine.rows[i].y)
                            .onTapGesture {
                                browsing = false
                                browseOffset = 0
                                player.seek(to: line.start)
                            }
                    }
                }
                interludeDots(fontSize: fontSize, height: geo.size.height)
            }
            .frame(width: geo.size.width, height: geo.size.height,
                   alignment: .topLeading)
            .clipped()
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
            .contentShape(Rectangle())
            .gesture(DragGesture()
                .onChanged { value in
                    browsing = true
                    browseTask?.cancel()
                    browseOffset += -(value.translation.height - lastDrag)
                    lastDrag = value.translation.height
                }
                .onEnded { _ in
                    lastDrag = 0
                    browseTask = Task {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if !Task.isCancelled {
                            browsing = false
                            browseOffset = 0
                        }
                    }
                })
            .onAppear {
                engine.playing = player.isPlaying
                engine.configure(targets: targets, focus: max(focus, 0),
                                 viewportHeight: geo.size.height, scales: scales)
            }
            .onChange(of: focus) { _, _ in
                engine.configure(targets: targets, focus: max(focus, 0),
                                 viewportHeight: geo.size.height, scales: scales)
            }
            .onChange(of: browseOffset) { _, _ in
                engine.configure(targets: targets, focus: max(focus, 0),
                                 viewportHeight: geo.size.height, scales: scales,
                                 immediate: browsing)
            }
            .onChange(of: lines.count) { _, _ in
                engine.configure(targets: targets, focus: max(focus, 0),
                                 viewportHeight: geo.size.height, scales: scales)
            }
            .onChange(of: player.isPlaying) { _, playing in
                engine.playing = playing
                engine.configure(targets: targets, focus: max(focus, 0),
                                 viewportHeight: geo.size.height, scales: scales)
                if playing { engine.start() }
            }
            .onDisappear { engine.stop() }
        }
    }

    @ViewBuilder
    private func lyricRow(line: LyricLine, index: Int, focus: Int,
                          fontSize: CGFloat, width: CGFloat) -> some View {
        let distance = index - focus
        let isCurrent = distance == 0
        let blur: CGFloat = (browsing || isCurrent) ? 0
            : (distance < 0 ? 4.5 : min(4.5, 1.25 + 1.25 * CGFloat(distance))) * 0.566
        VStack(alignment: .leading, spacing: fontSize * 0.05) {
            WordFlowLayout(lineHeight: fontSize * 1.42) {
                ForEach(Array(line.words.enumerated()), id: \.element.id) { wi, word in
                    wordView(line: line, word: word, wordIndex: wi,
                             isCurrent: isCurrent, fontSize: fontSize)
                }
            }
            if let translation = line.translation, !translation.isEmpty {
                Text(translation)
                    .font(.system(size: max(8, fontSize * 0.55), weight: .regular))
                    .foregroundStyle(.white.opacity(isCurrent ? 0.352 : 0.229))
                    .lineLimit(1)
            }
        }
        .padding(.vertical, fontSize * 0.4)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(0.8 * (isCurrent ? 1.0 : (browsing ? 0.85 : 0.8)))
        .blur(radius: blur)
    }

    @ViewBuilder
    private func wordView(line: LyricLine, word: LyricWord, wordIndex: Int,
                          isCurrent: Bool, fontSize: CGFloat) -> some View {
        if isCurrent {
            TimelineView(.animation) { _ in
                currentWord(line: line, word: word, wordIndex: wordIndex,
                            fontSize: fontSize)
            }
        } else {
            Text(word.text)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white.opacity(0.223))
        }
    }

    /// Current-line word: feathered sweep alpha, 0.05em rise,
    /// long-note emphasis scale and glow.
    private func currentWord(line: LyricLine, word: LyricWord,
                             wordIndex: Int, fontSize: CGFloat) -> some View {
        let t = player.currentTime - 0.100
        let feather = 1.42 * fontSize
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        // Cursor polyline over measured widths.
        var cursorX: CGFloat = -feather / 2
        var nodes: [(Double, CGFloat)] = [(line.words.first?.start ?? line.start, cursorX)]
        var wordCenter: CGFloat = 0
        for (i, w) in line.words.enumerated() {
            var width = (w.text as NSString).size(withAttributes: [.font: font]).width
            if i == 0 || i == line.words.count - 1 { width += feather / 2 }
            nodes.append((w.start, cursorX))
            if i == wordIndex { wordCenter = cursorX + width / 2 }
            cursorX += width
            nodes.append((w.start + w.duration, cursorX))
        }
        var cursor = nodes.last?.1 ?? 0
        if t <= (nodes.first?.0 ?? 0) {
            cursor = nodes.first?.1 ?? 0
        } else {
            for i in 1..<nodes.count where t <= nodes[i].0 {
                let (t0, x0) = nodes[i - 1]
                let (t1, x1) = nodes[i]
                let f = t1 > t0 ? (t - t0) / (t1 - t0) : 1
                cursor = x0 + (x1 - x0) * CGFloat(f)
                break
            }
        }
        let u = min(max((wordCenter - (cursor - feather / 2)) / feather, 0), 1)
        let lit = 1 - u * u * (3 - 2 * u)
        let alpha = 0.343 + (1.0 - 0.343) * Double(lit)

        let progress = min(max((player.currentTime - word.start) / word.duration, 0), 1)
        let rise = -0.05 * fontSize * CGFloat(1 - pow(1 - progress, 3))

        // Long-note emphasis.
        var scale: CGFloat = 1
        var glow: CGFloat = 0
        if word.duration >= 1.0 {
            let x = word.duration / 2
            let shape = x > 1 ? sqrt(x) : x * x * x
            let isLast = wordIndex == line.words.count - 1
            let amount = min(1.2, shape * 0.6 * (isLast ? 1.6 : 1))
            let pulse = sin(min(progress, 1) * .pi)
            scale = 1 + 0.1 * CGFloat(amount * pulse)
            let bx = word.duration / 3
            let bShape = bx > 1 ? sqrt(bx) : bx * bx * bx
            let blurAmt = min(0.8, bShape * 0.5 * (isLast ? 1.5 : 1))
            glow = min(0.3, CGFloat(blurAmt) * 0.3) * fontSize * CGFloat(pulse)
        }

        return Text(word.text)
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(.white.opacity(alpha))
            .shadow(color: .white.opacity(glow > 0 ? 0.8 : 0), radius: glow)
            .scaleEffect(scale)
            .offset(y: rise)
    }

    /// Three breathing dots during a >= 4s interlude gap.
    @ViewBuilder
    private func interludeDots(fontSize: CGFloat, height: CGFloat) -> some View {
        let focus = focusIndex
        if focus >= 0, focus + 1 < lines.count {
            let gapStart = lines[focus].end
            let gapEnd = lines[focus + 1].start
            let now = player.currentTime
            if gapEnd - gapStart >= 4, now >= gapStart, now < gapEnd - 0.75 {
                TimelineView(.animation) { context in
                    let elapsed = now - gapStart
                    let duration = gapEnd - gapStart
                    let breathe = 1 + 0.05 * sin(context.date.timeIntervalSinceReferenceDate
                                                 * 2 * .pi / 4.7)
                    HStack(spacing: fontSize * 0.45 * 0.7) {
                        ForEach(0..<3, id: \.self) { i in
                            let w = min(max(2.25 * elapsed / max(duration - 0.75, 0.1)
                                            - 0.75 * Double(i), 0.25), 1)
                            Circle()
                                .fill(.white.opacity(0.8 * w))
                                .frame(width: fontSize * 0.45 * 0.7,
                                       height: fontSize * 0.45 * 0.7)
                        }
                    }
                    .scaleEffect(breathe)
                    .padding(.horizontal, 20)
                    .offset(y: height * 0.32 - 64 + fontSize * 0.4)
                }
            }
        }
    }
}
