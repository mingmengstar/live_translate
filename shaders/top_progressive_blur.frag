#include <flutter/runtime_effect.glsl>

// 顶部渐进模糊（v0.39.0）
//
// 对应 LSPosed 管理器 AGSL 渐进模糊的 Flutter 实现：单次渲染完成，
// 模糊半径沿纵向连续衰减（顶部强 → 向下 0），没有分层台阶，
// 也不会叠多层 BackdropFilter。
//
// v0.39.0 修正：
// - 旧版 7x7 轴对齐网格核在半径大时会采样成规则点阵，叠在文字上就是
//   「砂面玻璃」细纹；现在改为同心圆环采样（每环 8 点并逐环旋转角度），
//   没有网格方向，出图就是普通高斯模糊；
// - 最大半径从 16dp 降到 9dp，模糊带高度也压短，避免整块顶部糊成一片。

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
  float y = frag.y; // 逻辑坐标：0 在顶部（与 FlutterFragCoord 一致）
#ifdef IMPELLER_TARGET_OPENGLES
  // GLES 后端纹理采样 y 轴方向相反。
  uv.y = 1.0 - uv.y;
#endif
  float radius = u_strength * u_progress * falloff(y);
  vec4 src = texture(u_input, uv);
  if (radius <= 0.5) {
    frag_color = src;
    return;
  }

  // 同心圆环高斯：中心 + 4 环 x 8 点 = 33 次采样。
  // 每环按 r*1.7 弧度旋转，打破轴对齐采样点阵（消除砂面感）。
  vec2 rpx = vec2(radius) / u_size;
  vec4 acc = src * 0.18;
  float wsum = 0.18;
  const int RINGS = 4;
  for (int r = 1; r <= RINGS; r++) {
    float rr = float(r) / float(RINGS);
    float ringW = exp(-2.1 * rr * rr);
    float a0 = float(r) * 1.7;
    for (int k = 0; k < 8; k++) {
      float a = a0 + float(k) * 0.7853981634;
      vec2 off = vec2(cos(a), sin(a)) * (rr * rpx);
      vec2 s = clamp(uv + off, vec2(0.0), vec2(1.0));
      acc += texture(u_input, s) * ringW;
      wsum += ringW;
    }
  }
  vec4 blurred = acc / wsum;

  // 顶部极薄染色（保证标题可读），随进度淡入；刻意压低避免发白。
  vec3 col = mix(blurred.rgb, vec3(1.0), u_tint * u_progress);
  frag_color = vec4(col, blurred.a);
}
