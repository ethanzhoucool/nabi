import CoreGraphics
import CoreML
import Foundation
import Vision

// Finds the object the wearer is looking at in one glasses camera frame, and names it.
//
// There is no eye tracking on the glasses, so "looking at" means "in line with the head":
// the gaze point is a fixed spot in the camera image (the center of the part the glasses
// display covers, set by calibration). Everything runs on the phone.
//
// The main path is YOLO11n (Ultralytics, AGPL-3.0), an object detector for 80 everyday
// classes, bundled as YOLO11n.mlpackage and run through Vision: one pass gives tight boxes
// with names. COCO's 80 names miss many everyday things, so the one object the dot is on gets
// a second opinion from MobileCLIP (see ObjectNamer and name(_:in:)). If the model is missing or won't load, the older Apple Vision path runs:
//   1. Objectness saliency proposes boxes around distinct objects.
//   2. The box the gaze point falls in wins (the smallest one, if several overlap); else the
//      box nearest the gaze point, if it is close enough; else a fixed square around the gaze.
//   3. That region is cropped and classified against Vision's 1,303 built-in labels, skipping
//      labels that name a scene or a broad category instead of a thing.
//
// Everything here is plain CoreGraphics and Vision so it also runs on a Mac for quick tests.

struct GazeTarget: Equatable, Sendable {
  var label: String
  var confidence: Float
  // Normalized to the camera image, origin top-left.
  var box: CGRect
  // True when no object box was found and the label comes from a square around the gaze.
  var fromFallback: Bool
  var center: CGPoint { CGPoint(x: box.midX, y: box.midY) }
}

nonisolated final class GazeVision: @unchecked Sendable {
  // Where the wearer is looking, normalized to the camera image (origin top-left).
  var gaze = CGPoint(x: 0.5, y: 0.5)
  // Below this, a label is treated as a guess and not shown.
  var minConfidence: Float = 0.25

  // How far (normalized) a box center may be from the gaze point and still count.
  private let nearEnough: CGFloat = 0.18
  // Side of the fallback square around the gaze, as a fraction of the shorter image side.
  private let fallbackSide: CGFloat = 0.35

  // MARK: YOLO11n

  struct Detection: Sendable {
    // Normalized to the camera image, origin top-left.
    var box: CGRect
    var label: String
    var confidence: Float
  }

  // Compiled into the app as YOLO11n.mlmodelc. Nil if it isn't there or won't load.
  private lazy var detector: VNCoreMLModel? = {
    guard let url = Bundle.main.url(forResource: "YOLO11n", withExtension: "mlmodelc") else {
      lastError = "no YOLO11n model in the app"
      nabiLog("detector: \(lastError), using saliency and classification")
      return nil
    }
    do {
      let config = MLModelConfiguration()
      config.computeUnits = .all
      let model = try VNCoreMLModel(for: MLModel(contentsOf: url, configuration: config))
      nabiLog("detector: YOLO11n")
      return model
    } catch {
      lastError = "YOLO11n load: \(error)"
      nabiLog("detector: \(lastError), using saliency and classification")
      return nil
    }
  }()

  // COCO classes that aren't a thing to point at: the wearer's own hands and arms show up as
  // "person", and the table under everything as "dining table".
  static let skippedClasses: Set<String> = ["person", "dining table"]

  // The model's input, width / height (384x640).
  static let detectorAspect: CGFloat = 384.0 / 640.0

  /// Every object YOLO11n finds inside `crop` (normalized, origin top-left), with boxes in
  /// whole-frame coordinates. Running on a crop instead of the whole frame makes objects
  /// bigger to the model. Nil when the model isn't available, so the caller can fall back to
  /// saliency and classification.
  func detect(in image: CGImage, crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [Detection]? {
    guard let detector else { return nil }
    let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let pixels = CGRect(
      x: crop.minX * full.width, y: crop.minY * full.height,
      width: crop.width * full.width, height: crop.height * full.height
    ).integral.intersection(full)
    guard pixels.width >= 32, pixels.height >= 32, let cropped = image.cropping(to: pixels) else { return [] }
    // The crop in normalized frame coordinates after rounding to whole pixels.
    let c = CGRect(
      x: pixels.minX / full.width, y: pixels.minY / full.height,
      width: pixels.width / full.width, height: pixels.height / full.height)
    let request = VNCoreMLRequest(model: detector)
    // The crop is shaped like the model's input, so filling it stretches nothing.
    request.imageCropAndScaleOption = .scaleFill
    do {
      try VNImageRequestHandler(cgImage: cropped, orientation: .up).perform([request])
    } catch {
      lastError = "detect: \(error)"
      return []
    }
    let found = (request.results as? [VNRecognizedObjectObservation] ?? []).compactMap { o -> Detection? in
      guard let top = o.labels.first, top.confidence >= minConfidence,
            !Self.skippedClasses.contains(top.identifier) else { return nil }
      // Vision boxes are normalized to the crop with the origin bottom-left; flip to top-left
      // and place them back in the whole frame.
      let b = o.boundingBox
      return Detection(
        box: CGRect(
          x: c.minX + b.minX * c.width, y: c.minY + (1 - b.maxY) * c.height,
          width: b.width * c.width, height: b.height * c.height),
        label: Self.displayName(top.identifier), confidence: top.confidence)
    }
    lastDebug = "\(Int(pixels.width))x\(Int(pixels.height)) crop yolo=" + found.map { "\($0.label):\(String(format: "%.2f", $0.confidence))" }.joined(separator: ",")
    return found
  }

  // MARK: Naming the target

  // MobileCLIP names for the target (see ObjectNamer). Nil if its files are missing or the
  // model won't load, and then the YOLO names are used as they are.
  private lazy var namer: ObjectNamer? = {
    let n = ObjectNamer()
    nabiLog(n == nil ? "namer: no MobileCLIP, using YOLO names" : "namer: MobileCLIP-S0")
    return n
  }()

  // The YOLO name of the detection last named by name(_:in:), so the caller can find the
  // target's detection again when the shown name differs from YOLO's.
  private(set) var lastNamedYoloLabel: String?
  // A one-line note on the last naming decision, for logs.
  private(set) var lastNameDebug = ""

  /// The name to show for `detection`, the target, in `image` (the frame it was found in):
  /// YOLO's name when it is a reliable class and YOLO is sure, else what MobileCLIP says when it
  /// is clear, else a fallback. Call it only for the target: it caches per track.
  func name(_ detection: Detection, in image: CGImage) -> (String, Float) {
    lastNamedYoloLabel = detection.label
    guard let namer else { return (detection.label, detection.confidence) }
    let named = namer.name(image, box: detection.box, yoloLabel: detection.label, yoloConfidence: detection.confidence)
    lastNameDebug = "\(detection.label) \(Int(detection.confidence * 100))%: \(namer.lastDebug)"
    return named
  }

  // MARK: Apple Vision fallback

  // A one-line summary of the last analysis, for logs.
  private(set) var lastDebug = ""
  private(set) var lastError = ""

  func analyze(_ image: CGImage) -> GazeTarget? {
    let boxes = objectBoxes(in: image)
    let chosen = pickBox(boxes)
    let region = chosen ?? fallbackBox(imageSize: CGSize(width: image.width, height: image.height))
    lastDebug = "\(image.width)x\(image.height) boxes=\(boxes.count) chosen=\(chosen != nil) \(lastError)"
    guard let (label, confidence) = classify(image, region: padded(region, by: 0.12)) else { return nil }
    return GazeTarget(label: label, confidence: confidence, box: region, fromFallback: chosen == nil)
  }

  // MARK: Steps

  func objectBoxes(in image: CGImage) -> [CGRect] {
    let request = VNGenerateObjectnessBasedSaliencyImageRequest()
    do {
      try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
    } catch {
      lastError = "saliency: \(error)"
      return []
    }
    let objects = request.results?.first?.salientObjects ?? []
    // Vision boxes are normalized with the origin bottom-left; flip to top-left.
    return objects.map { o in
      let b = o.boundingBox
      return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
    }
    // A box covering most of the frame is the whole scene, not an object.
    .filter { $0.width * $0.height < 0.8 }
  }

  func pickBox(_ boxes: [CGRect]) -> CGRect? {
    let containing = boxes.filter { $0.contains(gaze) }
    if let smallest = containing.min(by: { $0.width * $0.height < $1.width * $1.height }) {
      return smallest
    }
    let nearest = boxes.min { distance($0.center, gaze) < distance($1.center, gaze) }
    if let nearest, distance(nearest.center, gaze) < nearEnough { return nearest }
    return nil
  }

  func fallbackBox(imageSize: CGSize) -> CGRect {
    let side = fallbackSide * min(imageSize.width, imageSize.height)
    let w = side / imageSize.width
    let h = side / imageSize.height
    return CGRect(x: gaze.x - w / 2, y: gaze.y - h / 2, width: w, height: h)
  }

  func classify(_ image: CGImage, region: CGRect) -> (String, Float)? {
    let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let pixels = CGRect(
      x: region.minX * full.width, y: region.minY * full.height,
      width: region.width * full.width, height: region.height * full.height
    ).integral.intersection(full)
    guard pixels.width >= 16, pixels.height >= 16, let crop = image.cropping(to: pixels) else { return nil }
    let request = VNClassifyImageRequest()
    do {
      try VNImageRequestHandler(cgImage: crop, orientation: .up).perform([request])
    } catch {
      lastError = "classify: \(error)"
      return nil
    }
    let ranked = (request.results ?? [])
      .filter { !Self.broadLabels.contains($0.identifier) }
      .sorted { $0.confidence > $1.confidence }
    lastDebug += " top=" + ranked.prefix(3).map { "\($0.identifier):\(String(format: "%.2f", $0.confidence))" }.joined(separator: ",")
    guard let best = ranked.first, best.confidence >= minConfidence else { return nil }
    return (Self.displayName(best.identifier), best.confidence)
  }

  // Note: Vision's neural models don't run in the iOS simulator (default device: "Failed to
  // create espresso context"; CPU: the same wrong label for every image; GPU: refused). Test
  // on an iPhone or a Mac; the simulator uses --fake-vision instead.

  // MARK: Labels

  // Labels that describe a scene, a room, a material or a whole category rather than one
  // object you could pick up. Picked by hand from Vision's label list.
  static let broadLabels: Set<String> = [
    "adult", "baby", "child", "teen", "people", "crowd",
    "structure", "building", "interior_room", "interior_shop", "outdoor", "land", "sky",
    "blue_sky", "cloudy", "daytime", "night_sky", "water", "water_body", "waterways",
    "furniture", "table", "desk", "material", "textile", "wood_processed", "wood_natural",
    "raw_glass", "machine", "tool", "container", "consumer_electronics", "housewares",
    "appliance", "office_supplies", "document", "printed_page", "screenshot", "illustrations",
    "art", "decoration", "light", "conveyance", "vehicle", "clothing", "food", "drink",
    "liquid", "animal", "mammal", "vegetation", "grass", "rocks", "sand", "snow", "dirt_road", "foliage", "games", "sport", "media",
    "music", "recreation", "celebration", "diagram", "chart", "handwriting", "frame",
    "living_room", "bedroom", "kitchen", "kitchen_room", "dining_room", "bathroom",
    "bathroom_room", "classroom", "cubicle", "conference", "office", "room",
    "utensil", "tableware", "cookware", "sports_equipment", "musical_instrument",
    "optical_equipment", "headgear", "footwear", "jewelry", "seat", "chair_other",
    "glove_other", "road_other", "snake_other", "candy_other", "celestial_body_other",
  ]

  // Shorter names for labels that read oddly on the glasses.
  static let renames: [String: String] = [
    "computer_mouse": "mouse", "computer_keyboard": "keyboard",
    "computer_monitor": "monitor", "computer_tower": "computer",
    "drinking_glass": "glass", "basket_container": "basket", "trash_can": "trash can",
    "wine_bottle": "bottle", "cardboard_box": "box", "speakers_music": "speaker",
    "pot_cooking": "pot", "light_bulb": "light bulb", "iron_clothing": "iron",
    "tea_drink": "tea", "sticky_note": "sticky note", "credit_card": "card",
    "play_card": "playing card", "eyeglasses": "glasses", "timepiece": "watch",
    // YOLO11n (COCO) names.
    "cell phone": "phone", "sports ball": "ball", "potted plant": "plant",
    "hair drier": "hair dryer", "wine glass": "glass", "tv": "screen",
  ]

  static func displayName(_ identifier: String) -> String {
    if let renamed = renames[identifier] { return renamed }
    return identifier.replacingOccurrences(of: "_", with: " ")
  }

  // MARK: Geometry

  func padded(_ r: CGRect, by f: CGFloat) -> CGRect {
    r.insetBy(dx: -r.width * f, dy: -r.height * f)
      .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
  }

  private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}

extension CGRect {
  var center: CGPoint { CGPoint(x: midX, y: midY) }
}
