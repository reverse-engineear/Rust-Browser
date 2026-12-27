#version 320 es
precision highp float;

#include <flutter/runtime_effect.glsl>

// Canvas GPU fragment shader used by GpuCanvasBackend when Flutter's shader
// asset pipeline is available. Modes are selected through u_geom1.w:
//   0 = linear gradient (4 stop slots)
//   1 = radial gradient (4 stop slots)
//   2 = textured quad
//   3 = textured quad + image filters + tint blend
uniform vec4 u_rect;    // local x, y, width, height
uniform vec4 u_geom0;   // gradient x0, y0, x1, y1 (relative to u_rect origin)
uniform vec4 u_geom1;   // radial r0, r1, opacity, mode
uniform vec4 u_stops;   // stop offsets s0..s3
uniform vec4 u_c0;
uniform vec4 u_c1;
uniform vec4 u_c2;
uniform vec4 u_c3;
uniform vec4 u_tint;    // straight RGBA mix/blend color
uniform vec4 u_filter;  // brightness, contrast, saturation, opacity
uniform vec4 u_tex;     // texel width, texel height, blur radius, blend mode
uniform sampler2D u_texture;

out vec4 fragColor;

vec4 sample_stops(float t) {
  t = clamp(t, 0.0, 1.0);
  if (t <= u_stops.x) {
    return u_c0;
  }
  if (t <= u_stops.y) {
    float w = clamp((t - u_stops.x) / max(u_stops.y - u_stops.x, 0.0001), 0.0, 1.0);
    return mix(u_c0, u_c1, w);
  }
  if (t <= u_stops.z) {
    float w = clamp((t - u_stops.y) / max(u_stops.z - u_stops.y, 0.0001), 0.0, 1.0);
    return mix(u_c1, u_c2, w);
  }
  float w = clamp((t - u_stops.z) / max(u_stops.w - u_stops.z, 0.0001), 0.0, 1.0);
  return mix(u_c2, u_c3, w);
}

vec4 grad_color_samples(float t) {
  return sample_stops(t);
}

vec4 sample_texture_approx(vec2 uv) {
  vec4 center = texture(u_texture, uv);
  float blur = u_tex.z;
  if (blur <= 0.001) {
    return center;
  }
  vec2 texel = u_tex.xy * blur;
  vec4 sum = center * 4.0;
  sum += texture(u_texture, uv + vec2(texel.x, 0.0));
  sum += texture(u_texture, uv - vec2(texel.x, 0.0));
  sum += texture(u_texture, uv + vec2(0.0, texel.y));
  sum += texture(u_texture, uv - vec2(0.0, texel.y));
  sum += texture(u_texture, uv + texel);
  sum += texture(u_texture, uv - texel);
  sum += texture(u_texture, uv + vec2(texel.x, -texel.y));
  sum += texture(u_texture, uv + vec2(-texel.x, texel.y));
  return sum / 12.0;
}

vec3 blend_channels(vec3 base, vec3 top, float mode) {
  if (mode < 0.5) {
    return top;
  } else if (mode < 1.5) {
    return base * top;
  } else if (mode < 2.5) {
    return base + top - base * top;
  } else if (mode < 3.5) {
    return mix(2.0 * base * top,
               1.0 - 2.0 * (1.0 - base) * (1.0 - top), step(0.5, base));
  } else if (mode < 4.5) {
    return min(vec3(1.0), base + top);
  } else if (mode < 5.5) {
    return abs(base - top);
  }
  return top;
}

void main() {
  vec2 frag = FlutterFragCoord().xy;
  vec2 local = frag - u_rect.xy;
#ifdef IMPELLER_TARGET_OPENGLES
  local.y = u_rect.w - local.y;
#endif
  vec2 uv = local / max(u_rect.zw, vec2(1.0, 1.0));
  float mode = u_geom1.w;
  vec4 outColor = vec4(0.0);

  if (mode < 0.5) {
    vec2 p = local;
    vec2 start = u_geom0.xy;
    vec2 end = u_geom0.zw;
    vec2 d = end - start;
    float t = dot(p - start, d) / max(dot(d, d), 0.0001);
    outColor = grad_color_samples(t);
    outColor.a *= u_geom1.z;
    outColor = vec4(outColor.rgb * outColor.a, outColor.a);
  } else if (mode < 1.5) {
    vec2 p = local;
    vec2 center = u_geom0.zw;
    float r0 = u_geom1.x;
    float r1 = u_geom1.y;
    float dist = distance(p, center);
    float t = (dist - r0) / max(r1 - r0, 0.0001);
    outColor = grad_color_samples(t);
    outColor.a *= u_geom1.z;
    outColor = vec4(outColor.rgb * outColor.a, outColor.a);
  } else {
    vec4 sampled = sample_texture_approx(uv);
    float alpha = sampled.a;
    vec3 rgb = alpha > 0.0001 ? sampled.rgb / alpha : sampled.rgb;
    if (mode > 2.5) {
      rgb *= u_filter.x;
      rgb = (rgb - vec3(0.5)) * u_filter.y + vec3(0.5);
      float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
      rgb = mix(vec3(luma), rgb, u_filter.z);
      alpha *= u_filter.w;
      rgb = clamp(rgb, 0.0, 1.0);
      float tintA = u_tint.a;
      rgb = mix(rgb, blend_channels(rgb, u_tint.rgb, u_tex.w), tintA);
    }
    alpha = clamp(alpha, 0.0, 1.0);
    outColor = vec4(clamp(rgb, 0.0, 1.0) * alpha, alpha);
  }
  fragColor = outColor;
}
