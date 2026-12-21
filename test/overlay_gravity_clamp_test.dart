/// 悬浮窗「拖不动 / 拖出屏」回归测试（v0.28.5）
///
/// ## 这个测试在锁什么
///
/// 用户真机实测（v0.28.4）：字幕条**只能往右拖**，往左拖到一半就推不动 ——
/// 左边缘露在屏幕外，怎么拖都进不去；右边却能一路拖到屏幕外。
///
/// 根因是一组「gravity 语义」与「clamp 坐标系」不一致：
///
/// | 环节 | 写法 | 真实语义 |
/// |---|---|---|
/// | `WindowSetup.setGravityFromAlignment("bottomCenter")` | `Gravity.BOTTOM` | 水平分量 0 → Android 按 **CENTER_HORIZONTAL** 处理 |
/// | `OverlayService.clampToScreen` | `gravity & HORIZONTAL_MASK == CENTER_HORIZONTAL ? 居中 : 左对齐` | 0 ≠ CENTER_HORIZONTAL → 被当成**左对齐**，只允许 `x ∈ [0, spanX]` |
///
/// 于是同一个 `params.x` 被两套坐标系各读一遍：`x=0` 在系统里是**居中**，
/// 却被 clamp 当成「左边界」；`x>0` 会被系统继续往右推，直到左边缘出屏。
/// 表现就是「能往右、不能往左」。
///
/// 修法（两处，缺一不可）：
/// 1. `WindowSetup` 的居中档**显式**写成 `TOP|CENTER_HORIZONTAL` / `BOTTOM|CENTER_HORIZONTAL`；
/// 2. `clampToScreen` 把「水平分量 == 0」也按居中处理（老数据/老 gravity 兜底）。
///
/// 同时必须守住：`onTouch` 的 `invertX/invertY` 要**按掩码**判断 ——
/// gravity 现在不再整值等于 `Gravity.BOTTOM`，用 `==` 比较会让上下拖动反掉。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 去掉 Java 行注释与块注释，只看真正生效的代码
String _stripJavaComments(String src) {
  final noBlock = src.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
  return noBlock
      .split('\n')
      .map((line) {
        final idx = line.indexOf('//');
        return idx == -1 ? line : line.substring(0, idx);
      })
      .join('\n');
}

const _dir = 'packages/flutter_screen_overlay/android/src/main/java/'
    'flutter/overlay/window/flutter_overlay_window/';

void main() {
  late String overlayService;
  late String windowSetup;

  setUpAll(() {
    final a = File('$_dir/OverlayService.java');
    final b = File('$_dir/WindowSetup.java');
    expect(a.existsSync(), true, reason: '找不到 fork 的 OverlayService.java');
    expect(b.existsSync(), true, reason: '找不到 fork 的 WindowSetup.java');
    overlayService = _stripJavaComments(a.readAsStringSync());
    windowSetup = _stripJavaComments(b.readAsStringSync());
  });

  group('居中档 gravity 必须显式带 CENTER_HORIZONTAL', () {
    test('topCenter / bottomCenter 不能只写 Gravity.TOP / Gravity.BOTTOM', () {
      // 只写 Gravity.BOTTOM 时水平分量是 0：系统按居中渲染，
      // 但 clampToScreen 的掩码判断认不出来 → 只允许往右拖。
      expect(
        RegExp(r'topCenter"\s*\)\s*\{\s*gravity\s*=\s*Gravity\.TOP\s*;')
            .hasMatch(windowSetup),
        false,
        reason: 'topCenter 必须显式 | Gravity.CENTER_HORIZONTAL',
      );
      expect(
        RegExp(r'bottomCenter"\s*\)\s*\{\s*gravity\s*=\s*Gravity\.BOTTOM\s*;')
            .hasMatch(windowSetup),
        false,
        reason: 'bottomCenter 必须显式 | Gravity.CENTER_HORIZONTAL',
      );
      // 正例：带 CENTER_HORIZONTAL（允许中间夹注释已剥掉）
      expect(
        RegExp(r'topCenter[\s\S]{0,200}?Gravity\.TOP\s*\|\s*Gravity\.CENTER_HORIZONTAL')
            .hasMatch(windowSetup),
        true,
        reason: 'topCenter 必须 = TOP | CENTER_HORIZONTAL',
      );
      expect(
        RegExp(r'bottomCenter[\s\S]{0,200}?Gravity\.BOTTOM\s*\|\s*Gravity\.CENTER_HORIZONTAL')
            .hasMatch(windowSetup),
        true,
        reason: 'bottomCenter 必须 = BOTTOM | CENTER_HORIZONTAL',
      );
    });
  });

  group('clampToScreen 必须按「系统实际的水平重力」判定', () {
    test('水平分量缺省（==0）也要按居中处理', () {
      // Android 的 Gravity.apply 对缺省水平分量按 CENTER_HORIZONTAL 处理。
      // clamp 不跟着这么做，就会出现「x=0 是居中，却当成左边界」的矛盾。
      expect(
        RegExp(
          r'\(params\.gravity\s*&\s*Gravity\.HORIZONTAL_GRAVITY_MASK\)\s*==\s*Gravity\.CENTER_HORIZONTAL'
          r'[\s\S]{0,300}?==\s*0',
        ).hasMatch(overlayService),
        true,
        reason: 'clampToScreen 必须同时接受「水平分量为 0 = 居中」这种情况',
      );
    });

    test('居中区间必须是 [-span/2, +span/2]，不是 [0, span]', () {
      expect(
        RegExp(
          r'final int half = spanX / 2;\s*params\.x = clampInt\(params\.x, -half, half\);',
        ).hasMatch(overlayService),
        true,
        reason: '居中 gravity 下 params.x 是相对屏幕中点的偏移，'
            '合法区间是 [-span/2, +span/2]',
      );
    });
  });

  group('拖动方向的 invertX / invertY 必须按掩码判断', () {
    test('不能用 gravity == Gravity.BOTTOM 这种整值比较', () {
      // 居中档现在是 BOTTOM | CENTER_HORIZONTAL，整值不再等于 Gravity.BOTTOM。
      // 用 == 比较会让 invertY 变 false → 上下拖动颠倒。
      expect(
        RegExp(r'WindowSetup\.gravity\s*==\s*Gravity\.BOTTOM\s*[|)]')
            .hasMatch(overlayService),
        false,
        reason: 'invertY 必须按 VERTICAL_GRAVITY_MASK 掩码判断',
      );
      expect(
        RegExp(r'WindowSetup\.gravity\s*==\s*\(Gravity\.BOTTOM\s*\|\s*Gravity\.RIGHT\)')
            .hasMatch(overlayService),
        false,
        reason: 'invertX/invertY 必须按掩码判断，不能整值比较',
      );
      expect(
        overlayService.contains('Gravity.VERTICAL_GRAVITY_MASK'),
        true,
        reason: '必须用掩码取垂直重力',
      );
      expect(
        overlayService.contains('Gravity.HORIZONTAL_GRAVITY_MASK'),
        true,
        reason: '必须用掩码取水平重力',
      );
    });
  });
}
