/// 悬浮窗渲染表面回归测试（v0.12.5）
///
/// ## 这个测试在锁什么
///
/// P0-A「悬浮窗看不见」曾经耗掉很多轮排查。最终用真机读数定位到：
/// 插件用 `FlutterTextureView` 承载 overlay，在
/// `TYPE_APPLICATION_OVERLAY` + 无 Activity 的窗口里，读数是
/// `avail=true` + `pixels=0/60480` —— **Surface 就绪，但一个像素都没
/// 合成上去**。关键证据是：把 Impeller 关掉回退 Skia 后，
/// 这两个读数**逐字不变**，说明问题与 GPU 后端无关，而在
/// 「TextureView 依赖宿主 View 树 draw pass」这条路径本身。
///
/// 修复方式：fork 插件，改用 `FlutterSurfaceView(ctx, true)`
/// （透明模式），它有独立 SurfaceFlinger 层，不依赖宿主 draw pass。
///
/// 这些断言是**字面量匹配**，故意写死：它们锁的是「用哪种渲染表面」
/// 这个决策本身。谁要是把它改回 TextureView，必须同时改掉这个测试，
/// 那样至少会在 code review 里被看见，而不是又悄悄回退到 0 像素。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 去掉 Java/Kotlin 行注释与块注释，只看真正生效的代码
String stripJavaComments(String src) {
  final noBlock = src.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
  return noBlock
      .split('\n')
      .map((line) {
        final idx = line.indexOf('//');
        return idx == -1 ? line : line.substring(0, idx);
      })
      .join('\n');
}

void main() {
  group('悬浮窗渲染表面必须是 SurfaceView（P0-A 修复的硬约束）', () {
    const servicePath = 'packages/flutter_screen_overlay/android/src/main/java/'
        'flutter/overlay/window/flutter_overlay_window/OverlayService.java';

    late String service;

    setUpAll(() {
      final f = File(servicePath);
      expect(
        f.existsSync(),
        true,
        reason: '找不到 fork 的 OverlayService，'
            '说明 pubspec 可能又被指回 pub 上的版本了',
      );
      service = stripJavaComments(f.readAsStringSync());
    });

    test('必须使用 FlutterSurfaceView 且开启透明模式', () {
      expect(
        service.contains('new FlutterSurfaceView('),
        true,
        reason: 'overlay 必须用 SurfaceView：TextureView 在无 Activity 的 '
            'TYPE_APPLICATION_OVERLAY 窗口里拿不到有效合成，'
            '真机表现为 avail=true + pixels=0',
      );
      // 透明模式：字幕条是圆角卡片 + 半透明背景，必须 renderTransparently
      //
      // 注意正则不能写成 `\([^)]*,\s*true\s*\)`：实参本身含括号
      // （`FlutterSurfaceView(getApplicationContext(), true)`），
      // `[^)]*` 会在第一个 `)` 处截断导致误判失败。
      expect(
        RegExp(r'new FlutterSurfaceView\([\s\S]{0,200}?,\s*true\s*\)')
            .hasMatch(service),
        true,
        reason: 'FlutterSurfaceView 必须传 renderTransparently=true，'
            '否则悬浮窗背景会变成不透明黑块',
      );
    });

    test('不得再出现 FlutterTextureView 构造', () {
      expect(
        service.contains('new FlutterTextureView('),
        false,
        reason: '已经证伪的路径不要回来：TextureView 在这个窗口里'
            '永远产出 0 个可见像素',
      );
    });

    test('pubspec 必须指向本地 fork，不能指回 pub 版本', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final stripped = pubspec
          .split('\n')
          .map((line) {
            final idx = line.indexOf('#');
            return idx == -1 ? line : line.substring(0, idx);
          })
          .join('\n');

      expect(
        stripped.contains('path: packages/flutter_screen_overlay'),
        true,
        reason: 'pubspec 必须用 path 依赖指向 fork。'
            '指回 pub 上 1.0.7 会丢掉 SurfaceView 修复，悬浮窗重新变空',
      );
      expect(
        stripped.contains('flutter_screen_overlay: ^1.0.7'),
        false,
        reason: '不能再依赖 pub 上的版本',
      );
    });
  });

  group('渲染像素判据必须认 SurfaceView 后端', () {
    test('contentActuallyPainted 必须同时接受 texture 与 surface', () {
      final src = File('lib/core/overlay/overlay_controller.dart')
          .readAsStringSync();
      // 只取 contentActuallyPainted 的实现体，避免误匹配别处
      final start = src.indexOf('bool? get contentActuallyPainted');
      expect(start, greaterThan(-1), reason: '找不到 contentActuallyPainted');
      final body = src.substring(start, start + 1200);

      expect(
        body.contains("'surface'"),
        true,
        reason: '换 SurfaceView 后 renderBackend 会是 surface。'
            '若判据只认 texture，contentActuallyPainted 会恒为 null，'
            '「已确证可见」永远无法成立',
      );
      expect(
        body.contains("'texture'"),
        true,
        reason: '仍需兼容 TextureView 后端（旧插件版本）',
      );
    });

    test('不得把 null 当成 true（历史 P0 的老坑）', () {
      final src = File('lib/core/overlay/overlay_controller.dart')
          .readAsStringSync();
      final start = src.indexOf('bool? get contentActuallyPainted');
      final body = src.substring(start, start + 1200);

      // 必须保留「读不到就返回 null」的早退
      expect(
        RegExp(r'if \(n == null\) return null;').hasMatch(body),
        true,
        reason: '读不到像素数时必须返回 null（未知），绝不当成 true',
      );
    });
  });
}