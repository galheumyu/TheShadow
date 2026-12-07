shader_type particles;
// Custom process already integrates VELOCITY into TRANSFORM; without this Godot
// also applies VELOCITY before process() (~2x speed, looks like a center suck).
render_mode disable_velocity;

// Single stable rim (return-only when lost — no per-frame binary snap flash).
// Wall: curl in body; hole entry → silent wall respawn (no eject); near-edge draw-hidden.
// Soft masks are binarized in GDScript. match_score is color-only.

uniform sampler2D hole_mask : filter_nearest, repeat_disable;
uniform sampler2D shadow_mask : filter_linear, repeat_disable, hint_default_transparent;
// 1×N texture of edge UVs (RG). Rim particles spawn uniformly along this contour.
uniform sampler2D rim_contour : filter_nearest, repeat_disable, hint_default_black;
uniform int rim_contour_count = 0;
// Light stir of outer wall only.
uniform float shadow_pull_strength : hint_range(0.0, 80.0) = 4.0;
uniform float shadow_band : hint_range(0.005, 0.1) = 0.03;
uniform float shadow_guard_lo : hint_range(0.0, 1.0) = 0.85;
uniform float shadow_guard_hi : hint_range(0.0, 1.0) = 0.98;
uniform vec2 wall_half_extents = vec2(6.0, 3.5);
uniform vec3 particle_tint = vec3(0.35, 0.65, 1.0);

uniform float base_speed_min : hint_range(0.0, 2.0) = 0.12;
uniform float base_speed_max : hint_range(0.0, 2.0) = 0.35;
uniform float turb_strength : hint_range(0.0, 5.0) = 0.32;
uniform float turb_scale : hint_range(0.1, 8.0) = 1.35;
uniform float turb_time_scale : hint_range(0.0, 2.0) = 0.2;
uniform float flow_blend : hint_range(0.0, 10.0) = 1.0;

uniform float hole_keep_threshold : hint_range(0.0, 1.0) = 0.55;
// Kept for compatibility; force pile-up disabled (0). Edge wall is draw-hidden instead.
uniform float wall_edge_clearance : hint_range(0.0, 40.0) = 0.0;
uniform float wall_edge_start : hint_range(0.0, 20.0) = 0.6;
uniform float wall_edge_end : hint_range(0.0, 40.0) = 5.0;

uniform float rim_birth_chance : hint_range(0.0, 1.0) = 0.42;
uniform float rim_project : hint_range(0.0, 4.0) = 0.9;
uniform float rim_spring : hint_range(0.0, 40.0) = 2.0;
uniform float rim_fv_strength : hint_range(0.0, 20.0) = 1.2;
uniform float rim_tangent_speed : hint_range(0.0, 2.0) = 0.018;
uniform float rim_damping : hint_range(0.0, 8.0) = 3.5;
uniform float rim_snap_step : hint_range(0.0, 0.5) = 0.06;
// Birth-only slight wall bias. Process uses keep_rim_on_edge instead of per-frame snap.
uniform float rim_wall_bias : hint_range(0.0, 0.3) = 0.02;
// Step size when rim is lost into hole or deep wall (no full snap_to_edge = no flash).
uniform float rim_return_step : hint_range(0.0, 0.3) = 0.05;

uniform float damping : hint_range(0.0, 5.0) = 0.3;
uniform float max_speed : hint_range(0.1, 5.0) = 0.85;
uniform float scale_min : hint_range(0.05, 2.0) = 0.4;
uniform float scale_max : hint_range(0.05, 2.0) = 1.0;

float next_rand(inout uint seed) {
	seed = seed * 1103515245u + 12345u;
	return float(seed >> 16u) / 65535.0;
}

// Pass INDEX explicitly from start/process; do not access stage built-ins here.
// Keep color timing tied to particle identity, independent of position and TIME.
// INDEX also stays fixed after respawn, preventing periodic color jumps.
// Preserve scale in CUSTOM.x; stable color patch lives in CUSTOM.w (rim role uses CUSTOM.y).
float stable_color_offset(uint particle_index) {
	uint seed = particle_index * 747796405u + 2891336453u;
	return next_rand(seed);
}

float mask_at(vec2 uv) {
	if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
		return 0.0;
	}
	// Hard sample (mask should already be binary from GDScript).
	return step(hole_keep_threshold, texture(hole_mask, uv).r);
}

vec2 world_to_uv(vec2 pos) {
	return pos / wall_half_extents * 0.5 + vec2(0.5);
}

vec2 uv_to_world(vec2 uv) {
	return (uv * 2.0 - vec2(1.0)) * wall_half_extents;
}

vec2 contour_uv(int i) {
	int n = max(rim_contour_count, 1);
	int idx = i % n;
	if (idx < 0) {
		idx += n;
	}
	float u = (float(idx) + 0.5) / float(n);
	return texture(rim_contour, vec2(u, 0.5)).rg;
}

vec2 contour_tangent(int i) {
	vec2 a = uv_to_world(contour_uv(i));
	vec2 b = uv_to_world(contour_uv(i + 1));
	vec2 tt = b - a;
	if (length(tt) > 1e-5) {
		return normalize(tt);
	}
	return vec2(1.0, 0.0);
}

float shadow_at(vec2 uv) {
	if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
		return 0.0;
	}
	return texture(shadow_mask, vec2(uv.x, 1.0 - uv.y)).a;
}

vec2 mask_gradient(vec2 uv) {
	ivec2 sz = textureSize(hole_mask, 0);
	vec2 texel = 1.0 / max(vec2(sz), vec2(1.0));
	float dx = mask_at(uv + vec2(texel.x, 0.0)) - mask_at(uv - vec2(texel.x, 0.0));
	float dy = mask_at(uv + vec2(0.0, texel.y)) - mask_at(uv - vec2(0.0, texel.y));
	return vec2(dx, dy) / (2.0 * texel);
}

// apply_bias: 1 at birth only. Per-frame bias + spring was the fast radial flash.
vec2 snap_to_edge(vec2 pos, float apply_bias) {
	vec2 uv = world_to_uv(pos);
	float m = mask_at(uv);
	vec2 grad = mask_gradient(uv);
	float g = length(grad);
	vec2 n = g > 1e-4 ? grad / g : (length(pos) > 1e-4 ? normalize(pos) : vec2(1.0, 0.0));
	vec2 t = vec2(-n.y, n.x);
	vec2 g1 = mask_gradient(world_to_uv(pos + t * 0.07));
	vec2 g2 = mask_gradient(world_to_uv(pos - t * 0.07));
	float l1 = length(g1);
	float l2 = length(g2);
	vec2 n1 = l1 > 1e-4 ? g1 / l1 : n;
	vec2 n2 = l2 > 1e-4 ? g2 / l2 : n;
	float corner = 1.0 - clamp(dot(n1, n2), 0.0, 1.0);
	float step_len = clamp((hole_keep_threshold - m) * rim_project * 0.35, -rim_snap_step, rim_snap_step);
	step_len *= mix(1.0, 0.22, corner);
	pos += n * step_len;
	if (apply_bias > 0.5) {
		pos += n * rim_wall_bias * mix(1.0, 0.35, corner);
	}
	return pos;
}

// True when neighborhood contains both hole and wall (particle sits on the silhouette).
float on_hole_edge(vec2 uv) {
	ivec2 sz = textureSize(hole_mask, 0);
	vec2 texel = 1.0 / max(vec2(sz), vec2(1.0));
	float mn = 1.0;
	float mx = 0.0;
	for (int oy = -1; oy <= 1; oy++) {
		for (int ox = -1; ox <= 1; ox++) {
			float v = mask_at(uv + vec2(float(ox), float(oy)) * texel);
			mn = min(mn, v);
			mx = max(mx, v);
		}
	}
	return (1.0 - step(0.5, mn)) * step(0.5, mx);
}

// Place a rim on the wall side of the silhouette along a ray (binary search).
// No walking across the field — avoids the old "suck toward center" look.
vec2 reseat_rim_from_ray(vec2 pos) {
	vec2 base_dir = length(pos) > 1e-4 ? normalize(pos) : vec2(1.0, 0.0);
	float r_out = length(wall_half_extents) * 0.98;

	for (int attempt = 0; attempt < 4; attempt++) {
		float rot = float(attempt) * 0.78539816339; // 45°
		float c = cos(rot);
		float s = sin(rot);
		vec2 dir2 = vec2(base_dir.x * c - base_dir.y * s, base_dir.x * s + base_dir.y * c);

		// Skip rays that never cross the hole (e.g. moon gaps).
		bool hit_hole = false;
		for (int k = 0; k < 8; k++) {
			float r = r_out * (1.0 - float(k) / 7.0);
			if (mask_at(world_to_uv(dir2 * r)) < hole_keep_threshold) {
				hit_hole = true;
				break;
			}
		}
		if (!hit_hole) {
			continue;
		}

		// r_lo in hole, r_hi on wall; converge to the wall-side boundary.
		float r_lo = 0.0;
		float r_hi = r_out;
		for (int i = 0; i < 16; i++) {
			float r_mid = 0.5 * (r_lo + r_hi);
			if (mask_at(world_to_uv(dir2 * r_mid)) >= hole_keep_threshold) {
				r_hi = r_mid;
			} else {
				r_lo = r_mid;
			}
		}

		vec2 p = dir2 * r_hi;
		// Sit on the wall side of the contour so on_hole_edge stays true.
		p = snap_to_edge(p, 1.0);
		p = snap_to_edge(p, 0.0);
		vec2 uv = world_to_uv(p);
		if (on_hole_edge(uv) > 0.5 && mask_at(uv) >= hole_keep_threshold) {
			return p;
		}
		vec2 g = mask_gradient(uv);
		if (length(g) > 1e-4) {
			p += normalize(g) * rim_wall_bias;
		}
		return p;
	}

	// Last resort: snap inward from outside along the original direction.
	vec2 p = base_dir * r_out;
	for (int s2 = 0; s2 < 8; s2++) {
		p = snap_to_edge(p, 0.0);
	}
	return snap_to_edge(p, 1.0);
}

// Prefer contour table (uniform along silhouette). Radial ray is fallback only.
vec2 reseat_rim(vec2 pos, uint particle_index) {
	if (rim_contour_count >= 2) {
		uint seed = particle_index * 747796405u + 2891336453u + uint(TIME * 97.0);
		int i = int(next_rand(seed) * float(rim_contour_count));
		vec2 p = uv_to_world(contour_uv(i));
		p = snap_to_edge(p, 1.0);
		p = snap_to_edge(p, 0.0);
		return p;
	}
	return reseat_rim_from_ray(pos);
}

vec2 keep_rim_on_edge(vec2 pos, uint particle_index) {
	vec2 uv0 = world_to_uv(pos);
	float m0 = mask_at(uv0);
	float on0 = on_hole_edge(uv0);
	if (on0 > 0.5 && m0 >= hole_keep_threshold) {
		return pos;
	}

	vec2 grad0 = mask_gradient(uv0);
	float g0 = length(grad0);
	// Far from the contour: one-shot reseat onto the edge (no field walk).
	if (g0 <= 1e-3) {
		return reseat_rim(pos, particle_index);
	}

	// Near the contour: tiny return steps only.
	for (int i = 0; i < 4; i++) {
		vec2 uv = world_to_uv(pos);
		float m = mask_at(uv);
		float on_edge = on_hole_edge(uv);
		if (on_edge > 0.5 && m >= hole_keep_threshold) {
			return pos;
		}
		vec2 radial = length(pos) > 1e-4 ? normalize(pos) : vec2(1.0, 0.0);
		vec2 grad = mask_gradient(uv);
		float g = length(grad);
		vec2 n = g > 1e-4 ? grad / g : radial;
		if (m < hole_keep_threshold) {
			pos += n * rim_return_step;
		} else {
			pos -= n * rim_return_step;
		}
	}

	// Still not seated after local steps — snap once instead of walking farther.
	vec2 uv1 = world_to_uv(pos);
	if (!(on_hole_edge(uv1) > 0.5 && mask_at(uv1) >= hole_keep_threshold)) {
		return reseat_rim(pos, particle_index);
	}
	return pos;
}

float stream_psi(vec2 p, float t, float s) {
	float a = sin(p.x * s * 0.7 + t * 0.85) * cos(p.y * s * 0.65 - t * 0.65);
	float b = 0.5 * sin(p.x * s * 1.35 - t * 0.95) * cos(p.y * s * 1.25 + t * 0.5);
	float c = 0.25 * sin(p.x * s * 2.1 + t * 0.4) * cos(p.y * s * 1.9 - t * 0.7);
	return a + b + c;
}

vec2 curl_flow(vec2 p, float t) {
	float e = 0.1;
	float s0 = turb_scale * 0.55;
	float s1 = turb_scale;
	float ddx = (
		(stream_psi(p + vec2(e, 0.0), t, s0) - stream_psi(p - vec2(e, 0.0), t, s0)) * 0.55
		+ (stream_psi(p + vec2(e, 0.0), t, s1) - stream_psi(p - vec2(e, 0.0), t, s1)) * 0.45
	) / (2.0 * e);
	float ddy = (
		(stream_psi(p + vec2(0.0, e), t, s0) - stream_psi(p - vec2(0.0, e), t, s0)) * 0.55
		+ (stream_psi(p + vec2(0.0, e), t, s1) - stream_psi(p - vec2(0.0, e), t, s1)) * 0.45
	) / (2.0 * e);
	return vec2(ddy, -ddx) * turb_strength;
}

// Place a wall-body particle in deep wall with normal crawl speed (birth + silent hole respawn).
void place_wall_body(inout uint seed, out vec3 out_pos, out vec3 out_vel) {
	bool found = false;
	ivec2 sz = textureSize(hole_mask, 0);
	vec2 texel = 1.0 / max(vec2(sz), vec2(1.0));
	out_pos = vec3(0.0);
	for (int i = 0; i < 32; i++) {
		out_pos.x = (next_rand(seed) * 2.0 - 1.0) * wall_half_extents.x;
		out_pos.y = (next_rand(seed) * 2.0 - 1.0) * wall_half_extents.y;
		out_pos.z = 0.0;
		vec2 u = world_to_uv(out_pos.xy);
		float here = mask_at(u);
		float ring = mask_at(u + vec2(texel.x, 0.0))
			* mask_at(u - vec2(texel.x, 0.0))
			* mask_at(u + vec2(0.0, texel.y))
			* mask_at(u - vec2(0.0, texel.y));
		if (here > 0.5 && ring > 0.5) {
			found = true;
			break;
		}
	}
	if (!found) {
		float ang = next_rand(seed) * TAU;
		float rad = min(wall_half_extents.x, wall_half_extents.y) * 0.88;
		out_pos = vec3(cos(ang) * rad, sin(ang) * rad, 0.0);
	}
	float speed = mix(base_speed_min, base_speed_max, next_rand(seed));
	float ang0 = next_rand(seed) * TAU;
	out_vel = vec3(cos(ang0) * speed, sin(ang0) * speed, 0.0);
}

void make_birth(
	uint seed_in,
	uint index_in,
	out vec3 out_pos,
	out vec3 out_vel,
	out float out_scale,
	out float out_role,
	out float out_dir,
	out vec4 out_color
) {
	uint seed = seed_in;
	out_pos = vec3(0.0);
	out_role = 0.0;
	out_dir = 0.0;

	if (next_rand(seed) < rim_birth_chance) {
		out_role = 1.0;
		out_dir = next_rand(seed) < 0.5 ? 1.0 : -1.0;
		vec2 p;
		vec2 tt;
		if (rim_contour_count >= 2) {
			// Uniform along baked silhouette — works for concave / multi-piece masks.
			int i = int(fract((float(index_in) + 0.5) * 0.6180339887) * float(rim_contour_count));
			p = uv_to_world(contour_uv(i));
			p = snap_to_edge(p, 1.0);
			vec2 g0 = mask_gradient(world_to_uv(p));
			float glen = length(g0);
			tt = glen > 1e-4 ? normalize(vec2(-g0.y, g0.x)) : contour_tangent(i);
			p += tt * (fract(float(index_in) * 0.3819660112) - 0.5) * 0.03;
		} else {
			float ang = fract((float(index_in) + 0.5) * 0.6180339887) * TAU;
			vec2 dir2 = vec2(cos(ang), sin(ang));
			p = reseat_rim_from_ray(dir2 * length(wall_half_extents) * 0.98);
			vec2 g0 = mask_gradient(world_to_uv(p));
			float glen = length(g0);
			tt = glen > 1e-4 ? normalize(vec2(-g0.y, g0.x)) : vec2(1.0, 0.0);
			p += tt * (fract(float(index_in) * 0.3819660112) - 0.5) * 0.08;
		}
		p = keep_rim_on_edge(p, index_in);
		out_pos = vec3(p.x, p.y, 0.0);
		out_vel = vec3(tt * rim_tangent_speed * out_dir, 0.0);
	} else {
		// Wall births only in interior wall (all neighbors wall) — leave the edge to rim.
		place_wall_body(seed, out_pos, out_vel);
	}

	out_scale = mix(scale_min, scale_max, next_rand(seed));
	// Alpha carries role for the draw shader (INSTANCE_CUSTOM alone is unreliable).
	out_color = vec4(particle_tint, out_role);
}

void start() {
	vec3 pos;
	vec3 vel;
	float sc;
	float role;
	float dir;
	vec4 col;
	make_birth(uint(INDEX) * 747796405u + RANDOM_SEED + 2891336453u, uint(INDEX), pos, vel, sc, role, dir, col);

	VELOCITY = vel;
	// x=scale, y=rim role, z=rim dir, w=stable color patch (hand/match hue system).
	CUSTOM = vec4(sc, role, dir, stable_color_offset(uint(INDEX)));
	TRANSFORM = mat4(
		vec4(sc, 0.0, 0.0, 0.0),
		vec4(0.0, sc, 0.0, 0.0),
		vec4(0.0, 0.0, sc, 0.0),
		vec4(pos, 1.0)
	);
	COLOR = col;
}

void process() {
	if (RESTART) {
		vec3 pos;
		vec3 vel;
		float sc;
		float role;
		float dir;
		vec4 col;
		make_birth(
			uint(INDEX) * 747796405u + RANDOM_SEED + 2891336453u + uint(TIME * 1000.0),
			uint(INDEX),
			pos, vel, sc, role, dir, col
		);
		VELOCITY = vel;
		CUSTOM = vec4(sc, role, dir, stable_color_offset(uint(INDEX)));
		TRANSFORM = mat4(
			vec4(sc, 0.0, 0.0, 0.0),
			vec4(0.0, sc, 0.0, 0.0),
			vec4(0.0, 0.0, sc, 0.0),
			vec4(pos, 1.0)
		);
		COLOR = col;
	} else {
		float sc = CUSTOM.x;
		float role = CUSTOM.y;
		float dir = CUSTOM.z;
		float color_off = CUSTOM.w;
		bool is_rim = role > 0.5;
		vec3 pos = TRANSFORM[3].xyz;
		vec2 vel = VELOCITY.xy;

		vec2 uv = world_to_uv(pos.xy);
		float m = mask_at(uv);
		vec2 grad = mask_gradient(uv);
		float g = length(grad);
		vec2 n = g > 1e-4 ? grad / g : (length(pos.xy) > 1e-4 ? normalize(pos.xy) : vec2(1.0, 0.0));
		vec2 t = vec2(-n.y, n.x);

		if (is_rim) {
			if (abs(dir) < 0.5) {
				dir = 1.0;
			}
			// Keep a visible silhouette ring: tangent crawl + return-only when lost (no per-frame snap).
			float on_edge = on_hole_edge(uv);
			vec2 g1c = mask_gradient(world_to_uv(pos.xy + t * 0.07));
			vec2 g2c = mask_gradient(world_to_uv(pos.xy - t * 0.07));
			float l1c = length(g1c);
			float l2c = length(g2c);
			vec2 n1c = l1c > 1e-4 ? g1c / l1c : n;
			vec2 n2c = l2c > 1e-4 ? g2c / l2c : n;
			float corner = 1.0 - clamp(dot(n1c, n2c), 0.0, 1.0);

			vel -= n * dot(vel, n);
			if (m < hole_keep_threshold) {
				vel += n * (hole_keep_threshold - m) * rim_spring * (1.0 - 0.75 * corner) * DELTA;
			}
			// Only crawl when seated on the edge; otherwise keep_rim_on_edge will re-seat.
			float crawl = on_edge;
			vel += (t * rim_tangent_speed * dir * crawl - vel) * rim_fv_strength * DELTA;
			vel *= exp(-rim_damping * (1.0 + corner) * DELTA);

			float rim_max = max_speed * 0.12;
			float spd = length(vel);
			if (spd > rim_max && spd > 1e-5) {
				vel *= rim_max / spd;
			}

			pos.xy += vel * DELTA;
			pos.xy = keep_rim_on_edge(pos.xy, uint(INDEX));
			pos.z = 0.0;

			vec2 uv2 = world_to_uv(pos.xy);
			vec2 grad2 = mask_gradient(uv2);
			float g2 = length(grad2);
			vec2 n2 = g2 > 1e-4 ? grad2 / g2 : n;
			vec2 t2 = vec2(-n2.y, n2.x);
			float on2 = on_hole_edge(uv2);
			vel = t2 * rim_tangent_speed * dir * on2;
			vel -= n2 * dot(vel, n2);
		} else if (m < hole_keep_threshold) {
			// Inside hole: silent respawn onto deep wall (draw already hides hole; no eject streak).
			uint seed = uint(INDEX) * 747796405u + RANDOM_SEED + 2891336453u + uint(TIME * 1000.0) + 17u;
			vec3 new_pos;
			vec3 new_vel;
			place_wall_body(seed, new_pos, new_vel);
			pos = new_pos;
			vel = new_vel.xy;
		} else {
			// Wall body: curl in place. No clearance pile-up. No suck to dilated shadow ring.
			float edge_w = smoothstep(wall_edge_start, wall_edge_end, g);
			float in_wall = step(hole_keep_threshold, m);
			float far_field = (1.0 - edge_w) * in_wall;
			vec2 radial = length(pos.xy) > 1e-4 ? normalize(pos.xy) : vec2(1.0, 0.0);

			// Deep interior only (neighbors wall) — blocks shadow attractor near the hole apron.
			ivec2 sz = textureSize(hole_mask, 0);
			vec2 texel = 1.0 / max(vec2(sz), vec2(1.0));
			float deep = mask_at(uv)
				* mask_at(uv + vec2(texel.x * 2.0, 0.0))
				* mask_at(uv - vec2(texel.x * 2.0, 0.0))
				* mask_at(uv + vec2(0.0, texel.y * 2.0))
				* mask_at(uv - vec2(0.0, texel.y * 2.0));

			vec2 flow = curl_flow(pos.xy, TIME * turb_time_scale);
			flow -= radial * min(dot(flow, radial), 0.0);
			float blend = 1.0 - exp(-flow_blend * DELTA);
			vel = mix(vel, flow, blend * far_field);

			vel += n * wall_edge_clearance * edge_w * DELTA;

			vel -= n * min(dot(vel, n), 0.0);
			vel -= radial * min(dot(vel, radial), 0.0);

			// Shadow: light stir of deep outer wall only. Attracting to the 0.5 shadow isolevel
			// around a hole-filling body was the "fly to center" look — disable near the hole.
			float shadow_guard = smoothstep(shadow_guard_lo, shadow_guard_hi, m) * far_field * deep;
			vec2 s_diff = vec2(
				shadow_at(uv + vec2(shadow_band, 0.0)) - shadow_at(uv - vec2(shadow_band, 0.0)),
				shadow_at(uv + vec2(0.0, shadow_band)) - shadow_at(uv - vec2(0.0, shadow_band))
			);
			float s_mag = length(s_diff);
			if (s_mag > 1e-4 && shadow_guard > 1e-4) {
				// Stir along the shadow gradient, but do NOT attract onto the isolevel
				// (drop the (0.5 - s_here) term that pulled particles onto the outline).
				vec2 s_force = (s_diff / s_mag) * shadow_pull_strength * 0.25 * shadow_guard;
				s_force -= n * min(dot(s_force, n), 0.0);
				s_force -= radial * min(dot(s_force, radial), 0.0);
				vel += s_force * DELTA;
			}

			vel *= exp(-damping * DELTA);

			float spd = length(vel);
			if (spd > max_speed && spd > 1e-5) {
				vel *= max_speed / spd;
			}

			pos.xy += vel * DELTA;
			pos.z = 0.0;

			// Stepped into the hole this frame → silent respawn (same as above).
			if (mask_at(world_to_uv(pos.xy)) < hole_keep_threshold) {
				uint seed = uint(INDEX) * 747796405u + RANDOM_SEED + 2891336453u + uint(TIME * 1000.0) + 31u;
				vec3 new_pos;
				vec3 new_vel;
				place_wall_body(seed, new_pos, new_vel);
				pos = new_pos;
				vel = new_vel.xy;
			}
		}

		// Soft inward bounce — hard clamp was piling a bright rectangular "outer rim".
		// Keep near zero so wall dust reaches the viewport edge (large margin left a blank frame).
		float margin = 0.02;
		vec2 lim = wall_half_extents - vec2(margin);
		if (abs(pos.x) > lim.x) {
			pos.x = clamp(pos.x, -lim.x, lim.x);
			vel.x = -vel.x * 0.35;
		}
		if (abs(pos.y) > lim.y) {
			pos.y = clamp(pos.y, -lim.y, lim.y);
			vel.y = -vel.y * 0.35;
		}

		VELOCITY = vec3(vel, 0.0);
		CUSTOM = vec4(sc, role, dir, color_off);
		TRANSFORM = mat4(
			vec4(sc, 0.0, 0.0, 0.0),
			vec4(0.0, sc, 0.0, 0.0),
			vec4(0.0, 0.0, sc, 0.0),
			vec4(pos, 1.0)
		);
		COLOR = vec4(particle_tint, role);
	}
}
