shader_type canvas_item;
render_mode unshaded, blend_disabled;

uniform vec4 shadow_color : source_color = vec4(0.115, 0.115, 0.115, 1.0);
uniform vec4 haze_color : source_color = vec4(0.175, 0.175, 0.175, 1.0);
uniform vec2 haze_center = vec2(0.43, 0.34);
uniform float haze_variation : hint_range(0.0, 0.5) = 0.32;
uniform float grain_strength : hint_range(0.0, 0.08) = 0.04;

float hash_pixel(vec2 position) {
    return fract(52.9829189 * fract(dot(position, vec2(0.06711056, 0.00583715))));
}

float smooth_noise(vec2 position) {
    vec2 cell = floor(position);
    vec2 local = fract(position);
    vec2 weight = local * local * (3.0 - 2.0 * local);
    float lower = mix(hash_pixel(cell), hash_pixel(cell + vec2(1.0, 0.0)), weight.x);
    float upper = mix(hash_pixel(cell + vec2(0.0, 1.0)),
        hash_pixel(cell + vec2(1.0, 1.0)), weight.x);
    return mix(lower, upper, weight.y);
}

void fragment() {
    float aspect = SCREEN_PIXEL_SIZE.y / SCREEN_PIXEL_SIZE.x;
    vec2 offset = (UV - haze_center) * vec2(aspect, 1.0);
    float falloff = length(offset * vec2(0.9, 1.35));
    vec2 fog_uv = UV * vec2(aspect, 1.0);
    float clouds = 0.7 * smooth_noise(fog_uv * 4.0)
        + 0.3 * smooth_noise(fog_uv * 9.0 + vec2(11.0, 7.0));
    float haze = 1.0 - smoothstep(0.02, 1.12, falloff + (clouds - 0.5) * haze_variation);
    vec3 background = mix(shadow_color.rgb, haze_color.rgb, haze);
    float grain = hash_pixel(floor(FRAGCOORD.xy)) - 0.5;
    COLOR = vec4(background + grain * grain_strength * mix(0.65, 1.0, haze), 1.0);
}
