#!/usr/bin/env swift
// Native adapter for the same local Apple Vision engine used by ocrmac.
// Requires macOS and Apple's Swift command line tools; no Python or remote API.
import Foundation
import Vision
import ImageIO
import CoreImage
import CryptoKit

struct OCRLine: Codable {
    let text: String
    let confidence: Float
    let bbox: [Double] // normalized lower-left origin, in the selected region
}
struct OCRRegion: Codable {
    let name: String
    let pixelCrop: [Int]
    let lines: [OCRLine]
}
struct ImageResult: Codable {
    let sourceFile: String
    let sourcePath: String
    let sha256: String
    let orientation: UInt32
    let width: Int
    let height: Int
    let regions: [OCRRegion]
    let textFile: String
    let pageReadFile: String
    let characters: Int
    let words: Int
}

let fm = FileManager.default
let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String, default fallback: String = "") -> String {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return fallback }
    return args[i + 1]
}
if args.contains("--help") || option("--input-dir").isEmpty || option("--output-dir").isEmpty {
    print("Usage: swift process_image_collection_vision.swift --input-dir DIR --output-dir DIR [--skip-first N] [--exclude-files NAME,NAME] [--limit N] [--orientation up|right|down|left] [--resume]")
    exit(args.contains("--help") ? 0 : 2)
}
let input = URL(fileURLWithPath: option("--input-dir"), isDirectory: true)
let output = URL(fileURLWithPath: option("--output-dir"), isDirectory: true)
let skip = Int(option("--skip-first", default: "0")) ?? 0
let limit = Int(option("--limit", default: "0")) ?? 0
let excludedNames = Set(option("--exclude-files").split(separator: ",").map(String.init))
let orientationName = option("--orientation", default: "up")
let orientations: [String: CGImagePropertyOrientation] = ["up": .up, "right": .right, "down": .down, "left": .left]
guard let orientation = orientations[orientationName], skip >= 0, limit >= 0 else {
    fatalError("Invalid orientation, skip, or limit")
}
let jsonEncoder = JSONEncoder()
jsonEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
let ciContext = CIContext(options: [.useSoftwareRenderer: false])
let extensions = Set(["jpg", "jpeg", "png", "heic", "tif", "tiff"])
let files = try fm.contentsOfDirectory(at: input, includingPropertiesForKeys: [.isRegularFileKey])
    .filter { extensions.contains($0.pathExtension.lowercased()) }
    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
let candidates = Array(files.dropFirst(skip)).filter { !excludedNames.contains($0.lastPathComponent) }
let selected = limit == 0 ? candidates : Array(candidates.prefix(limit))
for name in ["text", "json", "raw", "page_reads"] {
    try fm.createDirectory(at: output.appendingPathComponent(name), withIntermediateDirectories: true)
}

func hash(_ path: URL) throws -> String {
    let data = try Data(contentsOf: path, options: .mappedIfSafe)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
func recognize(_ image: CGImage) throws -> [OCRLine] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US"]
    request.usesLanguageCorrection = true
    request.minimumTextHeight = 0.0
    try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
    return (request.results ?? []).compactMap { observation in
        guard let candidate = observation.topCandidates(1).first else { return nil }
        let b = observation.boundingBox
        return OCRLine(text: candidate.string, confidence: candidate.confidence,
                       bbox: [b.minX, b.minY, b.width, b.height])
    }
}
func renderedText(_ lines: [OCRLine]) -> String {
    // Preserve Vision's block/column order; geometric row sorting interleaves columns.
    lines.map(\.text).joined(separator: "\n")
}
func writeJSON<T: Encodable>(_ value: T, _ path: URL) throws {
    try jsonEncoder.encode(value).write(to: path, options: .atomic)
}

var results: [ImageResult] = []
var errors: [[String: String]] = []
let started = ISO8601DateFormatter().string(from: Date())
for (index, source) in selected.enumerated() {
    do {
        let result: ImageResult = try autoreleasepool {
            let digest = try hash(source)
            let stem = source.deletingPathExtension().lastPathComponent
            let jsonPath = output.appendingPathComponent("json/\(stem).json")
            if args.contains("--resume"), let data = try? Data(contentsOf: jsonPath),
               let previous = try? JSONDecoder().decode(ImageResult.self, from: data),
               previous.sha256 == digest, previous.orientation == orientation.rawValue,
               fm.fileExists(atPath: previous.textFile), fm.fileExists(atPath: previous.pageReadFile) {
                return previous
            }
            guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
                  let raw = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                throw NSError(domain: "OCR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot decode source image"])
            }
            let oriented = CIImage(cgImage: raw).oriented(orientation)
            guard let image = ciContext.createCGImage(oriented, from: oriented.extent) else {
                throw NSError(domain: "OCR", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot orient image"])
            }
            let fullLines = try recognize(image)
            let full = OCRRegion(name: "full_spread", pixelCrop: [0, 0, image.width, image.height], lines: fullLines)
            var regions = [full]
            // Independent page reads reduce small-font losses and preserve the spread order.
            let half = image.width / 2
            let overlap = image.width / 10
            for (name, x, width) in [("left_page", 0, half + overlap), ("right_page", half - overlap, image.width - half + overlap)] {
                let rect = CGRect(x: x, y: 0, width: width, height: image.height)
                if let crop = image.cropping(to: rect) {
                    regions.append(OCRRegion(name: name, pixelCrop: [x, 0, width, image.height], lines: try recognize(crop)))
                }
            }
            let pageText = regions.dropFirst().map { "[\($0.name.replacingOccurrences(of: "_", with: " "))]\n\(renderedText($0.lines))" }.joined(separator: "\n\n")
            let rawPath = output.appendingPathComponent("raw/\(stem)_full_spread.txt")
            try renderedText(fullLines).write(to: rawPath, atomically: true, encoding: .utf8)
            let textPath = output.appendingPathComponent("text/\(stem).txt")
            let primaryText = renderedText(fullLines)
            try primaryText.write(to: textPath, atomically: true, encoding: .utf8)
            let pageReadPath = output.appendingPathComponent("page_reads/\(stem).txt")
            try pageText.write(to: pageReadPath, atomically: true, encoding: .utf8)
            let record = ImageResult(sourceFile: source.lastPathComponent, sourcePath: source.path, sha256: digest,
                                     orientation: orientation.rawValue, width: image.width, height: image.height,
                                     regions: regions, textFile: textPath.path, pageReadFile: pageReadPath.path,
                                     characters: primaryText.count,
                                     words: primaryText.split(whereSeparator: { $0.isWhitespace }).count)
            try writeJSON(record, jsonPath)
            return record
        }
        results.append(result)
        print("[\(index + 1)/\(selected.count)] \(result.sourceFile): \(result.characters) characters, \(result.words) words")
        fflush(stdout)
    } catch {
        errors.append(["source_file": source.lastPathComponent, "error": String(describing: error)])
        print("ERROR \(source.lastPathComponent): \(error)")
        fflush(stdout)
    }
}
let combined = results.map { result -> String in
    let content = (try? String(contentsOfFile: result.textFile, encoding: .utf8)) ?? ""
    return "===== \(result.sourceFile) =====\n\n\(content)"
}.joined(separator: "\n\n\n")
try combined.write(to: output.appendingPathComponent("coaching-walkthrus.txt"), atomically: true, encoding: .utf8)
let exclusionDescription = (Array(files.prefix(skip)).map(\.lastPathComponent) + excludedNames.sorted()).joined(separator: ", ")
let markdown = "# Coaching WalkThrus — photo OCR\n\nLocal Apple Vision OCR. Photo order; excluded filenames: \(exclusionDescription.isEmpty ? "none" : exclusionDescription). Uncorrected extraction: recognition and reading-order errors may remain. See JSON for source hashes, confidence and bounding boxes; raw/ contains full-spread reads and page_reads/ contains alternate overlapping page reads.\n\n" + results.map { result -> String in
    let content = (try? String(contentsOfFile: result.textFile, encoding: .utf8)) ?? ""
    return "## \(result.sourceFile)\n\n\(content)"
}.joined(separator: "\n\n")
try markdown.write(to: output.appendingPathComponent("coaching-walkthrus.md"), atomically: true, encoding: .utf8)
let alternate = "OVERLAPPING PAGE READS — ALTERNATE OCR\n\nThese independent page reads can recover small or faint text missed in the main transcript. The crops overlap to avoid cutting words at the gutter; repeated material is expected. This is an alternate extraction, not corrected or additional source content.\n\n" + results.map { result -> String in
    let content = (try? String(contentsOfFile: result.pageReadFile, encoding: .utf8)) ?? ""
    return "===== \(result.sourceFile) =====\n\n\(content)"
}.joined(separator: "\n\n\n")
try alternate.write(to: output.appendingPathComponent("coaching-walkthrus-alternate-page-reads.txt"), atomically: true, encoding: .utf8)
let manifest: [String: Any] = [
    "collection": output.lastPathComponent, "input_dir": input.path, "output_dir": output.path,
    "started_at": started, "completed_at": ISO8601DateFormatter().string(from: Date()),
    "method": "Apple Vision VNRecognizeTextRequest accurate; local; full-spread primary plus independent left/right page reads with 20 percent total overlap",
    "language": "en-US", "language_correction": true, "orientation": orientationName,
    "raw_coordinate_system": "normalized lower-left origin relative to each OCR region; image pixel crops top-left origin",
    "source_images": files.count, "excluded_first_images": Array(files.prefix(skip)).map(\.lastPathComponent),
    "explicitly_excluded_files": excludedNames.sorted(),
    "selected_images": selected.count, "processed_images": results.count, "errors": errors,
    "characters": results.reduce(0) { $0 + $1.characters }, "words": results.reduce(0) { $0 + $1.words },
    "records": try results.map { try JSONSerialization.jsonObject(with: jsonEncoder.encode($0)) }
]
try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    .write(to: output.appendingPathComponent("manifest.json"), options: .atomic)
print("DONE: \(results.count)/\(selected.count) photos; \(errors.count) errors; \(output.path)")
exit(errors.isEmpty ? 0 : 1)
