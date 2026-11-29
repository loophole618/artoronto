"""Skyewriter's Downtown block skins (one GLB per module or porch) as USDZ the phone can stack.

  py -3.14 <blender skill>/blender.py run tools/skins_to_usdz.py -- <skyewriter skin dir> [out dir] [--full]

Reads the light skins (<block>-lite.glb; --full takes <block>-skin.glb) named in the dir's
skins.json, and writes, for each, <out>/<block>.usdz plus <out>/skins.json (sha256, triangles,
materials, bounds). The default out is field-tests/fit/skins, which is gitignored: the skins are
Skyhook product geometry and stay off the public repo. The studio receiver serves that folder.

Each skin keeps its OWN frame, the block frame of Skyewriter's placements (fourplex-placements.json,
Skyhook.Core BlockPlacement): metres, origin at the block's insertion corner. In Revit terms (z up) a
block point p lands at host = origin + Rz(rotation) p; the USDZ is Y up (x, z, -y), as Skyewriter's
export_ar.py writes the whole fourplex, so the phone applies the same placement about its Y axis.

Two things follow Skyewriter's export_ar.py (read there, not changed):
  - Same-coloured materials merge into one, so each skin draws once per colour.
  - Blender's USD exporter writes every material opaque, so glass gets its opacity back afterwards.
One thing is new: AR has no ground to hide what is below grade. The basement block (B) always sits at
GF - one storey (WingMap.GetLevelZ: 1.5 - 3.2004 m) and each porch at GF with a stair down to the
basement door, so both are cut at grade in their own frame (B at block z = 1.7004, porches at -1.5).
"""
import hashlib
import json
import os
import sys

import bpy  # noqa: F401  (first, before bmesh / mathutils)
import bmesh
from mathutils import Vector

argv = sys.argv[sys.argv.index("--") + 1:]
full = "--full" in argv
argv = [a for a in argv if a != "--full"]
src = os.path.abspath(argv[0])
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = os.path.abspath(argv[1]) if len(argv) > 1 else os.path.join(repo, "field-tests", "fit", "skins")
os.makedirs(out, exist_ok=True)

# Block z of grade for blocks that always reach below it: the basement module sits at GF - 3.2004 m, and
# every porch at GF (1.5 m) with its stair down to the basement door 4.5 m under its floor.
GRADE_IN_BLOCK = {"DT_MOD-B": 1.7004, "DT_PCH": -1.5}


def grade_for(block):
    return next((z for k, z in GRADE_IN_BLOCK.items() if block == k or block.startswith(k + "-")), None)


def colour_key(m):
    bsdf = m.node_tree.nodes.get("Principled BSDF") if m and m.use_nodes and m.node_tree else None
    c = bsdf.inputs["Base Color"].default_value[:3] if bsdf else (m.diffuse_color[:3] if m else (0.8, 0.8, 0.8))
    a = bsdf.inputs["Alpha"].default_value if bsdf else 1.0
    return tuple(round(v, 3) for v in (*c, a))


def convert(glb, block, cut):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.import_scene.gltf(filepath=glb)        # glTF Y up -> Blender Z up: Revit's own block frame
    meshes = [o for o in bpy.data.objects if o.type == "MESH"]
    assert meshes, block + ": no meshes"
    bm = bmesh.new()
    mats, keys = [], {}
    for o in meshes:
        me = o.data
        slot = []
        for m in me.materials:
            k = colour_key(m)
            if k not in keys:
                keys[k] = len(mats)
                mats.append(m)
            slot.append(keys[k])
        f0 = len(bm.faces)
        v0 = len(bm.verts)
        bm.from_mesh(me)
        bm.verts.ensure_lookup_table()
        bm.faces.ensure_lookup_table()
        for v in bm.verts[v0:]:
            v.co = o.matrix_world @ v.co
        for f in bm.faces[f0:]:
            f.material_index = slot[f.material_index] if f.material_index < len(slot) else 0
    if cut is not None:
        bmesh.ops.bisect_plane(bm, geom=bm.verts[:] + bm.edges[:] + bm.faces[:], dist=1e-5,
                               plane_co=(0, 0, cut), plane_no=(0, 0, 1), clear_inner=True)
    bmesh.ops.triangulate(bm, faces=bm.faces[:])
    tris = len(bm.faces)
    name = block.replace("-", "_")
    me = bpy.data.meshes.new(name)
    bm.to_mesh(me)
    bm.free()
    for m in mats:
        me.materials.append(m)
    me.shade_flat()
    for o in list(bpy.data.objects):
        bpy.data.objects.remove(o)
    obj = bpy.data.objects.new(name, me)
    bpy.context.scene.collection.objects.link(obj)
    used = {p.material_index for p in me.polygons}
    for i in reversed(range(len(me.materials))):
        if i not in used:
            me.materials.pop(index=i)
    bpy.context.view_layer.update()
    pts = [Vector(c) for c in obj.bound_box]
    lo = [min(p[i] for p in pts) for i in range(3)]
    hi = [max(p[i] for p in pts) for i in range(3)]
    if cut is not None:
        assert abs(lo[2] - cut) < 0.002, "%s: the cut did not land on grade (%.4f)" % (block, lo[2])

    from pxr import Sdf, Tf, Usd, UsdShade, UsdUtils
    usdc = os.path.join(out, block + ".usdc")
    usdz = os.path.join(out, block + ".usdz")
    want = dict(filepath=usdc, selected_objects_only=False, export_materials=True, generate_preview_surface=True,
                generate_materialx_network=False, convert_world_material=False, export_lights=False,
                export_cameras=False, export_animation=False, export_hair=False, export_uvmaps=False,
                export_normals=True, use_instancing=False, evaluation_mode="RENDER",
                convert_orientation=True, export_global_forward_selection="NEGATIVE_Z", export_global_up_selection="Y",
                root_prim_path="/" + name)
    known = set(bpy.ops.wm.usd_export.get_rna_type().properties.keys())
    bpy.ops.wm.usd_export(**{k: v for k, v in want.items() if k in known})
    alpha = {Tf.MakeValidIdentifier(m.name): colour_key(m)[3] for m in me.materials if m}
    stage = Usd.Stage.Open(usdc)
    glass = 0
    for prim in stage.Traverse():
        if prim.GetTypeName() == "Shader":
            a = alpha.get(prim.GetParent().GetName(), 1.0)
            if a < 0.999:
                UsdShade.Shader(prim).CreateInput("opacity", Sdf.ValueTypeNames.Float).Set(float(a))
                glass += 1
    stage.GetRootLayer().Save()
    del stage
    if os.path.exists(usdz):
        os.remove(usdz)
    assert UsdUtils.CreateNewARKitUsdzPackage(Sdf.AssetPath(usdc), usdz), "could not pack " + usdz
    os.remove(usdc)
    assert glass == sum(1 for v in alpha.values() if v < 0.999), block + ": a see-through material went missing"
    with open(usdz, "rb") as f:
        sha = hashlib.sha256(f.read()).hexdigest()
    return {"block": block, "file": block + ".usdz", "sha256": sha, "triangles": tris,
            "materials": len(me.materials), "glass": glass, "cutAtBlockZ": cut,
            "minRevitM": [round(v, 4) for v in lo], "maxRevitM": [round(v, 4) for v in hi],
            "bytes": os.path.getsize(usdz)}


with open(os.path.join(src, "skins.json"), encoding="utf-8") as f:
    rows = json.load(f)["skins"]
done, report = set(), []
for row in rows:
    glb = row["file" if full else "lite"]
    block = glb.replace("-lite.glb", "").replace("-skin.glb", "").replace("-full", "")
    if block in done:
        continue                      # the fallback row repeats porch 09
    done.add(block)
    r = convert(os.path.join(src, glb), block, grade_for(block))
    r["view"] = row["view"]
    print("SKIN " + json.dumps(r))
    report.append(r)
    if block == "DT_MOD-B":
        # Units on a 6" foundation instead of a basement (David, 2026-11-29: "units can start at grade
        # +6in for snow"): the 1-Bed's B module then stands whole above grade, so it needs an uncut copy.
        r = convert(os.path.join(src, glb), "DT_MOD-B-uncut", None)
        r["view"] = row["view"]
        print("SKIN " + json.dumps(r))
        report.append(r)

manifest = {
    "note": "Skyewriter Downtown block skins as USDZ, each in its own block frame (Y up, metres). "
            "Revit placement: host = origin + Rz(rotationDeg) * p (z up); in these files (x, y, z) = Revit (x, z, -y). "
            "Made by artoronto tools/skins_to_usdz.py from skyhook-skyewriter blender/downtown-blocks/skin.",
    "level": "full" if full else "lite",
    "skins": report,
}
with open(os.path.join(out, "skins.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
print("DONE %d skins, %d triangles -> %s" % (len(report), sum(r["triangles"] for r in report), out))
