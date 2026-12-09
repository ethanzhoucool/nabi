"""Drive the follower arm with the leader arm, like lerobot-teleoperate, without the wrist spin.

    python tools/leader_teleop.py --follower /dev/tty.usbmodemXXXX --leader /dev/tty.usbmodemYYYY

Needs both calibrations (nabi_follower and nabi_leader). This is for trying the arms out; it
is not one of Nabi's safety-checked paths (see nabi_robot/arm.py), so stay next to the arm and
the 12 V plug. Ctrl-C quits, and the follower goes limp, so hold it first.

Why not lerobot-teleoperate: the wrist roll reads from -180 to +180 degrees. Turn the leader's
wrist past half a turn and its reading jumps from +180 to -180, and the follower spins almost a
full turn the other way to follow it, twisting the wrist cable. Here the leader's wrist angle
is followed without the jump, and the follower's wrist stops at WRIST_LIMIT_DEG until the
leader comes back.
"""

import argparse
import logging
import time

from lerobot.robots.so_follower import SOFollower, SOFollowerRobotConfig
from lerobot.teleoperators.so_leader import SOLeader, SOLeaderTeleopConfig

FOLLOWER_ID = "nabi_follower"
LEADER_ID = "nabi_leader"
RATE_HZ = 60
STEP_DEG = 10.0  # most a joint moves in one command, so a start from a different pose is slow
WRIST_LIMIT_DEG = 170.0  # the follower's wrist roll stays within this of straight


class Unwrapper:
    """Turns a reading that wraps at +-180 into a continuous angle."""

    def __init__(self, angle):
        self.last = angle
        self.total = angle

    def update(self, angle):
        step = (angle - self.last + 180.0) % 360.0 - 180.0
        self.last = angle
        self.total += step
        return self.total


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--follower", required=True, help="the follower's motor board port")
    parser.add_argument("--leader", required=True, help="the leader's motor board port")
    args = parser.parse_args()

    # LeRobot logs a warning every time STEP_DEG trims a command, which floods the terminal
    # while the follower catches up at the start.
    logging.getLogger("lerobot.robots.utils").setLevel(logging.ERROR)

    leader = SOLeader(SOLeaderTeleopConfig(port=args.leader, id=LEADER_ID))
    robot = SOFollower(SOFollowerRobotConfig(port=args.follower, id=FOLLOWER_ID, max_relative_target=STEP_DEG))
    leader.connect(calibrate=False)
    if not leader.is_calibrated:
        leader.disconnect()
        raise SystemExit("The leader's calibration doesn't match its file. Run lerobot-calibrate for nabi_leader.")
    # robot.connect() without its torque-on surprise: every servo's goal is set to where it
    # already is before configure() turns the torque on, so nothing jumps to an old goal.
    robot.bus.connect()
    if not robot.is_calibrated:
        robot.bus.disconnect()
        leader.disconnect()
        raise SystemExit("The follower's calibration doesn't match its file. Run lerobot-calibrate for nabi_follower.")
    here = robot.bus.sync_read("Present_Position", normalize=False)
    robot.bus.sync_write("Goal_Position", here, normalize=False)
    robot.configure()

    try:
        action = leader.get_action()
        wrist = Unwrapper(action["wrist_roll.pos"])
        held = False
        print("Move the leader. Ctrl-C quits (hold the follower first).", flush=True)
        dt = 1 / RATE_HZ
        while True:
            start = time.monotonic()
            action = leader.get_action()
            angle = wrist.update(action["wrist_roll.pos"])
            action["wrist_roll.pos"] = max(-WRIST_LIMIT_DEG, min(WRIST_LIMIT_DEG, angle))
            if (abs(angle) > WRIST_LIMIT_DEG) != held:
                held = not held
                print("Wrist at its limit: turn the leader's wrist back." if held else "Wrist following again.", flush=True)
            robot.send_action(action)
            time.sleep(max(0.0, dt - (time.monotonic() - start)))
    except KeyboardInterrupt:
        pass
    finally:
        robot.disconnect()
        leader.disconnect()
        print("Torque off, ports closed.", flush=True)


if __name__ == "__main__":
    main()
