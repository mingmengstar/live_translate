#include <flutter/runtime_effect.glsl>

// 顶部渐进模糊（v0.38.0）
//
// 对应 LSPosed 管理器 AGSL 渐进模糊的 Flutter 实现：单次渲染完成，
// 模糊半径沿纵向连续衰减（顶部强 → 向下 0），没有分层台阶，
// 也不会叠多层 BackdropFilter。
//
// ImageFilter.shader 约定：
//   - 第一个 float uniform 必须是 vec2，引擎注入纹理尺寸；
//   - 第一个 sampler2D 由引擎注入滤波输入。

uniform vec2 u_size;        // 引擎注入：纹理尺寸
uniform sampler2D u_input;  // 引擎注入：滤波输入（背景）
uniform float u_progress;   // 0..1 滚动进度
uniform float u_barBottom;  // 标题条下沿（像素，自纹理顶算起）
uniform float u_fade;       // 羽化带高度（像素）
uniform float u_strength;   // 最大模糊半径（像素）
uniform float u_tint;       // 顶部染色 alpha

out vec4 frag_color;

// 纵向衰减：标题条区满强度，羽化带内 smoothstep 衰减到 0。
float falloff(float y) {
  if (y <= u_barBottom) return 1.0;
  float u = clamp((y - u_barBottom) / max(u_fade, 1.0), 0.0, 1.0);
  return 1.0 - u * u * (3.0 - 2.0 * u);
}

void main() {
  vec2 frag = FlutterFragCoord().xy;
  vec2 uv = frag / u_size;
#ifdef IMPELLER_TARGET_OPENGLES
  // GLES 后端 y 轴方向相反。
  uv.y = 1.0 - uv.y;
#endif
  float y = uv.y * u_size.y;

  float radius = u_strength * u_progress * falloff(y);
  vec4 src = texture(u_input, uv);
  if (radius <= 0.35) {
    frag_color = src;
    return;
  }

  // 7x7 高斯（固定 49 次采样，半径只改偏移与权重，GPU 开销恒定）。
  vec2 texel = 1.0 / u_size;
  vec4 acc = vec4(0.0);
  float wsum = 0.0;
  for (int i = -3; i <= 3; i++) {
    for (int j = -3; j <= 3; j++) {
      vec2 off = vec2(float(i), float(j)) * radius * 0.33;
      vec2 s = clamp(uv + off * texel, vec2(0.0), vec2(1.0));
      float w = exp(-(float(i * i + j * j)) / 4.5);
      acc += texture(u_input, s) * w;
      wsum += w;
    }
  }
  vec4 blurred = acc / wsum;

  // 顶部薄染色（保证标题可读），随进度淡入。
  vec3 tintCol = vec3(1.0);
  vec3 col = mix(blurred.rgb, tintCol, u_tint * u_progress);
  frag_color = vec4(col, blurred.a);
}
