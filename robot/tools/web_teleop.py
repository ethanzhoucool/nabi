"""Let someone drive the follower arm from a web page, with a live camera view.

    python tools/web_teleop.py /dev/tty.usbmodemXXXX            # the arm, at http://127.0.0.1:8000
    python tools/web_teleop.py /dev/tty.usbmodemXXXX --public   # plus a public link, through cloudflared
    python tools/web_teleop.py --fake                           # no arm: a pretend one, for trying the page

The script prints a link with a secret key in it. Anyone with the link can move the arm, so
send it only to people you trust, and stop the script (Ctrl-C) to turn the link off. --public
needs cloudflared (brew install cloudflared); its free quick tunnels need no account, and the
address changes every time.

The page works with a PS4 or Xbox controller plugged into the remote person's computer (same
buttons as tools/gamepad_teleop.py), with the keyboard, or with on-screen sticks on a phone.
Nothing moves unless an input is held: let go and the arm holds still. If the page stops
sending for COMMAND_TIMEOUT_S (a dropped connection, a closed tab), the arm holds still too.
One person drives at a time; anyone else who opens the link watches.

This is for showing the arm off, not one of Nabi's safety-checked paths (see
nabi_robot/arm.py). Stay next to the arm with the 12 V plug in reach while someone drives.
"""

import argparse
import json
import re
import secrets
import shutil
import signal
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROBOT_ID = "nabi_follower"
CALIBRATION = Path.home() / ".cache/huggingface/lerobot/calibration/robots/so_follower" / f"{ROBOT_ID}.json"
PAGE = Path(__file__).with_name("web_teleop.html")
JOINTS = ["shoulder_pan", "shoulder_lift", "elbow_flex", "wrist_flex", "wrist_roll", "gripper"]
RATE_HZ = 50
SPEED_DEG_S = 40  # top joint speed with an input fully on and the page's speed at 100%
GRIPPER_SPEED = 60  # gripper is 0 (closed) to 100 (open), in units per second
MARGIN_DEG = 5  # keep goals this far inside the calibrated range
# A goal stays at most this far from where the joint is, so a blocked joint doesn't build up a
# goal far ahead and lurch once it's free. Gripper in percent, the rest in degrees.
LEAD = {"gripper": 15.0}
LEAD_DEG = 8.0
STEPS_PER_TURN = 4096
COMMAND_TIMEOUT_S = 0.3  # no command for this long and the arm holds still
DRIVER_TIMEOUT_S = 5.0  # the driver's seat frees up after this long without commands


def joint_limits():
    """Each joint's calibrated range in the degrees LeRobot uses (0 at the middle of the range)."""
    calibration = json.loads(CALIBRATION.read_text())
    limits = {}
    for name, c in calibration.items():
        half = (c["range_max"] - c["range_min"]) / 2 * 360 / (STEPS_PER_TURN - 1)
        limits[name] = (-half + MARGIN_DEG, half - MARGIN_DEG)
    limits["gripper"] = (0.0, 100.0)
    return limits


class FakeArm:
    """Stands in for the follower so the page can be tried without hardware."""

    def __init__(self):
        self.pos = {name: 0.0 for name in JOINTS}
        self.pos["gripper"] = 50.0

    def read(self):
        return dict(self.pos)

    def send(self, target):
        self.pos.update(target)

    def close(self):
        pass


class RealArm:
    def __init__(self, port):
        from lerobot.robots.so_follower import SOFollower, SOFollowerRobotConfig

        self.robot = SOFollower(SOFollowerRobotConfig(port=port, id=ROBOT_ID, max_relative_target=10.0))
        # Connect without the torque-on jump: set every goal to where the servo already is
        # before configure() turns the torque on.
        self.robot.bus.connect()
        if not self.robot.is_calibrated:
            self.robot.bus.disconnect()
            raise SystemExit("The servos' calibration doesn't match the file. Run lerobot-calibrate again.")
        here = self.robot.bus.sync_read("Present_Position", normalize=False)
        self.robot.bus.sync_write("Goal_Position", here, normalize=False)
        self.robot.configure()

    def read(self):
        obs = self.robot.get_observation()
        return {name: obs[f"{name}.pos"] for name in JOINTS}

    def send(self, target):
        self.robot.send_action({f"{name}.pos": value for name, value in target.items()})

    def close(self):
        self.robot.disconnect()


class Controller:
    """Shared state between the web requests and the loop that moves the arm."""

    def __init__(self, arm, limits):
        self.arm = arm
        self.limits = limits
        self.lock = threading.Lock()
        self.velocity = {name: 0.0 for name in JOINTS}
        self.speed = 0.5
        self.last_command = 0.0
        self.driver = None
        self.driver_seen = 0.0
        self.present = arm.read()
        self.target = dict(self.present)
        self.stop = threading.Event()

    def _free_stale_seat(self, now):
        if self.driver is not None and now - self.driver_seen > DRIVER_TIMEOUT_S:
            self.driver = None

    def command(self, client, velocity, speed):
        """Take one command from a page; returns whether this client is the driver."""
        now = time.monotonic()
        with self.lock:
            self._free_stale_seat(now)
            if self.driver is None and any(velocity.values()):
                self.driver = client
            if self.driver != client:
                return False
            self.driver_seen = now
            self.velocity = {name: max(-1.0, min(1.0, float(velocity.get(name, 0.0)))) for name in JOINTS}
            self.speed = max(0.1, min(1.0, float(speed)))
            self.last_command = now
            return True

    def release(self, client):
        with self.lock:
            if self.driver == client:
                self.driver = None
                self.velocity = {name: 0.0 for name in JOINTS}

    def state(self, client):
        with self.lock:
            self._free_stale_seat(time.monotonic())
            return {
                "joints": {name: round(v, 1) for name, v in self.present.items()},
                "limits": self.limits,
                "driving": self.driver == client,
                "someone_else": self.driver not in (None, client),
            }

    def run(self):
        dt = 1 / RATE_HZ
        while not self.stop.is_set():
            start = time.monotonic()
            with self.lock:
                fresh = start - self.last_command < COMMAND_TIMEOUT_S
                velocity = dict(self.velocity) if fresh else None
                speed = self.speed
            present = self.arm.read()
            if velocity and any(velocity.values()):
                for name, v in velocity.items():
                    rate = GRIPPER_SPEED if name == "gripper" else SPEED_DEG_S
                    low, high = self.limits[name]
                    goal = self.target[name] + v * rate * speed * dt
                    lead = LEAD.get(name, LEAD_DEG)
                    goal = min(max(goal, present[name] - lead), present[name] + lead)
                    self.target[name] = min(max(goal, low), high)
                self.arm.send(self.target)
            else:
                # Not moving: keep the goal where the arm is, so the next move starts from there.
                self.target = dict(present)
            with self.lock:
                self.present = present
            time.sleep(max(0.0, dt - (time.monotonic() - start)))


class Camera:
    """Grabs frames on its own thread and keeps the latest one as a JPEG."""

    def __init__(self, index, width=640, height=480, fps=15):
        import cv2

        self.cv2 = cv2
        self.capture = cv2.VideoCapture(index)
        self.capture.set(cv2.CAP_PROP_FRAME_WIDTH, width)
        self.capture.set(cv2.CAP_PROP_FRAME_HEIGHT, height)
        self.period = 1 / fps
        self.frame = None
        self.condition = threading.Condition()
        if not self.capture.isOpened():
            raise SystemExit(f"Can't open camera {index}. Try another --camera index, or --no-camera.")
        threading.Thread(target=self._grab, daemon=True).start()

    def _grab(self):
        while True:
            ok, image = self.capture.read()
            if ok:
                ok, jpeg = self.cv2.imencode(".jpg", image, [self.cv2.IMWRITE_JPEG_QUALITY, 70])
            if ok:
                with self.condition:
                    self.frame = jpeg.tobytes()
                    self.condition.notify_all()
            time.sleep(self.period)

    def next_frame(self, timeout=2.0):
        with self.condition:
            self.condition.wait(timeout)
            return self.frame


def open_tunnel(local_url):
    """Start a cloudflared quick tunnel to local_url; returns (process, public address)."""
    cloudflared = shutil.which("cloudflared") or next(
        (str(p) for p in [Path.home() / ".revyl/bin/cloudflared"] if p.exists()), None
    )
    if cloudflared is None:
        raise SystemExit("--public needs cloudflared: brew install cloudflared")
    process = subprocess.Popen(
        [cloudflared, "tunnel", "--no-autoupdate", "--url", local_url],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
    )
    deadline = time.monotonic() + 30
    last = ""
    for line in process.stderr:
        last = line.strip() or last
        found = re.search(r"https://[a-z0-9-]+\.trycloudflare\.com", line)
        if found:
            # Keep reading its log so the pipe never fills up and stalls the tunnel.
            threading.Thread(target=lambda: [None for _ in process.stderr], daemon=True).start()
            return process, found.group(0)
        if time.monotonic() > deadline:
            break
    process.terminate()
    raise SystemExit(f"cloudflared didn't give a public address. Its last message: {last}\n"
                     "Cloudflare's free tunnels sometimes refuse for a minute; try again shortly.")


def make_handler(controller, camera, key):
    page = PAGE.read_text()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _authorized(self, query):
            return secrets.compare_digest(query.get("k", [""])[0], key)

        def _send(self, code, body, content_type="application/json"):
            data = body.encode() if isinstance(body, str) else body
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            url = urlparse(self.path)
            query = parse_qs(url.query)
            if not self._authorized(query):
                return self._send(403, "This link needs its key. Ask for the full link.", "text/plain")
            if url.path == "/":
                return self._send(200, page, "text/html; charset=utf-8")
            if url.path == "/state":
                state = controller.state(query.get("c", [""])[0])
                state["camera"] = camera is not None
                return self._send(200, json.dumps(state))
            if url.path == "/video" and camera is not None:
                self.send_response(200)
                self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                try:
                    while not controller.stop.is_set():
                        frame = camera.next_frame()
                        if frame is None:
                            continue
                        self.wfile.write(b"--frame\r\nContent-Type: image/jpeg\r\n")
                        self.wfile.write(f"Content-Length: {len(frame)}\r\n\r\n".encode())
                        self.wfile.write(frame + b"\r\n")
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return
            self._send(404, "Not found", "text/plain")

        def do_POST(self):
            url = urlparse(self.path)
            query = parse_qs(url.query)
            if not self._authorized(query):
                return self._send(403, "{}")
            length = min(int(self.headers.get("Content-Length", 0)), 4096)
            try:
                body = json.loads(self.rfile.read(length) or b"{}")
            except json.JSONDecodeError:
                return self._send(400, "{}")
            client = str(body.get("client", ""))[:64]
            if url.path == "/command":
                driving = controller.command(client, body.get("velocity", {}), body.get("speed", 0.5))
                return self._send(200, json.dumps({"driving": driving}))
            if url.path == "/release":
                controller.release(client)
                return self._send(200, "{}")
            self._send(404, "{}")

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("port", nargs="?", help="the follower's motor board port")
    parser.add_argument("--fake", action="store_true", help="no arm: drive a pretend one")
    parser.add_argument("--camera", type=int, default=0, help="camera index for the live view (default 0)")
    parser.add_argument("--no-camera", action="store_true", help="no live view")
    parser.add_argument("--http-port", type=int, default=8000)
    parser.add_argument("--public", action="store_true", help="also open a public link with cloudflared")
    args = parser.parse_args()
    if not args.fake and not args.port:
        parser.error("give the arm's port, or --fake")
    if not CALIBRATION.exists():
        raise SystemExit(f"No calibration at {CALIBRATION}. Run lerobot-calibrate first.")

    camera = None if args.no_camera else Camera(args.camera)
    arm = FakeArm() if args.fake else RealArm(args.port)
    controller = Controller(arm, joint_limits())
    loop = threading.Thread(target=controller.run, daemon=True)
    loop.start()

    key = secrets.token_urlsafe(9)
    # Only this computer can reach the server directly; a tunnel gives other people the link.
    server = ThreadingHTTPServer(("127.0.0.1", args.http_port), make_handler(controller, camera, key))
    server.daemon_threads = True
    # Closing the terminal tab or a plain kill stops it the same way Ctrl-C does: torque off,
    # tunnel closed.
    def interrupt(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGHUP, interrupt)
    tunnel = None
    try:
        print(f"On this computer: http://127.0.0.1:{args.http_port}/?k={key}", flush=True)
        if args.public:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            tunnel, address = open_tunnel(f"http://127.0.0.1:{args.http_port}")
            print(f"Send this link: {address}/?k={key}", flush=True)
        print("Ctrl-C stops it (the arm goes limp, so hold it first).", flush=True)
        if tunnel is None:
            server.serve_forever()
        else:
            tunnel.wait()
            print("The tunnel closed.", flush=True)
    except KeyboardInterrupt:
        pass
    finally:
        if tunnel is not None:
            tunnel.terminate()
        controller.stop.set()
        loop.join(timeout=1)
        server.server_close()
        arm.close()
        print("Torque off, port closed, link off.", flush=True)


if __name__ == "__main__":
    main()
