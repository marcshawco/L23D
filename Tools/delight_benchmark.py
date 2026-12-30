"""Measures the lighting removal in Blender/l23d_scene.py against objects whose true colors are known.

    blender -b --factory-startup --python Tools/delight_benchmark.py -- --out <folder> [--only name,name]

Each case paints a known color map on a shape, lights it (shadows and bounced light included), bakes
what a camera would record as the "scan", removes the light, and compares with the truth.
Error = typical per-pixel color error in percent, ignoring overall brightness and tint.
"""
import importlib.util
import json
import math
import os
import sys
import tempfile
import time

import bpy
import numpy as np

sys.dont_write_bytecode = True  # Blender/ is bundled into the apps; keep caches out
HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("l23d_scene", os.path.join(HERE, "..", "Blender", "l23d_scene.py"))
scene_script = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scene_script)
SIZE = 1024

# name: (colors, lighting)
CASES = {
    "patches_window": ("patches", "window"),
    "patches_sun": ("patches", "sun"),
    "patches_twotone": ("patches", "twotone"),
    "patches_hdri": ("patches", "hdri"),
    "plain_window": ("plain", "window"),
    "noise_window": ("noise", "window"),
    # Traps: here the light is even, so the right answer is to change nothing.
    "trap_split_even": ("split", "even"),
    "trap_gradient_even": ("gradient", "even"),
    "split_window": ("split", "window"),
}


def subject():
    scene_script.clear_scene()
    bpy.ops.mesh.primitive_monkey_add(size=0.25, location=(0, 0, 0.19))
    head = bpy.context.active_object
    modifier = head.modifiers.new("Subdivision", "SUBSURF")
    modifier.levels = 2
    bpy.ops.object.modifier_apply(modifier=modifier.name)
    bpy.ops.mesh.primitive_cylinder_add(vertices=64, radius=0.12, depth=0.06, location=(0, 0, 0.03))
    head.select_set(True)
    bpy.context.view_layer.objects.active = head
    bpy.ops.object.join()
    bpy.ops.object.shade_smooth_by_angle(angle=math.radians(40))
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    bpy.ops.uv.smart_project(angle_limit=math.radians(66), island_margin=0.01)
    bpy.ops.object.mode_set(mode="OBJECT")
    return head


def paint(kind):
    mat = bpy.data.materials.new("Scan")
    mat.use_nodes = True
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    bsdf = nodes["Principled BSDF"]
    bsdf.inputs["Specular IOR Level"].default_value = 0
    bsdf.inputs["Roughness"].default_value = 1
    if kind == "plain":
        bsdf.inputs["Base Color"].default_value = (0.6, 0.55, 0.5, 1)
        return mat
    where = nodes.new("ShaderNodeNewGeometry")
    if kind in ("split", "gradient"):
        axis = nodes.new("ShaderNodeSeparateXYZ")
        links.new(where.outputs["Position"], axis.inputs[0])
        ramp = nodes.new("ShaderNodeMapRange")
        low, high = (0.189, 0.191) if kind == "split" else (0.0, 0.32)
        ramp.inputs["From Min"].default_value, ramp.inputs["From Max"].default_value = low, high
        links.new(axis.outputs["Z"], ramp.inputs["Value"])
        colors = nodes.new("ShaderNodeValToRGB")
        colors.color_ramp.elements[0].color = (0.12, 0.12, 0.12, 1)
        colors.color_ramp.elements[1].color = (0.7, 0.7, 0.7, 1)
        links.new(ramp.outputs[0], colors.inputs[0])
        links.new(colors.outputs[0], bsdf.inputs["Base Color"])
        return mat
    texture = nodes.new("ShaderNodeTexVoronoi" if kind == "patches" else "ShaderNodeTexNoise")
    texture.inputs["Scale"].default_value = 25 if kind == "patches" else 60
    links.new(where.outputs["Position"], texture.inputs["Vector"])
    fit = nodes.new("ShaderNodeMapRange")
    fit.data_type = "FLOAT_VECTOR"
    vectors = [i for i in fit.inputs if i.type == "VECTOR"]
    vectors[3].default_value, vectors[4].default_value = (0.12,) * 3, (0.75,) * 3
    links.new(texture.outputs["Color"], vectors[0])
    links.new(next(o for o in fit.outputs if o.type == "VECTOR"), bsdf.inputs["Base Color"])
    return mat


def add_light(kind, energy, location, size, color=(1, 1, 1)):
    data = bpy.data.lights.new("Light", kind)
    data.energy, data.color = energy, color
    if kind == "AREA":
        data.size = size
    else:
        data.angle = size
    lamp = bpy.data.objects.new("Light", data)
    bpy.context.scene.collection.objects.link(lamp)
    lamp.location = location
    scene_script.aim(lamp, scene_script.Vector((0, 0, 0.15)))


def light(kind):
    world = bpy.data.worlds.new("World")
    bpy.context.scene.world = world
    world.use_nodes = True
    sky = world.node_tree.nodes["Background"]
    ambient = {"window": 0.25, "sun": 0.35, "twotone": 0.15, "even": 1.0, "hdri": 0}[kind]
    sky.inputs["Color"].default_value = (1, 1, 1, 1)
    sky.inputs["Strength"].default_value = ambient
    if kind == "hdri":
        node = world.node_tree.nodes.new("ShaderNodeTexEnvironment")
        node.image = bpy.data.images.load(scene_script.builtin_hdri())
        world.node_tree.links.new(node.outputs[0], sky.inputs["Color"])
        sky.inputs["Strength"].default_value = 1
    if kind == "window":
        add_light("AREA", 14, (1.2, -0.6, 0.8), 0.9, (1, 0.97, 0.9))
    if kind == "sun":
        add_light("SUN", 2.2, (0.8, -0.8, 1.2), math.radians(1), (1, 0.95, 0.88))
    if kind == "twotone":
        add_light("AREA", 12, (1.2, -0.8, 0.6), 0.6, (1, 0.75, 0.5))
        add_light("AREA", 8, (-1.2, 0.4, 0.7), 0.6, (0.5, 0.7, 1))
    if kind != "even":
        bpy.ops.mesh.primitive_plane_add(size=3)
        floor = bpy.data.materials.new("Floor")
        floor.use_nodes = True
        floor.node_tree.nodes["Principled BSDF"].inputs["Base Color"].default_value = (0.35, 0.3, 0.25, 1)
        bpy.context.active_object.data.materials.append(floor)


def bake(obj, name, **options):
    image = bpy.data.images.new(name, SIZE, SIZE, alpha=True, float_buffer=True)
    image.colorspace_settings.name = "Non-Color"
    nodes = obj.active_material.node_tree.nodes
    node = nodes.new("ShaderNodeTexImage")
    node.image = image
    nodes.active = node
    bpy.ops.object.select_all(action="DESELECT")
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj
    bpy.ops.object.bake(type="DIFFUSE", margin=0, use_clear=True, **options)
    nodes.remove(node)
    return scene_script.image_pixels(image).copy()


def to_srgb(c):
    c = np.clip(c, 0, 1)
    return np.where(c <= 0.0031308, c * 12.92, 1.055 * c ** (1 / 2.4) - 0.055)


def error(estimate, truth, covered):
    """Median and 90th percentile error of log color, after matching overall level per channel."""
    d = np.log(np.maximum(estimate[covered], 1e-3)) - np.log(np.maximum(truth[covered], 1e-3))
    d = np.abs(d - np.median(d, axis=0))
    return [round(100 * float(np.percentile(d, p)), 1) for p in (50, 90)]


def run(name, out):
    colors, lighting = CASES[name]
    obj = subject()
    obj.data.materials.append(paint(colors))
    scene_script.setup_render(64, 960, False)
    bpy.context.scene.cycles.use_denoising = False
    truth = bake(obj, "truth", pass_filter={"COLOR"})
    light(lighting)
    seen = bake(obj, "seen", pass_filter={"COLOR", "DIRECT", "INDIRECT"})
    covered = truth[:, 3] > 0.5
    # Expose like a camera would, and store 8-bit sRGB like a scan does.
    recorded = np.ones_like(seen)
    recorded[:, :3] = np.round(to_srgb(seen[:, :3] * 0.8 / np.percentile(seen[covered, :3], 99)) * 255) / 255
    photo = bpy.data.images.new("scan_color", SIZE, SIZE)
    photo.pixels.foreach_set(recorded.astype(np.float32).ravel())
    photo.filepath_raw = os.path.join(out or tempfile.mkdtemp(), name + "_color.png")
    photo.file_format = "PNG"
    photo.save()
    photo = bpy.data.images.load(photo.filepath_raw)  # like a real scan: a file, not memory
    for other in list(bpy.data.objects):
        if other != obj:
            bpy.data.objects.remove(other, do_unlink=True)
    nodes, links = obj.active_material.node_tree.nodes, obj.active_material.node_tree.links
    node = nodes.new("ShaderNodeTexImage")
    node.image = photo
    links.new(node.outputs["Color"], nodes["Principled BSDF"].inputs["Base Color"])

    began = time.time()
    facts = scene_script.remove_baked_light([obj], 1.0)
    seconds = time.time() - began
    before = scene_script.to_linear(recorded[:, :3])
    after = before
    if facts:
        light_image = next(i for i in bpy.data.images if i.name.endswith("_scan_light"))
        after = before / scene_script.image_pixels(light_image)[:, :3]
    if out:
        for label, data in (("truth", truth[:, :3]), ("scan", before), ("fixed", after)):
            show = np.ones_like(recorded)
            show[:, :3] = to_srgb(data * 0.35 / np.median(data[covered]))
            show[~covered, :3] = 0
            image = bpy.data.images.new(label, SIZE, SIZE)
            image.pixels.foreach_set(show.astype(np.float32).ravel())
            image.filepath_raw = os.path.join(out, f"{name}_{label}.png")
            image.file_format = "PNG"
            image.save()
    return {"case": name, "before": error(before, truth[:, :3], covered), "after": error(after, truth[:, :3], covered), "seconds": round(seconds, 1), "facts": facts}


def main():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    out = argv[argv.index("--out") + 1] if "--out" in argv else ""
    names = argv[argv.index("--only") + 1].split(",") if "--only" in argv else list(CASES)
    if out:
        os.makedirs(out, exist_ok=True)
    for name in names:
        print("L23D_BENCH " + json.dumps(run(name, out)), flush=True)


main()
