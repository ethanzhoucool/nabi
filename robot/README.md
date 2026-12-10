# robot

Arm control for Nabi. This drives the SO-101 follower arm from the laptop over USB with [LeRobot](https://github.com/huggingface/lerobot).

Status: Phase 0. The follower arm is built, its servos have their ids and it is calibrated (December 2026). It has been driven with a PS4 controller through `tools/gamepad_teleop.py`, but not yet through `NabiArm`. The safety limits in `nabi_robot/config.py` are not set, so `NabiArm` refuses to move the arm until they are filled in during Phase 2.

## What's here

| File | What it is |
|---|---|
| `requirements.txt` | Pinned top-level packages: `lerobot[feetech,hardware]==0.7.0` and pytest |
| `requirements-lock.txt` | Every package version from the tested install (`pip freeze`) |
| `nabi_robot/config.py` | Port, arm id and the safety limits from [docs/safety.md](../docs/safety.md) |
| `nabi_robot/limits.py` | The workspace box, speed limit and gripper torque checks |
| `nabi_robot/arm.py` | `NabiArm`, a small wrapper around LeRobot's `SO101Follower` |
| `tests/` | Tests for the checks. No hardware needed |
| `tools/chain_setup.py` | Gives the servos their ids with the arm already built (see step 2) |
| `tools/gamepad_teleop.py` | Drives the follower joint by joint with a PS4 controller, for trying it out |
| `tools/leader_teleop.py` | Drives the follower with the leader, without the wrist spin `lerobot-teleoperate` has |
| `tools/web_teleop.py` | Lets someone drive the follower from a web page, over a link you send them |

## Set up the environment

LeRobot 0.7.0 needs Python 3.12 or newer. Its guide uses 3.12 with conda, and says any environment manager works. This project uses a plain venv with Homebrew's Python 3.12.

```bash
cd robot
brew install python@3.12            # if python3.12 isn't installed yet
python3.12 -m venv .venv
source .venv/bin/activate
pip install --upgrade pip
pip install -r requirements.txt      # or requirements-lock.txt for the exact tested set
pytest
```

The `feetech` extra adds the motor driver for the STS3215 servos. The `hardware` extra adds `pynput`, `pyserial` and `deepdiff`, which the calibrate and teleoperate commands use. Recording datasets and training come later (Phase 6) and need more extras, such as `dataset` and `training`. Those also need `ffmpeg`.

On Apple Silicon, PyTorch needs macOS 14 or newer.

## First run with the kit

Do these steps for the follower arm and then the leader arm. The follower uses `--robot.*` flags and the leader uses `--teleop.*` flags. Keep the follower's 12 V plug within reach, as in [hardware/README.md](../hardware/README.md#wiring).

### 1. Find the ports

Plug the motor board into USB and power, then run:

```bash
lerobot-find-port
```

Unplug the USB cable when it asks and press Enter. It prints the port, something like `/dev/tty.usbmodem585A0076841`. Do this for each arm and write down which port is which. Put the follower's port in `FOLLOWER_PORT` in `nabi_robot/config.py`.

### 2. Set the motor ids

New motors all start with id 1, so each one needs its own id once. The command asks you to plug in one motor at a time, starting with the gripper.

```bash
lerobot-setup-motors --robot.type=so101_follower --robot.port=<follower port>
lerobot-setup-motors --teleop.type=so101_leader --teleop.port=<leader port>
```

If the arm is already built, moving that one cable from servo to servo is awkward. `tools/chain_setup.py` does the same job with the board's cable left on the base servo:

```bash
python tools/chain_setup.py <port>
```

Unplug every servo-to-servo cable first, with the power off. The script gives the base servo a temporary id, then asks you to plug the links back in one at a time, from the base up, and gives each new servo its id as it appears. Turn the power off before each plug. Two new servos on the cable at once both answer at id 1, and their replies garble, so add one link at a time. The script works out where it is from the ids it finds, so it is safe to stop and run again. It assumes the SO-101 order: base, shoulder, elbow, wrist flex, wrist roll, gripper.

### 3. Calibrate

Move the arm so every joint is in the middle of its range, press Enter, then move each joint through its full range.

```bash
lerobot-calibrate --robot.type=so101_follower --robot.port=<follower port> --robot.id=nabi_follower
lerobot-calibrate --teleop.type=so101_leader --teleop.port=<leader port> --teleop.id=nabi_leader
```

Every joint has to reach both ends of its range before the second Enter. A joint that only went one way gets a range of about half what it should be. Nabi's follower came out at 196° to 222° for the bending joints and 141° for the gripper. If the numbers are wrong, run the command again and type `c` at the prompt to recalibrate. Pressing Enter there keeps the old file.

Use `nabi_follower` as the follower id. That is `FOLLOWER_ID` in `config.py`, and `NabiArm` loads the calibration saved under that name (in `~/.cache/huggingface/lerobot/calibration/`).

### 4. Check it with the leader arm

```bash
lerobot-teleoperate \
    --robot.type=so101_follower --robot.port=<follower port> --robot.id=nabi_follower \
    --teleop.type=so101_leader --teleop.port=<leader port> --teleop.id=nabi_leader
```

Moving the leader by hand should move the follower. Follow the testing rules in [docs/safety.md](../docs/safety.md#rules-for-testing): nobody at the table, and a second person at the 12 V plug.

With `lerobot-teleoperate`, turning the leader's wrist past half a turn makes the follower's wrist spin almost a full turn the other way, because the reading jumps from +180 to -180 degrees. `tools/leader_teleop.py` does the same job without that: the follower's wrist stops at 170 degrees until the leader turns back. It also moves each joint at most 10 degrees per step, so a start from a different pose is slow.

```bash
.venv/bin/python tools/leader_teleop.py --follower <follower port> --leader <leader port>
```

### Try the follower with a PS4 controller

Before the leader arm is built, `tools/gamepad_teleop.py` drives the calibrated follower joint by joint. It needs `pygame`, which is in `requirements.txt`. Pair the controller over Bluetooth first: hold Share, then PS, until the light bar double-flashes, then connect it in System Settings → Bluetooth.

```bash
python tools/gamepad_teleop.py --dry-run    # controller only: prints the targets
python tools/gamepad_teleop.py <follower port>
```

| Control | Joint |
|---|---|
| Hold L1 | Nothing moves without it. Let go and the arm holds still |
| Left stick left/right | Base |
| Left stick up/down | Shoulder |
| Right stick up/down | Elbow |
| Right stick left/right | Wrist roll |
| D-pad up/down | Wrist flex |
| R2 / L2 | Open / close the gripper |
| Options | Quit. Torque goes off and the arm drops, so hold it first |

Joints move at up to 40°/s and stay 5° inside the calibrated range. Each servo's goal is set to where it already is before torque comes on, so nothing jumps at start. `--debug` prints what the controller and arm report.

On macOS, SDL's HIDAPI driver kept dropping a Bluetooth DualShock 4 and adding it again every second or two, so the script uses the system driver (`SDL_JOYSTICK_HIDAPI=0`). It also sets `SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS=1`, because a terminal program is never the frontmost app and SDL ignores the controller otherwise.

This script is for trying the arm out. It doesn't go through `NabiArm` or the Phase 2 limits, so stay next to the arm and the 12 V plug.

### Let someone drive it over the internet

```bash
.venv/bin/python tools/web_teleop.py <follower port> --public
```

This prints a link with a secret key in it. Whoever opens it sees the camera and can drive the arm with a keyboard, a PS4 or Xbox controller (hold L1, same layout as above), or on-screen sticks on a phone. Nothing moves unless they're holding a control. If their connection drops for a third of a second, the arm holds still. One person drives at a time, and anyone else with the link watches.

`--public` uses a free Cloudflare quick tunnel (`brew install cloudflared`), so the address changes every run. Ctrl-C turns the link off and the arm goes limp. The first run asks for camera access; allow it for the terminal. `--camera 1` picks another camera, `--no-camera` turns the view off, and `--fake` runs a pretend arm for trying the page.

Anyone with the link can move the arm, so only send it to people you trust, and stay next to the arm and the 12 V plug while they drive.

## Safety limits (Phase 2)

`nabi_robot/config.py` has three limits from docs/safety.md, all marked TODO:

- `max_joint_speed_deg_s`: top joint speed. `move_to()` splits every move into steps that stay under it.
- `workspace`: the box the gripper must stay inside. `move_to_xyz()` refuses any point outside it.
- `gripper_max_torque_limit`: written to the gripper servo's `Max_Torque_Limit` register on connect (1000 means 100%). LeRobot already writes 500 there by default.

Until a limit is set, the check that uses it raises `LimitError` and the arm does not move. `tests/test_limits.py` has a test that fails once the real values go in, as a reminder to review the tests then.

`move_to_xyz()` does nothing past the box check, because inverse kinematics is Phase 4.

## LeRobot docs used

- [Installation](https://huggingface.co/docs/lerobot/installation)
- [SO-101](https://huggingface.co/docs/lerobot/so101): find port, setup motors, calibrate
- [Cheat sheet](https://huggingface.co/docs/lerobot/cheat-sheet): all CLI commands
- [lerobot 0.7.0 on PyPI](https://pypi.org/project/lerobot/0.7.0/)

The command names here (`lerobot-find-port`, `lerobot-setup-motors`, `lerobot-calibrate`, `lerobot-teleoperate`) and the `so101_follower` and `so101_leader` types were checked against the installed 0.7.0 package. Older guides use `python -m lerobot.find_port` and other names that no longer work.
