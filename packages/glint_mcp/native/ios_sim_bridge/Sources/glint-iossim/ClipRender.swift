import AVFoundation
import CoreText
import Foundation
import QuartzCore

/// Joins the kept ranges of one flow's raw recordings into a short clip, mapping touches through the same table as the video.
enum ClipRender {
    struct Source: Decodable {
        let path: String
        let start: Double
        let duration: Double
        var note: String?
    }

    struct Range: Decodable {
        var source: Int
        var from: Double
        var to: Double
    }

    struct Touch: Decodable {
        var source: Int
        let t: Double
        let points: [[Double]]
    }

    struct Plan: Decodable {
        let title: String
        let height: Double
        let scale: Double
        var sources: [Source]
        var ranges: [Range]
        var touches: [Touch]
    }

    struct Cut {
        let seconds: Double
        let changed: Bool
        let note: String?
    }

    struct Piece {
        var range: Range
        var cut: Cut?
        var at = 0.0
    }

    /// One raw recording; times past its last frame show that frame, since a still screen writes none.
    final class Video {
        let source: Source
        let track: AVAssetTrack
        let length: Double
        private let generator: AVAssetImageGenerator

        init(_ source: Source) throws {
            self.source = source
            let asset = AVURLAsset(url: URL(fileURLWithPath: source.path))
            let sem = DispatchSemaphore(value: 0)
            asset.loadValuesAsynchronously(forKeys: ["duration", "tracks"]) { sem.signal() }
            sem.wait()
            guard let track = asset.tracks(withMediaType: .video).first else {
                throw TouchOverlay.Failure.noVideoTrack
            }
            self.track = track
            length = CMTimeGetSeconds(track.timeRange.end)
            generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            generator.maximumSize = CGSize(width: 256, height: 256)
        }

        var size: CGSize {
            let shown = track.naturalSize.applying(track.preferredTransform)
            return CGSize(width: abs(shown.width), height: abs(shown.height))
        }

        func fingerprint(_ t: Double) -> [UInt8] {
            let at = seconds(min(max(t, 0), max(length - 0.002, 0)))
            guard let image = try? generator.copyCGImage(at: at, actualTime: nil) else { return [] }
            return FrameSampler.fingerprint(image)
        }
    }

    static let band = 48.0
    static let minCut = 1.0
    static let labelFor = 1.5
    static let finalHold = 1.2

    static func seconds(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }

    static func run(plan url: URL, out: URL) throws {
        var plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: url))
        let sourceCount = plan.sources.count
        let (videos, readable) = load(&plan)
        var pieces = assemble(plan, videos)
        let composition = AVMutableComposition()
        guard !pieces.isEmpty, let first = videos.first,
              let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw TouchOverlay.Failure.noVideoTrack }

        let height = plan.height
        let width = (first.size.width * (height - band) / first.size.height / 2).rounded() * 2
        let canvas = CGSize(width: width, height: height)
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var placements: [Int: CGAffineTransform] = [:]
        var cursor = CMTime.zero
        for i in pieces.indices {
            let range = pieces[i].range
            let video = videos[range.source]
            pieces[i].at = CMTimeGetSeconds(cursor)
            let begin = cursor
            cursor = try append(range, of: video, to: track, at: cursor, hold: i == pieces.count - 1 ? finalHold : 0)

            let scale = min(width / video.size.width, (height - band) / video.size.height)
            let place = CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(
                translationX: (width - video.size.width * scale) / 2, y: band))
            placements[range.source] = place
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layer.setTransform(video.track.preferredTransform.concatenating(place), at: begin)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: begin, end: cursor)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)
        }
        let total = CMTimeGetSeconds(cursor)

        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: canvas)
        parent.isGeometryFlipped = true
        let videoLayer = CALayer()
        videoLayer.frame = parent.frame
        parent.addSublayer(videoLayer)
        caption(plan.title, pieces: pieces, canvas: canvas, total: total, on: parent)

        var drawn = 0
        for touch in plan.touches {
            guard let piece = pieces.first(where: {
                $0.range.source == touch.source && touch.t >= $0.range.from && touch.t < $0.range.to
            }), let place = placements[touch.source] else { continue }
            let points = touch.points.map { p -> [Double] in
                let moved = CGPoint(x: p[0], y: p[1]).applying(place)
                return [moved.x, moved.y, p[2]]
            }
            TouchOverlay.addFinger(
                TouchOverlay.Finger(t: piece.at + touch.t - piece.range.from, points: points),
                radius: TouchOverlay.radius * plan.scale * place.a, total: total, to: parent)
            drawn += 1
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = instructions
        videoComposition.renderSize = canvas
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer, in: parent)

        try? FileManager.default.removeItem(at: out)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw TouchOverlay.Failure.exportFailed("no export session")
        }
        export.outputURL = out
        export.outputFileType = .mp4
        export.videoComposition = videoComposition
        let done = DispatchSemaphore(value: 0)
        export.exportAsynchronously { done.signal() }
        done.wait()
        if export.status != .completed {
            throw TouchOverlay.Failure.exportFailed(export.error?.localizedDescription ?? "status \(export.status.rawValue)")
        }

        let skipped = sourceCount - videos.count
        let report: [String: Any] = [
            "done": true,
            "duration": total,
            "pieces": pieces.map { ["source": readable[$0.range.source], "from": $0.range.from, "to": $0.range.to, "at": $0.at] },
            "skipped": skipped,
            "cuts": pieces.compactMap { p in p.cut.map { ["at": p.at, "seconds": $0.seconds, "changed": $0.changed] } },
            "touches": drawn,
            "dropped": plan.touches.count - drawn,
        ]
        let json = try JSONSerialization.data(withJSONObject: report)
        print(String(decoding: json, as: UTF8.self))
    }

    /// Opens the recordings that can be read and renumbers [plan] to them; also returns each one's index in the original plan.
    static func load(_ plan: inout Plan) -> ([Video], [Int]) {
        var videos: [Video] = []
        var readable: [Int] = []
        var lost = false
        for (index, var source) in plan.sources.enumerated() {
            if lost { source.note = "part unreadable" }
            guard let video = try? Video(source) else {
                lost = true
                continue
            }
            lost = false
            videos.append(video)
            readable.append(index)
        }
        plan.sources = videos.map { $0.source }
        plan.ranges = plan.ranges.compactMap { range in
            var range = range
            guard let index = readable.firstIndex(of: range.source) else { return nil }
            range.source = index
            return range
        }
        plan.touches = plan.touches.compactMap { touch in
            var touch = touch
            guard let index = readable.firstIndex(of: touch.source) else { return nil }
            touch.source = index
            return touch
        }
        if plan.ranges.isEmpty, let first = videos.first {
            plan.ranges = [Range(source: 0, from: 0, to: max(0.1, min(1.5, first.source.duration)))]
        }
        return (videos, readable)
    }

    /// Inserts [range] at [cursor], holding the last frame for any part past the end of the recording and for [hold] more; returns the new end.
    static func append(_ range: Range, of video: Video, to track: AVMutableCompositionTrack, at cursor: CMTime, hold: Double) throws -> CMTime {
        var end = cursor
        let recorded = min(range.to, video.length) - range.from
        if recorded > 0.001 {
            let slice = CMTimeRange(start: seconds(range.from), duration: seconds(recorded))
            try track.insertTimeRange(slice, of: video.track, at: end)
            end = end + slice.duration
        }
        let held = max(range.to - max(range.from, video.length), 0) + hold
        if held > 0.001 {
            let frame = seconds(min(1.0 / 60, video.length))
            let last = min(seconds(max(range.to, 1.0 / 60)), video.track.timeRange.end)
            let slice = CMTimeRange(start: last - frame, duration: frame)
            try track.insertTimeRange(slice, of: video.track, at: end)
            track.scaleTimeRange(CMTimeRange(start: end, duration: frame), toDuration: seconds(held))
            end = end + seconds(held)
        }
        return end
    }

    /// The kept ranges plus whatever changed between them, each marked with the cut before it.
    static func assemble(_ plan: Plan, _ videos: [Video]) -> [Piece] {
        let starts = videos.map { $0.source.start }
        var pieces: [Piece] = []
        var end = (source: 0, t: 0.0)

        func keep(_ range: Range) {
            var range = range
            if let last = pieces.last, last.range.source == range.source, range.from - last.range.to < minCut {
                pieces[pieces.count - 1].range.to = max(last.range.to, range.to)
            } else {
                if let last = pieces.last, last.range.source == range.source { range.from = max(range.from, last.range.to) }
                let skipped = starts[range.source] + range.from - (starts[end.source] + end.t)
                let resumed = range.source != end.source ? videos[range.source].source.note : nil
                var cut: Cut?
                if skipped >= minCut || resumed != nil {
                    let changed = FrameSampler.differs(
                        videos[end.source].fingerprint(end.t), videos[range.source].fingerprint(range.from))
                    cut = Cut(seconds: skipped, changed: changed, note: resumed)
                }
                pieces.append(Piece(range: range, cut: cut))
            }
            end = (range.source, max(range.to, pieces.last!.range.to))
        }

        for var next in plan.ranges.sorted(by: { ($0.source, $0.from) < ($1.source, $1.from) }) {
            let from = starts[end.source] + end.t
            let to = starts[next.source] + next.from
            if to - from >= minCut {
                let before = videos[end.source].fingerprint(end.t)
                let after = videos[next.source].fingerprint(next.from)
                if let flash = changeBetween(from, to, before: before, after: after, videos) {
                    keep(flash)
                }
                if FrameSampler.differs(before, after) {
                    let floor = end.source == next.source ? end.t : 0
                    next.from = min(next.from, max(floor, next.from - 0.7))
                }
            }
            keep(next)
        }

        if let last = videos.indices.last {
            let finish = videos[last].source.duration
            if starts[last] + finish - (starts[end.source] + end.t) >= minCut,
               FrameSampler.differs(videos[end.source].fingerprint(end.t), videos[last].fingerprint(finish)) {
                keep(Range(source: last, from: max(0, finish - 1), to: finish))
            }
        }
        return pieces
    }

    /// A second around the first screen in a gap that matches neither end of it, such as a message that came and went.
    static func changeBetween(_ from: Double, _ to: Double, before: [UInt8], after: [UInt8], _ videos: [Video]) -> Range? {
        let step = max(0.5, (to - from) / 60)
        var at = from + step
        while at < to - 0.5 {
            if let i = videos.lastIndex(where: { $0.source.start <= at }) {
                let t = at - videos[i].source.start
                if t < videos[i].source.duration {
                    let seen = videos[i].fingerprint(t)
                    if FrameSampler.differs(seen, before) && FrameSampler.differs(seen, after) {
                        return Range(source: i, from: max(0, t - 0.3), to: min(videos[i].source.duration, t + 0.7))
                    }
                }
            }
            at += step
        }
        return nil
    }

    /// The band above the video: the flow's name, and each cut's length while the piece after it starts.
    static func caption(_ title: String, pieces: [Piece], canvas: CGSize, total: Double, on parent: CALayer) {
        let strip = CALayer()
        strip.frame = CGRect(x: 0, y: 0, width: canvas.width, height: band)
        strip.backgroundColor = CGColor(gray: 0.1, alpha: 1)
        parent.addSublayer(strip)
        parent.addSublayer(text(title, x: 14, width: canvas.width * 0.6 - 14, alignment: .left))

        for (i, piece) in pieces.enumerated() {
            guard let cut = piece.cut else { continue }
            var words: [String] = []
            if cut.seconds >= minCut { words.append("\(Int(cut.seconds.rounded())) s cut") }
            if cut.changed { words.append("screen changed") }
            if let note = cut.note { words.append(note) }
            if words.isEmpty { continue }
            let label = text(words.joined(separator: " · "), x: 14, width: canvas.width - 28, alignment: .right)
            label.backgroundColor = CGColor(gray: 0.1, alpha: 1)
            label.opacity = 0
            let next = i + 1 < pieces.count ? pieces[i + 1].at : total
            let until = min(piece.at + labelFor, next - 0.002)
            label.add(TouchOverlay.track("opacity", [(piece.at - 0.001, 0.0), (piece.at, 1.0), (until, 1.0), (until + 0.001, 0.0)],
                                         total: total), forKey: "show")
            parent.addSublayer(label)
        }
    }

    /// Text drawn into an image, since a CATextLayer renders nothing in an export from a command line tool.
    static func text(_ string: String, x: Double, width: Double, alignment: CTTextAlignment) -> CALayer {
        let layer = CALayer()
        layer.frame = CGRect(x: x, y: 9, width: width, height: 30)
        guard let context = CGContext(
            data: nil, width: max(Int(width), 1), height: 30, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return layer }
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: CTFontCreateWithName("Helvetica-Bold" as CFString, 22, nil),
            kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: 1),
        ]
        let full = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(nil, string as CFString, attributes as CFDictionary)!)
        let ellipsis = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(nil, "…" as CFString, attributes as CFDictionary)!)
        let line = CTLineCreateTruncatedLine(full, width, .end, ellipsis) ?? full
        let used = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.textPosition = CGPoint(x: alignment == .right ? max(width - used, 0) : 0, y: 8)
        CTLineDraw(line, context)
        let image = context.makeImage()
        layer.contents = image
        if alignment == .right, let image = image {
            let shown = min(used + 12, width)
            layer.contents = image.cropping(to: CGRect(x: max(Double(image.width) - shown, 0), y: 0, width: shown, height: 30))
            layer.frame = CGRect(x: x + width - shown, y: 9, width: shown, height: 30)
        }
        return layer
    }
}
