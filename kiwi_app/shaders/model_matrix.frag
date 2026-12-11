#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uTime;
out vec4 fragColor;

void main() {
  vec2 xy = FlutterFragCoord().xy;
  vec2 center = uSize * 0.5;
  float scale = min(uSize.x, uSize.y);
  vec2 p = (xy - center) / scale;
  float radius = length(p);
  float spacing = max(scale / 46.0, 4.0);
  vec2 grid = (xy - center) / spacing;
  vec2 cell = floor(grid + 0.5);
  vec2 local = fract(grid + 0.5) - 0.5;
  float cr = length(cell * spacing / scale);
  float falloff = 1.0 - smoothstep(0.08, 0.56, cr);
  float ripple = 0.5 + 0.5 * sin(cr * 42.0 - uTime * 1.3 + sin(cell.x * 0.3) * 0.65);
  float noise = fract(sin(dot(cell, vec2(12.9898, 78.233))) * 43758.5453);
  float dotRadius = (0.035 + 0.15 * falloff * (0.45 + 0.55 * ripple)) * (0.7 + 0.3 * noise);
  float antialias = 1.0 / spacing;
  float dotShape = 1.0 - smoothstep(dotRadius, dotRadius + antialias, length(local));
  float glow = dotShape * falloff * (0.25 + 0.75 * ripple);
  fragColor = vec4(vec3(glow), 1.0);
}
