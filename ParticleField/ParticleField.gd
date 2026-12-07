extends Node3D
class_name ParticleField

## Half-size of the wall in local X/Y.
@export var wall_half_extents: Vector2 = Vector2(6.0, 3.5):
	set(value):
		wall_half_extents = value
		if is_node_ready():
			_apply_shared_uniforms()

## Soft sources are binarized so the edge is one hard contour (no gray band / fake layers).
@export var hole_mask: Texture2D:
	set(value):
		hole_mask = _harden_mask(value)
		if is_node_ready():
			_apply_shared_uniforms()
			# Wall field must re-birth on the new silhouette.
			_restart_particles()

## Shadow detected by the vision process; wall particles gather on its outline.
var shadow_mask: Texture2D:
	set(value):
		shadow_mask = value
		if is_node_ready():
			_apply_shadow_mask()

@onready var particles: GPUParticles3D = $GPUParticles3D
@onready var outline_mesh: MeshInstance3D = $HoleOutline
@onready var static_rim: MultiMeshInstance3D = $StaticRim

var _process_material: ShaderMaterial
var _draw_material: ShaderMaterial
var _outline_material: ShaderMaterial
var _rim_material: ShaderMaterial

const HARDEN_THRESHOLD := 0.5
## Target rim count: dense enough to cover the silhouette without becoming a solid bar.
const STATIC_RIM_TARGET := 3600
## Minimum spacing in edge texels between static rim dots (1 = keep every edge texel up to target).
const STATIC_RIM_MIN_STRIDE := 1
## Along-edge shimmer amplitude (world units).
const STATIC_RIM_FLOW_AMP := 0.015

## World size of each static rim dot (near wall dust so each reads as a soft particle).
@export var static_rim_dot_size: float = 0.12

## Lower saturation produces softer colors instead of vivid neon hues.
@export_range(0.0, 1.0) var color_saturation: float = 0.5
## Larger spread makes neighboring patches change at more different distances.
@export_range(0.0, 0.8) var color_spread: float = 0.45
## Smaller values make feedback changes slower; units are inverse seconds.
@export_range(0.1, 10.0) var color_response_speed: float = 2.0
var _distance_target: float = 0.0
var _distance_progress: float = 0.0
var _score_target: float = 0.0
var _score_progress: float = 0.0


func _ready() -> void:
	_process_material = particles.process_material as ShaderMaterial
	_draw_material = particles.material_override as ShaderMaterial
	_outline_material = outline_mesh.material_override as ShaderMaterial
	_rim_material = static_rim.material_override as ShaderMaterial
	# Edge is owned by StaticRim; grey stroke and dynamic rim stay off.
	outline_mesh.visible = false
	if _process_material:
		_process_material.set_shader_parameter("rim_birth_chance", 0.0)
		_process_material.set_shader_parameter("rim_contour_count", 0)
	if hole_mask != null:
		hole_mask = _harden_mask(hole_mask)
	particles.emitting = true
	_apply_shared_uniforms()
	_apply_shadow_mask()
	set_feedback(0.0, 0.0)
	_update_visibility_aabb()


# Receive targets only; smooth them once per frame, independent of call count.
func set_feedback(distance_proximity: float, match_score: float) -> void:
	_distance_target = clampf(distance_proximity, 0.0, 1.0)
	_score_target = clampf(match_score, 0.0, 1.0)


func _process(delta: float) -> void:
	_distance_progress = lerpf(
		_distance_progress, _distance_target, 1.0 - exp(-color_response_speed * delta))
	_score_progress = lerpf(
		_score_progress, _score_target, 1.0 - exp(-color_response_speed * delta))
	if _draw_material:
		_draw_material.set_shader_parameter("distance_proximity", _distance_progress)
		_draw_material.set_shader_parameter("match_score", _score_progress)
		_draw_material.set_shader_parameter("color_saturation", color_saturation)
		_draw_material.set_shader_parameter("color_spread", color_spread)
	if _outline_material:
		_outline_material.set_shader_parameter("distance_proximity", _distance_progress)
		_outline_material.set_shader_parameter("match_score", _score_progress)
		_outline_material.set_shader_parameter("color_saturation", color_saturation)
		_outline_material.set_shader_parameter("color_spread", color_spread)
	if _rim_material:
		_rim_material.set_shader_parameter("distance_proximity", _distance_progress)
		_rim_material.set_shader_parameter("match_score", _score_progress)
		_rim_material.set_shader_parameter("color_saturation", color_saturation)
		_rim_material.set_shader_parameter("color_spread", color_spread)


func set_hole_mask(texture: Texture2D) -> void:
	hole_mask = texture


func set_shadow_mask(texture: Texture2D) -> void:
	shadow_mask = texture


func _harden_mask(texture: Texture2D) -> Texture2D:
	if texture == null:
		return null
	var image := texture.get_image()
	if image == null:
		return texture
	if image.is_compressed():
		image = image.duplicate()
		image.decompress()
	else:
		image = image.duplicate()
	for y in range(image.get_height()):
		for x in range(image.get_width()):
			var v := 1.0 if image.get_pixel(x, y).r >= HARDEN_THRESHOLD else 0.0
			image.set_pixel(x, y, Color(v, v, v, 1.0))
	return ImageTexture.create_from_image(image)


func _apply_shadow_mask() -> void:
	if _process_material:
		_process_material.set_shader_parameter("shadow_mask", shadow_mask)


func _apply_shared_uniforms() -> void:
	if _process_material:
		_process_material.set_shader_parameter("wall_half_extents", wall_half_extents)
		_process_material.set_shader_parameter("rim_birth_chance", 0.0)
		_process_material.set_shader_parameter("rim_contour_count", 0)
		if hole_mask:
			_process_material.set_shader_parameter("hole_mask", hole_mask)
	if _draw_material:
		_draw_material.set_shader_parameter("wall_half_extents", wall_half_extents)
		if hole_mask:
			_draw_material.set_shader_parameter("hole_mask", hole_mask)
	if _outline_material and hole_mask:
		_outline_material.set_shader_parameter("hole_mask", hole_mask)
	_update_outline_mesh()
	_rebuild_static_rim()
	_update_visibility_aabb()


func _rebuild_static_rim() -> void:
	if static_rim == null:
		return
	if hole_mask == null:
		_clear_static_rim()
		return

	var image := hole_mask.get_image()
	if image == null:
		_clear_static_rim()
		return
	if image.is_compressed():
		image = image.duplicate()
		image.decompress()

	var width := image.get_width()
	var height := image.get_height()
	if width < 2 or height < 2:
		_clear_static_rim()
		return

	var edge_uvs: Array[Vector2] = []
	var edge_tangents: Array[Vector2] = []
	var dirs: Array[Vector2i] = [
		Vector2i(-1, 0), Vector2i(1, 0), Vector2i(0, -1), Vector2i(0, 1)
	]
	for y in range(height):
		for x in range(width):
			if image.get_pixel(x, y).r < HARDEN_THRESHOLD:
				continue
			var is_edge := false
			for d in dirs:
				var nx := x + d.x
				var ny := y + d.y
				if nx < 0 or ny < 0 or nx >= width or ny >= height:
					is_edge = true
					break
				if image.get_pixel(nx, ny).r < HARDEN_THRESHOLD:
					is_edge = true
					break
			if not is_edge:
				continue
			# Exact texel center — same silhouette the outline shader samples.
			edge_uvs.append(Vector2((float(x) + 0.5) / float(width), (float(y) + 0.5) / float(height)))
			edge_tangents.append(_edge_world_tangent(image, x, y, width, height))

	var edge_count := edge_uvs.size()
	if edge_count == 0:
		_clear_static_rim()
		return

	var step := maxi(
		STATIC_RIM_MIN_STRIDE,
		ceili(float(edge_count) / float(STATIC_RIM_TARGET))
	)
	var samples: Array[Vector2] = []
	var tangents: Array[Vector2] = []
	for i in range(0, edge_count, step):
		samples.append(edge_uvs[i])
		tangents.append(edge_tangents[i])
	var count := samples.size()

	var mm := static_rim.multimesh
	if mm == null:
		mm = MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_custom_data = true
		var quad := QuadMesh.new()
		quad.size = Vector2(static_rim_dot_size, static_rim_dot_size)
		mm.mesh = quad
		static_rim.multimesh = mm
	elif mm.mesh is QuadMesh:
		(mm.mesh as QuadMesh).size = Vector2(static_rim_dot_size, static_rim_dot_size)

	mm.instance_count = count
	for i in range(count):
		var uv: Vector2 = samples[i]
		var pos := Vector3(
			(uv.x * 2.0 - 1.0) * wall_half_extents.x,
			(uv.y * 2.0 - 1.0) * wall_half_extents.y,
			0.03
		)
		mm.set_instance_transform(i, Transform3D(Basis.IDENTITY, pos))
		var patch := fposmod(float(i) * 0.6180339887, 1.0)
		var tangent: Vector2 = tangents[i]
		var phase := fposmod(float(i) * 0.3819660112, 1.0)
		# r=color patch, g/b=world tangent, a=flow phase
		mm.set_instance_custom_data(i, Color(patch, tangent.x, tangent.y, phase))

	if _rim_material:
		_rim_material.set_shader_parameter("flow_amplitude", STATIC_RIM_FLOW_AMP)


func _clear_static_rim() -> void:
	if static_rim == null or static_rim.multimesh == null:
		return
	static_rim.multimesh.instance_count = 0


## World-space tangent at an edge texel (perpendicular to hole→wall normal).
func _edge_world_tangent(image: Image, x: int, y: int, width: int, height: int) -> Vector2:
	var normal := Vector2.ZERO
	var dirs: Array[Vector2i] = [
		Vector2i(-1, 0), Vector2i(1, 0), Vector2i(0, -1), Vector2i(0, 1)
	]
	for d in dirs:
		var nx := x + d.x
		var ny := y + d.y
		var hole := nx < 0 or ny < 0 or nx >= width or ny >= height
		if not hole:
			hole = image.get_pixel(nx, ny).r < HARDEN_THRESHOLD
		if hole:
			# From hole neighbor toward this wall texel.
			normal += Vector2(float(-d.x), float(-d.y))
	if normal.length_squared() < 1e-6:
		return Vector2(1.0, 0.0)
	normal = normal.normalized()
	# Convert pixel-space tangent into wall world units, then normalize.
	var tangent_uv := Vector2(-normal.y / float(width), normal.x / float(height))
	var tangent_world := Vector2(
		tangent_uv.x * 2.0 * wall_half_extents.x,
		tangent_uv.y * 2.0 * wall_half_extents.y
	)
	if tangent_world.length_squared() < 1e-8:
		return Vector2(1.0, 0.0)
	return tangent_world.normalized()


func _update_outline_mesh() -> void:
	if outline_mesh == null:
		return
	outline_mesh.visible = false
	var quad := outline_mesh.mesh as QuadMesh
	if quad == null:
		quad = QuadMesh.new()
		outline_mesh.mesh = quad
	quad.size = wall_half_extents * 2.0
	outline_mesh.position = Vector3(0.0, 0.0, 0.02)


func _restart_particles() -> void:
	if particles == null:
		return
	particles.restart()
	particles.emitting = true


func _update_visibility_aabb() -> void:
	if particles == null:
		return
	particles.visibility_aabb = AABB(
		Vector3(-wall_half_extents.x - 1.0, -wall_half_extents.y - 1.0, -1.0),
		Vector3(wall_half_extents.x * 2.0 + 2.0, wall_half_extents.y * 2.0 + 2.0, 2.0)
	)
