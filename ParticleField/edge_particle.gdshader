shader_type spatial;
// Static rim dots on the hole silhouette, with a tiny along-edge shimmer.
render_mode blend_add, depth_draw_never, cull_disabled, unshaded, shadows_disabled;

uniform sampler2D particle_tex : source_color, filter_linear;
uniform float distance_proximity : hint_range(0.0, 1.0) = 0.0;
uniform float match_score : hint_range(0.0, 1.0) = 0.0;
uniform float color_saturation : hint_range(0.0, 1.0) = 0.5;
uniform float color_spread : hint_range(0.0, 0.8) = 0.45;
uniform float emission_strength : hint_range(0.0, 8.0) = 1.9;
uniform float flow_amplitude : hint_range(0.0, 0.08) = 0.015;
uniform float flow_speed : hint_range(0.0, 4.0) = 1.2;

varying vec3 local_particle_color;

vec3 hue_to_rgb(float hue) {
	vec3 channels = abs(fract(vec3(hue) + vec3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
	return mix(vec3(1.0), clamp(channels - 1.0, 0.0, 1.0), color_saturation);
}

void vertex() {
	float patch = INSTANCE_CUSTOM.r;
	vec2 tangent = INSTANCE_CUSTOM.gb;
	float phase = INSTANCE_CUSTOM.a;
	float begin = patch * color_spread;
	float finish = 1.0 - (1.0 - patch) * color_spread;
	float local_progress = smoothstep(begin, finish, distance_proximity);
	float hue = fract(mix(2.0 / 3.0, -1.0, local_progress));
	local_particle_color = hue_to_rgb(hue);

	// Basis is identity, so world tangent == local XY. Gentle crawl along the edge only.
	float along = sin(TIME * flow_speed + phase * 6.2831853) * flow_amplitude;
	VERTEX.xy += tangent * along;
}

void fragment() {
	vec4 tex = texture(particle_tex, UV);
	float score_brightness = mix(0.35, 2.0, match_score);
	vec3 col = local_particle_color * tex.rgb * score_brightness;
	float alpha = tex.a;
	ALBEDO = col * alpha;
	ALPHA = max(alpha, 0.001);
	EMISSION = col * emission_strength * alpha;
}
