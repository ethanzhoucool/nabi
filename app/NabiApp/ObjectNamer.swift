import CoreGraphics
import CoreML
import Foundation
import Vision

// Gives the target a better name than YOLO11n's 80 COCO classes allow.
//
// YOLO11n finds boxes well but can only call a thing by one of its 80 classes, so a pen comes
// out as "toothbrush" and an air purifier as "cup" or "train". For the one object the dot is
// on, a square crop around its box goes through MobileCLIP-S0's image encoder (Apple, weights
// under the Apple Sample Code License, from apple/coreml-mobileclip on Hugging Face), and the
// resulting embedding is compared with text embeddings of a few hundred everyday desk and
// room words. The text side was run once on a Mac and ships as ObjectNames.bin (Float32, one
// 512-number row per word, each the average over a few prompts such as "a photo of a {word}.")
// with ObjectNames.json (the words, and for each the group it belongs to, such as
// "highlighter" in "pen"), so only the image encoder runs on the phone.
//
// Of the three rules below, the first matters most: on the 200 clean desk detections CLIP on
// its own called most keyboards "laptop", a third of laptops "desk" and mice "phone", while
// YOLO had all of them right.
//
// Which name is shown:
//   1. A YOLO class that is reliable in a room (laptop, keyboard, phone, bottle, cup and the
//      like) with YOLO confidence at least trustedConfidence keeps its YOLO name.
//   2. Otherwise the CLIP group that wins, if it has at least minGroupShare of the probability
//      and at least marginRatio times the runner-up group. Within the group, its top word if
//      that word holds most of the group's share ("highlighter"), else the group's name ("pen").
//   3. Otherwise the YOLO name if the class is a reliable one, else "object".
//
// The result is cached per track: CLIP runs on the first few frames of a new target, then
// every refreshEvery-th frame, and the probabilities are averaged over the recent runs, so the
// name doesn't flicker frame to frame.
//
// Plain CoreGraphics, Core ML and Vision so it also runs on a Mac for tests. Not thread-safe:
// use it from one queue.
nonisolated final class ObjectNamer: @unchecked Sendable {
  // YOLO classes (GazeVision display names) that are right nearly every time they show up at
  // a desk or in a room. Anything else is often COCO's nearest stand-in for something it
  // doesn't know: in tests a pen came out as "toothbrush", an air purifier as "train" or
  // "toilet", a tissue box as "bed" (97%), a plush bird as "cat" (92%) or "clock" (97%), a
  // nightstand as "oven" (99%) and a face as "sink". Foods and the like aren't listed either:
  // MobileCLIP knows them by name.
  static let trustedClasses: Set<String> = [
    "laptop", "keyboard", "mouse", "phone", "screen", "remote", "book", "bottle", "cup",
    "glass", "bowl", "chair", "couch", "plant", "backpack", "suitcase",
  ]
  var trustedConfidence: Float = 0.5
  var minGroupShare: Float = 0.4
  var marginRatio: Float = 2
  var refreshEvery = 4
  // How many recent CLIP runs are averaged.
  var window = 4
  // CLIP's logit scale: similarities are multiplied by this before the softmax.
  let logitScale: Float = 100
  static let genericName = "object"

  private let model: VNCoreMLModel
  private let names: [String]
  private let groups: [String]
  private let groupNames: [String]
  private let groupOf: [Int]
  private let embeddings: [Float]
  private let dim = 512

  // The current track.
  private var trackBox: CGRect?
  private var recent: [[Float]] = []
  private var calls = 0
  // What the last name() call decided, for logs.
  private(set) var lastDebug = ""
  // Time of the last CLIP run, in ms.
  private(set) var lastMs: Double = 0

  /// Nil when a resource is missing or the model won't load; GazeVision then keeps YOLO names.
  init?(bundle: Bundle = .main) {
    struct Words: Decodable { var names: [String]; var groups: [String] }
    guard let modelURL = bundle.url(forResource: "MobileCLIPImage", withExtension: "mlmodelc"),
          let binURL = bundle.url(forResource: "ObjectNames", withExtension: "bin"),
          let jsonURL = bundle.url(forResource: "ObjectNames", withExtension: "json"),
          let words = try? JSONDecoder().decode(Words.self, from: Data(contentsOf: jsonURL)),
          let data = try? Data(contentsOf: binURL) else { return nil }
    let floats = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    guard words.names.count == words.groups.count, floats.count == words.names.count * dim else { return nil }
    do {
      let config = MLModelConfiguration()
      config.computeUnits = .all
      model = try VNCoreMLModel(for: MLModel(contentsOf: modelURL, configuration: config))
    } catch {
      return nil
    }
    names = words.names
    groups = words.groups
    var order: [String] = []
    var index: [String: Int] = [:]
    groupOf = words.groups.map { g in
      if let i = index[g] { return i }
      index[g] = order.count
      order.append(g)
      return order.count - 1
    }
    groupNames = order
    embeddings = floats
  }

  func reset() {
    trackBox = nil
    recent.removeAll()
    calls = 0
  }

  /// The name to show for the target in `box` (normalized, origin top-left), which YOLO
  /// called `yoloLabel` with `yoloConfidence`.
  func name(_ image: CGImage, box: CGRect, yoloLabel: String, yoloConfidence: Float) -> (String, Float) {
    let trusted = Self.trustedClasses.contains(yoloLabel)
    if trusted && yoloConfidence >= trustedConfidence {
      lastDebug = "yolo \(yoloLabel)"
      return (yoloLabel, yoloConfidence)
    }
    // Same object as last time?
    if let t = trackBox, iou(t, box) < 0.3, hypot(t.midX - box.midX, t.midY - box.midY) > 0.1 {
      reset()
    }
    trackBox = box
    calls += 1
    if recent.count < 3 || calls % refreshEvery == 0, let p = probabilities(image, box: box) {
      recent.append(p)
      if recent.count > window { recent.removeFirst() }
    }
    if let (label, share) = decide() {
      return (label, share)
    }
    lastDebug += " -> fallback"
    return trusted ? (yoloLabel, yoloConfidence) : (Self.genericName, yoloConfidence)
  }

  /// The decision from the averaged probabilities, or nil when CLIP isn't clear enough.
  private func decide() -> (String, Float)? {
    guard !recent.isEmpty else { return nil }
    var p = [Float](repeating: 0, count: names.count)
    for r in recent { for i in p.indices { p[i] += r[i] / Float(recent.count) } }
    var g = [Float](repeating: 0, count: groupNames.count)
    for i in p.indices { g[groupOf[i]] += p[i] }
    let ranked = g.indices.sorted { g[$0] > g[$1] }
    let best = ranked[0]
    let runnerUp = ranked.count > 1 ? g[ranked[1]] : 0
    let top = p.indices.filter { groupOf[$0] == best }.max { p[$0] < p[$1] }!
    lastDebug = "clip \(groupNames[best]) \(String(format: "%.2f", g[best])) (\(names[top]) \(String(format: "%.2f", p[top]))) vs \(ranked.count > 1 ? groupNames[ranked[1]] : "-") \(String(format: "%.2f", runnerUp)) n=\(recent.count)"
    guard g[best] >= minGroupShare, g[best] >= marginRatio * runnerUp else { return nil }
    let label = p[top] >= 0.6 * g[best] ? names[top] : groupNames[best]
    return (label, g[best])
  }

  /// CLIP's probability for each word, for a square crop around `box`.
  func probabilities(_ image: CGImage, box: CGRect) -> [Float]? {
    let t0 = Date()
    defer { lastMs = Date().timeIntervalSince(t0) * 1000 }
    let W = CGFloat(image.width), H = CGFloat(image.height)
    let r = CGRect(x: box.minX * W, y: box.minY * H, width: box.width * W, height: box.height * H)
    // A square with a little room around the object, at least 40 pixels across.
    let side = max(max(r.width, r.height) * 1.3, 40)
    let square = CGRect(x: r.midX - side / 2, y: r.midY - side / 2, width: side, height: side)
      .integral.intersection(CGRect(x: 0, y: 0, width: W, height: H))
    guard square.width >= 16, square.height >= 16, let crop = image.cropping(to: square) else { return nil }
    let request = VNCoreMLRequest(model: model)
    request.imageCropAndScaleOption = .scaleFill
    do {
      try VNImageRequestHandler(cgImage: crop, orientation: .up).perform([request])
    } catch {
      return nil
    }
    guard let out = (request.results?.first as? VNCoreMLFeatureValueObservation)?.featureValue.multiArrayValue,
          out.count >= dim else { return nil }
    var v = [Float](repeating: 0, count: dim)
    for i in 0..<dim { v[i] = out[i].floatValue }
    let norm = max(sqrt(v.reduce(0) { $0 + $1 * $1 }), 1e-6)
    var sims = [Float](repeating: 0, count: names.count)
    embeddings.withUnsafeBufferPointer { e in
      for k in 0..<names.count {
        var s: Float = 0
        let row = k * dim
        for i in 0..<dim { s += v[i] * e[row + i] }
        sims[k] = s / norm
      }
    }
    // Softmax.
    let top = sims.max() ?? 0
    let ex = sims.map { exp(logitScale * ($0 - top)) }
    let sum = ex.reduce(0, +)
    return ex.map { $0 / sum }
  }

  private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    guard !i.isNull else { return 0 }
    let inter = i.width * i.height
    return inter / (a.width * a.height + b.width * b.height - inter)
  }
}
