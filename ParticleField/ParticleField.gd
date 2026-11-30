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
			# Rim/wall must re-birth on the new silhouette — otherwise the old circle rim stays.
			_restart_particles()

## Shadow detected by the vision process; wall particles gather on its outline.
var shadow_mask: Texture2D:
	set(value):
		shadow_mask = value
		if is_node_ready():
			_apply_shadow_mask()

@onready var particles: GPUParticles3D = $GPUParticles3D

var _process_material: ShaderMaterial
var _draw_material: ShaderMaterial

const HARDEN_THRESHOLD := 0.5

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
		if hole_mask:
			_process_material.set_shader_parameter("hole_mask", hole_mask)
	if _draw_material:
		_draw_material.set_shader_parameter("wall_half_extents", wall_half_extents)
		if hole_mask:
			_draw_material.set_shader_parameter("hole_mask", hole_mask)
	_update_visibility_aabb()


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
