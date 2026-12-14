import bpy
from mathutils import Vector
from pathlib import Path
import os
import sys

bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.render.engine = 'CYCLES'
scene.cycles.device = 'CPU'
scene.cycles.samples = 4
scene.cycles.use_denoising = False
scene.render.resolution_x = 288
scene.render.resolution_y = 512
scene.render.resolution_percentage = 50
scene.render.fps = 12
scene.frame_start = 1
scene.frame_end = 96
scene.render.image_settings.file_format = 'PNG'
scene.world = bpy.data.worlds.new('Room ambience')
scene.world.color = (0.25, 0.25, 0.25)

def material(name, color):
    item = bpy.data.materials.new(name)
    item.diffuse_color = (*color, 1)
    item.use_nodes = True
    item.node_tree.nodes.get('Principled BSDF').inputs['Base Color'].default_value = (*color, 1)
    return item

floor = material('Floor', (0.30, 0.45, 0.52))
teal = material('Teal', (0.09, 0.54, 0.47))
orange = material('Orange', (0.95, 0.40, 0.11))
ink = material('Outline', (0.035, 0.025, 0.03))
cream = material('Illustration', (0.97, 0.85, 0.68))

def block(name, position, half_dimensions, color):
    bpy.ops.mesh.primitive_cube_add(size=2, location=position)
    item = bpy.context.object
    item.name = name
    item.scale = half_dimensions
    item.data.materials.append(color)
    return item

def disk(name, x, y, z, radius, color):
    bpy.ops.mesh.primitive_circle_add(
        vertices=32, radius=radius, fill_type='NGON', location=(x, y, z),
        rotation=(1.5707963268, 0, 0),
    )
    item = bpy.context.object
    item.name = name
    item.data.materials.append(color)
    return item

block('Ground', (0, 0, -0.12), (6, 6, 0.12), floor)
block('Back wall', (0, 3, 2), (6, 0.16, 2), teal)
block('Pedestal', (1.15, 0.4, 0.45), (0.4, 0.5, 0.45), orange)
disk('Character silhouette', -0.45, 0.0, 1.3, 0.57, ink)
disk('Paper face', -0.45, -0.012, 1.3, 0.52, cream)
disk('Left eye', -0.62, -0.025, 1.42, 0.048, ink)
disk('Right eye', -0.28, -0.025, 1.42, 0.048, ink)
block('Paper torso', (-0.45, 0.0, 0.50), (0.25, 0.025, 0.29), orange)

bpy.ops.object.light_add(type='AREA', location=(-3, -4, 7))
bpy.context.object.name = 'Key light'
bpy.context.object.data.energy = 900
bpy.context.object.data.shape = 'DISK'
bpy.context.object.data.size = 4

bpy.ops.object.camera_add()
camera = bpy.context.object
scene.camera = camera
camera.data.lens = 42
camera_keys = (
    (1, (-1.0, -8.4, 3.3), (0.3, 0, 1.2)),
    (48, (0.10, -7.7, 2.9), (0.3, 0, 1.2)),
    (49, (1.1, -7.6, 3.1), (0.2, 0, 1.2)),
    (96, (0.35, -8.8, 3.4), (0.25, 0, 1.2)),
)
for frame, position, target in camera_keys:
    camera.location = position
    camera.rotation_euler = (Vector(target) - camera.location).to_track_quat('-Z', 'Y').to_euler()
    camera.keyframe_insert(data_path='location', frame=frame)
    camera.keyframe_insert(data_path='rotation_euler', frame=frame)

scene.timeline_markers.new('Opening shot', frame=1)
scene.timeline_markers.new('Closing shot', frame=49)

panels = material('Warm wall panel', (0.68, 0.43, 0.20))
light_blue = material('Window glow', (0.20, 0.49, 0.63))
for x in (-3.1, 0.0, 3.1):
    block('Recess panel', (x, 2.8, 2.12), (1.32, 0.10, 1.18), panels)
    block('Tall window', (x, 2.66, 2.20), (1.12, 0.05, 0.88), light_blue)
    block('Window frame vertical', (x, 2.56, 2.20), (0.038, 0.08, 0.88), ink)
    block('Window frame horizontal', (x, 2.56, 2.20), (1.12, 0.08, 0.038), ink)
block('Pedestal top', (1.15, 0.4, 0.95), (0.46, 0.57, 0.075), cream)
bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=2, radius=0.26, location=(1.15, 0.40, 1.29))
bpy.context.object.name = 'Copper faceted globe'
bpy.context.object.data.materials.append(orange)

out = Path(sys.argv[sys.argv.index('--') + 1]).resolve()
scene.render.threads_mode = 'FIXED'
scene.render.threads = int(os.environ.get('BLENDER_THREADS', '2'))
scene.frame_set(1)
scene.render.filepath = '//frames/frame_'
bpy.ops.wm.save_as_mainfile(filepath=str(out / 'museum.blend'))

# The approved still is bundled for reproducing the demo. This render gives
# the same handoff filename for a future shot made with this scene.
scene.frame_set(30)
scene.render.resolution_percentage = 100
scene.cycles.samples = 16
scene.render.filepath = str(out / 'ltx-input.png')
bpy.ops.render.render(write_still=True)
