import AppKit
import Foundation
import Vision

func sample() -> NSImage {
    NSImage(size: NSSize(width: 600, height: 200), flipped: false) { frame in
        NSColor.white.setFill()
        frame.fill()
        ("Allow glint 123" as NSString).draw(at: NSPoint(x: 40, y: 80), withAttributes: [
            .font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black,
        ])
        return true
    }
}

guard CommandLine.arguments.count > 1,
      let image = CommandLine.arguments[1] == "--warm"
          ? sample() : NSImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])),
      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write("usage: glint-ocr <image> | --warm\n".data(using: .utf8)!)
    exit(2)
}
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
try VNImageRequestHandler(cgImage: cg).perform([request])
let w = Double(cg.width), h = Double(cg.height)
var out: [[String: Any]] = []
for observation in request.results ?? [] {
    guard let text = observation.topCandidates(1).first?.string else { continue }
    let b = observation.boundingBox
    out.append(["text": text, "x": b.minX * w, "y": (1 - b.maxY) * h, "w": b.width * w, "h": b.height * h])
}
let data = try JSONSerialization.data(withJSONObject: out)
FileHandle.standardOutput.write(data)
