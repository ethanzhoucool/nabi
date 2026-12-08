import CoreGraphics
import Foundation

// How far away the target is, from how big its box is.
//
// The camera sits at the left end of the frame and the display is in front of the right eye,
// about 10 cm apart, so the eye sees a near object at a different angle from the camera (see
// Calibration.at(depth:)). Correcting that needs the object's distance. Everyday objects come in
// fairly standard sizes, so the box size plus the camera's focal length gives a usable distance:
// distance = real size / (box size in the image / focal length).
//
// Each class has a typical size along its long side and its short side. A box is measured both
// ways and the nearer answer wins: a tilted or partly hidden object only ever looks smaller than
// it is, which makes it look farther, never nearer. Sides cut off by the edge of the detection
// crop are skipped for the same reason.
//
// Plain CoreGraphics and Foundation so it also runs in a Mac test harness. Not thread-safe:
// use one DepthSmoother from one queue.
nonisolated enum DepthEstimator {
  // Typical size in meters as seen in a photo: the long side and the short side of its box.
  // Where the short side changes a lot with the viewing angle (a bowl seen from above is round),
  // short is the largest it gets, so it can't make the object look nearer than it is.
  // Keys are GazeVision display names (YOLO11n COCO classes after renames, and a few Apple
  // Vision labels that the fallback path can produce).
  static let sizes: [String: (long: Double, short: Double)] = [
    "laptop": (0.34, 0.26),
    // Mostly a laptop's own keyboard (about 28 cm by 11 cm), which YOLO11n finds as a keyboard.
    "keyboard": (0.30, 0.11),
    "mouse": (0.11, 0.07),
    "phone": (0.15, 0.075),
    "remote": (0.18, 0.05),
    "bottle": (0.24, 0.075),
    "wine bottle": (0.30, 0.08),
    "cup": (0.10, 0.09),
    "mug": (0.10, 0.09),
    "glass": (0.18, 0.08),
    "bowl": (0.16, 0.16),
    "book": (0.24, 0.24),
    "scissors": (0.20, 0.20),
    "toothbrush": (0.19, 0.19),
    "teddy bear": (0.30, 0.30),
    "clock": (0.30, 0.30),
    "vase": (0.25, 0.25),
    "plant": (0.40, 0.40),
    "screen": (0.70, 0.45),
    "monitor": (0.60, 0.40),
    "chair": (0.90, 0.60),
    "couch": (2.0, 0.9),
    "bed": (2.0, 2.0),
    "backpack": (0.45, 0.32),
    "handbag": (0.32, 0.32),
    "suitcase": (0.60, 0.42),
    "umbrella": (0.90, 0.90),
    "banana": (0.19, 0.19),
    "apple": (0.08, 0.08),
    "orange": (0.08, 0.08),
    "sandwich": (0.13, 0.13),
    "donut": (0.09, 0.09),
    "pizza": (0.30, 0.30),
    "cake": (0.20, 0.20),
    "knife": (0.22, 0.22),
    "fork": (0.19, 0.19),
    "spoon": (0.17, 0.17),
    "ball": (0.22, 0.22),
    "microwave": (0.50, 0.32),
    "toaster": (0.30, 0.22),
    "oven": (0.60, 0.60),
    "sink": (0.55, 0.55),
    "refrigerator": (1.75, 0.75),
    "hair dryer": (0.25, 0.25),
    "cat": (0.45, 0.45),
    "dog": (0.60, 0.60),
  ]

  // Distances outside this are treated as these limits.
  static let range: ClosedRange<Double> = 0.2...10

  /// The distance to an object in meters, or nil for a class with no typical size.
  /// - box: the object's box, normalized to the camera image (origin top-left).
  /// - focal: the camera's focal length in normalized units: image widths (x) and image
  ///   heights (y) per unit of tangent. From Calibration.focal.
  /// - crop: where the detector looked. Box sides on its edge may be cut off.
  static func estimate(label: String, box: CGRect, focal: CGSize, crop: CGRect? = nil) -> Double? {
    guard let size = sizes[label], focal.width > 0, focal.height > 0,
          box.width > 0, box.height > 0 else { return nil }
    // A side is cut off when the box touches the crop edge, or the frame edge.
    let limit = (crop ?? CGRect(x: 0, y: 0, width: 1, height: 1))
      .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    let e = 0.006
    let cutX = box.minX <= limit.minX + e || box.maxX >= limit.maxX - e
    let cutY = box.minY <= limit.minY + e || box.maxY >= limit.maxY - e
    // Angular size of each side, in tangent units (about size / distance).
    let ax = Double(box.width / focal.width), ay = Double(box.height / focal.height)
    let best: Double
    switch (cutX, cutY) {
    case (false, false):
      // Whole box: try both ways round and keep the nearer answer, since a tilted or partly
      // hidden object only ever looks smaller.
      let (long, short) = ax >= ay ? (ax, ay) : (ay, ax)
      best = min(size.long / long, size.short / short)
    case (true, true):
      // Nothing whole to measure. Unknown, so the smoother keeps its last value.
      return nil
    default:
      // One side cut off: its angle is only a lower bound, so it can't be sorted against the
      // whole side. If the whole side were the long one, the cut side could be at most
      // whole * short / long; when it's bigger than that, the whole side is the short one.
      let (whole, cut) = cutX ? (ay, ax) : (ax, ay)
      best = (cut > whole * size.short / size.long ? size.short : size.long) / whole
    }
    return min(max(best, range.lowerBound), range.upperBound)
  }
}

// Steadies the target's distance from frame to frame. It averages inverse distance, because
// the parallax shift is proportional to 1 / distance, and starts over when the target changes.
nonisolated final class DepthSmoother: @unchecked Sendable {
  // Weight of each new measurement.
  var alpha = 0.3
  private var inverse: Double?
  private var label: String?
  private var lastBox: CGRect?

  // The smoothed distance, nil when there is no estimate.
  var depth: Double? { inverse.map { 1 / $0 } }

  func reset() {
    inverse = nil
    label = nil
    lastBox = nil
  }

  /// Feeds the current target and its distance in this frame (nil if unknown). Returns the
  /// smoothed distance.
  @discardableResult
  func update(label: String?, box: CGRect?, depth: Double?) -> Double? {
    guard let label, let box else {
      reset()
      return nil
    }
    // A new target: a different name or a box somewhere else entirely.
    if label != self.label || lastBox.map({ hypot($0.midX - box.midX, $0.midY - box.midY) > 0.25 }) ?? true {
      inverse = nil
    }
    self.label = label
    lastBox = box
    if let depth, depth > 0 {
      inverse = inverse.map { $0 + (1 / depth - $0) * alpha } ?? 1 / depth
    }
    return self.depth
  }
}
