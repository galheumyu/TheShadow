class_name HandDistanceReceiver
extends Node
## Connect this signal to a particle system without changing its shape logic.
## proximity: 0 = far, 1 = near. Read distance_m for RealSense measurements.
## The signal keeps its normalized-distance argument. It is -1.0 in RealSense mode.
signal distance_updated(proximity: float, valid: bool, distance_norm: float)

# 监听端口必须与 Python 一致；超时按秒计，平滑速度越大响应越快。
# The port must match Python; timeout is in seconds and higher smoothing speed responds faster.
@export var port: int = 4242
@export var timeout_seconds: float = 0.5
@export var smoothing_speed: float = 8.0
var proximity: float = 0.0
var valid: bool = false
var holding_color: bool = false
var distance_norm: float = -1.0
var distance_m: float = -1.0
# _target 是收到的目标值；proximity 是每帧逐渐接近目标的平滑值。
# _target is the received target; proximity is the smoothed value approaching it each frame.
var _target: float = 0.0
var _last_packet_ms: int = -1
var _hold_color_until_ms: int = 0
var _udp := PacketPeerUDP.new()

# 节点初始化时绑定本机 UDP 端口；多个接收器不能重复占用同一端口。
# Bind the local UDP port at initialization; receivers must not compete for the same port.
func _ready() -> void:
	# Listen only on this computer. Python sends JSON packets to this port.
	var error := _udp.bind(port, "127.0.0.1")
	if error != OK:
		push_error("Cannot bind UDP port %d: %s" % [port, error_string(error)])
		set_process(false)

func _process(delta: float) -> void:
	# Drain queued packets so the latest measurement becomes the target.
	# 读完积压消息，最终使用最新值，避免显示旧测量。
	# Drain queued messages so the newest measurement becomes the target.
	while _udp.get_available_packet_count() > 0:
		# 将收到的字节转为 UTF-8 文本，再把 JSON 解析为字典。
		# Decode received bytes as UTF-8, then parse JSON into a dictionary.
		var data = JSON.parse_string(_udp.get_packet().get_string_from_utf8())
		# JSON parsing returns null if the packet is not valid JSON.
		if not data is Dictionary:
			continue
		# The local Python sender defines the fields and their types.
		# 信任本机 Python 按约定发送字段；无效测量让颜色回到远端。
		# Trust the local Python sender's field contract; invalid tracking returns colors to the far state.
		var incoming_valid: bool = data["valid"]
		_last_packet_ms = Time.get_ticks_msec()
		if incoming_valid:
			_target = data["proximity"]
			_hold_color_until_ms = _last_packet_ms + 200 if data.get("mode") == "realsense" else 0
			# 两种距离分别保存，未提供的单位用 -1 表示。
			# Keep both units separate and use -1 for the unavailable measurement.
			var normalized = data.get("distance_norm")
			var meters = data.get("distance_m")
			distance_norm = float(normalized) if normalized != null else -1.0
			distance_m = float(meters) if meters != null else -1.0
		else:
			# Missing hands are invalid measurements, not zero distance.
			if data.get("mode") != "realsense":
				_hold_color_until_ms = 0
			distance_norm = -1.0
			distance_m = -1.0
		valid = incoming_valid
	# Also reset if Python stops without sending a final packet.
	# Python 异常退出也能由超时检测到，不会一直保持最后的近距离状态。
	# Timeout also handles a crashed sender instead of retaining its last proximity forever.
	if _last_packet_ms < 0 or Time.get_ticks_msec() - _last_packet_ms > timeout_seconds * 1000.0:
		valid = false
		_hold_color_until_ms = 0
		distance_norm = -1.0
		distance_m = -1.0
	# 短暂遮挡时只留住颜色，距离仍立即标为无效。
	# Brief occlusion holds the color while immediately marking the distance invalid.
	holding_color = not valid and Time.get_ticks_msec() < _hold_color_until_ms
	if not valid and not holding_color:
		_target = 0.0
	# Frame-rate-independent smoothing prevents abrupt color changes.
	# 指数平滑使用 delta，减少帧率变化和测量抖动对颜色的影响。
	# Exponential smoothing uses delta for consistent response across frame rates and less jitter.
	if not holding_color:
		proximity = lerpf(proximity, _target, 1.0 - exp(-smoothing_speed * delta))
	# Consumers receive the smoothed value every frame, even between packets.
	# 每帧广播平滑值；独立演示和颜色适配器可以订阅此信号。
	# Emit the smoothed value every frame; demo visuals and adapters can subscribe.
	distance_updated.emit(proximity, valid, distance_norm)

func _exit_tree() -> void:
	# Release the port when this node leaves the scene.
	_udp.close()
