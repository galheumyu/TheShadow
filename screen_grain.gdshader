shader_type canvas_item;
render_mode unshaded, blend_disabled;

uniform sampler2D screen_texture : hint_screen_texture, repeat_disable, filter_nearest;
uniform float strength : hint_range(0.0, 0.2) = 0.085;
uniform float grain_size : hint_range(1.0, 5.0) = 2.0;
uniform float refresh_rate : hint_range(0.0, 30.0) = 8.0;

float grain(vec2 seed) {
	vec3 q = fract(vec3(seed.xyx) * 0.1031);
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

void fragment() {
	vec3 scene = texture(screen_texture, SCREEN_UV).rgb;
	vec2 cell = floor(SCREEN_UV / (SCREEN_PIXEL_SIZE * grain_size));
	float tick = floor(TIME * refresh_rate);
	vec2 seed = cell + vec2(tick * 17.0, tick * 31.0);
	vec3 noise = vec3(grain(seed), grain(seed + vec2(19.0, 47.0)),
		grain(seed + vec2(73.0, 11.0))) - 0.5;
	COLOR = vec4(clamp(scene + noise * strength, 0.0, 1.0), 1.0);
}
