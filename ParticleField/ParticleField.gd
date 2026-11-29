extends Node3D
class_name ParticleField

## Half-size of the wall in local X/Y.
# 粒子墙的局部半宽、半高，用于坐标到遮罩 UV 的映射。
# Local wall half-width and half-height define the mapping from positions to mask UVs.
@export var wall_half_extents: Vector2 = Vector2(6.0, 3.5):
	set(value):
		wall_half_extents = value
		if is_node_ready():
			_apply_shared_uniforms()

# 形状遮罩：黑色区域为空洞，白色区域允许显示粒子。
# Shape mask: black marks the hole and white allows particles to remain visible.
@export var hole_mask: Texture2D:
	set(value):
		hole_mask = value
		if is_node_ready():
			_apply_shared_uniforms()

@onready var particles: GPUParticles3D = $GPUParticles3D

# 运动材质控制粒子位置；绘制材质控制颜色、透明度和发光。
# The process material controls motion; the draw material controls color, alpha, and emission.
var _process_material: ShaderMaterial
var _draw_material: ShaderMaterial

## Lower saturation produces softer colors instead of vivid neon hues.
@export_range(0.0, 1.0) var color_saturation: float = 0.5
# spread 控制每个粒子渐变起止点的差异，不是按墙面位置划分固定区域。
# Spread varies per-particle transition endpoints; it does not partition fixed spatial regions.
## Larger spread makes neighboring patches change at more different distances.
@export_range(0.0, 0.8) var color_spread: float = 0.45
## Smaller values make color changes slower; units are inverse seconds.
@export_range(0.1, 10.0) var color_response_speed: float = 2.0
var _color_target: float = 0.0
var _color_progress: float = 0.0



func _ready() -> void:
	_process_material = particles.process_material as ShaderMaterial
	_draw_material = particles.material_override as ShaderMaterial
	particles.emitting = true
	_apply_shared_uniforms()
	set_match_score(0.0)
	_update_visibility_aabb()


# Receive a target only; smooth it once per frame, independent of call count.
# 只更新颜色目标值，实际平滑放在每帧处理中，避免调用次数影响速度。
# Only set the color target here; smooth per frame so call count does not affect response.
func set_match_score(score: float) -> void:
	_color_target = clampf(score, 0.0, 1.0)


func _process(delta: float) -> void:
	# A slower response prevents camera noise from rapidly sweeping the hue wheel.
	# 这是接收器之后的第二层平滑，用于让色相变化更柔和。
	# This second smoothing stage follows receiver smoothing to soften hue changes.
	_color_progress = lerpf(_color_progress, _color_target, 1.0 - exp(-color_response_speed * delta))
	if _draw_material:
		# 把 CPU 侧数值传给 GPU Shader 的 uniform 参数。
		# Upload CPU-side values into GPU shader uniforms.
		_draw_material.set_shader_parameter("color_progress", _color_progress)
		_draw_material.set_shader_parameter("color_saturation", color_saturation)
		_draw_material.set_shader_parameter("color_spread", color_spread)


func set_hole_mask(texture: Texture2D) -> void:
	hole_mask = texture


# 让运动和绘制使用同一张遮罩，避免位置约束与可见空洞不一致。
# Share the same mask between motion and drawing so constraints match the visible hole.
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


# 设置可见包围盒，供引擎判断整个粒子系统是否在相机视野内。
# Set the visibility bounds used by the engine to cull the particle system.
func _update_visibility_aabb() -> void:
	if particles == null:
		return
	particles.visibility_aabb = AABB(
		Vector3(-wall_half_extents.x - 1.0, -wall_half_extents.y - 1.0, -1.0),
		Vector3(wall_half_extents.x * 2.0 + 2.0, wall_half_extents.y * 2.0 + 2.0, 2.0)
	)
