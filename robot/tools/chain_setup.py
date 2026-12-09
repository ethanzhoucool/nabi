"""Give an SO-101 arm's servos their IDs by growing the daisy chain one servo at a time.

New STS3215 servos all answer at ID 1, so they can't share the bus until each has its own ID.
LeRobot's `lerobot-setup-motors` has you move the board's cable from servo to servo. This
script leaves the board's cable on the base servo and has you plug in the links between servos
instead, from the base up, so the arm ends up wired the way it will run.

    python tools/chain_setup.py /dev/tty.usbmodemXXXX

1. Unplug every servo-to-servo cable; the board's cable goes to the base servo only.
2. The script gives the base a temporary ID (20), so the next servo's factory ID 1 is free.
3. Plug in the next link (base -> shoulder lift, then -> elbow, and so on). Each new servo is
   found at whatever ID it has (usually the factory ID 1) and gets its ID (2 to 6).
4. When the gripper has ID 6, the base gets its real ID, 1.

The script only reads the bus until it sees the change it expects, so it is safe to stop and
run again: it works out where it is from the IDs it finds. Turn the power off before plugging
or unplugging a servo cable.
"""

import sys
import time

from lerobot.motors import Motor, MotorNormMode
from lerobot.motors.feetech import FeetechMotorsBus

NAMES = ["shoulder_pan", "shoulder_lift", "elbow_flex", "wrist_flex", "wrist_roll", "gripper"]
TEMP_ID = 20
BAUD = 1_000_000
POLL_SECONDS = 1.0
KNOWN = {TEMP_ID, 2, 3, 4, 5, 6}


def scan(bus, definition):
    """IDs answering at 1 Mbaud, or None when the replies are garbled (two servos at one ID)."""
    try:
        bus.set_baudrate(BAUD)
        return set(bus._scan(definition))
    except Exception:
        return None


def change_id(bus, name, old_id):
    # A servo that is still powering up can miss the write: the next scan finds it and tries again.
    try:
        bus.setup_motor(name, initial_baudrate=BAUD, initial_id=old_id)
    except ConnectionError as e:
        print(f"  {name}: no answer yet ({e}); trying again.", flush=True)
        time.sleep(POLL_SECONDS)
        return
    print(f"  {name}: ID {old_id} -> {bus.motors[name].id}", flush=True)


def main(port):
    motors = {name: Motor(i + 1, "sts3215", MotorNormMode.RANGE_M100_100) for i, name in enumerate(NAMES)}
    motors["temp"] = Motor(TEMP_ID, "sts3215", MotorNormMode.RANGE_M100_100)
    bus = FeetechMotorsBus(port, motors)
    bus.connect(handshake=False)
    definition = bus._definition("gripper")
    last_message = None

    def say(message):
        nonlocal last_message
        if message != last_message:
            print(message, flush=True)
            last_message = message

    try:
        while True:
            ids = scan(bus, definition)
            if ids is None:
                say("Garbled replies: two servos share an ID. Unplug the link you just added and plug in one at a time.")
            elif ids == {1, 2, 3, 4, 5, 6}:
                print("Done: all six servos answer at IDs 1 to 6.", flush=True)
                return
            elif ids == {TEMP_ID, 2, 3, 4, 5, 6}:
                change_id(bus, "shoulder_pan", TEMP_ID)
            elif 1 in ids and len(ids) > 1 and ids <= {1, 2, 3, 4, 5, 6}:
                # Set up already; a servo missed one scan. A lone servo at ID 1 is a new one
                # straight from the factory, so it falls through and gets the temporary ID.
                say(f"Servos at IDs {sorted(ids)}. Waiting for the rest to answer.")
            elif not ids:
                say("No servo answers. Check that the power supply is on and the board's cable is on the base servo.")
            elif len(ids) == 1 and not ids <= KNOWN:
                (found,) = ids
                print(f"Base servo found at ID {found}. Giving it a temporary ID.", flush=True)
                change_id(bus, "temp", found)
            elif TEMP_ID in ids and len(ids - KNOWN) == 1:
                (found,) = ids - KNOWN
                new_name = next(n for n in NAMES[1:] if bus.motors[n].id not in ids)
                change_id(bus, new_name, found)
            else:
                next_name = next((n for n in NAMES[1:] if bus.motors[n].id not in ids), None)
                if TEMP_ID not in ids or next_name is None or len(ids - KNOWN) > 1:
                    say(f"Unexpected IDs on the bus: {sorted(ids)}. Unplug every servo-to-servo link and start again.")
                else:
                    say(f"Servos at IDs {sorted(ids)}. Power off, plug in the link to the {next_name.replace('_', ' ')} servo, power on.")
            time.sleep(POLL_SECONDS)
    except KeyboardInterrupt:
        print("Stopped.", flush=True)
    finally:
        bus.set_baudrate(BAUD)
        bus._close()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python tools/chain_setup.py <port>")
    main(sys.argv[1])
