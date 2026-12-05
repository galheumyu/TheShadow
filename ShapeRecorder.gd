extends Node
class_name ShapeRecorder

## Record-shape tool for building the shape library.
##   F  Ask vision for the shape the player is holding. Vision votes over its last ~10
##      frames, so hold the pose still. The result is frozen on screen as an outline.
##      Press F again to drop it (and record again).
##   S  Save the frozen shape as a PNG in the shape library.
##
## Saved PNGs follow the wall's own mask convention, so any of them can be dropped into
## ParticleWall.image_mask_rounds as they are: opaque, shape black on white, and row 0 at the
## bottom of the wall (so a saved file looks upside down in an image viewer).
## The game itself does not read the library; picking which shapes become rounds is done by hand.

enum State { IDLE, WAITING, FROZEN }

## Where shapes are saved while running from the editor (shared through git).
const LIBRARY_DIR := "res://HoleMask/captured"
## res:// cannot be written in an exported game.
const FALLBACK_DIR := "user://captured_shapes"
const REQUEST_TIMEOUT := 2.0
## Below this the voted frames disagreed a lot: the hand was moving.
const LOW_STABILITY := 0.85
const OUTLINE_COLOR := Color(0.25, 1.0, 0.85, 1.0)
const FILL_COLOR := Color(0.25, 1.0, 0.85, 0.16)

var _link: VisionLink
var _state := State.IDLE
var _request_id := 0
var _waiting_for := 0.0
## The shape as vision sent it: screen orientation (row 0 at the top),
## shape dark (0) on light (255).
var _frozen: Image
var _stability := 0.0
var _overlay: TextureRect
var _label: Label
var _message := ""
var _message_until := 0


func setup(link: VisionLink) -> void:
	_link = link
	_link.shape_captured.connect(_on_shape_captured)
	_link.shape_capture_failed.connect(_on_shape_capture_failed)


func _ready() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 15
	add_child(layer)

	_overlay = TextureRect.new()
	_overlay.visible = false
	_overlay.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_overlay.stretch_mode = TextureRect.STRETCH_SCALE
	_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.add_child(_overlay)
	_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	_label = Label.new()
	_label.position = Vector2(24, 56)
	_label.add_theme_font_size_override("font_size", 18)
	_label.add_theme_color_override("font_color", OUTLINE_COLOR)
	_label.add_theme_color_override("font_shadow_color", Color(0.0, 0.0, 0.0, 0.9))
	_label.add_theme_constant_override("shadow_offset_x", 1)
	_label.add_theme_constant_override("shadow_offset_y", 1)
	layer.add_child(_label)


func _process(delta: float) -> void:
	if _state == State.WAITING:
		_waiting_for += delta
		if _waiting_for > REQUEST_TIMEOUT:
			_state = State.IDLE
			_show("No answer from vision - is it running and calibrated?")
	_update_label()


func _unhandled_input(event: InputEvent) -> void:
	if event is not InputEventKey:
		return
	if not event.pressed or event.echo:
		return
	if event.ctrl_pressed or event.meta_pressed or event.alt_pressed:
		return

	match event.keycode:
		KEY_F:
			_on_freeze_key()
		KEY_S:
			_on_save_key()


func _on_freeze_key() -> void:
	match _state:
		State.IDLE:
			_request_id += 1
			_state = State.WAITING
			_waiting_for = 0.0
			_link.request_shape_capture(_request_id)
		State.FROZEN:
			_drop_frozen("Shape dropped")
		State.WAITING:
			pass


func _on_save_key() -> void:
	if _state != State.FROZEN:
		_show("Nothing to save - press F to record a shape first")
		return
	var path := _save_frozen()
	if path.is_empty():
		return
	_drop_frozen("Saved %s" % path.get_file())


func _on_shape_captured(request_id: int, image: Image, stability: float) -> void:
	# Answers to an older request (or after a timeout) are ignored.
	if _state != State.WAITING or request_id != _request_id:
		return
	_frozen = image
	_stability = stability
	_overlay.texture = ImageTexture.create_from_image(_make_outline_image(image))
	_overlay.visible = true
	_state = State.FROZEN


func _on_shape_capture_failed(request_id: int, error: String) -> void:
	if _state != State.WAITING or request_id != _request_id:
		return
	_state = State.IDLE
	_show("Could not record: %s" % error)


func _drop_frozen(message: String) -> void:
	_state = State.IDLE
	_frozen = null
	_overlay.visible = false
	_overlay.texture = null
	if not message.is_empty():
		_show(message)


func _show(text: String, milliseconds := 4000) -> void:
	_message = text
	_message_until = Time.get_ticks_msec() + milliseconds


func _update_label() -> void:
	if Time.get_ticks_msec() < _message_until:
		_label.text = _message
		return
	match _state:
		State.WAITING:
			_label.text = "Recording shape..."
		State.FROZEN:
			_label.text = "SHAPE FROZEN (steadiness %.2f)   S = save   F = drop" % _stability
			if _stability < LOW_STABILITY:
				_label.text += "\nThe hand moved - hold still and press F again for a cleaner shape"
		_:
			_label.text = ""


## Saves the frozen shape to the library and returns the path, or "" if it failed.
func _save_frozen() -> String:
	var dir := LIBRARY_DIR if OS.has_feature("editor") else FALLBACK_DIR
	var error := DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	if error != OK:
		_show("Cannot create %s (error %d)" % [dir, error])
		return ""

	var stamp := Time.get_datetime_string_from_system()
	stamp = stamp.replace("-", "").replace(":", "").replace("T", "_")
	var path := "%s/shape_%s.png" % [dir, stamp]
	var suffix := 2
	while FileAccess.file_exists(path):
		path = "%s/shape_%s_%d.png" % [dir, stamp, suffix]
		suffix += 1

	var image := _frozen.duplicate() as Image
	# Vision's mask has row 0 at the top of the screen; the wall's textures have row 0 at the
	# bottom (see VisionLink.set_target). Flip so the file works as an image round unchanged.
	image.flip_y()
	image.convert(Image.FORMAT_RGB8)
	error = image.save_png(path)
	if error != OK:
		_show("Could not save %s (error %d)" % [path, error])
		return ""
	return path


## Transparent image with the shape's edge drawn solid and its inside lightly filled.
## The mask from vision is strictly black (0) and white (255), so two pixels differ exactly
## where there is an edge; this keeps the loop cheap (it runs once per recording).
func _make_outline_image(mask: Image) -> Image:
	var gray := mask.duplicate() as Image
	gray.convert(Image.FORMAT_L8)
	var width := gray.get_width()
	var height := gray.get_height()
	var src := gray.get_data()

	var out := PackedByteArray()
	out.resize(width * height * 4)
	var edge_r := OUTLINE_COLOR.r8
	var edge_g := OUTLINE_COLOR.g8
	var edge_b := OUTLINE_COLOR.b8
	var edge_a := OUTLINE_COLOR.a8
	var fill_r := FILL_COLOR.r8
	var fill_g := FILL_COLOR.g8
	var fill_b := FILL_COLOR.b8
	var fill_a := FILL_COLOR.a8

	for y in range(1, height - 1):
		var row := y * width
		for x in range(1, width - 1):
			var i := row + x
			var v := src[i]
			var is_edge := (
				v != src[i - 1] or v != src[i + 1]
				or v != src[i - width] or v != src[i + width]
			)
			if is_edge:
				out[i * 4] = edge_r
				out[i * 4 + 1] = edge_g
				out[i * 4 + 2] = edge_b
				out[i * 4 + 3] = edge_a
			elif v == 0:
				out[i * 4] = fill_r
				out[i * 4 + 1] = fill_g
				out[i * 4 + 2] = fill_b
				out[i * 4 + 3] = fill_a

	return Image.create_from_data(width, height, false, Image.FORMAT_RGBA8, out)
