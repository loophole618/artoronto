"""Stage a building for the CITY test-fit: copy its USDZ and write an editable colour palette.

    pip install usd-core              (once; the USD reader)
    py tools/fit_palette.py <model.usdz> [--anchor 3.5052,0,1.7272] [--keep-colours]

Writes field-tests/fit/model.usdz and field-tests/fit/palette.json (private: field-tests/ is
gitignored, and the model is Skyhook product geometry, not for this public repo). The studio
receiver (tools/look_server.py) serves both; the app re-reads the palette every 2 s while FIT is
on, so edit palette.json and the phone recolours while you look.

palette.json:
  anchor     the model's point (metres, its own frame) that goes on the lot: the centre of the
             street wall at grade. The app puts it `setback` behind the lot's front edge.
  look       "palette" (the colours below) or "modelled" (the USDZ's own materials)
  lighting   "lit" (shaded by the scene light) or "unlit" (flat colour, reads like a drawing)
  opacity    a multiplier on every material (0.5 = a ghost of the building)
  materials  one per material, matched in the app by its triangle count (names don't survive
             RealityKit's loader; the counts do, and in this model each one is unique):
             rgb (sRGB 0-1, as you'd pick it), opacity, and optional roughness, metallic, emissive.
--keep-colours rewrites everything but the colours already in an existing palette.json.
"""
import argparse, hashlib, json, pathlib, shutil, sys

from pxr import Usd, UsdGeom, UsdShade

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "field-tests" / "fit"


def srgb(c):
    """USD preview-surface colours are linear; the palette is in sRGB, the way colours are picked."""
    return round(12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055, 3)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model")
    ap.add_argument("--anchor", default="3.5052,0,1.7272",
                    help="street-wall centre at grade, model metres (Downtown fourplex: bay mateline, 5'-8\" behind the porch line)")
    ap.add_argument("--keep-colours", action="store_true")
    a = ap.parse_args()

    src = pathlib.Path(a.model)
    stage = Usd.Stage.Open(str(src))
    tris, mats = {}, {}
    for prim in stage.Traverse():
        if prim.IsA(UsdGeom.Mesh):
            counts = UsdGeom.Mesh(prim).GetFaceVertexCountsAttr().Get() or []
            for sub in UsdGeom.Subset.GetAllGeomSubsets(UsdGeom.Imageable(prim)):
                mat, _ = UsdShade.MaterialBindingAPI(sub.GetPrim()).ComputeBoundMaterial()
                if mat:
                    n = sum(counts[i] - 2 for i in sub.GetIndicesAttr().Get())
                    tris[mat.GetPrim().GetName()] = tris.get(mat.GetPrim().GetName(), 0) + n
        if prim.IsA(UsdShade.Shader):
            sh = UsdShade.Shader(prim)
            c, o = sh.GetInput("diffuseColor"), sh.GetInput("opacity")
            mats[prim.GetParent().GetName()] = (list(c.Get()) if c and c.Get() is not None else [0.8] * 3,
                                                float(o.Get()) if o and o.Get() is not None else 1.0)

    if len(set(tris.values())) != len(tris):
        print("warning: two materials share a triangle count; the app can't tell those apart", file=sys.stderr)

    old = {}
    if a.keep_colours and (OUT / "palette.json").exists():
        old = {m["name"]: m for m in json.loads((OUT / "palette.json").read_text())["materials"]}
    materials = []
    for name, n in sorted(tris.items(), key=lambda kv: -kv[1]):
        rgb, op = mats.get(name, ([0.8] * 3, 1.0))
        entry = {"name": name, "tris": n, "rgb": [srgb(x) for x in rgb], "opacity": round(op, 3)}
        if name in old:
            entry.update({k: v for k, v in old[name].items() if k not in ("name", "tris")})
        materials.append(entry)

    OUT.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, OUT / "model.usdz")
    sha = hashlib.sha256((OUT / "model.usdz").read_bytes()).hexdigest()
    prev = json.loads((OUT / "palette.json").read_text()) if a.keep_colours and (OUT / "palette.json").exists() else {}
    palette = {
        "model": src.name, "sha256": sha,
        "anchor": [float(x) for x in a.anchor.split(",")],
        "look": prev.get("look", "palette"), "lighting": prev.get("lighting", "lit"), "opacity": prev.get("opacity", 1.0),
        "materials": materials,
    }
    # one material per line, so it reads and edits as a list
    head = {k: v for k, v in palette.items() if k != "materials"}
    text = json.dumps(head, indent=1)[:-2] + ',\n "materials": [\n'
    text += ",\n".join("  " + json.dumps(m) for m in materials) + "\n ]\n}\n"
    json.loads(text)
    (OUT / "palette.json").write_text(text)
    print(f"{len(materials)} materials, {sum(tris.values())} triangles, sha256 {sha[:16]} -> {OUT}")


if __name__ == "__main__":
    main()
