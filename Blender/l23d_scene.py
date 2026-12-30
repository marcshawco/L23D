"""
L23D → Blender: build a photoreal, ready-to-render scene from a scanned model.

Run headless (what the L23D HQ Mac app does):
    blender -b --factory-startup --python l23d_scene.py -- \
        --model model.usdz --out scene.blend [--render preview.png] [--samples 128]

Or inside Blender: Scripting tab → Open this file → edit MODEL_PATH below → Run Script.

What it sets up:
  * Imports USDZ / USD / GLB / glTF / OBJ (meters, Z-up), centers it on the floor.
  * Fixes materials: color maps sRGB, data maps (normal/roughness/metallic) Non-Color,
    normal map wired, physically plausible specular.
  * Ultra models: pulls out Apple's displacement map (left unconnected in the USDZ) and
    wires real displacement; tune it with the "L23D Relief" value node.
  * Cycles on the GPU (Metal/OptiX/CUDA when available) with denoising, AgX color.
  * Lighting: an HDRI that ships with Blender for realistic reflections, plus a soft key
    light; a neutral studio floor that catches shadows; matching background.
  * Camera framed at a three-quarter view (50 mm).
  * Packs all textures into the .blend so it is one self-contained file.
  * Removes baked-in lighting: works out how the room lit the subject and divides that out of
    the color map, so the scan isn't lit twice. The color texture itself is untouched; the
    "L23D De-light" value node goes from 0 (as scanned) to 1 (fully removed).
Prints one line starting with "L23D_RESULT " followed by JSON (for the Mac app and tests).
"""

import argparse
import json
import math
import os
import re
import struct
import sys
import warnings
import zipfile
import zlib

import bpy
import numpy as np
from mathutils import Vector, kdtree

# Blender 5 warns that use_nodes is going away; we only set it for older versions.
warnings.filterwarnings("ignore", category=DeprecationWarning)

# Used when run from Blender's Scripting tab (no command-line arguments).
MODEL_PATH = ""
DELIGHT_STRENGTH = 1.0


# ---------------------------------------------------------------- arguments

def parse_args():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    parser = argparse.ArgumentParser(description="Build a photoreal Blender scene from an L23D scan.")
    parser.add_argument("--model", default=MODEL_PATH, help="USDZ/USD/GLB/glTF/OBJ file")
    parser.add_argument("--out", default="", help="Where to save the .blend (optional)")
    parser.add_argument("--render", default="", help="Where to save a preview PNG (optional)")
    parser.add_argument("--samples", type=int, default=128, help="Cycles samples for the saved scene")
    parser.add_argument("--preview-samples", type=int, default=64, help="Cycles samples for the preview render")
    parser.add_argument("--resolution", type=int, default=1920, help="Render width (16:9)")
    parser.add_argument("--preview-scale", type=int, default=50, help="Preview size in percent")
    parser.add_argument("--hdri", default="", help="HDRI file (default: one that ships with Blender)")
    parser.add_argument("--delight", type=float, default=DELIGHT_STRENGTH,
                        help="How much of the scan's baked-in lighting to remove, 0 to 1 (0 = off)")
    parser.add_argument("--light-map", default="", help="Where to save the light found in the scan, as a PNG (optional)")
    parser.add_argument("--cpu", action="store_true", help="Render on the CPU")
    return parser.parse_args(argv)


# ---------------------------------------------------------------- scene

def clear_scene():
    for obj in list(bpy.data.objects):
        bpy.data.objects.remove(obj, do_unlink=True)
    for collection in (bpy.data.meshes, bpy.data.materials, bpy.data.cameras, bpy.data.lights, bpy.data.images):
        for block in list(collection):
            if block.users == 0:
                collection.remove(block)


def import_model(path):
    """Imports the file and returns the new mesh objects."""
    before = set(bpy.data.objects)
    ext = os.path.splitext(path)[1].lower()
    if ext in (".usdz", ".usd", ".usdc", ".usda"):
        try:
            bpy.ops.wm.usd_import(filepath=path, import_materials=True)
        except TypeError:
            bpy.ops.wm.usd_import(filepath=path)
    elif ext in (".glb", ".gltf"):
        bpy.ops.import_scene.gltf(filepath=path)
    elif ext == ".obj":
        if hasattr(bpy.ops.wm, "obj_import"):
            bpy.ops.wm.obj_import(filepath=path, forward_axis="NEGATIVE_Z", up_axis="Y")
        else:
            bpy.ops.import_scene.obj(filepath=path)
    else:
        raise SystemExit(f"Unsupported model type: {ext}")
    new_objects = [o for o in bpy.data.objects if o not in before]
    meshes = [o for o in new_objects if o.type == "MESH"]
    if not meshes:
        raise SystemExit("The file had no meshes.")
    return new_objects, meshes


def world_bounds(objects):
    lo = Vector((math.inf,) * 3)
    hi = Vector((-math.inf,) * 3)
    bpy.context.view_layer.update()
    for obj in objects:
        for corner in obj.bound_box:
            p = obj.matrix_world @ Vector(corner)
            lo = Vector(map(min, lo, p))
            hi = Vector(map(max, hi, p))
    return lo, hi


def place_on_floor(new_objects, meshes):
    """Parents everything to one empty and moves it so the model sits centered on z = 0."""
    root = bpy.data.objects.new("L23D_Model", None)
    bpy.context.scene.collection.objects.link(root)
    top_level = [o for o in new_objects if o.parent is None]
    for obj in top_level:
        obj.parent = root
    lo, hi = world_bounds(meshes)
    root.location = Vector((-(lo.x + hi.x) / 2, -(lo.y + hi.y) / 2, -lo.z))
    bpy.context.view_layer.update()
    for mesh in meshes:
        for poly in mesh.data.polygons:
            poly.use_smooth = True
    return root, world_bounds(meshes)


# ---------------------------------------------------------------- materials

DATA_HINTS = ("normal", "rough", "metal", "occlusion", "_ao", "ao_", "displacement", "height", "bump")


def fix_materials(meshes):
    """Makes every scanned material physically sensible for Cycles."""
    fixed = 0
    textures = 0
    for mesh in meshes:
        for slot in mesh.material_slots:
            mat = slot.material
            if mat is None or not mat.use_nodes:
                continue
            nodes, links = mat.node_tree.nodes, mat.node_tree.links
            bsdf = next((n for n in nodes if n.type == "BSDF_PRINCIPLED"), None)
            if bsdf is None:
                continue
            for node in nodes:
                if node.type == "TEX_IMAGE" and node.image is not None:
                    textures += 1
                    name = (node.image.name + " " + (node.image.filepath or "")).lower()
                    feeds_color = any(l.to_socket == bsdf.inputs["Base Color"] for l in node.outputs["Color"].links)
                    # Go by what the map is wired to, not only its name (Apple calls the normal map "norm0").
                    feeds_glow = any(l.to_socket == bsdf.inputs["Emission Color"] for l in node.outputs["Color"].links)
                    is_data = not feeds_color and not feeds_glow and (
                        any(o.is_linked for o in node.outputs) or any(h in name for h in DATA_HINTS))
                    try:
                        node.image.colorspace_settings.name = "Non-Color" if is_data else "sRGB"
                    except TypeError:
                        pass
                    node.interpolation = "Cubic" if feeds_color else "Linear"
            # Normal map: make sure an image named like a normal map is wired through a Normal Map node.
            if not bsdf.inputs["Normal"].is_linked:
                normal_tex = next((n for n in nodes if n.type == "TEX_IMAGE" and n.image
                                   and re.search(r"normal|norm\d|_nrm", n.image.name.lower())), None)
                if normal_tex is not None:
                    nmap = nodes.new("ShaderNodeNormalMap")
                    links.new(normal_tex.outputs["Color"], nmap.inputs["Color"])
                    links.new(nmap.outputs["Normal"], bsdf.inputs["Normal"])
            # Scans are dielectric (skin, cloth, wood, plastic): sensible specular, no metal unless mapped.
            if "Specular IOR Level" in bsdf.inputs:
                bsdf.inputs["Specular IOR Level"].default_value = 0.5
            if not bsdf.inputs["Metallic"].is_linked:
                bsdf.inputs["Metallic"].default_value = 0.0
            fixed += 1
    return fixed, textures


# ---------------------------------------------------------------- lighting removal
#
# A scan's color map is (true color) x (light that fell on it). We bake how a soft lamp from each
# of 20 directions would light this exact shape, shadows included, then find the mix of lamps that
# best explains the brightness differences between nearby points. Real color changes (paint, print,
# skin tone) don't follow the shape, so they count as outliers and stay in the texture.

BAKE_SIZE = 1024
MIN_SHADING = 0.2
# Scans have junk near the ground: scraps of floor and an underside no photo saw. The light is
# worked out without this share of the height (it is still removed there).
GROUND_BAND = 0.06
HUE_TOLERANCE = 0.15  # tuned with Tools/delight_benchmark.py


def lamp_directions():
    """The 20 corners of a dodecahedron: evenly spread over the sphere."""
    g = (1 + math.sqrt(5)) / 2
    points = [(x, y, z) for x in (-1, 1) for y in (-1, 1) for z in (-1, 1)]
    for a in (-1 / g, 1 / g):
        for b in (-g, g):
            points += [(0, a, b), (a, b, 0), (b, 0, a)]
    return [Vector(p).normalized() for p in points]


def to_linear(c):
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def image_pixels(image):
    pixels = np.empty(image.size[0] * image.size[1] * 4, dtype=np.float32)
    image.pixels.foreach_get(pixels)
    return pixels.reshape(-1, 4)


def color_texture(material):
    """The image node that feeds Base Color directly, if any."""
    if material is None or not material.use_nodes:
        return None, None
    bsdf = next((n for n in material.node_tree.nodes if n.type == "BSDF_PRINCIPLED"), None)
    if bsdf is None or not bsdf.inputs["Base Color"].is_linked:
        return None, None
    node = bsdf.inputs["Base Color"].links[0].from_node
    return (bsdf, node) if node.type == "TEX_IMAGE" and node.image is not None else (None, None)


def bake_lamps(meshes, materials, size):
    """Returns, per material, positions (N,3), coverage (N,) and lamp shading (N,20)."""
    scene = bpy.context.scene
    targets, stand_ins = {}, {}
    for mat in materials:
        image = bpy.data.images.new("L23D_bake", size, size, alpha=True, float_buffer=True)
        image.colorspace_settings.name = "Non-Color"
        white = bpy.data.materials.new("L23D_bake")
        white.use_nodes = True
        nodes, links = white.node_tree.nodes, white.node_tree.links
        nodes.clear()
        diffuse = nodes.new("ShaderNodeBsdfDiffuse")
        diffuse.inputs["Color"].default_value = (1, 1, 1, 1)
        output = nodes.new("ShaderNodeOutputMaterial")
        links.new(diffuse.outputs[0], output.inputs["Surface"])
        node = nodes.new("ShaderNodeTexImage")
        node.image = image
        nodes.active = node
        targets[mat], stand_ins[mat] = image, white

    slots = [(slot, slot.material) for mesh in meshes for slot in mesh.material_slots]
    lamp_data = bpy.data.lights.new("L23D_bake", "SUN")
    lamp_data.energy = math.pi  # white surface facing the lamp = 1
    lamp_data.angle = math.radians(60)
    lamp = bpy.data.objects.new("L23D_bake", lamp_data)
    scene.collection.objects.link(lamp)
    saved = (scene.cycles.samples, scene.world)
    scene.world = None
    empty = bpy.data.materials.new("L23D_bake")
    try:
        for slot, mat in slots:
            slot.material = stand_ins.get(mat, empty)
        bpy.ops.object.select_all(action="DESELECT")
        bakeable = [m for m in meshes if m.data.uv_layers and all(mat in targets for sl, mat in slots if sl.id_data == m)]
        for mesh in bakeable:
            mesh.select_set(True)
        bpy.context.view_layer.objects.active = bakeable[0]

        def bake(kind, **options):
            bpy.ops.object.bake(type=kind, margin=0, use_clear=True, **options)
            return {mat: image_pixels(image) for mat, image in targets.items()}

        scene.cycles.samples = 1
        where = bake("POSITION")
        result = {mat: {"position": px[:, :3].copy(), "covered": px[:, 3] > 0.5, "lamps": []} for mat, px in where.items()}
        scene.cycles.samples = 32
        for direction in lamp_directions():
            lamp.rotation_euler = direction.to_track_quat("Z", "Y").to_euler()
            for mat, px in bake("DIFFUSE", pass_filter={"DIRECT"}).items():
                result[mat]["lamps"].append(px[:, 0].copy())
        for data in result.values():
            data["lamps"] = np.stack(data["lamps"], axis=1)
        return result
    finally:
        for slot, mat in slots:
            slot.material = mat
        scene.cycles.samples, scene.world = saved
        bpy.data.objects.remove(lamp, do_unlink=True)
        for block in list(stand_ins.values()) + [empty]:
            bpy.data.materials.remove(block)
        for image in targets.values():
            bpy.data.images.remove(image)


def nearby_pairs(position, color, count, rng):
    """Index pairs of sample points that are close in 3D and have the same hue, so they are
    probably the same material and any brightness difference comes from the light."""
    tree = kdtree.KDTree(len(position))
    for i, p in enumerate(position):
        tree.insert(p, i)
    tree.balance()
    size = float(np.linalg.norm(position.max(axis=0) - position.min(axis=0)))
    pairs = []
    for i in rng.choice(len(position), min(count, len(position)), replace=False):
        for reach in (0.03, 0.08):
            near = tree.find_range(position[i], size * reach)
            if len(near) > 1:
                for k in rng.integers(0, len(near), 8):
                    if near[k][1] != i:
                        pairs.append((i, near[k][1]))
    pairs = np.array(pairs, dtype=np.int64).reshape(-1, 2)
    hue = np.log(np.maximum(color, 1e-4))
    hue -= hue.mean(axis=1, keepdims=True)
    return pairs[np.abs(hue[pairs[:, 0]] - hue[pairs[:, 1]]).max(axis=1) < HUE_TOLERANCE]


def non_negative_fit(ata, atb, start, steps=300):
    """Least squares with no negative lamps (there is no negative light)."""
    x = start.copy()
    for _ in range(steps):
        for j in range(len(x)):
            x[j] = max(0.0, x[j] - (ata[j] @ x - atb[j]) / ata[j, j])
    return x


def fit_lamps(brightness, lamps, pairs):
    """Lamp strengths that explain brightness differences between neighbors. If two neighbors
    have the same true color then b1 * shade2 = b2 * shade1; robust weights ignore the rest."""
    p, q = pairs[:, 0], pairs[:, 1]
    bp, bq = brightness[p], brightness[q]
    rows = (bp[:, None] * lamps[q] - bq[:, None] * lamps[p]) / (bp + bq)[:, None]
    mean = lamps.mean(axis=0)
    count = lamps.shape[1]
    even = np.full(count, 1.0 / mean.sum())
    x = even.copy()
    for _ in range(25):
        shade = np.maximum(lamps @ x, 1e-3)
        scale = 2.0 / (shade[p] + shade[q])
        error = (rows @ x) * scale
        width = max(1.4826 * np.median(np.abs(error)), 0.004)
        weight = scale ** 2 / (1 + (error / (2 * width)) ** 2) ** 2
        ata = (rows * weight[:, None]).T @ rows / weight.sum()
        keep = 1e-3 * np.trace(ata) / count  # lean slightly toward even light
        ata += keep * np.eye(count) + 10 * np.outer(mean, mean)  # and fix the average at 1
        x = non_negative_fit(ata, keep * even + 10 * mean, x)
    return x


def grow(values, covered, size, steps=8):
    """Spreads colors past the edges of UV islands so seams don't show."""
    grid, mask = values.reshape(size, size, -1).copy(), covered.reshape(size, size).copy()
    for _ in range(steps):
        total, hits = np.zeros_like(grid), np.zeros((size, size, 1), dtype=np.float32)
        for axis, shift in ((0, 1), (0, -1), (1, 1), (1, -1)):
            near = np.roll(mask, shift, axis)[..., None]
            total += np.roll(grid, shift, axis) * near
            hits += near
        fill = ~mask & (hits[..., 0] > 0)
        grid[fill] = total[fill] / hits[fill]
        mask |= fill
    grid[~mask] = 1
    return grid


def remove_baked_light(meshes, strength, size=BAKE_SIZE, seed=1, light_map=""):
    """Divides the scan's own lighting out of its color maps (non-destructively, in the shader).
    Returns facts for the report, or None when there is nothing to do."""
    if strength <= 0:
        return None
    found = {}
    for mesh in meshes:
        for slot in mesh.material_slots:
            bsdf, node = color_texture(slot.material)
            if bsdf is not None and mesh.data.uv_layers:
                found[slot.material] = (bsdf, node)
    if not found:
        return None
    baked = bake_lamps(meshes, list(found), size)

    rng = np.random.default_rng(seed)
    heights = np.concatenate([baked[mat]["position"][baked[mat]["covered"], 2] for mat in found])
    ground = heights.min() + GROUND_BAND * np.ptp(heights) if len(heights) else 0
    positions, colors, lamps = [], [], []
    for mat, (_, node) in found.items():
        small = node.image.copy()
        small.scale(size, size)
        color = image_pixels(small)[:, :3]
        if not small.is_float:
            color = to_linear(color)
        bpy.data.images.remove(small)
        data = baked[mat]
        data["color"] = color
        # Skip bare, nearly black and blown-out spots: they say nothing about the light.
        level = color.mean(axis=1)
        usable = np.flatnonzero(data["covered"] & (data["position"][:, 2] > ground) & (level > 0.004) & (color.max(axis=1) < 0.98) & (data["lamps"].sum(axis=1) > 0.05))
        pick = rng.choice(usable, min(len(usable), 20000 // len(found)), replace=False)
        positions.append(data["position"][pick])
        colors.append(color[pick])
        lamps.append(data["lamps"][pick])
    position, color, lamp = np.concatenate(positions), np.concatenate(colors), np.concatenate(lamps)
    if len(position) < 2000:
        return None
    pairs = nearby_pairs(position, color, 6000, rng)
    if len(pairs) < 2000:
        return None
    fits = np.stack([fit_lamps(np.maximum(color[:, c], 1e-4), lamp, pairs) for c in range(3)], axis=1)

    # Keep each channel's average the same, so overall brightness and tint don't move.
    shade = np.maximum(lamp @ fits, MIN_SHADING)
    level = (color / shade).mean(axis=0) / np.maximum(color.mean(axis=0), 1e-6)
    for mat, (bsdf, node) in found.items():
        data = baked[mat]
        shading = np.maximum(data["lamps"] @ fits, MIN_SHADING) * level
        grid = grow(shading.astype(np.float32), data["covered"], size)
        add_delight_nodes(mat, bsdf, node, grid, strength)
        if light_map and len(found) == 1:  # one map can only describe one texture
            write_light_map(light_map, grid)
    spread = np.percentile(shade.mean(axis=1), [5, 95])
    return {"strength": strength, "contrast": round(float(spread[1] / spread[0]), 2)}


def write_light_map(path, grid, max_light=4.0):
    """Saves the light as an 8-bit PNG: value = sqrt(light / 4) x 255. LightMap.swift reads it.
    Written by hand so no color management touches the numbers."""
    rng = np.random.default_rng(0)
    encoded = np.sqrt(np.clip(grid / max_light, 0, 1)) * 255
    # A little random rounding hides the steps between levels.
    pixels = np.clip(np.floor(encoded + rng.random(encoded.shape)), 0, 255).astype(np.uint8)[::-1]  # top row first
    height, width = pixels.shape[:2]
    rows = np.concatenate([np.zeros((height, 1), np.uint8), pixels.reshape(height, -1)], axis=1).tobytes()

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    with open(path, "wb") as file:
        file.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                   + chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))


def add_delight_nodes(mat, bsdf, node, grid, strength):
    size = grid.shape[0]
    image = bpy.data.images.new(mat.name + "_scan_light", size, size, float_buffer=True)
    image.colorspace_settings.name = "Non-Color"
    pixels = np.ones((size, size, 4), dtype=np.float32)
    pixels[..., :3] = grid
    image.pixels.foreach_set(pixels.ravel())
    image.file_format = "OPEN_EXR"
    image.pack()

    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    light = nodes.new("ShaderNodeTexImage")
    light.image = image
    light.label = "Light in the scan"
    if node.inputs["Vector"].is_linked:
        links.new(node.inputs["Vector"].links[0].from_socket, light.inputs["Vector"])
    amount = nodes.new("ShaderNodeValue")
    amount.name = amount.label = "L23D De-light"
    amount.outputs[0].default_value = strength
    fade = nodes.new("ShaderNodeMix")
    fade.data_type = "RGBA"
    divide = nodes.new("ShaderNodeMix")
    divide.data_type = "RGBA"
    divide.blend_type = "DIVIDE"
    divide.clamp_result = True
    # Mix nodes have one set of sockets per data type; pick the color ones.
    def color_in(n, letter):
        return next(i for i in n.inputs if i.type == "RGBA" and i.name == letter)
    def color_out(n):
        return next(o for o in n.outputs if o.type == "RGBA")
    color_in(fade, "A").default_value = (1, 1, 1, 1)
    links.new(amount.outputs[0], fade.inputs[0])
    links.new(light.outputs["Color"], color_in(fade, "B"))
    divide.inputs[0].default_value = 1
    links.new(node.outputs["Color"], color_in(divide, "A"))
    links.new(color_out(fade), color_in(divide, "B"))
    links.new(color_out(divide), bsdf.inputs["Base Color"])
    x, y = node.location
    for i, n in enumerate((light, amount, fade, divide)):
        n.location = (x - 300 + 200 * i, y + 350)


# ---------------------------------------------------------------- displacement (Ultra models)

def find_displacement(model_path, work_dir):
    """Apple's Ultra (.custom) models ship a displacement map that the USD material leaves
    unconnected, so importers skip it. Pulls it out of the USDZ (or a *_disp* file beside the model)."""
    pattern = re.compile(r"_disp\d*\.(png|exr|tif|tiff)$", re.IGNORECASE)
    if model_path.lower().endswith(".usdz") and zipfile.is_zipfile(model_path):
        with zipfile.ZipFile(model_path) as archive:
            names = [n for n in archive.namelist() if pattern.search(n)]
            if names:
                os.makedirs(work_dir, exist_ok=True)
                target = os.path.join(work_dir, os.path.basename(names[0]))
                with archive.open(names[0]) as src, open(target, "wb") as dst:
                    dst.write(src.read())
                return target
    folder = os.path.dirname(model_path)
    for name in sorted(os.listdir(folder)):
        if pattern.search(name):
            return os.path.join(folder, name)
    return None


def add_displacement(meshes, image_path, radius):
    """Real surface relief: true displacement with a mid level of 0.5 (Apple's encoding).
    Strength lives in one Value node named "L23D Relief" so it is easy to tune."""
    image = bpy.data.images.load(image_path, check_existing=True)
    try:
        image.colorspace_settings.name = "Non-Color"
    except TypeError:
        pass
    done = 0
    for mesh in meshes:
        for slot in mesh.material_slots:
            mat = slot.material
            if mat is None or not mat.use_nodes:
                continue
            nodes, links = mat.node_tree.nodes, mat.node_tree.links
            output = next((n for n in nodes if n.type == "OUTPUT_MATERIAL" and n.is_active_output), None)
            output = output or next((n for n in nodes if n.type == "OUTPUT_MATERIAL"), None)
            if output is None or output.inputs["Displacement"].is_linked:
                continue
            tex = nodes.new("ShaderNodeTexImage")
            tex.image = image
            tex.interpolation = "Cubic"
            tex.label = "Displacement"
            relief = nodes.new("ShaderNodeValue")
            relief.name = relief.label = "L23D Relief"
            relief.outputs[0].default_value = round(radius * 0.02, 5)
            disp = nodes.new("ShaderNodeDisplacement")
            disp.inputs["Midlevel"].default_value = 0.5
            links.new(tex.outputs["Color"], disp.inputs["Height"])
            links.new(relief.outputs[0], disp.inputs["Scale"])
            links.new(disp.outputs["Displacement"], output.inputs["Displacement"])
            if hasattr(mat, "displacement_method"):
                mat.displacement_method = "BOTH"
            elif hasattr(mat, "cycles"):
                mat.cycles.displacement_method = "BOTH"
            done += 1
    return done


# ---------------------------------------------------------------- lighting, floor, camera

def builtin_hdri():
    """Picks an HDRI that ships with Blender (no download needed)."""
    folder = bpy.utils.system_resource("DATAFILES", path="studiolights/world")
    if folder and os.path.isdir(folder):
        files = sorted(f for f in os.listdir(folder) if f.lower().endswith((".exr", ".hdr")))
        for preferred in ("interior.exr", "courtyard.exr", "forest.exr", "city.exr"):
            if preferred in files:
                return os.path.join(folder, preferred)
        if files:
            return os.path.join(folder, files[0])
    return ""


def setup_world(hdri_path, background=(0.42, 0.42, 0.42)):
    """HDRI for lighting and reflections; a soft studio gray where the camera looks at the sky."""
    world = bpy.data.worlds.new("L23D_World")
    bpy.context.scene.world = world
    world.use_nodes = True
    nt = world.node_tree
    nt.nodes.clear()
    out = nt.nodes.new("ShaderNodeOutputWorld")
    mix = nt.nodes.new("ShaderNodeMixShader")
    light_path = nt.nodes.new("ShaderNodeLightPath")
    lighting = nt.nodes.new("ShaderNodeBackground")
    lighting.inputs["Strength"].default_value = 0.5
    backdrop = nt.nodes.new("ShaderNodeBackground")
    backdrop.inputs["Color"].default_value = (*background, 1.0)
    backdrop.inputs["Strength"].default_value = 1.0
    if hdri_path and os.path.exists(hdri_path):
        env = nt.nodes.new("ShaderNodeTexEnvironment")
        env.image = bpy.data.images.load(hdri_path, check_existing=True)
        nt.links.new(env.outputs["Color"], lighting.inputs["Color"])
    else:
        lighting.inputs["Color"].default_value = (0.8, 0.8, 0.8, 1.0)
    nt.links.new(light_path.outputs["Is Camera Ray"], mix.inputs["Fac"])
    nt.links.new(lighting.outputs["Background"], mix.inputs[1])
    nt.links.new(backdrop.outputs["Background"], mix.inputs[2])
    nt.links.new(mix.outputs["Shader"], out.inputs["Surface"])
    return os.path.basename(hdri_path) if hdri_path else "none"


def add_floor(size, color=(0.42, 0.42, 0.42)):
    bpy.ops.mesh.primitive_plane_add(size=size, location=(0, 0, 0))
    floor = bpy.context.active_object
    floor.name = "L23D_Floor"
    mat = bpy.data.materials.new("L23D_Floor")
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes.get("Principled BSDF")
    bsdf.inputs["Base Color"].default_value = (*color, 1.0)
    bsdf.inputs["Roughness"].default_value = 0.85
    floor.data.materials.append(mat)
    return floor


def add_key_light(center, radius):
    data = bpy.data.lights.new("L23D_Key", type="AREA")
    data.shape = "DISK"
    data.size = max(radius * 2.5, 0.3)
    key = bpy.data.objects.new("L23D_Key", data)
    bpy.context.scene.collection.objects.link(key)
    distance = max(radius * 4, 0.6)
    # Same brightness on the subject at any size (inverse-square falloff).
    data.energy = 45 * distance ** 2
    key.location = center + Vector((-distance * 0.7, -distance * 0.8, distance * 1.1))
    aim(key, center)
    return key


def aim(obj, target):
    direction = target - obj.location
    obj.rotation_euler = direction.to_track_quat("-Z", "Y").to_euler()


def add_camera(center, radius, lens=50.0, aspect=16 / 9):
    data = bpy.data.cameras.new("L23D_Camera")
    data.lens = lens
    data.clip_start = max(radius * 0.01, 0.001)
    data.clip_end = max(radius * 200, 100)
    camera = bpy.data.objects.new("L23D_Camera", data)
    bpy.context.scene.collection.objects.link(camera)
    # Distance that fits a sphere of `radius` in the narrower (vertical) field of view, with margin.
    sensor = data.sensor_width
    hfov = 2 * math.atan(sensor / (2 * lens))
    vfov = 2 * math.atan(math.tan(hfov / 2) / aspect)
    # The bounding sphere is generous for most shapes, so frame a little inside it.
    distance = radius / math.sin(min(hfov, vfov) / 2) * 0.85
    azimuth, elevation = math.radians(35), math.radians(15)
    offset = Vector((math.sin(azimuth) * math.cos(elevation), -math.cos(azimuth) * math.cos(elevation), math.sin(elevation)))
    camera.location = center + offset * distance
    aim(camera, center)
    bpy.context.scene.camera = camera
    return camera


# ---------------------------------------------------------------- render settings

def setup_render(samples, resolution, use_cpu):
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    cycles = scene.cycles
    cycles.samples = samples
    cycles.use_denoising = True
    cycles.use_adaptive_sampling = True
    cycles.max_bounces = 12
    device = "CPU"
    if not use_cpu:
        try:
            prefs = bpy.context.preferences.addons["cycles"].preferences
            for backend in ("METAL", "OPTIX", "CUDA", "HIP", "ONEAPI"):
                try:
                    prefs.compute_device_type = backend
                except TypeError:
                    continue
                prefs.get_devices()
                gpus = [d for d in prefs.devices if d.type != "CPU"]
                if gpus:
                    for d in prefs.devices:
                        d.use = True
                    device = "GPU"
                    break
        except Exception:
            device = "CPU"
    cycles.device = device
    scene.render.resolution_x = resolution
    scene.render.resolution_y = int(round(resolution * 9 / 16))
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = False
    view = scene.view_settings
    for transform in ("AgX", "Filmic"):
        try:
            view.view_transform = transform
            break
        except TypeError:
            continue
    try:
        view.look = "AgX - Medium High Contrast" if view.view_transform == "AgX" else "Medium High Contrast"
    except TypeError:
        pass
    return device


# ---------------------------------------------------------------- main

def main():
    args = parse_args()
    if not args.model:
        raise SystemExit("Pass --model path/to/model.usdz (or set MODEL_PATH in the script).")
    model = os.path.abspath(args.model)

    clear_scene()
    new_objects, meshes = import_model(model)
    root, (lo, hi) = place_on_floor(new_objects, meshes)
    materials_fixed, textures = fix_materials(meshes)

    size = hi - lo
    center = (lo + hi) / 2
    radius = max(size.length / 2, 0.01)

    device = setup_render(args.samples, args.resolution, args.cpu)
    try:
        delight = remove_baked_light(meshes, min(max(args.delight, 0), 1), light_map=args.light_map)
    except Exception as error:  # a scene with the scan's own lighting beats no scene
        delight = {"error": str(error)}
    if args.light_map and not args.out and not args.render:  # only the light was asked for
        print("L23D_RESULT " + json.dumps({"delight": delight}), flush=True)
        return

    displacement = find_displacement(model, os.path.join(os.path.dirname(os.path.abspath(args.out or model)), "textures"))
    displaced = add_displacement(meshes, displacement, radius) if displacement else 0

    hdri = setup_world(args.hdri or builtin_hdri())
    add_floor(size=max(radius * 40, 4))
    add_key_light(center, radius)
    add_camera(center, radius)

    triangles = sum(sum(len(p.vertices) - 2 for p in m.data.polygons) for m in meshes)
    result = {
        "model": os.path.basename(model),
        "meshes": len(meshes),
        "triangles": triangles,
        "materials": materials_fixed,
        "textures": textures,
        "size_m": [round(size.x, 4), round(size.y, 4), round(size.z, 4)],
        "device": device,
        "hdri": hdri,
        "displacement": displaced,
        "delight": delight,
    }

    if args.out:
        out = os.path.abspath(args.out)
        os.makedirs(os.path.dirname(out), exist_ok=True)
        try:
            bpy.ops.file.pack_all()
        except RuntimeError as error:
            result["pack_warning"] = str(error)
        bpy.context.preferences.filepaths.save_version = 0  # no .blend1 backups
        bpy.ops.wm.save_as_mainfile(filepath=out, compress=True)
        result["blend"] = out

    if args.render:
        scene = bpy.context.scene
        full_samples = scene.cycles.samples
        scene.cycles.samples = args.preview_samples
        scene.render.resolution_percentage = args.preview_scale
        scene.render.image_settings.file_format = "PNG"
        scene.render.filepath = os.path.abspath(args.render)
        bpy.ops.render.render(write_still=True)
        scene.cycles.samples = full_samples
        scene.render.resolution_percentage = 100
        result["preview"] = os.path.abspath(args.render)

    print("L23D_RESULT " + json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
