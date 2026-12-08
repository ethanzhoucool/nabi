# Hardware

## Parts

The full list with prices and sources is in [bom.csv](bom.csv). Prices were checked in October 2026. Seeed sells in US dollars, so those lines are converted at 1.40 CAD/USD, and shipping is an estimate.

## Arm

Nabi uses the SO-101 arm from the [SO-ARM100](https://github.com/TheRobotStudio/SO-ARM100) project, which is released under Apache-2.0. Its parts are printed from the upstream STL files using the print settings in that repository.

The servos come from the SO-ARM101 Pro kit. The follower arm, which does the picking, uses 12 V STS3215 servos rated at 30 kg·cm, and Seeed lists its payload as 500 g. The leader arm uses 7.4 V servos and is only plugged in when recording demonstrations for the [learned grasp policy](../docs/design.md#picking-and-handing-over).

## Wiring

```mermaid
flowchart LR
    psu12[12 V 5 A supply] --> fb[Follower motor board]
    fb --> fs[6 x STS3215 12 V servos]
    psu5[5 V supply] --> lb[Leader motor board] --> ls[6 x STS3215 7.4 V servos]
    fb -- USB-C --> laptop[Laptop]
    lb -- USB-C --> laptop
    webcam[Overhead webcam] -- USB --> laptop
```

The servos on each arm are daisy-chained on one bus. The follower arm's 12 V supply stays within reach of the person supervising: unplugging it cuts power to the moving arm without touching the laptop or the camera.

## Printed parts

Both arms are printed from the upstream SO-101 files. The only other parts are the overhead camera mount and the table mat.

Upstream has two mounting plates for the motor board, and the Pro kit needs [`Seeedstudio_Mounting_Plate_SO101.stl`](https://github.com/TheRobotStudio/SO-ARM100/blob/main/STL/SO101/Individual/Seeedstudio_Mounting_Plate_SO101.stl). The kit's board is Seeed's bus servo driver board, which has a USB-C port, a green screw terminal and a "TTL Model" label. Its four M2 holes are 16.5 × 21 mm apart, and they don't line up with `WaveShare_Mounting_Plate_SO101.stl`, which was made for Waveshare's board.

The overhead camera stands on a post next to the arm, about 45 cm tall, and looks down at the table. The post is based on the SO-ARM100 project's [overhead webcam mount](https://github.com/TheRobotStudio/SO-ARM100/tree/main/Optional/Overhead_Cam_Mount_Webcam) (Apache-2.0), which is three printed parts held together with eight of the M2 screws that come with the servos:

| Part | Source |
|---|---|
| `arm_base.stl` | Upstream, unchanged. The follower arm sits on it, so the clamps that hold the arm down hold the post too, and the camera is always in the same place relative to the arm |
| `cam_mount_bottom.stl` | Upstream, unchanged. The lower half of the post |
| [`overhead_cam_mount/cam_mount_top_tripod.stl`](overhead_cam_mount/cam_mount_top_tripod.stl) | Nabi's replacement for upstream's `cam_mount_top.stl`. Same post, with a flat plate on top instead of a hinge |

Upstream's top part ends in a hinge that only fits the XPCAM N5 webcam. Nabi's top part ends in an 8 mm plate with a 6.8 mm hole in front of the post, braced by a gusset on each side. A 1/4"-20 × 1/2" bolt goes up through the hole into the webcam's tripod socket, and the webcam's own hinge tilts it down at the table. Any webcam with a tripod socket fits. Nabi uses the Saylas N51A (see [bom.csv](bom.csv)), which has a 110° view.

![Side and top views of the tripod-plate top part](overhead_cam_mount/preview.png)

[`overhead_cam_mount/build.py`](overhead_cam_mount/build.py) makes the part: it downloads upstream's top part from a pinned commit, cuts it off below the hinge and adds the plate. Change the sizes at the top of the file and run it again to make a different version. Print it lying on its side, like the upstream post, so the plate and gussets need no supports.

Set the webcam to 640 × 480 at 30 fps. Higher resolutions only slow down detection.

| Part | Purpose |
|---|---|
| ArUco table mat | A paper sheet, printed at exact scale, with four markers and an outline for the arm's base |

Nabi's own designs in this folder, including the camera mount's top part, are published under the CERN-OHL-S v2 licence. The top part is derived from the SO-ARM100 design, which stays under Apache-2.0.
