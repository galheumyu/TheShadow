shader_type spatial;
// Continuous hole silhouette, lit like particle_dust (same hue / score / additive glow).
render_mode blend_add, depth_draw_never, cull_disabled, unshaded, shadows_disabled;

uniform sampler2D hole_mask : filter_nearest, repeat_disable, hint_default_white;
uniform float hole_keep_threshold : hint_range(0.0, 1.0) = 0.55;
uniform float outline_texels : hint_range(0.5, 4.0) = 2.0;
uniform float distance_proximity : hint_range(0.0, 1.0) = 0.0;
uniform float match_score : hint_range(0.0, 1.0) = 0.0;
uniform float color_saturation : hint_range(0.0, 1.0) = 0.5;
uniform float color_spread : hint_range(0.0, 0.8) = 0.45;
uniform float emission_strength : hint_range(0.0, 8.0) = 1.45;
uniform float rim_emission_boost : hint_range(1.0, 4.0) = 1.45;

varying vec3 local_particle_color;

vec3 hue_to_rgb(float hue) {
	vec3 channels = abs(fract(vec3(hue) + vec3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
	return mix(vec3(1.0), clamp(channels - 1.0, 0.0, 1.0), color_saturation);
}

float mask_at(vec2 uv) {
	if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
		return 0.0;
	}
	return step(hole_keep_threshold, texture(hole_mask, uv).r);
}

void vertex() {
	// Stable patch from UV so the stroke shifts hue like neighboring wall particles.
	float patch = fract(UV.x * 12.9898 + UV.y * 78.233);
	float begin = patch * color_spread;
	float finish = 1.0 - (1.0 - patch) * color_spread;
	float local_progress = smoothstep(begin, finish, distance_proximity);
	float hue = fract(mix(2.0 / 3.0, -1.0, local_progress));
	local_particle_color = hue_to_rgb(hue);
}

void fragment() {
	// QuadMesh UV.y is top-down; particle wall UVs grow with world +Y.
	vec2 uv = vec2(UV.x, 1.0 - UV.y);
	ivec2 sz = textureSize(hole_mask, 0);
	vec2 texel = 1.0 / max(vec2(sz), vec2(1.0));
	float here = mask_at(uv);

	// Paint only on the wall side so the hole stays empty.
	if (here < 0.5) {
		discard;
	}

	float nearest_hole = outline_texels + 1.0;
	int radius = int(ceil(outline_texels));
	for (int oy = -radius; oy <= radius; oy++) {
		for (int ox = -radius; ox <= radius; ox++) {
			float dist = length(vec2(float(ox), float(oy)));
			if (dist > outline_texels + 0.01 || dist < 0.001) {
				continue;
			}
			if (mask_at(uv + vec2(float(ox), float(oy)) * texel) < 0.5) {
				nearest_hole = min(nearest_hole, dist);
			}
		}
	}

	if (nearest_hole > outline_texels) {
		discard;
	}

	// Soft core like particle_tex: bright near the cut, gentle falloff into the wall.
	float t = clamp(nearest_hole / max(outline_texels, 0.001), 0.0, 1.0);
	float alpha = pow(1.0 - t, 1.35);
	alpha = smoothstep(0.05, 0.92, alpha);

	float score_brightness = mix(0.25, 2.0, match_score);
	vec3 col = local_particle_color * score_brightness;
	float emit = emission_strength * rim_emission_boost;
	ALBEDO = col * alpha;
	ALPHA = max(alpha, 0.001);
	EMISSION = col * emit * alpha;
}
