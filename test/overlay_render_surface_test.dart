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

/// 去掉 Dart 行注释与块注释，只看真正生效的代码。
/// 注释里允许出现反例说明（例如「不要再写 fontFamily」），断言不能被它误伤。
String stripDartComments(String src) {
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

  // ==========================================================================
  // v0.16.2：文字显示不全的根因守护
  // ==========================================================================
  //
  // 用户在真机上反复反馈「文字显示不全 / 原文第一行看不见」。静态排查定位到
  // 三处**必然**导致裁剪的写法，这里用字面量断言把它们钉住，防止回退。
  group('文字不得被裁剪（v0.16.2 根因守护）', () {
    late String overlaySrc;

    setUpAll(() {
      // 先剥离注释：源码注释里刻意保留了反例说明（如「不要再写 fontFamily」），
      // 不剥离会让字面量断言自相矛盾地误报。
      overlaySrc = stripDartComments(
        File('lib/ui/overlay_screen.dart').readAsStringSync(),
      );
    });

    test('悬浮窗主题不得指定未打包的 fontFamily', () {
      // `fontFamily: 'NotoSansSC'` 曾经存在，但 pubspec 只打包了
      // assets/models/，项目里没有任何 .ttf/.otf。指定不存在的字体时，
      // TextPainter 与最终 Text 的字体回退链不一致 → 量够了却仍裁半行。
      final themeStart = overlaySrc.indexOf('class OverlayApp');
      expect(themeStart, greaterThan(-1), reason: '找不到 OverlayApp');
      final themeBody = overlaySrc.substring(themeStart, themeStart + 1200);

      expect(
        RegExp(r"fontFamily:\s*'").hasMatch(themeBody),
        false,
        reason: 'OverlayApp 的 ThemeData 不得写 fontFamily：'
            '项目未打包任何字体资源，写死字体会让测量与渲染的 fallback '
            '不一致，直接表现为最后一行被切成半行/整行消失。'
            '要换字体必须先在 pubspec 里真的打包字体。',
      );
    });

    test('内容 Column 必须顶部对齐，不能 end（否则裁掉的是第一行）', () {
      final start = overlaySrc.indexOf('Widget _buildContent(');
      expect(start, greaterThan(-1), reason: '找不到 _buildContent');
      final body = overlaySrc.substring(start, start + 4000);

      expect(
        body.contains('mainAxisAlignment: MainAxisAlignment.start'),
        true,
        reason: '窗口一旦比内容高，end 对齐会把余量全留在顶部，'
            '被裁掉的就是最上面那行原文 —— 用户看到「原文第一行不见了」。'
            '必须用 start，让裁剪发生在底部空白区。',
      );
      expect(
        body.contains('mainAxisAlignment: MainAxisAlignment.end'),
        false,
        reason: '禁止回退到 end 对齐',
      );
    });

    test('窗口初始高度必须不小于 overlay 侧内容上限', () {
      final ctrl = File('lib/core/overlay/overlay_controller.dart')
          .readAsStringSync();

      // 初始高度上限必须与 overlay 的 _maxWindowHeightDp 同步（620）
      expect(
        ctrl.contains('620.0'),
        true,
        reason: 'kOverlayHeightDpFor 的上限必须 >= overlay 的 '
            '_maxWindowHeightDp（620）。旧值 330 会让窗口一出生就比'
            '内容矮，首帧必然裁字。',
      );
      expect(
        ctrl.contains('clamp(150.0, 330.0)'),
        false,
        reason: '禁止回退到 330 上限',
      );
      // v0.19.0：单段上限从 6 行降到 2 行（用户要求原文/译文各占两行），
      // 初始高度也必须按 2 行算，否则窗口一出生比内容高一倍。
      expect(
        RegExp(r'\*\s*2\s*\*\s*2').hasMatch(ctrl),
        true,
        reason: 'kOverlayHeightDpFor 必须按「2 行 × 2 段」算内容高度，'
            '与 overlay 侧 _kMaxTextLines = 2 对齐。',
      );
      expect(
        RegExp(r'\*\s*6\s*\*\s*2').hasMatch(ctrl),
        false,
        reason: '不得再按 6 行算：_kMaxTextLines 已降到 2。',
      );
    });

    test('测量与渲染必须共用同一组常量（禁止两处各写裸字面量）', () {
      // 控制栏高度、横向内边距、图标宽度等必须走 _k* 常量
      expect(
        overlaySrc.contains('height: _kChromeH'),
        true,
        reason: '控制栏高度必须用 _kChromeH，否则算高与真渲染会错位',
      );
      expect(
        RegExp(r'height:\s*34\s*,').hasMatch(overlaySrc),
        false,
        reason: '禁止再写裸字面量 34（控制栏高度）',
      );
      expect(
        overlaySrc.contains('size: _kIconW'),
        true,
        reason: '行首图标宽度必须用 _kIconW，否则 textWidth 算错 → 折行数错',
      );
      // 测量函数里不能再出现独立的 iconW/iconGap 局部常量
      expect(
        RegExp(r'const iconW\s*=').hasMatch(overlaySrc),
        false,
        reason: '测量侧不得再自建 iconW 局部常量，必须用 _kIconW',
      );
    });

    test('设置没变化时也必须重算高度', () {
      final start = overlaySrc.indexOf('void _applySettings(');
      expect(start, greaterThan(-1), reason: '找不到 _applySettings');
      final body = overlaySrc.substring(start, start + 1400);

      // 早退分支里必须有 _scheduleResize()
      final eqIdx = body.indexOf('if (next == _settings)');
      expect(eqIdx, greaterThan(-1), reason: '找不到相等判断');
      final branch = body.substring(eqIdx, eqIdx + 400);
      expect(
        branch.contains('_scheduleResize()'),
        true,
        reason: '设置值相同时也必须 _scheduleResize()：'
            '窗口刚建好时高度是 showOverlay 的初始值，若此时主 App 推来'
            '一份相同设置就 return，那次 resize 永远不会发生，'
            '窗口会永久停在错误高度上。',
      );
    });

    test('_scheduleResize 必须主动调度帧（否则轮询兜底永远不执行）', () {
      final start = overlaySrc.indexOf('void _scheduleResize(');
      expect(start, greaterThan(-1), reason: '找不到 _scheduleResize');
      final body = overlaySrc.substring(start, start + 600);

      // addPostFrameCallback 只是把回调塞进队列，不会主动调度新帧。
      // 轮询分支与「设置值相同」分支都不会 setState，界面静止时没有下一帧，
      // 回调永远不执行 —— 400ms 轮询兜底就完全等于摆设。
      expect(
        body.contains('ensureVisualUpdate()'),
        true,
        reason: '_scheduleResize 必须调用 ensureVisualUpdate()：'
            'addPostFrameCallback 不会主动调度帧，界面静止时回调不会执行。',
      );
    });
  });

  // ==========================================================================
  // v0.18.1：真机截图「BOTTOM OVERFLOWED / 文字重叠」根因守护
  // ==========================================================================
  //
  // 用户真机截图里同时出现 8 / 23 / 25 / 71 PIXELS 四条溢出警告，且多张卡片
  // 文字互相叠画。根因：卡片列表被 `for (final w in cardWidgets)
  // Flexible(fit: loose, child: w)` 逐张包住 —— N 张卡片平分窗口高度，
  // 每张只拿到 1/N，内容比 1/N 高 ⇒ 每张都溢出，而 RenderFlex 溢出既不
  // 裁剪还会叠画。这里用字面量断言把它钉死。
  group('卡片不得被压扁（v0.18.1 溢出根因守护）', () {
    late String overlaySrc;

    setUpAll(() {
      overlaySrc = stripDartComments(
        File('lib/ui/overlay_screen.dart').readAsStringSync(),
      );
    });

    test('卡片列表不得逐张套 Flexible（会平分高度导致每张都溢出）', () {
      final start = overlaySrc.indexOf('Widget _buildContent(');
      expect(start, greaterThan(-1), reason: '找不到 _buildContent');
      final body = overlaySrc.substring(start, start + 4000);

      expect(
        RegExp(r'for\s*\(\s*final\s+w\s+in\s+cardWidgets\s*\)').hasMatch(body),
        false,
        reason: '禁止把 cardWidgets 逐张包进 Flexible：'
            'Flexible 让 N 张卡片平分窗口当前高度，每张只得到 1/N，'
            '内容必然高于 1/N → 每张都 RenderFlex 溢出，'
            '真机表现为黄黑条纹 + 卡片文字互相重叠。',
      );
      expect(
        body.contains('children: cardWidgets'),
        true,
        reason: '卡片列表必须直接交给 Column（按自然高度排列），'
            '窗口高度由 _computeTotalHeightDp 单独算并 resize。',
      );
    });

    test('内容区必须有裁剪兜底（resize 未落地的那一帧不许画条纹）', () {
      final start = overlaySrc.indexOf('Widget build(BuildContext context)');
      expect(start, greaterThan(-1), reason: '找不到 build');
      final end = overlaySrc.indexOf('Widget _buildContent(', start);
      expect(end, greaterThan(start), reason: '找不到 _buildContent 定义边界');
      final body = overlaySrc.substring(start, end);

      expect(
        body.contains('SingleChildScrollView'),
        true,
        reason: 'resize 是异步的，必然存在「内容已变高、窗口还没长起来」的一帧。'
            '必须用 SingleChildScrollView 给子项无界高度并硬裁剪，'
            '否则该帧直接画出 BOTTOM OVERFLOWED 条纹。',
      );
      expect(
        body.contains('NeverScrollableScrollPhysics'),
        true,
        reason: '滚动必须禁用：窗口高度最终等于内容高度，滚动永不必要，'
            '允许滚动会抢走「点一下呼出控制栏」的 tap。',
      );
    });

    test('句子归属必须按 isFinal 判定，不得用文本断裂猜句子边界', () {
      final start = overlaySrc.indexOf('void _applyPendingToCards(');
      expect(start, greaterThan(-1), reason: '找不到 _applyPendingToCards');
      final body = overlaySrc.substring(start, start + 3000);

      expect(
        body.contains('isFinal && lastCard.isFinal && !isContinuation'),
        true,
        reason: '只有「两侧都已定稿且不是续写」才允许开新卡片。'
            'ASR 部分结果会反复改写前半段，任何基于 startsWith 的'
            '「断裂即新句」猜测都会把一句话拆成多张碎片卡片。',
      );
      expect(
        RegExp(r'source\.length\s*<\s*_lastPushedSource\.length').hasMatch(body),
        false,
        reason: '禁止回退到「原文变短即新句」的旧启发式',
      );
    });

    test('卡片数量必须有上限（否则顶到 800dp 后新字幕永远被裁）', () {
      expect(
        overlaySrc.contains('_kMaxCards'),
        true,
        reason: '卡片必须限量：无限累积会把窗口顶到 _maxWindowHeightDp 上限，'
            '之后新卡片只能被裁掉，看起来像「字幕卡住不动」。',
      );
    });
  });
}