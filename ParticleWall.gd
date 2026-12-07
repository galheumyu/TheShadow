extends Node3D

enum GameState { INTRO, PLAYING, ROUND_SUCCESS, ROUND_FAILED }

class MatchHoldMeter extends Control:
	var progress := 0.0

	func set_progress(value: float) -> void:
		if progress == value:
			return
		progress = value
		queue_redraw()

	func _draw() -> void:
		var track := Rect2(Vector2(0.5, 0.5), size - Vector2.ONE)
		draw_rect(track, Color(0.02, 0.02, 0.06, 0.32))
		if progress > 0.0:
			var end_x := lerpf(track.position.x, track.end.x, progress)
			var points := PackedVector2Array([
				track.position, Vector2(end_x, track.position.y),
				Vector2(end_x, track.end.y), Vector2(track.position.x, track.end.y),
			])
			var dim := Color(0.84, 0.87, 0.95, 0.28)
			var bright := Color(0.98, 0.98, 1.0, 0.95)
			draw_polygon(points, PackedColorArray([dim, bright, bright, dim]))
			draw_line(Vector2(end_x, -5.0), Vector2(end_x, size.y + 5.0), bright, 1.0, true)
		draw_rect(track, Color(0.93, 0.94, 1.0, 0.8), false, 1.0)


const ROUND_DURATION := 35.0
const MATCH_HOLD_DURATION := 2.0
const SUCCESS_PAUSE := 1.5
## After a timeout the game moves on by itself; this is how long the "time's up" screen stays.
const FAIL_PAUSE := 1.5

@export_category("Shape Matching")
## Ordered image-mask rounds. Use an opaque 12:7 image with the shape in black and the background in white.
@export var image_mask_rounds: Array[Texture2D] = []
## Show round details, the timer, and operator instructions during play.
@export var show_debug_hud := false
## Open a separate window with live round details and operator shortcuts.
@export var show_operator_window := true

@onready var _field: ParticleField = $ParticleField
@onready var _link: VisionLink = $VisionLink
@onready var _hand_receiver: HandDistanceReceiver = $HandDistanceReceiver
var _state: GameState = GameState.INTRO
## Index (into the image masks) of the shape being played; also the target id sent to vision.
var _shape_index := 0
## Play order of the current lap: every shape exactly once, shuffled again for each lap.
var _round_order: Array[int] = []
var _order_pos := 0
var _lap := 1
var _time_remaining := ROUND_DURATION
var _match_elapsed := 0.0
var _transition_elapsed := 0.0
var _match_held := false
var _space_held := false
var _last_shadow: Texture2D
var _status_text := ""
var _status_until := 0
var _valid_image_masks: Array[Texture2D] = []
var _audio: GameAudio

var _header_label: Label
var _timer_label: Label
var _message_label: Label
var _prompt_label: Label
var _score_label: Label
var _match_hold_meter: MatchHoldMeter
var _operator_status: Label
var _calib_rect: TextureRect


func _ready() -> void:
	_fit_particle_wall()
	get_viewport().size_changed.connect(_fit_particle_wall)
	_link.calibration_finished.connect(_on_calibration_finished)
	_collect_image_masks()
	_reset_order()
	_build_hud()
	if show_operator_window:
		if Engine.is_embedded_in_editor():
			print("Operator window is hidden in embedded play. Disable Embed Game on Next Play to open it separately.")
		else:
			_build_operator_window()
	# F = record the shape the player is holding, S = save it to the shape library.
	var shape_recorder := ShapeRecorder.new()
	shape_recorder.setup(_link)
	add_child(shape_recorder)
	_audio = GameAudio.new()
	add_child(_audio)
	_apply_target_shape()
	_update_hud()


func _fit_particle_wall() -> void:
	var camera: Camera3D = $Camera3D
	var viewport_size := get_viewport().get_visible_rect().size
	if viewport_size.x <= 0 or viewport_size.y <= 0:
		return
	var depth := -camera.to_local(_field.global_position).z
	var corner := _field.to_local(camera.project_position(viewport_size, depth))
	_field.wall_half_extents = Vector2(absf(corner.x), absf(corner.y))


func _process(delta: float) -> void:
	_update_shadow_mask()
	if _state == GameState.PLAYING:
		_time_remaining = maxf(_time_remaining - delta, 0.0)
		_match_held = _link.matched or _space_held
		if _match_held:
			_match_elapsed += delta
			if _match_elapsed >= MATCH_HOLD_DURATION:
				_finish_round(true)
		else:
			_match_elapsed = 0.0

		if _state == GameState.PLAYING and _time_remaining <= 0.0:
			_finish_round(false)
	elif _state == GameState.ROUND_SUCCESS or _state == GameState.ROUND_FAILED:
		_transition_elapsed += delta
		var pause := SUCCESS_PAUSE if _state == GameState.ROUND_SUCCESS else FAIL_PAUSE
		if _transition_elapsed >= pause:
			_advance_round()

	_update_particle_feedback()
	_audio.update(delta, _state == GameState.PLAYING and _link.valid, _link.iou, _match_held)
	_update_hud()


func _unhandled_input(event: InputEvent) -> void:
	if event is not InputEventKey:
		return

	if event.keycode == KEY_SPACE:
		if event.echo:
			return      # holding the key repeats it; only the press and the release matter
		_space_held = event.pressed and _state == GameState.PLAYING
		return

	if not event.pressed or event.echo:
		return

	match event.keycode:
		KEY_ENTER, KEY_KP_ENTER:
			match _state:
				GameState.INTRO:
					_start_round()
		KEY_R:
			_start_game()
		KEY_C:
			_toggle_calibration_screen()


func _update_shadow_mask() -> void:
	# Hand the newest shadow to the wall. Dropped when vision reports no valid frame,
	# otherwise the last outline would stay on the wall forever.
	var shadow: Texture2D = _link.shadow_texture if _link.valid else null
	if shadow == _last_shadow:
		return
	_last_shadow = shadow
	_field.set_shadow_mask(shadow)


func _toggle_calibration_screen() -> void:
	if _calib_rect == null:
		var layer := CanvasLayer.new()
		layer.layer = 20
		add_child(layer)
		_calib_rect = TextureRect.new()
		_calib_rect.visible = false
		_calib_rect.texture = preload("res://calibration_board.png")
		_calib_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		_calib_rect.stretch_mode = TextureRect.STRETCH_SCALE
		_calib_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
		layer.add_child(_calib_rect)
		_calib_rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_calib_rect.visible = not _calib_rect.visible
	if _calib_rect.visible:
		_link.request_calibration()


func _on_calibration_finished(ok: bool, error: String) -> void:
	# The calibration board always goes away, so pressing C again is always a fresh attempt.
	if _calib_rect != null:
		_calib_rect.visible = false
	if ok:
		_set_status("Calibrated")
	else:
		_set_status("Calibration failed: %s" % error)
		push_warning("vision: calibration failed (%s)" % error)


func _set_status(text: String) -> void:
	_status_text = text
	_status_until = Time.get_ticks_msec() + 3000


func _start_game() -> void:
	_reset_order()
	_start_round()


## Start over: lap 1 with a fresh shuffle.
func _reset_order() -> void:
	_lap = 1
	_build_round_order(-1)
	_order_pos = 0
	_shape_index = _round_order[0] if not _round_order.is_empty() else 0


## A lap plays every shape exactly once, in random order. The first shape of a new lap is never
## the one that ended the previous lap (pass its index as previous_last; -1 for none).
func _build_round_order(previous_last: int) -> void:
	_round_order.clear()
	for index in range(_round_count()):
		_round_order.append(index)
	_round_order.shuffle()
	if _round_order.size() > 1 and _round_order[0] == previous_last:
		var swap_with := randi_range(1, _round_order.size() - 1)
		var first := _round_order[0]
		_round_order[0] = _round_order[swap_with]
		_round_order[swap_with] = first


## Next shape of the lap; after the last one a new, reshuffled lap begins. The game never ends.
func _advance_round() -> void:
	_order_pos += 1
	if _order_pos >= _round_order.size():
		_lap += 1
		_build_round_order(_shape_index)
		_order_pos = 0
	if not _round_order.is_empty():
		_shape_index = _round_order[_order_pos]
	_start_round()


func _start_round() -> void:
	_state = GameState.PLAYING
	_time_remaining = ROUND_DURATION
	_match_elapsed = 0.0
	_transition_elapsed = 0.0
	_match_held = false
	_apply_target_shape()
	_audio.round_started()


func _finish_round(success: bool) -> void:
	_match_held = false
	_transition_elapsed = 0.0
	if success:
		_state = GameState.ROUND_SUCCESS
		_audio.round_succeeded()
	else:
		_state = GameState.ROUND_FAILED
		_match_elapsed = 0.0
		_audio.round_failed()


func _apply_target_shape() -> void:
	if _valid_image_masks.is_empty():
		push_error("No image masks assigned to image_mask_rounds.")
		return
	var mask: Texture2D = _valid_image_masks[clampi(_shape_index, 0, _valid_image_masks.size() - 1)]
	_field.set_hole_mask(mask)
	# Vision uses the same hardened mask the particles see.
	_link.set_target(_field.hole_mask if _field.hole_mask else mask, _shape_index)


func _collect_image_masks() -> void:
	for index in range(image_mask_rounds.size()):
		var mask := image_mask_rounds[index]
		if mask == null:
			push_error("Image-mask round %d has no texture assigned." % (index + 1))
			continue
		_valid_image_masks.append(mask)
	if _valid_image_masks.is_empty():
		push_error("image_mask_rounds is empty — add captured shape textures to play.")


func _round_count() -> int:
	return _valid_image_masks.size()


func _round_name(index: int) -> String:
	if _valid_image_masks.is_empty():
		return "NONE"
	var mask := _valid_image_masks[clampi(index, 0, _valid_image_masks.size() - 1)]
	var mask_name := mask.resource_name
	if mask_name.is_empty():
		mask_name = mask.resource_path.get_file().get_basename()
	if mask_name.is_empty():
		mask_name = "IMAGE %d" % (index + 1)
	return mask_name.replace("_", " ").to_upper()


func _build_hud() -> void:
	var canvas := CanvasLayer.new()
	canvas.layer = 10
	add_child(canvas)

	var root := Control.new()
	root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	canvas.add_child(root)

	_header_label = _make_label(root, Control.PRESET_TOP_WIDE, 24.0, 76.0, 26)
	_header_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER

	_timer_label = _make_label(root, Control.PRESET_TOP_WIDE, 80.0, 116.0, 22)
	_timer_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT

	_message_label = _make_label(root, Control.PRESET_BOTTOM_WIDE, -174.0, -120.0, 28)
	_message_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_message_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_message_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART

	_score_label = _make_label(root, Control.PRESET_TOP_LEFT, 53.0, 83.0, 20)
	_score_label.anchor_left = 0.155
	_score_label.anchor_right = 0.155
	_score_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_score_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_score_label.add_theme_font_override("font", preload("res://Inter-Medium.ttf"))
	_score_label.add_theme_color_override("font_color", Color("#FFFFFFFF"))
	var score_gap := 12.0
	var score_font := _score_label.get_theme_font("font")
	var score_size := _score_label.get_theme_font_size("font_size")
	var score_width := ceilf(score_font.get_string_size("SIMILARITY  0.00", HORIZONTAL_ALIGNMENT_LEFT, -1, score_size).x)
	var row_shift := (score_width + score_gap) * 0.5
	_score_label.offset_left = row_shift - score_gap - score_width
	_score_label.offset_right = row_shift - score_gap

	_match_hold_meter = MatchHoldMeter.new()
	_match_hold_meter.name = "MatchHoldMeter"
	_match_hold_meter.anchor_left = 0.155
	_match_hold_meter.anchor_right = 0.845
	_match_hold_meter.offset_left = row_shift
	_match_hold_meter.offset_right = row_shift
	_match_hold_meter.offset_top = 58.0
	_match_hold_meter.offset_bottom = 78.0
	_match_hold_meter.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(_match_hold_meter)
	_match_hold_meter.resized.connect(_match_hold_meter.queue_redraw)

	_prompt_label = _make_label(root, Control.PRESET_BOTTOM_WIDE, -70.0, -20.0, 18)
	_prompt_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_prompt_label.add_theme_color_override("font_color", Color(0.84, 0.9, 1.0, 0.74))

	_header_label.visible = show_debug_hud
	_timer_label.visible = show_debug_hud
	_message_label.visible = show_debug_hud
	_prompt_label.visible = show_debug_hud


func _build_operator_window() -> void:
	get_tree().root.gui_embed_subwindows = false
	var window := Window.new()
	window.title = "Shape Match — Operator"
	window.force_native = true
	window.size = Vector2i(440, 200)
	window.min_size = window.size
	window.close_requested.connect(window.hide)
	window.window_input.connect(_unhandled_input)
	window.focus_exited.connect(func() -> void: _space_held = false)

	_operator_status = Label.new()
	_operator_status.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_operator_status.offset_left = 16.0
	_operator_status.offset_top = 16.0
	_operator_status.offset_right = -16.0
	_operator_status.offset_bottom = -16.0
	_operator_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_operator_status.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_operator_status.add_theme_font_size_override("font_size", 16)
	window.add_child(_operator_status)
	add_child(window)
	if window.is_embedded():
		window.hide()
		print("Operator window is hidden because this run only supports embedded subwindows.")


func _make_label(parent: Control, preset: Control.LayoutPreset, top: float, bottom: float, font_size: int) -> Label:
	var label := Label.new()
	label.set_anchors_and_offsets_preset(preset)
	label.offset_top = top
	label.offset_bottom = bottom
	label.add_theme_font_size_override("font_size", font_size)
	label.add_theme_color_override("font_color", Color(0.97, 0.98, 1.0, 0.95))
	# 两层低透明度的阴影，让文字边缘过渡更柔和。
	# Two light shadow layers soften the edges around the text.
	label.add_theme_color_override("font_shadow_color", Color(0.0, 0.0, 0.0, 0.16))
	label.add_theme_constant_override("shadow_outline_size", 5)
	label.add_theme_constant_override("shadow_offset_x", 0)
	label.add_theme_constant_override("shadow_offset_y", 0)
	label.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.12))
	label.add_theme_constant_override("outline_size", 2)
	parent.add_child(label)
	return label


func _update_hud() -> void:
	_header_label.text = "SHAPE MATCH  |  LAP %d  |  ROUND %d/%d  |  TARGET: %s" % [
		_lap,
		_order_pos + 1,
		_round_count(),
		_round_name(_shape_index),
	]
	_timer_label.text = "TIME  %02d" % ceili(_time_remaining)
	_score_label.text = ("SIMILARITY  %.2f" % _link.iou) if _link.valid else "SIMILARITY  --"
	var hold_progress := 1.0 if _state == GameState.ROUND_SUCCESS else clampf(_match_elapsed / MATCH_HOLD_DURATION, 0.0, 1.0)
	_match_hold_meter.set_progress(hold_progress)

	match _state:
		GameState.INTRO:
			_message_label.text = "Match your shadow to the glowing shape"
			_prompt_label.text = "Press ENTER to begin  |  SPACE = simulate"
			_timer_label.text = ""
		GameState.PLAYING:
			_message_label.text = "Hold your shadow in the shape" if _match_held else "Move your shadow into the shape"
			_prompt_label.text = "Move your shadow into the shape  |  SPACE = simulate  |  R restart"
		GameState.ROUND_SUCCESS:
			_message_label.text = "Shape matched!"
			_prompt_label.text = "Next shape..."
		GameState.ROUND_FAILED:
			_message_label.text = "Time's up"
			_prompt_label.text = "Next shape..."
			_timer_label.text = ""

	if Time.get_ticks_msec() < _status_until:
		_prompt_label.text = _status_text
	_prompt_label.text += "  |  C = recalibrate"
	if _operator_status != null:
		_operator_status.text = "%s\nTIME  %02d   |   %s\n\n%s\n%s" % [
			_header_label.text, ceili(_time_remaining), _score_label.text,
			_message_label.text, _prompt_label.text,
		]


func _update_particle_feedback() -> void:
	var distance_proximity := 0.0
	if _hand_receiver.valid or _hand_receiver.holding_color:
		distance_proximity = _hand_receiver.proximity
	var match_score := _link.iou if _link.valid else 0.0
	var hold_progress := clampf(_match_elapsed / MATCH_HOLD_DURATION, 0.0, 1.0)
	_field.set_feedback(distance_proximity, maxf(match_score, hold_progress))
