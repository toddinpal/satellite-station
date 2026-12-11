#include <flutter/runtime_effect.glsl>

uniform vec2 center;
uniform float radius;
uniform float equalArea;
uniform vec2 observer;
uniform vec3 sun;
uniform float nightOpacity;
uniform vec3 satellite;
uniform float footprintCosine;
uniform float borderRadians;
uniform float cityLightIntensity;
uniform sampler2D world;
uniform sampler2D cityLights;
out vec4 color;

void main() {
  const float pi = 3.141592653589793;
  vec2 direction = (FlutterFragCoord().xy - center) / radius;
  float distance = min(length(direction), 1.0);
  float angle = equalArea > 0.5 ? 2.0 * asin(distance) : pi * distance;
  float latitude = observer.x;
  float longitude = observer.y;
  vec3 front = vec3(cos(latitude) * cos(longitude), cos(latitude) * sin(longitude), sin(latitude));
  vec3 east = vec3(-sin(longitude), cos(longitude), 0.0);
  vec3 north = cross(front, east);
  vec3 point = normalize(cos(angle) * front +
      sin(angle) * (direction.x * east - direction.y * north) / max(distance, 0.000001));
  vec2 uv = vec2(0.5 + atan(point.y, point.x) / (2.0 * pi),
                0.5 - asin(clamp(point.z, -1.0, 1.0)) / pi);
  vec3 base = texture(world, uv).rgb;
  float sunlight = dot(point, sun);

  if (nightOpacity >= 0.0) {
    float shadow = (1.0 - smoothstep(-borderRadians, borderRadians, sunlight)) * nightOpacity;
    base = mix(base, vec3(0.06, 0.09, 0.16), shadow);
    float terminator = 1.0 - smoothstep(0.0, borderRadians, abs(sunlight));
    base = mix(base, vec3(1.0, 0.86, 0.56), terminator * 0.65);
  }
  if (cityLightIntensity > 0.0) {
    float darkness = 1.0 - smoothstep(-0.024, 0.0, sunlight);
    vec4 light = texture(cityLights, uv) * (darkness * cityLightIntensity);
    base = base * (1.0 - light.a) + light.rgb;
  }
  if (footprintCosine <= 1.0) {
    float separation = dot(point, satellite) - footprintCosine;
    float width = borderRadians * sqrt(max(0.0, 1.0 - footprintCosine * footprintCosine));
    float interior = smoothstep(-width, width, separation);
    float outline = 1.0 - smoothstep(0.0, width, abs(separation));
    base = mix(base, vec3(0.25, 0.86, 0.78), interior * 0.20);
    base = mix(base, vec3(0.28, 0.93, 0.83), outline * 0.88);
  }
  color = vec4(base, 1.0);
}
