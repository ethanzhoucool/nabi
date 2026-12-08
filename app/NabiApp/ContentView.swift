import SwiftUI
import UIKit
import MWDATCamera
import MWDATCore
import MWDATDisplay
import MWDATInputs
import MWDATMockDevice

// Nabi on Meta Ray-Ban Display glasses: the glasses camera streams to the iPhone, Apple
// Vision finds the object straight ahead of the wearer and names it, and the glasses show a
// red dot on that object with its label. A Neural Band pinch locks the target (later, the
// robot arm picks up the locked object); another pinch unlocks it.
//
// Runs against real glasses on an iPhone, or a mock pair in the simulator (launch with
// --feed <video path> to give the mock camera something to look at).

struct ReadyTimeout: Error {}

@MainActor
@Observable
final class NabiModel {
  var status = "Starting"
  var needsRegistration = false
  var needsCameraPermission = false
  var previewDisplay: (any MockDisplayKit)?

  // What the phone shows: the latest camera frame and the target.
  var cameraFrame: UIImage?
  var target: GazeTarget?
  var locked = false
  var visionMs = 0
  var detectorName = ""

  // Calibration: how a point in the camera image maps onto the glasses display.
  var calibration = Calibration.load() {
    didSet { calibration.save(); renderSoon() }
  }

  @ObservationIgnored private var mock: (any MockGlasses)?
  @ObservationIgnored private var session: DeviceSession?
  @ObservationIgnored private var display: Display?
  @ObservationIgnored private var inputs: Inputs?
  @ObservationIgnored private var camera: Camera?
  @ObservationIgnored private var tokens: [any AnyListenerToken] = []
  @ObservationIgnored private var inputTask: Task<Void, Never>?
  @ObservationIgnored private let vision = GazeVision()
  @ObservationIgnored private let tracker = TargetTracker()
  @ObservationIgnored private let visionQueue = DispatchQueue(label: "nabi.vision", qos: .userInitiated)
  @ObservationIgnored private var visionBusy = false
  @ObservationIgnored private var lastVisionAt: Double = 0

  // The simulator always uses the mock glasses. On an iPhone the app talks to real glasses
  // through the Meta AI app, unless it is launched with --mock.
  #if targetEnvironment(simulator)
  let usesMock = true
  #else
  let usesMock = CommandLine.arguments.contains("--mock")
  #endif

  // MARK: Startup

  func start() async {
    guard session == nil else { return }
    do {
      if usesMock {
        try startMock()
      } else {
        try await waitForRegistration()
      }
      setStatus(usesMock ? "Waiting for the mock glasses" : "Waiting for your glasses to connect")
      // Meta's CameraAccess sample waits on the selector's active-device stream, not on
      // Device.linkState: a Device read through deviceForIdentifier never updates on its own.
      let selector = AutoDeviceSelector(wearables: Wearables.shared)
      try await waitForActiveDevice(selector)

      let session = try Wearables.shared.createSession(deviceSelector: selector)
      self.session = session
      let states = session.stateStream()
      try session.start()
      setStatus("Starting the session")
      for await state in states {
        nabiLog("session state: \(state)")
        if state == .started { break }
      }

      try await startDisplay(session)
      startInputs(session)
      try await startCamera(session)

      if usesMock {
        // Chrome preview at http://127.0.0.1:9000/ with Meta's Display Simulator extension.
        do {
          let port = try await MockDeviceKit.shared.startTestServer(port: 9000)
          nabiLog("test server on port \(port)")
        } catch {
          nabiLog("test server failed: \(error)")
        }
      }
      renderSoon()
      if fakeVision != nil { driveFakeVision() }
      if CommandLine.arguments.contains("--demo") { runDemo() }
    } catch {
      setStatus("Error: \(error)")
    }
  }

  private func startMock() throws {
    MockDeviceKit.shared.enable(
      config: MockDeviceKitConfig(initiallyRegistered: true, initialPermissionsGranted: true))
    let glasses = try MockDeviceKit.shared.pairGlasses(model: .metaRayBanDisplay)
    mock = glasses
    // Meta's BirdSpotter sample does all three: on, opened, worn.
    glasses.powerOn()
    glasses.unfold()
    glasses.don()
    // The mock camera needs something to show: a video file, or the phone's back camera.
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--feed"), i + 1 < args.count {
      glasses.services.camera.setCameraFeed(fileURL: URL(fileURLWithPath: args[i + 1]))
    } else {
      glasses.services.camera.setCameraFeed(cameraFacing: .back)
    }
    previewDisplay = glasses.services.display
  }

  // Real glasses: the app has to be registered with the Meta AI app first. With Developer
  // Mode on for the glasses in Meta AI, no Meta app ID is needed. Registration opens Meta AI,
  // which sends the user back through the nabi:// link (handled in NabiApp).
  private func waitForRegistration() async throws {
    let states = Wearables.shared.registrationStateStream()
    if Wearables.shared.registrationState == .registered { return }
    needsRegistration = true
    setStatus("Tap Connect glasses. Developer Mode must be on for your glasses in Meta AI.")
    for await state in states {
      nabiLog("registration state: \(state)")
      if state == .registered { break }
    }
    needsRegistration = false
  }

  func connectGlasses() {
    Task {
      do {
        try await Wearables.shared.startRegistration()
      } catch {
        setStatus("Registration failed: \(error)")
      }
    }
  }

  // Waits until the glasses show up as the active device. Real glasses can take a while (asleep,
  // folded, not worn, still reconnecting after Meta AI hands back), so this keeps waiting and
  // says so on screen instead of giving up. The mock gives up after 10 s.
  private func waitForActiveDevice(_ selector: AutoDeviceSelector) async throws {
    let start = ContinuousClock.now
    var attempt = 0
    while true {
      attempt += 1
      let devices = Wearables.shared.devices
      nabiLog("waiting for an active device, attempt \(attempt), known devices: \(devices.count)")
      let found = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
          for await id in selector.activeDeviceStream() {
            nabiLog("active device: \(String(describing: id))")
            if id != nil { return true }
          }
          nabiLog("active device stream ended")
          return false
        }
        group.addTask {
          try? await Task.sleep(for: .seconds(10))
          return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
      }
      if found { return }
      if usesMock { throw ReadyTimeout() }
      let waited = Int((ContinuousClock.now - start).components.seconds)
      setStatus("Still looking for your glasses (\(waited) s). Make sure they are on, unfolded, worn and connected in Meta AI.")
      try await Task.sleep(for: .seconds(1))
    }
  }

  private func setStatus(_ text: String) {
    status = text
    nabiLog("status: \(text)")
  }

  // MARK: Camera and vision

  private func startCamera(_ session: DeviceSession) async throws {
    if !usesMock {
      let status = try await Wearables.shared.checkPermissionStatus(.camera)
      nabiLog("camera permission: \(status)")
      if status != .granted {
        needsCameraPermission = true
        setStatus("Tap Allow camera. Meta AI will ask you to let Nabi use the glasses camera.")
        while try await Wearables.shared.checkPermissionStatus(.camera) != .granted {
          try await Task.sleep(for: .seconds(1))
        }
        needsCameraPermission = false
      }
    }
    // Low resolution is plenty for finding one object, and leaves room on the link.
    // --res medium or --res high to try a sharper stream.
    let args = CommandLine.arguments
    var resolution = StreamingResolution.low
    if let i = args.firstIndex(of: "--res"), i + 1 < args.count {
      resolution = args[i + 1] == "high" ? .high : args[i + 1] == "medium" ? .medium : .low
    }
    nabiLog("camera resolution: \(resolution)")
    let config = StreamConfiguration(videoCodec: .raw, resolution: resolution, frameRate: 15)
    guard let camera = try session.addCamera(config: config) else {
      setStatus("The glasses camera is not available")
      return
    }
    self.camera = camera
    let stream = camera.stream
    tokens.append(stream.statePublisher.listen { [weak self] state in
      nabiLog("camera state: \(state)")
      Task { @MainActor in
        if state == .streaming { self?.setStatus("Look at an object") }
      }
    })
    tokens.append(stream.errorPublisher.listen { [weak self] error in
      nabiLog("camera error: \(error)")
      Task { @MainActor in
        if case .deviceNotConnected = error {
          // The stream runs over Bluetooth Classic (see project.yml). On 1.0.x every failure to
          // bring up the link shows as deviceNotConnected, so this can't say which part failed.
          self?.setStatus("Camera stream could not connect (\(error)). Check the glasses are on, unfolded and connected over Bluetooth, then try again.")
        } else {
          self?.setStatus("Camera: \(error.localizedDescription)")
        }
      }
    })
    tokens.append(stream.videoFramePublisher.listen { [weak self] frame in
      guard let image = frame.makeUIImage() else { return }
      Task { @MainActor in self?.received(image) }
    })
    stream.start()
    setStatus("Starting the glasses camera")
  }

  func requestCameraPermission() {
    Task {
      do {
        let status = try await Wearables.shared.requestPermission(.camera)
        nabiLog("camera permission after request: \(status)")
      } catch {
        setStatus("Camera permission failed: \(error)")
      }
    }
  }

  // Frames arrive at up to 15 per second. Vision runs on one at a time, at most about 8 times
  // a second; frames that arrive while it is busy are skipped, so it never falls behind.
  // Vision and the tracker run off the main thread, on visionQueue only.
  @ObservationIgnored private var lastRealFrameAt: Double = 0

  private func received(_ image: UIImage, real: Bool = true) {
    if real { lastRealFrameAt = Self.nowMs() }
    cameraFrame = image
    // The window height depends on the camera frame's shape (see Calibration). Only real
    // frames count, not the stand-in gray frame.
    if real, image.size.height > 0 {
      let aspect = Double(image.size.width / image.size.height)
      if abs(aspect - calibration.cameraAspect) > 0.01 {
        nabiLog("camera frame \(Int(image.size.width))x\(Int(image.size.height))")
        calibration.cameraAspect = aspect
      }
    }
    let now = Self.nowMs()
    guard !visionBusy, now - lastVisionAt > 120 else { return }
    visionBusy = true
    lastVisionAt = now
    let locked = self.locked
    let calibration = self.calibration
    let vision = self.vision
    let tracker = self.tracker
    let fake = self.fakeVision
    visionQueue.async {
      // Redrawn here, off the main thread.
      guard let cg = Self.standardized(image) else {
        Task { @MainActor [weak self] in self?.visionBusy = false }
        return
      }
      let t0 = Self.nowMs()
      let boxes: [CGRect]
      let classify: (CGRect) -> (String, Float)?
      var detector = "Apple Vision"
      if let fake {
        detector = "fake"
        boxes = fake.boxes(at: t0, gaze: calibration.gaze)
        classify = { fake.label(for: $0, gaze: calibration.gaze) }
      } else if let detections = vision.detect(
        in: cg, crop: calibration.detectionCrop(frameWidth: cg.width, frameHeight: cg.height)) {
        detector = "YOLO11n"
        vision.gaze = calibration.gaze
        // YOLO11n names every box it finds, so naming a box is a lookup, not a second model.
        boxes = detections.map(\.box)
        classify = { box in
          detections.min {
            hypot($0.box.midX - box.midX, $0.box.midY - box.midY)
              < hypot($1.box.midX - box.midX, $1.box.midY - box.midY)
          }.map { ($0.label, $0.confidence) }
        }
      } else {
        vision.gaze = calibration.gaze
        let found = vision.objectBoxes(in: cg)
        // No object boxes: try a square around the gaze point instead.
        boxes = found.isEmpty ? [vision.fallbackBox(imageSize: CGSize(width: cg.width, height: cg.height))] : found
        classify = { vision.classify(cg, region: vision.padded($0, by: 0.12)) }
      }
      let target = tracker.update(
        boxes: boxes, gaze: calibration.gaze, locked: locked, now: t0,
        field: calibration.fieldWindow, classify: classify)
      let event = tracker.lastEvent
      let ms = Int(Self.nowMs() - t0)
      let used = detector
      if fake == nil { FrameLog.shared.maybeSave(cg, at: t0, calibration: calibration, target: target, ms: ms) }
      Task { @MainActor [weak self] in self?.analyzed(target, event: event, ms: ms, detector: used) }
    }
  }

  // Camera frames can come in a pixel layout Vision misreads, so each frame is redrawn into a
  // plain 8-bit sRGB image first, at most 720 pixels wide, which is plenty for one object and
  // keeps Vision fast.
  nonisolated private static func standardized(_ image: UIImage) -> CGImage? {
    let scale = min(1, 720 / max(image.size.width, 1))
    let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
    guard size.width > 0, size.height > 0 else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }.cgImage
  }

  private func analyzed(_ next: GazeTarget?, event: String, ms: Int, detector: String) {
    visionBusy = false
    visionMs = ms
    if detector != detectorName {
      nabiLog("detector in use: \(detector)")
      detectorName = detector
    }
    if !event.isEmpty { nabiLog("tracker: \(event)") }
    if next == nil && locked {
      locked = false
      nabiLog("lost the locked object")
    }
    guard next != target else { return }
    if next?.label != target?.label {
      nabiLog("target: \(next.map { "\($0.label) \(Int($0.confidence * 100))%" } ?? "none") (\(ms) ms)")
    }
    target = next
    renderSoon()
  }

  // With --fake-vision and no camera frames (the simulator's mock camera stops without a
  // video feed), feed a plain gray frame on a timer so the made-up detections still run.
  private func driveFakeVision() {
    let gray = UIGraphicsImageRenderer(size: CGSize(width: 360, height: 640)).image { ctx in
      UIColor(white: 0.3, alpha: 1).setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 360, height: 640))
    }
    Task { @MainActor [weak self] in
      while let self {
        if Self.nowMs() - self.lastRealFrameAt > 1000 { self.received(gray, real: false) }
        try? await Task.sleep(for: .milliseconds(150))
      }
    }
  }

  // --fake-vision: made-up detections, for the simulator, where Vision can't run.
  @ObservationIgnored private lazy var fakeVision: FakeVision? =
    CommandLine.arguments.contains("--fake-vision") ? FakeVision(start: Self.nowMs()) : nil

  // MARK: Input

  private func startInputs(_ session: DeviceSession) {
    do {
      guard let inputs = try session.addInputs() else {
        nabiLog("inputs unavailable, using phone buttons only")
        return
      }
      self.inputs = inputs
      // Inputs needs no Developer Center step in Developer Mode (Meta, discussion #352).
      // Real glasses never send Back: the Neural Band Back gesture closes the app on the
      // glasses and ends the session (Meta, issue #349).
      tokens.append(inputs.errorPublisher.listen { [weak self] error in
        nabiLog("inputs error: \(error)")
        Task { @MainActor in
          if error == .communicationError {
            // A short Bluetooth stall: input resumes on its own, and late events are dropped.
            self?.setStatus("Neural Band link stalled for a moment. Late pinches are ignored.")
          } else {
            self?.setStatus("Neural Band input unavailable (\(error)). Use the phone button.")
          }
        }
      })
      let events = inputs.events
      inputTask = Task { [weak self] in
        for await event in events { self?.handle(event) }
      }
    } catch {
      nabiLog("addInputs failed: \(error)")
    }
  }

  // Over Bluetooth the band's events can stall and then arrive in a burst (seen on real
  // glasses: about 9 s of swipes delivered within 0.2 s). A late pinch could lock the wrong
  // object, so events that arrive more than lateLimitMs after they were made are dropped.
  // Each event carries the glasses' own clock; the smallest phone-minus-glasses gap seen so
  // far is the "on time" baseline.
  @ObservationIgnored private var bestGapMs: Double?
  private static let lateLimitMs: Double = 400

  private func isLate(_ timestampMs: Int64) -> Bool {
    // The mock's timestamps don't share a clock with the phone's, so only real glasses are checked.
    guard !usesMock else { return false }
    let gap = Self.nowMs() - Double(timestampMs)
    guard let best = bestGapMs, gap >= best else {
      bestGapMs = gap
      return false
    }
    return gap - best > Self.lateLimitMs
  }

  nonisolated private static func nowMs() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

  private func handle(_ event: InputEvent) {
    switch event {
    case .select(_, let ts):
      if isLate(ts) { nabiLog("dropped late pinch"); return }
      nabiLog("input: select")
      toggleLock()
    case .nav(let direction, _, _):
      nabiLog("input: nav \(direction) (unused)")
    default:
      // Drags come with every pinch; Back never reaches apps on real glasses.
      break
    }
  }

  func toggleLock() {
    if locked {
      locked = false
      nabiLog("unlocked")
    } else if let target {
      locked = true
      nabiLog("locked: \(target.label)")
    } else {
      nabiLog("pinch with nothing to lock")
    }
    renderSoon()
  }

  // Stand-in for the Neural Band pinch: in the simulator it goes through the mock glasses'
  // input service, so it reaches the app the same way a real pinch would.
  func pinch() { if inputs != nil, let mock { mock.services.input.select() } else { toggleLock() } }

  // Used by CI: lock whatever is in view, then unlock, with time for a screenshot after each.
  private func runDemo() {
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(6)); self?.pinch()
      try? await Task.sleep(for: .seconds(4)); self?.pinch()
    }
  }

  // MARK: Display

  private func startDisplay(_ session: DeviceSession) async throws {
    let display = try session.addDisplay()
    self.display = display
    let (displayStates, cont) = AsyncStream.makeStream(of: DisplayState.self)
    tokens.append(display.statePublisher.listen { cont.yield($0) })
    display.start()
    for await state in displayStates {
      nabiLog("display state: \(state)")
      if state == .started { break }
    }
  }

  // Sending a frame to the glasses takes a while over Bluetooth (measured on real glasses:
  // a 600x600 image about 650 ms, a 300x85 image with native text about 200 ms, native text
  // alone about 70 ms). So the dot is drawn into a small image, the label is native text,
  // and only one frame is in flight at a time: when it lands, the newest state goes next.
  @ObservationIgnored private var sending = false
  @ObservationIgnored private var dirty = false
  @ObservationIgnored private var lastSent: DisplayContent?

  private func renderSoon() {
    dirty = true
    guard !sending else { return }
    Task { await sendLoop() }
  }

  private func sendLoop() async {
    sending = true
    defer { sending = false }
    while dirty {
      dirty = false
      let content = DisplayContent.make(target: target, locked: locked, calibration: calibration)
      // Skip frames that would look the same as the one already on the glasses.
      if let lastSent, !content.differsVisibly(from: lastSent) { continue }
      await send(content)
      lastSent = content
    }
  }

  private func send(_ content: DisplayContent) async {
    guard let display else { return }
    let field = content.drawField()
    let view = FlexBox(
      direction: .column, spacing: 6, alignment: .center, crossAlignment: .center,
      padding: EdgeInsets(top: 8, bottom: 20, leading: 20, trailing: 20)
    ) {
      MWDATDisplay.Image(image: field, sizePreset: .fill)
      MWDATDisplay.Text(content.title, style: .heading).alignSelf(.center)
      MWDATDisplay.Text(content.subtitle, style: .meta, color: .secondary).alignSelf(.center)
    }
    .onTap { [weak self] in Task { @MainActor in self?.toggleLock() } }
    let start = ContinuousClock.now
    do {
      try await display.send(view)
    } catch {
      nabiLog("send failed: \(error)")
      return
    }
    let d = start.duration(to: .now).components
    let ms = Int(Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15)
    nabiLog("frame sent in \(ms) ms: \(content.title)")
  }
}

// MARK: - Calibration

// The glasses display covers a small window of what the camera sees. Calibration describes
// that window in the camera image (normalized, origin top-left): its center, which is also
// the gaze point, and its width as a fraction of the camera image width. Measured by eye on
// Ray-Ban Display: the window is about the right half of the camera image and a little below
// the middle, because the camera sits at the left end of the frame and the display is in the
// right lens.
//
// The window's height is worked out rather than guessed. The display is 600x600, a square of
// about 14 degrees a side (20 degrees diagonal), and camera pixels are square, so the window is
// as tall as it is wide in camera pixels: width * 360 / 640 of the frame height for the 360x640
// stream. Height stretch is there in case lens distortion bends it.
//
// The dot is drawn in a 240x150 field that fills only the top of the display (fieldOnDisplay),
// with the label below it, so a camera point goes to display coordinates and then to the field.
struct Calibration: Equatable, Codable {
  var centerX: Double = 0.75
  var centerY: Double = 0.6
  var width: Double = 0.45
  var heightStretch: Double = 1
  // Camera frame width / height, taken from the frames. 360x640 is the low resolution stream.
  // Not saved: it comes from the stream each run.
  var cameraAspect: Double = 360.0 / 640.0

  private enum CodingKeys: String, CodingKey { case centerX, centerY, width, heightStretch }

  // Where the dot field sits on the 600x600 display, from the layout in send(): 20 px padding
  // left and right, 8 px on top, and the 240x150 image filled to 560 px wide, so 350 px tall.
  static let fieldOnDisplay = CGRect(x: 20.0 / 600, y: 8.0 / 600, width: 560.0 / 600, height: 350.0 / 600)

  var gaze: CGPoint { CGPoint(x: centerX, y: centerY) }

  // Display window height as a fraction of the camera image height.
  var height: Double { width * cameraAspect * heightStretch }

  // The camera region the whole display covers, for drawing on the phone.
  var window: CGRect {
    CGRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
  }

  // The camera region the dot field covers: the only place the dot can be.
  var fieldWindow: CGRect {
    let w = window, f = Self.fieldOnDisplay
    return CGRect(
      x: w.minX + f.minX * w.width, y: w.minY + f.minY * w.height,
      width: f.width * w.width, height: f.height * w.height)
  }

  // Where the detector looks: 1.5 times the display window's width around its center,
  // shaped like the model's 384x640 input so nothing is stretched. On a 360x640 frame with
  // the default window that is 243x405 px, enlarged to 384x640, so objects reach the model
  // about 1.5 times bigger than when the whole frame is squeezed in. Objects outside the crop
  // can't get the dot anyway, since it only shows inside the display.
  func detectionCrop(frameWidth: Int, frameHeight: Int) -> CGRect {
    let fw = Double(max(frameWidth, 1)), fh = Double(max(frameHeight, 1))
    let aspect = Double(GazeVision.detectorAspect)
    var w = min(fw, 1.5 * width * fw)
    var h = w / aspect
    if h > fh { h = fh; w = min(fw, h * aspect) }
    let nw = w / fw, nh = h / fh
    return CGRect(
      x: min(max(centerX - nw / 2, 0), 1 - nw), y: min(max(centerY - nh / 2, 0), 1 - nh),
      width: nw, height: nh)
  }

  // A camera point to a spot on the dot field, 0...1 on both axes when inside it.
  func toDisplay(_ p: CGPoint) -> CGPoint {
    let f = fieldWindow
    return CGPoint(x: (p.x - f.minX) / f.width, y: (p.y - f.minY) / f.height)
  }

  // A new key, so values saved by older versions of these sliders aren't misread.
  private static let key = "calibration.display"

  static func load() -> Calibration {
    guard let data = UserDefaults.standard.data(forKey: key),
          let c = try? JSONDecoder().decode(Calibration.self, from: data) else { return Calibration() }
    return c
  }

  func save() {
    if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
  }
}

// MARK: - Simulated vision

// Two made-up objects for testing the tracker and display where Vision can't run: a cup that
// drifts side to side near the gaze point, and a mouse that appears right on it from 8 s to
// 20 s, so the dot should switch to the mouse and then back.
nonisolated struct FakeVision: Sendable {
  let start: Double

  private func cupBox(_ s: Double, gaze: CGPoint) -> CGRect {
    let x = gaze.x + 0.12 * sin(s * 0.6)
    // A little above the gaze: the dot field is the top of the display, so the gaze point
    // sits near its bottom edge.
    return CGRect(x: x - 0.09, y: gaze.y - 0.02 - 0.05, width: 0.18, height: 0.1)
  }
  private func mouseBox(gaze: CGPoint) -> CGRect {
    CGRect(x: gaze.x - 0.05, y: gaze.y - 0.035, width: 0.1, height: 0.07)
  }

  func boxes(at now: Double, gaze: CGPoint) -> [CGRect] {
    let s = (now - start) / 1000
    var boxes = [cupBox(s, gaze: gaze)]
    if (8...20).contains(s) { boxes.append(mouseBox(gaze: gaze)) }
    return boxes
  }

  func label(for box: CGRect, gaze: CGPoint) -> (String, Float)? {
    let m = mouseBox(gaze: gaze)
    return hypot(box.midX - m.midX, box.midY - m.midY) < 0.01 ? ("mouse", 0.8) : ("cup", 0.9)
  }
}

// MARK: - What the glasses show

struct DisplayContent: Equatable {
  // Dot position in the field, 0...1; nil when there is no target.
  var dot: CGPoint?
  var locked: Bool
  var title: String
  var subtitle: String

  static let fieldSize = CGSize(width: 240, height: 150)

  static func make(target: GazeTarget?, locked: Bool, calibration: Calibration) -> DisplayContent {
    guard let target else {
      return DisplayContent(dot: nil, locked: false, title: "Look at an object", subtitle: "Nabi finds what is in front of you")
    }
    let p = calibration.toDisplay(target.box.dotAnchor(in: calibration.fieldWindow) ?? target.center)
    let percent = Int((target.confidence * 100).rounded())
    return DisplayContent(
      dot: p, locked: locked, title: target.label.capitalized,
      subtitle: locked ? "Locked. Pinch to release" : "\(percent)% sure. Pinch to lock")
  }

  // Small dot moves are not worth a 200 ms send.
  func differsVisibly(from other: DisplayContent) -> Bool {
    if title != other.title || subtitle != other.subtitle || locked != other.locked { return true }
    switch (dot, other.dot) {
    case (nil, nil): return false
    case let (a?, b?): return hypot(a.x - b.x, a.y - b.y) > 0.03
    default: return true
    }
  }

  // The display can't place elements at a point, so the dot is drawn into a small image.
  // Black is see-through on the glasses.
  func drawField() -> UIImage {
    let size = Self.fieldSize
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
      let cg = ctx.cgContext
      UIColor.black.setFill()
      ctx.fill(CGRect(origin: .zero, size: size))
      guard let dot else {
        // No target: a faint ring where the gaze point is.
        cg.setStrokeColor(UIColor(white: 0.35, alpha: 1).cgColor)
        cg.setLineWidth(2)
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        cg.strokeEllipse(in: CGRect(x: c.x - 10, y: c.y - 10, width: 20, height: 20))
        return
      }
      let red = UIColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)
      let inside = (0.04...0.96).contains(dot.x) && (0.04...0.96).contains(dot.y)
      // Off the display: pin to the edge, smaller, so it reads as "over there".
      let x = min(max(dot.x, 0.04), 0.96) * size.width
      let y = min(max(dot.y, 0.06), 0.94) * size.height
      let r: CGFloat = inside ? 9 : 6
      for (g, a) in [(r + 9, 0.12), (r + 5, 0.22), (r + 2, 0.35)] {
        cg.setFillColor(red.withAlphaComponent(a).cgColor)
        cg.fillEllipse(in: CGRect(x: x - g, y: y - g, width: g * 2, height: g * 2))
      }
      cg.setFillColor(UIColor.white.cgColor)
      cg.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
      cg.setFillColor(red.cgColor)
      cg.fillEllipse(in: CGRect(x: x - r + 2.5, y: y - r + 2.5, width: (r - 2.5) * 2, height: (r - 2.5) * 2))
      if locked {
        cg.setStrokeColor(UIColor.white.cgColor)
        cg.setLineWidth(2)
        cg.strokeEllipse(in: CGRect(x: x - r - 7, y: y - r - 7, width: (r + 7) * 2, height: (r + 7) * 2))
      }
    }
  }
}

// MARK: - Phone UI

struct DisplayPreview: UIViewRepresentable {
  let display: any MockDisplayKit
  func makeUIView(context: Context) -> UIView { display.createPreviewView() }
  func updateUIView(_ uiView: UIView, context: Context) {}
}

// The camera frame with the target's box drawn over it, so the phone shows what Nabi sees.
struct CameraView: View {
  let frame: UIImage
  let target: GazeTarget?
  let locked: Bool
  let gaze: CGPoint
  // The parts of the camera image the glasses display and its dot field cover.
  let window: CGRect
  let field: CGRect

  var body: some View {
    SwiftUI.Image(uiImage: frame).resizable().scaledToFit()
      .overlay {
        GeometryReader { geo in
          let w = geo.size.width, h = geo.size.height
          Rectangle()
            .stroke(Color.yellow.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            .frame(width: window.width * w, height: window.height * h)
            .position(x: window.midX * w, y: window.midY * h)
          Rectangle()
            .stroke(Color.red.opacity(0.6), lineWidth: 1)
            .frame(width: field.width * w, height: field.height * h)
            .position(x: field.midX * w, y: field.midY * h)
          if let target {
            let b = target.box
            // A faint outline of what was found; the dot is the main thing, as on the glasses.
            Rectangle()
              .stroke(Color.white.opacity(locked ? 0.6 : 0.35), lineWidth: 1)
              .frame(width: b.width * w, height: b.height * h)
              .position(x: b.midX * w, y: b.midY * h)
            // The same dot the glasses show, at the same spot (see DisplayContent.make and
            // drawField): on the part of the object that is on the display, kept off the edge.
            let a = target.box.dotAnchor(in: field) ?? target.center
            let d = CGPoint(x: (a.x - field.minX) / field.width, y: (a.y - field.minY) / field.height)
            let inside = (0.04...0.96).contains(d.x) && (0.04...0.96).contains(d.y)
            let p = CGPoint(
              x: (field.minX + min(max(d.x, 0.04), 0.96) * field.width) * w,
              y: (field.minY + min(max(d.y, 0.06), 0.94) * field.height) * h)
            FloatingDot(locked: locked, small: !inside)
              .position(p)
              .animation(.easeOut(duration: 0.15), value: p)
            SwiftUI.Text(locked ? "\(target.label) (locked)" : target.label)
              .font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 3)
              .background(Capsule().fill(locked ? Color.red : Color.black.opacity(0.6)))
              .foregroundStyle(.white)
              .fixedSize()
              .position(x: p.x, y: p.y + 22)
          }
          Circle().stroke(Color.yellow, lineWidth: 1.5)
            .frame(width: 14, height: 14)
            .position(x: gaze.x * w, y: gaze.y * h)
        }
      }
  }
}

// The red dot as the glasses draw it: a soft red glow, a white rim and a red center, with a
// white ring when locked, and smaller when the target is off the display.
struct FloatingDot: View {
  let locked: Bool
  let small: Bool

  var body: some View {
    let r: CGFloat = small ? 6 : 9
    let red = Color(red: 1, green: 0.23, blue: 0.19)
    ZStack {
      Circle().fill(red.opacity(0.12)).frame(width: (r + 9) * 2, height: (r + 9) * 2)
      Circle().fill(red.opacity(0.22)).frame(width: (r + 5) * 2, height: (r + 5) * 2)
      Circle().fill(red.opacity(0.35)).frame(width: (r + 2) * 2, height: (r + 2) * 2)
      Circle().fill(Color.white).frame(width: r * 2, height: r * 2)
      Circle().fill(red).frame(width: (r - 2.5) * 2, height: (r - 2.5) * 2)
      if locked {
        Circle().stroke(Color.white, lineWidth: 2).frame(width: (r + 7) * 2, height: (r + 7) * 2)
      }
    }
    .allowsHitTesting(false)
  }
}

struct ContentView: View {
  @State private var model = NabiModel()
  @State private var showCalibration = false

  var body: some View {
    ScrollView {
      VStack(spacing: 14) {
        SwiftUI.Text("Nabi").font(.largeTitle.bold())
        SwiftUI.Text(model.status).font(.footnote).foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        if model.needsRegistration {
          SwiftUI.Button("Connect glasses") { model.connectGlasses() }.buttonStyle(.borderedProminent)
        }
        if model.needsCameraPermission {
          SwiftUI.Button("Allow camera") { model.requestCameraPermission() }.buttonStyle(.borderedProminent)
        }

        // What the glasses camera sees, with the dot drawn where the glasses show it.
        ZStack {
          Color.black
          if let frame = model.cameraFrame {
            CameraView(
              frame: frame, target: model.target, locked: model.locked,
              gaze: model.calibration.gaze, window: model.calibration.window,
              field: model.calibration.fieldWindow)
          } else {
            SwiftUI.Text("Camera").foregroundStyle(.gray)
          }
        }
        .aspectRatio(9.0 / 16.0, contentMode: .fit)
        .frame(maxHeight: 560)
        .clipShape(RoundedRectangle(cornerRadius: 12))

        // The mock glasses (simulator) have no lenses to look through, so show their display.
        if let display = model.previewDisplay {
          DisplayPreview(display: display)
            .aspectRatio(1, contentMode: .fit)
            .frame(maxHeight: 200)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }

        HStack {
          SwiftUI.Text(model.target.map { "\($0.label) (\(Int($0.confidence * 100))%)" } ?? "No target")
            .font(.headline)
          Spacer()
          SwiftUI.Text("\(model.detectorName.isEmpty ? "vision" : model.detectorName) \(model.visionMs) ms").font(.caption).foregroundStyle(.secondary)
        }

        SwiftUI.Button(model.locked ? "Release" : "Lock (pinch)") { model.pinch() }
          .buttonStyle(.borderedProminent)
          .tint(model.locked ? .gray : .red)

        DisclosureGroup("Calibrate the dot", isExpanded: $showCalibration) {
          VStack(alignment: .leading, spacing: 8) {
            SwiftUI.Text("On the camera view the yellow dashed square is the glasses display and the red box inside is where the dot can go. Look at an object and move these until the dot sits on it.")
              .font(.caption).foregroundStyle(.secondary)
            CalibrationSlider(label: "Gaze left/right", value: $model.calibration.centerX, range: 0.3...1.0)
            CalibrationSlider(label: "Gaze up/down", value: $model.calibration.centerY, range: 0.1...0.9)
            CalibrationSlider(label: "Display width", value: $model.calibration.width, range: 0.2...0.9)
            CalibrationSlider(label: "Height stretch", value: $model.calibration.heightStretch, range: 0.5...2)
            SwiftUI.Button("Reset") { model.calibration = Calibration() }
          }
        }
      }
      .padding()
    }
    .task { await model.start() }
  }
}

struct CalibrationSlider: View {
  let label: String
  @Binding var value: Double
  let range: ClosedRange<Double>

  var body: some View {
    HStack {
      SwiftUI.Text(label).font(.caption).frame(width: 110, alignment: .leading)
      Slider(value: $value, in: range)
      SwiftUI.Text(String(format: "%.2f", value)).font(.caption.monospacedDigit()).frame(width: 40)
    }
  }
}
