shader_type spatial;
render_mode blend_add, depth_draw_never, cull_disabled, unshaded, shadows_disabled;

uniform sampler2D particle_tex : source_color, filter_linear;
uniform sampler2D hole_mask : source_color, filter_nearest, hint_default_white;
uniform vec2 wall_half_extents = vec2(6.0, 3.5);
uniform vec3 particle_tint = vec3(0.35, 0.65, 1.0);
uniform float emission_strength : hint_range(0.0, 8.0) = 1.45;
uniform float rim_emission_boost : hint_range(1.0, 4.0) = 1.2;
uniform float hole_keep_threshold : hint_range(0.0, 1.0) = 0.55;
// Hide wall within this many texels of the hole edge so a second ring cannot show.
uniform float wall_edge_hide_texels : hint_range(1.0, 8.0) = 3.0;

varying float hole_fade;
varying float is_rim_v;

void vertex() {
	vec3 pos = MODEL_MATRIX[3].xyz;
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
	// Role from CUSTOM and COLOR.a (motion writes role into both).
	float is_rim = max(step(0.5, INSTANCE_CUSTOM.y), step(0.5, COLOR.a));
	is_rim_v = is_rim;
	hole_fade = mix(interior, 1.0, is_rim);
}

void fragment() {
	vec4 tex = texture(particle_tex, UV);
	float alpha = tex.a * hole_fade;
	vec3 col = particle_tint * tex.rgb;
	float emit = mix(emission_strength, emission_strength * rim_emission_boost, is_rim_v);
	ALBEDO = col * alpha;
	ALPHA = max(alpha, 0.001);
	EMISSION = col * emit * alpha;
}
