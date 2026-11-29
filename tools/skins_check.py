"""Stack Skyewriter's fourplex from the USDZ skins and compare it with Skyewriter's own baked AR fourplex.

  <python with usd-core> tools/skins_check.py <skyewriter downtown-blocks dir> [skins dir]

The placement is the one the phone will use (Y up): a skin point p goes to
    host = (ox, oz, -oy) + Ry(rotationDeg) p
where (ox, oy, oz) and rotationDeg are Skyewriter's Revit placement (fourplex-placements.json, z up).
Rz in Revit's frame is Ry by the same angle in the Y-up frame, since (x, y, z) -> (x, z, -y).
Passes when the stacked bounds match ar/DT-fourplex-ar-check.json (made from the full skins, so the
light skins may differ by a few centimetres).
"""
import json
import math
import os
import sys

from pxr import Usd, UsdGeom

src = os.path.abspath(sys.argv[1])
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
skins = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else os.path.join(repo, "field-tests", "fit", "skins")


def points(block):
    stage = Usd.Stage.Open(os.path.join(skins, block + ".usdz"))
    pts = []
    for prim in stage.Traverse():
        if prim.IsA(UsdGeom.Mesh):
            xf = UsdGeom.Xformable(prim).ComputeLocalToWorldTransform(Usd.TimeCode.Default())
            pts += [xf.Transform(p) for p in UsdGeom.Mesh(prim).GetPointsAttr().Get()]
    return pts


plan = json.load(open(os.path.join(src, "fourplex-placements.json"), encoding="utf-8"))
cache = {}
lo, hi = [math.inf] * 3, [-math.inf] * 3
for inst in plan["instances"]:
    block = inst["block"].replace("-full", "")
    pts = cache.setdefault(block, points(block))
    ox, oy, oz = inst["originM"]
    t = (ox, oz, -oy)
    a = math.radians(inst["rotationDeg"])
    c, s = math.cos(a), math.sin(a)
    for p in pts:
        q = (t[0] + c * p[0] + s * p[2], t[1] + p[1], t[2] - s * p[0] + c * p[2])
        for i in range(3):
            lo[i] = min(lo[i], q[i]); hi[i] = max(hi[i], q[i])

ref = json.load(open(os.path.join(src, "ar", "DT-fourplex-ar-check.json"), encoding="utf-8"))
# The reference is Revit-framed in its check file (z up): convert its bounds to Y up for the comparison.
rlo, rhi = ref["minM"], ref["maxM"]
want_lo = (rlo[0], rlo[2], -rhi[1])
want_hi = (rhi[0], rhi[2], -rlo[1])
worst = max(max(abs(a - b) for a, b in zip(lo, want_lo)), max(abs(a - b) for a, b in zip(hi, want_hi)))
print("stacked  lo %s  hi %s" % ([round(v, 3) for v in lo], [round(v, 3) for v in hi]))
print("skyewriter lo %s  hi %s" % ([round(v, 3) for v in want_lo], [round(v, 3) for v in want_hi]))
print("worst difference %.3f m -> %s" % (worst, "PASS" if worst < 0.1 else "FAIL"))
sys.exit(0 if worst < 0.1 else 1)
