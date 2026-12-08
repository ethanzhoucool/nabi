import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Keeps the last two minutes of camera frames that vision ran on in this run, two a second, in the app's
// Documents/frames folder, each as a JPEG with a JSON file beside it (calibration, target,
// timing). Pull them to a Mac with
//   xcrun devicectl device copy from --device <id> --domain-type appDataContainer \
//     --domain-identifier <bundle ID> --source Documents/frames --destination frames
// to tune detection on real glasses footage.
nonisolated final class FrameLog: @unchecked Sendable {
  static let shared = FrameLog()

  private let folder: URL
  private let keep = 240
  private let everyMs: Double = 500
  private var lastAt: Double = 0
  private var index = 0
  private let queue = DispatchQueue(label: "nabi.framelog", qos: .utility)

  private init() {
    folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("frames", isDirectory: true)
    // Start each run with an empty folder, so frames from different runs never mix.
    let folder = self.folder
    queue.async {
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
  }

  private struct Record: Encodable {
    var calibration: Calibration
    var label: String?
    var confidence: Float?
    var box: [Double]?
    // The target's estimated distance in meters (nil: unknown). The dot was drawn with the
    // calibration moved for it (Calibration.at(depth:)).
    var depth: Double?
    var ms: Int
    // Seconds since 1970, so frames can be put in order.
    var time: Double
  }

  // Called from the vision queue only.
  func maybeSave(_ image: CGImage, at now: Double, calibration: Calibration, target: GazeTarget?, depth: Double?, ms: Int) {
    guard now - lastAt >= everyMs else { return }
    lastAt = now
    let n = index % keep
    index += 1
    let record = Record(
      calibration: calibration, label: target?.label, confidence: target?.confidence,
      box: target.map { [$0.box.minX, $0.box.minY, $0.box.width, $0.box.height].map(Double.init) },
      depth: depth, ms: ms, time: Date().timeIntervalSince1970)
    let folder = self.folder
    queue.async {
      let name = String(format: "%03d", n)
      let jpg = folder.appendingPathComponent("\(name).jpg")
      if let dest = CGImageDestinationCreateWithURL(jpg as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(dest)
      }
      if let data = try? JSONEncoder().encode(record) {
        try? data.write(to: folder.appendingPathComponent("\(name).json"))
      }
    }
  }
}

// Nabi's log lines go to the system log and to Documents/nabi.log, which survives the app being
// relaunched by the Meta AI app. Copy it off the phone the same way as the frames.
nonisolated func nabiLog(_ message: String) {
  NSLog("NABI %@", message)
  AppLog.shared.append(message)
}

nonisolated final class AppLog: @unchecked Sendable {
  static let shared = AppLog()
  private let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("nabi.log")
  private let queue = DispatchQueue(label: "nabi.applog", qos: .utility)
  private let stamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
  }()

  private init() {
    // Keep the log small: start over when it passes 2 MB.
    if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 2_000_000 {
      try? FileManager.default.removeItem(at: url)
    }
    append("---- launch pid \(ProcessInfo.processInfo.processIdentifier)")
  }

  func append(_ message: String) {
    let line = "\(stamp.string(from: Date())) \(message)\n"
    let url = self.url
    queue.async {
      guard let data = line.data(using: .utf8) else { return }
      if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(data); try? h.close()
      } else {
        try? data.write(to: url)
      }
    }
  }
}
