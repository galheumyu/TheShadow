shader_type spatial;
render_mode blend_add, depth_draw_never, cull_disabled, unshaded, shadows_disabled;

uniform sampler2D particle_tex : source_color, filter_linear;
uniform sampler2D hole_mask : source_color, filter_nearest, hint_default_white;
uniform vec2 wall_half_extents = vec2(6.0, 3.5);
// Distance drives staggered per-particle hues (CUSTOM.w = stable patch).
uniform float distance_proximity : hint_range(0.0, 1.0) = 0.0;
// Similarity controls brightness while retaining visibility at a low score.
uniform float match_score : hint_range(0.0, 1.0) = 0.0;
uniform float color_saturation : hint_range(0.0, 1.0) = 0.5;
uniform float color_spread : hint_range(0.0, 0.8) = 0.45;
uniform float emission_strength : hint_range(0.0, 8.0) = 1.45;
uniform float rim_emission_boost : hint_range(1.0, 4.0) = 1.45;
uniform float hole_keep_threshold : hint_range(0.0, 1.0) = 0.55;
// Hide wall within this many texels of the hole edge so a second ring cannot show.
uniform float wall_edge_hide_texels : hint_range(0.0, 8.0) = 0.0;

varying float hole_fade;
varying float is_rim_v;
varying vec3 local_particle_color;

vec3 hue_to_rgb(float hue) {
	vec3 channels = abs(fract(vec3(hue) + vec3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
	return mix(vec3(1.0), clamp(channels - 1.0, 0.0, 1.0), color_saturation);
}

void vertex() {
	vec3 pos = MODEL_MATRIX[3].xyz;
	// CUSTOM.y = rim role; CUSTOM.w = stable color patch (from main hand-color system).
	float patch = INSTANCE_CUSTOM.w;
	float begin = patch * color_spread;
	float finish = 1.0 - (1.0 - patch) * color_spread;
	float local_progress = smoothstep(begin, finish, distance_proximity);
	float hue = fract(mix(2.0 / 3.0, -1.0, local_progress));
	local_particle_color = hue_to_rgb(hue);

	vec2 mask_uv = pos.xy / wall_half_extents * 0.5 + vec2(0.5);
	float interior = 0.0;
	if (mask_uv.x >= 0.0 && mask_uv.x <= 1.0 && mask_uv.y >= 0.0 && mask_uv.y <= 1.0) {
		float hard = step(hole_keep_threshold, texture(hole_mask, mask_uv).r);
		ivec2 sz = textureSize(hole_mask, 0);
		vec2 texel = 1.0 / max(vec2(sz), vec2(1.0));
		float ring = 1.0;
		for (int oy = -1; oy <= 1; oy++) {
			for (int ox = -1; ox <= 1; ox++) {
				vec2 ou = mask_uv + vec2(float(ox), float(oy)) * texel * wall_edge_hide_texels * 0.5;
				ring *= step(hole_keep_threshold, texture(hole_mask, ou).r);
			}
		}
		interior = hard * ring;
	}
	float is_rim = max(step(0.5, INSTANCE_CUSTOM.y), step(0.5, COLOR.a));
	is_rim_v = is_rim;
	hole_fade = mix(interior, 1.0, is_rim);
}

void fragment() {
	vec4 tex = texture(particle_tex, UV);
	float alpha = tex.a * hole_fade;
	float score_brightness = mix(0.25, 2.0, match_score);
	vec3 col = local_particle_color * tex.rgb * score_brightness;
	float emit = mix(emission_strength, emission_strength * rim_emission_boost, is_rim_v);
	ALBEDO = col * alpha;
	ALPHA = max(alpha, 0.001);
	EMISSION = col * emit * alpha;
}
