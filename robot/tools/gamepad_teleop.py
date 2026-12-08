"""Drive the follower arm joint by joint with a PS4 (or other SDL-supported) controller.

    python tools/gamepad_teleop.py /dev/tty.usbmodemXXXX
    python tools/gamepad_teleop.py --dry-run     # controller only: prints what it would send

Needs the follower's calibration (`lerobot-calibrate ... --robot.id=nabi_follower`) and
`pip install pygame`. This is for trying the arm out; it is not one of Nabi's safety-checked
paths (see nabi_robot/arm.py), so stay next to the arm and the 12 V plug.

Controls (hold L1 to move; let go and the arm holds still):
    left stick  left/right   base (shoulder pan)
    left stick  up/down      shoulder
    right stick up/down      elbow
    right stick left/right   wrist roll
    D-pad up/down            wrist flex
    R2 / L2                  open / close the gripper
    Options                  quit (torque goes off, so support the arm first)

Each joint moves at most SPEED_DEG_S, and goals stay MARGIN_DEG inside the calibrated range.
If the controller disconnects, the script quits and torque goes off, like Options.
"""

import argparse
import json
import os
import time
from pathlib import Path

os.environ.setdefault("PYGAME_HIDE_SUPPORT_PROMPT", "1")
# Run from a terminal, this process is never the frontmost app; without this, SDL ignores the
# controller's input (and on macOS often doesn't list it at all).
os.environ.setdefault("SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS", "1")
# SDL's HIDAPI driver keeps dropping and re-adding a Bluetooth DualShock 4 on macOS (every
# second or two in testing); the system driver keeps it connected.
os.environ.setdefault("SDL_JOYSTICK_HIDAPI", "0")

import pygame
from pygame._sdl2 import controller as sdl_controller

from lerobot.robots.so_follower import SOFollower, SOFollowerRobotConfig

ROBOT_ID = "nabi_follower"
CALIBRATION = Path.home() / ".cache/huggingface/lerobot/calibration/robots/so_follower" / f"{ROBOT_ID}.json"
RATE_HZ = 50
SPEED_DEG_S = 40  # top joint speed with a stick fully over
GRIPPER_SPEED = 60  # gripper is 0 (closed) to 100 (open), in units per second
MARGIN_DEG = 5  # keep goals this far inside the calibrated range
# A goal stays at most this far from where the joint is. If something blocks a joint (the
# table, a joint stop, a heavy object), the goal waits for it instead of running ahead, so the
# arm doesn't lurch to catch up once it's free. The gripper is in percent, the rest in degrees.
LEAD = {"gripper": 15.0}
LEAD_DEG = 8.0
DEADZONE = 0.15
STEPS_PER_TURN = 4096

# joint name -> (input, sign); a stick or trigger gives -1..1, buttons give -1, 0 or 1
STICKS = {
    "shoulder_pan": (pygame.CONTROLLER_AXIS_LEFTX, 1),
    "shoulder_lift": (pygame.CONTROLLER_AXIS_LEFTY, -1),
    "elbow_flex": (pygame.CONTROLLER_AXIS_RIGHTY, 1),
    "wrist_roll": (pygame.CONTROLLER_AXIS_RIGHTX, 1),
}


def joint_limits():
    """Each joint's calibrated range in the degrees LeRobot uses (0 at the middle of the range)."""
    calibration = json.loads(CALIBRATION.read_text())
    limits = {}
    for name, c in calibration.items():
        half = (c["range_max"] - c["range_min"]) / 2 * 360 / (STEPS_PER_TURN - 1)
        limits[name] = (-half + MARGIN_DEG, half - MARGIN_DEG)
    limits["gripper"] = (0.0, 100.0)  # the gripper is in percent, not degrees
    return limits


def axis(pad, which):
    value = pad.get_axis(which) / 32767
    if abs(value) < DEADZONE:
        return 0.0
    return max(-1.0, min(1.0, value))


def open_controller(wait_seconds=5.0):
    pygame.init()
    sdl_controller.init()
    # A Bluetooth controller can take a few seconds to be listed.
    deadline = time.monotonic() + wait_seconds
    while sdl_controller.get_count() == 0 and time.monotonic() < deadline:
        pygame.event.pump()
        time.sleep(0.1)
    if sdl_controller.get_count() == 0:
        raise SystemExit("No game controller found. Connect it over USB (a data cable) or Bluetooth.")
    pad = sdl_controller.Controller(0)
    print(f"Controller: {pad.name}", flush=True)
    return pad


class Pad:
    """The first game controller, reopened if SDL drops and re-adds it.

    On macOS SDL sometimes re-lists a Bluetooth controller just after opening it, which
    detaches the first handle. Only after GRACE_SECONDS with no controller does it count as gone.
    """

    GRACE_SECONDS = 3.0

    def __init__(self):
        self.pad = open_controller()
        self.lost_since = None

    def poll(self):
        """Pump events; the controller handle, or None while it's missing. Raises when gone."""
        pygame.event.get()
        if self.pad.attached():
            self.lost_since = None
            return self.pad
        if sdl_controller.get_count() > 0:
            self.pad = sdl_controller.Controller(0)
            if self.pad.attached():
                self.lost_since = None
                return self.pad
        self.lost_since = self.lost_since or time.monotonic()
        if time.monotonic() - self.lost_since > self.GRACE_SECONDS:
            raise ConnectionError("controller disconnected")
        return None


def step_targets(pad, target, limits, dt):
    """Move the targets by what the controller says; True while L1 is held."""
    if not pad.get_button(pygame.CONTROLLER_BUTTON_LEFTSHOULDER):
        return False
    step = SPEED_DEG_S * dt
    for name, (which, sign) in STICKS.items():
        target[name] += sign * axis(pad, which) * step
    dpad = pad.get_button(pygame.CONTROLLER_BUTTON_DPAD_UP) - pad.get_button(pygame.CONTROLLER_BUTTON_DPAD_DOWN)
    target["wrist_flex"] += dpad * step
    grip = axis(pad, pygame.CONTROLLER_AXIS_TRIGGERRIGHT) - axis(pad, pygame.CONTROLLER_AXIS_TRIGGERLEFT)
    target["gripper"] += grip * GRIPPER_SPEED * dt
    for name, (low, high) in limits.items():
        if name in target:
            target[name] = min(max(target[name], low), high)
    return True


def dry_run():
    limits = joint_limits()
    pads = Pad()
    target = {name: (0.0 if name != "gripper" else 50.0) for name in limits}
    print("Dry run, no arm. Hold L1 and use the sticks; Options quits.", flush=True)
    dt = 1 / RATE_HZ
    while True:
        pad = pads.poll()
        if pad is None:
            time.sleep(dt)
            continue
        if pad.get_button(pygame.CONTROLLER_BUTTON_START):
            print("\nQuit.", flush=True)
            return
        if step_targets(pad, target, limits, dt):
            print("  ".join(f"{n[:8]:>8} {v:6.1f}" for n, v in target.items()), end="\r", flush=True)
        time.sleep(dt)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("port", nargs="?")
    parser.add_argument("--dry-run", action="store_true", help="read the controller and print targets; no arm")
    parser.add_argument("--debug", action="store_true", help="print what the controller and arm report")
    args = parser.parse_args()
    if args.dry_run:
        return dry_run()
    if not args.port:
        parser.error("give the arm's port, or --dry-run")

    if not CALIBRATION.exists():
        raise SystemExit(f"No calibration at {CALIBRATION}. Run lerobot-calibrate first.")
    limits = joint_limits()
    pads = Pad()

    # max_relative_target caps how far one command can move a joint from where it is.
    robot = SOFollower(SOFollowerRobotConfig(port=args.port, id=ROBOT_ID, max_relative_target=10.0))
    # robot.connect() without its torque-on surprise: every servo's goal is set to where it
    # already is before configure() turns the torque on, so nothing jumps to an old goal.
    robot.bus.connect()
    if not robot.is_calibrated:
        robot.bus.disconnect()
        raise SystemExit("The servos' calibration doesn't match the file. Run lerobot-calibrate again.")
    here = robot.bus.sync_read("Present_Position", normalize=False)
    robot.bus.sync_write("Goal_Position", here, normalize=False)
    robot.configure()
    try:
        target = {k.removesuffix(".pos"): v for k, v in robot.get_observation().items() if k.endswith(".pos")}
        print("Hold L1 and use the sticks. Options quits.", flush=True)
        dt = 1 / RATE_HZ
        last_debug = 0.0
        while True:
            start = time.monotonic()
            try:
                pad = pads.poll()
            except ConnectionError:
                print("Controller disconnected: quitting (torque goes off).", flush=True)
                break
            if pad is None:
                time.sleep(dt)
                continue
            if pad.get_button(pygame.CONTROLLER_BUTTON_START):
                break

            moving = step_targets(pad, target, limits, dt)
            if moving:
                present = robot.get_observation()
                for name in target:
                    lead = LEAD.get(name, LEAD_DEG)
                    here = present[f"{name}.pos"]
                    target[name] = min(max(target[name], here - lead), here + lead)
                sent = robot.send_action({f"{name}.pos": value for name, value in target.items()})
            if args.debug and time.monotonic() - last_debug > 0.5:
                last_debug = time.monotonic()
                l1 = pad.get_button(pygame.CONTROLLER_BUTTON_LEFTSHOULDER)
                sticks = [round(axis(pad, a), 2) for a in range(4)]
                info = f"L1={l1} sticks={sticks} target pan={target['shoulder_pan']:.1f} lift={target['shoulder_lift']:.1f}"
                if moving:
                    info += f" sent pan={sent['shoulder_pan.pos']:.1f} lift={sent['shoulder_lift.pos']:.1f}"
                print(info, flush=True)

            time.sleep(max(0.0, dt - (time.monotonic() - start)))
    except KeyboardInterrupt:
        pass
    finally:
        robot.disconnect()
        print("Torque off, port closed.", flush=True)


if __name__ == "__main__":
    main()
