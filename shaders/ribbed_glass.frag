#version 460 core
// Ribbed glass over a picture: clear above uEdge, ribs below it.
#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec2 uSize;
uniform float uEdge;
uniform float uRib;
uniform sampler2D uScene;

out vec4 fragColor;

vec3 scene(vec2 p) {
  return texture(uScene, clamp(p / uSize, 0.0, 1.0)).rgb;
}

void main() {
  vec2 p = FlutterFragCoord().xy;
  vec3 c = vec3(0.0);
  if (p.y < uEdge) {
    c = scene(p) * (1.0 - 0.2 * exp(-(uEdge - p.y) * 0.07));
  } else {
    float f = fract(p.x / uRib) * 2.0 - 1.0;
    float bend = -58.0 * f * abs(f);
    for (int i = 0; i < 9; i++) {
      float a = (float(i) - 4.0) / 4.0;
      c += scene(p + vec2(bend + a * 10.0, a * 16.0));
    }
    c /= 9.0;
    c *= 0.9 + 0.13 * sqrt(max(0.0, 1.0 - f * f));
    float glint = max(0.0, 1.0 - abs(f + 0.62) * 5.0);
    c += 0.3 * glint * glint;
    c -= 0.14 * pow(abs(f), 9.0);
    c += 0.5 * smoothstep(4.0, 0.0, abs(p.y - uEdge - 2.0));
  }
  fragColor = vec4(clamp(c, 0.0, 1.0), 1.0);
}
