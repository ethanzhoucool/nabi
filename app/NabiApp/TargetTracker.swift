import CoreGraphics
import Foundation

// Decides which object the dot sits on, frame after frame.
//
// "In front" means close to the gaze point and small: the distance from the gaze point to the
// box (zero when the gaze is inside it) plus a little for the box's size. So with the gaze on a
// laptop's keys, the keyboard wins over the laptop, and a bottle right next to the gaze wins
// over the wall behind it.
//
// The dot sticks to an object. It moves to a different one only when:
//   - no part of the current object is on the glasses display any more, or it hasn't been
//     seen for holdMs, or
//   - another object is clearly more in front for several frames in a row. A locked target
//     never switches this way.
//
// Plain CoreGraphics and Foundation so it also runs in a Mac test harness. Not thread-safe:
// call it from one queue.
nonisolated final class TargetTracker: @unchecked Sendable {
  private(set) var current: GazeTarget?
  // How much farther than the object under the gaze a candidate must be estimated to count as
  // hidden behind it. 2 leaves room for size estimates that are off (a keyboard reads about
  // 1 m next to a 0.6 m laptop).
  var occlusionRatio = 2.0

  // A challenger must be this much closer to the gaze point (as a fraction of the current
  // object's distance) to count, for this many analyses in a row.
  var challengeRatio: CGFloat = 0.6
  var challengeFrames = 3
  // With a front score this low the current object is "in front" already and can't be
  // challenged.
  var settledDistance: CGFloat = 0.06
  // An object whose box is this close to the gaze point (or contains it) can become the target.
  var acquireDistance: CGFloat = 0.15
  // How much a box's size (square root of its area, normalized) adds to its front score.
  var sizeWeight: CGFloat = 0.25
  // How long a target survives without being seen.
  var holdMs: Double = 1200
  // How many recent labels vote on the name.
  var labelWindow = 5

  private var lastSeenAt: Double = 0
  private var recentLabels: [String] = []
  private var challenger: CGRect?
  private var challengerCount = 0

  // Events from the last update, for logs.
  private(set) var lastEvent = ""

  func reset() {
    current = nil
    recentLabels.removeAll()
    challenger = nil
    challengerCount = 0
  }

  /// - boxes: candidate object boxes in this frame (normalized, origin top-left).
  /// - classify: names the object in a box, or nil if unsure.
  /// - field: the camera region the dot can be drawn in (Calibration.fieldWindow). Objects with
  ///   no part inside it can't get the dot.
  func update(
    boxes: [CGRect], gaze: CGPoint, locked: Bool, now: Double,
    field: CGRect, classify: (CGRect) -> (String, Float)?
  ) -> GazeTarget? {
    update(boxes: boxes, locked: locked, now: now, view: { _ in (gaze, field) }, classify: classify)
  }

  /// The same, with the gaze point and dot field worked out per box. The camera and the eye
  /// are about 10 cm apart, so where the gaze point and the display fall in the camera image
  /// depends on how far away the object is (see Calibration.at(depth:)): a far object the
  /// wearer looks at sits further left in the camera image than a near one.
  /// - view: the gaze point and dot field (normalized camera coordinates) for an object in
  ///   this box, at that object's distance.
  func update(
    boxes: [CGRect], locked: Bool, now: Double,
    view: (CGRect) -> (gaze: CGPoint, field: CGRect),
    depth: (CGRect) -> Double? = { _ in nil },
    classify: (CGRect) -> (String, Float)?
  ) -> GazeTarget? {
    lastEvent = ""
    func onDisplay(_ b: CGRect) -> Bool { b.dotAnchor(in: view(b).field) != nil }
    func score(_ b: CGRect) -> CGFloat { frontScore(b, view(b).gaze) }
    // The line of sight stops at the nearest object it hits. Anything estimated well behind
    // that object is hidden by it, so a small object whose distance is overestimated (a short
    // bottle read as a tall one) can't take the dot from the laptop in front of it.
    let hit = boxes.filter { distanceToBox($0, view($0).gaze) == 0 }.compactMap(depth).min()
    func hidden(_ b: CGRect) -> Bool {
      guard let hit, let z = depth(b) else { return false }
      return z > hit * occlusionRatio
    }
    let nearest = boxes
      .filter { distanceToBox($0, view($0).gaze) <= acquireDistance && onDisplay($0) && !hidden($0) }
      .min { score($0) < score($1) }

    if let cur = current {
      if let match = bestMatch(for: cur.box, in: boxes), onDisplay(match) {
        lastSeenAt = now
        // Is something else clearly more in front?
        if !locked, let n = nearest, iou(n, match) < 0.3,
           score(match) > settledDistance,
           score(n) < score(match) * challengeRatio {
          if let c = challenger, iou(c, n) > 0.3 { challengerCount += 1 } else { challengerCount = 1 }
          challenger = n
          if challengerCount >= challengeFrames, let next = acquire(n, classify: classify, now: now) {
            lastEvent = "switched to a more central object"
            return next
          }
        } else {
          challenger = nil
          challengerCount = 0
        }
        follow(match, locked: locked, classify: classify)
        return current
      }
      // Not matched in this frame, or it left the display.
      let leftSquare = !onDisplay(cur.box)
      if !leftSquare && now - lastSeenAt <= holdMs {
        return current  // hold through a missed frame or two
      }
      lastEvent = leftSquare ? "target left the display square" : "target not seen for \(Int(holdMs)) ms"
      reset()
      if locked { return nil }
    }

    guard !locked, let n = nearest else { return nil }
    return acquire(n, classify: classify, now: now)
  }

  // MARK: Steps

  private func acquire(_ box: CGRect, classify: (CGRect) -> (String, Float)?, now: Double) -> GazeTarget? {
    guard let (label, confidence) = classify(box) else { return nil }
    reset()
    lastSeenAt = now
    recentLabels = [label]
    current = GazeTarget(label: label, confidence: confidence, box: box, fromFallback: false)
    if lastEvent.isEmpty { lastEvent = "new target" }
    return current
  }

  private func follow(_ box: CGRect, locked: Bool, classify: (CGRect) -> (String, Float)?) {
    guard var next = current else { return }
    // Glide toward the new position instead of jumping.
    let a: CGFloat = 0.5
    next.box = CGRect(
      x: next.box.minX + (box.minX - next.box.minX) * a,
      y: next.box.minY + (box.minY - next.box.minY) * a,
      width: next.box.width + (box.width - next.box.width) * a,
      height: next.box.height + (box.height - next.box.height) * a)
    // A locked target keeps its name. Otherwise the name is whatever most recent frames agree on.
    if !locked, let (label, confidence) = classify(box) {
      recentLabels.append(label)
      if recentLabels.count > labelWindow { recentLabels.removeFirst() }
      let counts = Dictionary(recentLabels.map { ($0, 1) }, uniquingKeysWith: +)
      if let (winner, votes) = counts.max(by: { $0.value < $1.value }),
         winner != next.label, votes * 2 > recentLabels.count {
        next.label = winner
      }
      if label == next.label { next.confidence = confidence }
    }
    current = next
  }

  // The box in this frame that is most likely the same object as `box`.
  // Boxes more than twice or less than half its size are a different object, such as the laptop
  // around a keyboard: when the keyboard is missed for a frame the target holds instead of
  // sliding onto the laptop.
  private func bestMatch(for box: CGRect, in boxes: [CGRect]) -> CGRect? {
    let area = max(box.width * box.height, 1e-6)
    let similar = boxes.filter { (0.5...2).contains($0.width * $0.height / area) }
    if let byOverlap = similar.max(by: { iou($0, box) < iou($1, box) }), iou(byOverlap, box) > 0.2 {
      return byOverlap
    }
    let near = similar.min { distance($0.center, box.center) < distance($1.center, box.center) }
    if let near, distance(near.center, box.center) < 0.12 { return near }
    return nil
  }

  // How directly in front a box is, lower is better: how far the gaze point is from the box
  // (zero inside it), plus a little for size so the smallest object under the gaze wins.
  func frontScore(_ b: CGRect, _ gaze: CGPoint) -> CGFloat {
    distanceToBox(b, gaze) + sizeWeight * sqrt(b.width * b.height)
  }

  private func distanceToBox(_ b: CGRect, _ p: CGPoint) -> CGFloat {
    let dx = max(b.minX - p.x, 0, p.x - b.maxX)
    let dy = max(b.minY - p.y, 0, p.y - b.maxY)
    return hypot(dx, dy)
  }

  private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    guard !i.isNull else { return 0 }
    let inter = i.width * i.height
    return inter / (a.width * a.height + b.width * b.height - inter)
  }

  private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}

extension CGRect {
  // Where the dot goes for an object in this box, given the camera region the dot field covers
  // (both normalized): the box center when it is on the field, else the middle of the part of
  // the box that is on the field, so a big object whose center is off the display still gets
  // the dot. Nil when no part of the box is on the field.
  func dotAnchor(in field: CGRect) -> CGPoint? {
    let c = CGPoint(x: midX, y: midY)
    if field.contains(c) { return c }
    let visible = intersection(field)
    guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
    return CGPoint(x: visible.midX, y: visible.midY)
  }
}
