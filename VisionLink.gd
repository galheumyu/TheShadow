extends Node
class_name VisionLink

## UDP link to the Python vision process (see vision/).
## Sends the target shape, receives the score and the detected shadow shape.

## Where vision listens for set_target (config.py: listen_addr).
@export var vision_host := "127.0.0.1"
@export var vision_port := 9001
## Where vision sends results (config.py: godot_addr).
@export var listen_port := 9002
## Size of the target mask sent to vision: keep the work_size aspect, small enough
## to stay in one datagram.
@export var mask_size := Vector2i(320, 180)
## Draw the detected shadow over the screen (debug). The particle wall already
## shows the shadow outline, so this is off by default.
@export var show_overlay := false
## Start the vision process with the game and stop it on exit.
@export var autostart := true
@export var vision_source := "webcam:0"
@export var vision_size := "1280x720"
## Show vision's own debug window (full camera view, draggable calibration corners, threshold slider).
@export var show_debug_window := true

signal score_received(iou: float, matched: bool)
signal calibration_finished(ok: bool, error: String)
## Answers to request_shape_capture(); request_id is the one that was passed in.
signal shape_captured(request_id: int, image: Image, stability: float)
signal shape_capture_failed(request_id: int, error: String)

var iou := 0.0
var matched := false
var valid := false
var shadow_texture: Texture2D

var _socket := PacketPeerUDP.new()
var _target_id := 0
var _target_packet := PackedByteArray()
var _acked := true
var _resend_in := 0.0
var _ping_in := 0.0
var _ping_packet := PackedByteArray()
var _overlay: TextureRect
var _label: Label
var _vision_pid := -1


func _ready() -> void:
	var err := _socket.bind(listen_port)
	if err != OK:
		push_error("VisionLink: cannot listen on port %d" % listen_port)
	if show_overlay:
		_build_overlay()
	_ping_packet = '{"type":"ping"}'.to_utf8_buffer()
	if autostart:
		_start_vision()


func _exit_tree() -> void:
	if _vision_pid > 0:
		OS.kill(_vision_pid)


func _start_vision() -> void:
	if OS.get_name() == "Windows":
		_start_vision_windows()
		return

	# Runs the repo's .venv interpreter from the project folder; the process log ends up
	# in user://vision.log.
	var dir := ProjectSettings.globalize_path("res://")
	var python := dir.path_join(".venv/bin/python")
	if not FileAccess.file_exists(python):
		push_warning("VisionLink: no python at %s; start vision by hand" % python)
		return
	var args := "-m vision.main run --source %s --size %s" % [vision_source, vision_size]
	if show_debug_window:
		args += " --show"
	var cmd := 'cd "%s" && exec "%s" %s >> "%s" 2>&1' % [
		dir, python, args, ProjectSettings.globalize_path("user://vision.log")]
	_vision_pid = OS.create_process("/bin/sh", ["-c", cmd])
	if _vision_pid <= 0:
		push_warning("VisionLink: could not start the vision process")

func _start_vision_windows() -> void:
	var dir := ProjectSettings.globalize_path("res://")
	var python := dir.path_join(".venv/Scripts/python.exe")
	if not FileAccess.file_exists(python):
		python = dir.path_join("HandTracking/.venv/Scripts/python.exe")
	if not FileAccess.file_exists(python):
		push_warning("VisionLink: no Windows Python environment found for vision")
		return

	# Start Python directly so Godot can stop it with the game.
	var bootstrap := "import os, runpy, sys; os.chdir(sys.argv.pop(1)); sys.stdout = sys.stderr = open(sys.argv.pop(1), 'w', encoding='utf-8', buffering=1); runpy.run_module('vision.main', run_name='__main__')"
	var args := PackedStringArray(["-c", bootstrap, dir, ProjectSettings.globalize_path("user://vision.log"),
		"run", "--source", vision_source, "--size", vision_size,
		"--listen", "127.0.0.1:%d" % vision_port, "--godot", "127.0.0.1:%d" % listen_port])
	if show_debug_window:
		args.append("--show")
	_vision_pid = OS.create_process(python, args)
	if _vision_pid <= 0:
		push_warning("VisionLink: could not start the vision process")


## Ask vision to recalibrate; it answers with calibration_finished.
func request_calibration() -> void:
	_socket.set_dest_address(vision_host, vision_port)
	_socket.put_packet(JSON.stringify({"type": "calibrate", "pattern": "board_v1"}).to_utf8_buffer())


## Ask vision for the shape the player is making right now. Vision votes over its last
## ~10 shadow frames and answers with shape_captured or shape_capture_failed.
## The image is in screen orientation (row 0 at the top), shape black on white, full
## resolution and not grown, unlike shadow_texture which is only meant for drawing.
func request_shape_capture(request_id: int) -> void:
	_socket.set_dest_address(vision_host, vision_port)
	_socket.put_packet(JSON.stringify({"type": "capture_shape", "request_id": request_id}).to_utf8_buffer())


func _process(delta: float) -> void:
	_receive()
	_resend(delta)
	_send_heartbeat(delta)
	if show_overlay:
		_update_overlay()


## Send the current target shape. Call it at the start of every round.
func set_target(mask: Texture2D, id: int) -> void:
	var source := mask.get_image()
	if source == null:
		return
	var image := source.duplicate() as Image
	# The wall fills the screen: stretching the square wall texture to the screen
	# aspect gives the shape as the camera sees it.
	image.resize(mask_size.x, mask_size.y, Image.INTERPOLATE_BILINEAR)
	# The wall's own mask textures have row 0 at the bottom of the wall; the shadow the
	# camera measures is in screen coordinates (row 0 at the top). Without this flip a
	# triangle scores against its own mirror image.
	image.flip_y()
	_target_id = id
	_target_packet = JSON.stringify({
		"type": "set_target",
		"target_id": id,
		"w": image.get_width(),
		"h": image.get_height(),
		"mask_png_b64": Marshalls.raw_to_base64(image.save_png_to_buffer()),
	}).to_utf8_buffer()
	_acked = false
	_resend_in = 0.0


func _receive() -> void:
	while _socket.get_available_packet_count() > 0:
		var msg = JSON.parse_string(_socket.get_packet().get_string_from_utf8())
		if typeof(msg) != TYPE_DICTIONARY:
			continue
		if msg.get("type") == "target_ack":
			if int(msg.get("target_id", -1)) == _target_id:
				_acked = true
		elif msg.get("type") == "calibrate_ack":
			calibration_finished.emit(bool(msg.get("ok", false)), str(msg.get("error", "")))
		elif msg.get("type") == "shape_capture":
			_apply_shape_capture(msg)
		elif msg.get("type") == "match":
			_apply_match(msg)


func _apply_match(msg: Dictionary) -> void:
	valid = bool(msg.get("valid", false))
	matched = valid and bool(msg.get("matched", false))
	iou = float(msg.get("iou", 0.0))
	score_received.emit(iou, matched)

	var b64: String = msg.get("shadow_png_b64", "")
	if b64.is_empty():
		return
	var image := Image.new()
	if image.load_png_from_buffer(Marshalls.base64_to_raw(b64)) != OK:
		return
	var texture := shadow_texture as ImageTexture
	if texture != null and texture.get_width() == image.get_width() \
			and texture.get_height() == image.get_height():
		texture.update(image)
	else:
		shadow_texture = ImageTexture.create_from_image(image)


func _apply_shape_capture(msg: Dictionary) -> void:
	var request_id := int(msg.get("request_id", -1))
	if not bool(msg.get("ok", false)):
		shape_capture_failed.emit(request_id, str(msg.get("error", "unknown error")))
		return
	var image := Image.new()
	var png := Marshalls.base64_to_raw(str(msg.get("mask_png_b64", "")))
	if image.load_png_from_buffer(png) != OK:
		shape_capture_failed.emit(request_id, "could not decode the shape image")
		return
	shape_captured.emit(request_id, image, float(msg.get("stability", 0.0)))


func _resend(delta: float) -> void:
	if _acked or _target_packet.is_empty():
		return
	_resend_in -= delta
	if _resend_in <= 0.0:
		_resend_in = 1.0     # UDP drops packets: repeat until vision acknowledges
		_socket.set_dest_address(vision_host, vision_port)
		_socket.put_packet(_target_packet)


func _send_heartbeat(delta: float) -> void:
	# The kill in _exit_tree only runs on a graceful quit; stopping the game from the
	# editor skips it. Vision exits on its own when the heartbeat stops.
	_ping_in -= delta
	if _ping_in <= 0.0:
		_ping_in = 1.0
		_socket.set_dest_address(vision_host, vision_port)
		_socket.put_packet(_ping_packet)


func _build_overlay() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 5
	add_child(layer)

	_overlay = TextureRect.new()
	_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_overlay.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_overlay.stretch_mode = TextureRect.STRETCH_SCALE
	_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_overlay.modulate = Color(1.0, 1.0, 1.0)
	layer.add_child(_overlay)

	_label = Label.new()
	_label.position = Vector2(24, 120)
	_label.add_theme_font_size_override("font_size", 18)
	_label.add_theme_color_override("font_color", Color(1.0, 1.0, 1.0))
	_label.add_theme_color_override("font_shadow_color", Color(0.0, 0.0, 0.0, 0.9))
	layer.add_child(_label)


func _update_overlay() -> void:
	_overlay.texture = shadow_texture
	var state := "-" if valid else "no signal"
	_label.text = "vision  iou %.2f  %s" % [iou, "MATCHED" if matched else state]
