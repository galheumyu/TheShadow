extends Node
class_name GameAudio

## Background music and sound effects.
## The files live in res://audio/ and are loaded by name, so a missing or not yet imported file
## only logs a warning and that one sound stays silent; the game keeps running.
##
##   bgm.ogg        background music, loops
##   start.wav      a new shape appears
##   proximity.wav  a steady tone recorded at C4. It loops while a round is in play, gets louder
##                  as the similarity rises and steps up a pentatonic scale (one octave at most).
##   charge.wav     plays while the match is being held, cut off when the hold ends
##   success.wav    the shape was matched
##   fail.wav       time ran out

const DIR := "res://audio/"
const MUSIC_BUS := "Music"
const SFX_BUS := "SFX"

## The proximity tone is silent below PROXIMITY_FLOOR and at full level from PROXIMITY_FULL on.
## PROXIMITY_FULL should equal match_enter in vision/config.py (the similarity that counts as a match).
const PROXIMITY_FLOOR := 0.15
const PROXIMITY_FULL := 0.75
## Semitones above the recorded note, from the lowest to the highest similarity.
const SCALE_STEPS: Array[int] = [0, 2, 4, 7, 9, 12]
const SILENT_DB := -60.0
## How fast the charge sound is faded out when the hold ends, in dB per second.
const CHARGE_FADE_DB_PER_SECOND := 400.0

var _music: AudioStreamPlayer
var _start: AudioStreamPlayer
var _proximity: AudioStreamPlayer
var _charge: AudioStreamPlayer
var _success: AudioStreamPlayer
var _fail: AudioStreamPlayer

## Smoothed similarity of the proximity tone: 0 = silent, 1 = a full match.
var _level := 0.0
var _step := 0
## Glides towards the current scale step so the pitch slides instead of jumping.
var _semitones := 0.0
var _was_charging := false
var _charge_fading := false


func _ready() -> void:
	_ensure_bus(MUSIC_BUS)
	_ensure_bus(SFX_BUS)
	_music = _make_player("bgm.ogg", MUSIC_BUS, true)
	_start = _make_player("start.wav", SFX_BUS)
	_proximity = _make_player("proximity.wav", SFX_BUS, true)
	_charge = _make_player("charge.wav", SFX_BUS)
	_success = _make_player("success.wav", SFX_BUS)
	_fail = _make_player("fail.wav", SFX_BUS)
	_play(_music)


## A new shape appeared.
func round_started() -> void:
	_play(_start)


## The shape was matched.
func round_succeeded() -> void:
	_play(_success)


## Time ran out.
func round_failed() -> void:
	_play(_fail)


## Call every frame. `playing`: a round is in progress and vision has a picture.
## `similarity`: the current score (0..1). `charging`: the match is being held.
func update(delta: float, playing: bool, similarity: float, charging: bool) -> void:
	if _music == null:
		return          # not in the scene tree yet
	_update_charge(delta, charging)
	_update_proximity(delta, playing and not charging, similarity)


func _update_charge(delta: float, charging: bool) -> void:
	if charging and not _was_charging:
		_charge_fading = false
		_charge.volume_db = 0.0
		_play(_charge)
	elif not charging and _was_charging:
		_charge_fading = true
	_was_charging = charging
	if _charge_fading:
		_charge.volume_db = move_toward(_charge.volume_db, SILENT_DB, CHARGE_FADE_DB_PER_SECOND * delta)
		if _charge.volume_db <= SILENT_DB + 1.0:
			_charge.stop()
			_charge.volume_db = 0.0
			_charge_fading = false


func _update_proximity(delta: float, active: bool, similarity: float) -> void:
	var target := 0.0
	if active:
		target = clampf((similarity - PROXIMITY_FLOOR) / (PROXIMITY_FULL - PROXIMITY_FLOOR), 0.0, 1.0)
	_level = lerpf(_level, target, 1.0 - exp(-6.0 * delta))

	if target == 0.0 and _level < 0.01:
		_level = 0.0
		if _proximity.playing:
			_proximity.stop()
		return

	if not _proximity.playing:
		_play(_proximity)
	_proximity.volume_db = linear_to_db(maxf(pow(_level, 1.5), 0.001))
	# Move to another scale step only when clearly past the middle between two steps, so a
	# similarity hovering near a boundary does not make the tone flutter between two notes.
	var wanted := _level * (SCALE_STEPS.size() - 1)
	if absf(wanted - _step) > 0.65:
		_step = clampi(roundi(wanted), 0, SCALE_STEPS.size() - 1)
	_semitones = lerpf(_semitones, float(SCALE_STEPS[_step]), 1.0 - exp(-18.0 * delta))
	_proximity.pitch_scale = pow(2.0, _semitones / 12.0)


func _play(player: AudioStreamPlayer) -> void:
	if player.stream != null:
		player.play()


func _make_player(file: String, bus: String, loop := false) -> AudioStreamPlayer:
	var player := AudioStreamPlayer.new()
	player.bus = bus
	var path := DIR + file
	if ResourceLoader.exists(path):
		var stream := load(path) as AudioStream
		if stream != null:
			if loop:
				_set_loop(stream)
			player.stream = stream
	else:
		push_warning("GameAudio: %s is missing or not imported yet; this sound stays silent." % path)
	add_child(player)
	return player


## Looping is set here instead of in the import settings, so it works for any copy of the files.
func _set_loop(stream: AudioStream) -> void:
	if stream is AudioStreamOggVorbis:
		(stream as AudioStreamOggVorbis).loop = true
	elif stream is AudioStreamWAV:
		var wav := stream as AudioStreamWAV
		wav.loop_mode = AudioStreamWAV.LOOP_FORWARD
		wav.loop_begin = 0
		wav.loop_end = int(wav.get_length() * wav.mix_rate)


func _ensure_bus(bus_name: String) -> void:
	if AudioServer.get_bus_index(bus_name) != -1:
		return
	AudioServer.add_bus()
	var index := AudioServer.bus_count - 1
	AudioServer.set_bus_name(index, bus_name)
	AudioServer.set_bus_send(index, "Master")
