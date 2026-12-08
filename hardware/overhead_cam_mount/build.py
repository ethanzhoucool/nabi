"""Build Nabi's overhead camera mount top for webcams with a tripod socket.

The SO-ARM100 overhead webcam mount is two posts stacked on each other. Its top
part ends in a hinge sized for the XPCAM N5 webcam. This script takes that top
part, cuts it off below the hinge and puts a flat plate on top. A 1/4"-20 bolt
goes up through the plate into the webcam's tripod socket, so any webcam with a
tripod thread fits, and the webcam's own hinge tilts it down at the table.

The upstream bottom part and arm base are printed unchanged.

Usage:
    pip install numpy trimesh manifold3d
    python build.py            # writes cam_mount_top_tripod.stl next to this file

The upstream STL is downloaded from a pinned commit, so the result doesn't
change when upstream does.
"""

from pathlib import Path
import urllib.request

import numpy as np
import trimesh
from manifold3d import Manifold, Mesh

UPSTREAM_COMMIT = "c8af7c4b7abe191b149c618bb36044425f4ad159"
UPSTREAM_URL = (
    "https://raw.githubusercontent.com/TheRobotStudio/SO-ARM100/"
    f"{UPSTREAM_COMMIT}/Optional/Overhead_Cam_Mount_Webcam/stl/cam_mount_top.stl"
)

# All sizes in mm. In the upstream file, +Y runs up the post: y = 0 is the
# joint with the bottom part and the webcam hinge starts at about y = 215.
# The post is 25.4 mm in X and 36.6 mm in Z, centred on x = 0, z = 0.
CUT_Y = 210.0  # keep the post below this; everything above is the old hinge
PLATE_THICKNESS = 8.0  # with a 1/2" bolt, about 4.7 mm goes into the socket
PLATE_Z_MIN = -18.3  # flush with the back of the post
PLATE_Z_MAX = 45.0  # reaches forward over the workspace
POST_HALF_X = 12.7  # plate is as wide as the post, so it prints without overhangs
HOLE_Z = 32.0  # bolt hole, in front of the post so the bolt goes in from below
HOLE_DIAMETER = 6.8  # clearance for a 1/4"-20 bolt (6.35 mm)
GUSSET_WIDTH = 4.0  # one gusset on each side, leaving room for the bolt head
GUSSET_DROP = 30.0  # how far down the post the gussets run

HERE = Path(__file__).resolve().parent
CACHE = HERE / ".cache" / "cam_mount_top.stl"
OUTPUT = HERE / "cam_mount_top_tripod.stl"


def to_manifold(mesh: trimesh.Trimesh) -> Manifold:
    return Manifold(
        Mesh(
            vert_properties=np.asarray(mesh.vertices, dtype=np.float32),
            tri_verts=np.asarray(mesh.faces, dtype=np.uint32),
        )
    )


def to_trimesh(solid: Manifold) -> trimesh.Trimesh:
    mesh = solid.to_mesh()
    return trimesh.Trimesh(vertices=mesh.vert_properties[:, :3], faces=mesh.tri_verts)


def box(x0, x1, y0, y1, z0, z1) -> Manifold:
    return Manifold.cube([x1 - x0, y1 - y0, z1 - z0]).translate([x0, y0, z0])


def gusset(x0: float, x1: float) -> Manifold:
    """A triangle under the forward part of the plate, braced against the post."""
    post_front = 17.0  # just inside the post's front face, so the two overlap
    # Triangle in the (z, y) plane: along the plate's underside, then down the post.
    profile = [
        (post_front, CUT_Y + 0.5),
        (PLATE_Z_MAX, CUT_Y + 0.5),
        (post_front, CUT_Y - GUSSET_DROP),
    ]
    corners = [(x, y, z) for x in (x0, x1) for z, y in profile]
    return Manifold.hull_points(corners)


def build() -> trimesh.Trimesh:
    if not CACHE.exists():
        CACHE.parent.mkdir(exist_ok=True)
        try:
            urllib.request.urlretrieve(UPSTREAM_URL, CACHE)
        except OSError as error:
            raise SystemExit(
                f"Couldn't download the upstream part ({error}).\n"
                f"Download it yourself and run this again:\n"
                f"  curl -L -o {CACHE} {UPSTREAM_URL}"
            ) from error
    upstream = to_manifold(trimesh.load(CACHE, force="mesh"))

    post = upstream ^ box(-50, 50, -1, CUT_Y, -50, 50)
    plate = box(-POST_HALF_X, POST_HALF_X, CUT_Y, CUT_Y + PLATE_THICKNESS, PLATE_Z_MIN, PLATE_Z_MAX)
    gussets = gusset(-POST_HALF_X, -POST_HALF_X + GUSSET_WIDTH) + gusset(
        POST_HALF_X - GUSSET_WIDTH, POST_HALF_X
    )
    hole = (
        Manifold.cylinder(PLATE_THICKNESS + 2, HOLE_DIAMETER / 2, circular_segments=64)
        .rotate([-90, 0, 0])
        .translate([0, CUT_Y - 1, HOLE_Z])
    )
    return to_trimesh(post + plate + gussets - hole)


if __name__ == "__main__":
    part = build()
    part.export(OUTPUT)
    size = part.bounds[1] - part.bounds[0]
    print(f"wrote {OUTPUT.name}: {size[0]:.1f} x {size[1]:.1f} x {size[2]:.1f} mm, watertight={part.is_watertight}")
