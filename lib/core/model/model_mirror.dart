/// 模型下载的镜像 / 域名回退策略
///
/// ## 为什么必须有它（真机事实）
///
/// 用户真机截图（v0.20.0）：
///
/// ```
/// model-sensevoice-int8.onnx 下载失败：SocketException: Failed host lookup:
/// 'huggingface.co' (OS Error: No address associated with hostname, errno = 7)
/// ```
///
/// 这不是「网络慢」，是**域名根本解析不出来** —— 当前网络（运营商 / 校园网 /
/// 部分 Wi-Fi）把 `huggingface.co` 的 DNS 掐掉了。清单里 31 个模型地址
/// 全是 `huggingface.co`，所以在这种网络下**所有模型都下不下来**，
/// 而旧实现只会把 `SocketException` 原样糊到界面上：
/// 用户看到一串英文 errno，既不知道原因也不知道该怎么办。
///
/// 现在两件事一起做：
/// 1. **域名回退**：`huggingface.co` 的资源再给一个 `hf-mirror.com` 候选地址，
///    官方源失败就自动换镜像重试（同一份文件、同样的相对路径，镜像同步官方仓库）；
/// 2. **人话报错**：把 `Failed host lookup` 这类底层异常翻译成
///    「无法解析域名 huggingface.co，已自动尝试镜像」并给出可操作的下一步。
///
/// 镜像只在**官方源失败之后**才用（[DownloadMirrorMode.auto]），
/// 官方能通时不会白绕一圈；同时也允许用户在「下载管理 → 下载源」里
/// 强制「优先镜像」（校园网下官方源常常是能 ping 通但极慢）。
library live_translate.core.model.model_mirror;

/// 下载源策略
enum DownloadMirrorMode {
  /// 先用官方源，失败自动换镜像（默认）
  auto,

  /// 只用官方源（镜像也同步失败时排除干扰）
  officialOnly,

  /// 直接用镜像（官方域名解析不通或极慢时首选）
  mirrorFirst,
}

/// 镜像 / 域名回退工具（纯函数，方便单测）
class ModelMirror {
  ModelMirror._();

  /// 官方域名
  static const String officialHost = 'huggingface.co';

  /// 国内可用的 HuggingFace 镜像域名
  static const String mirrorHost = 'hf-mirror.com';

  /// 取 URL 的 host（小写）；解析失败返回空串
  static String hostOf(String url) {
    final uri = Uri.tryParse(url);
    return uri == null ? '' : uri.host.toLowerCase();
  }

  /// 该地址是不是 HuggingFace 官方资源
  static bool isHuggingFace(String url) => hostOf(url) == officialHost;

  /// 把官方地址换成镜像地址；不是官方地址返回 null
  ///
  /// 只换 host，路径（`<repo>/resolve/main/<file>`）完全保留 ——
  /// hf-mirror 与官方仓库结构一致，路径可以直接搬。
  static String? mirrorOf(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.host.toLowerCase() != officialHost) return null;
    return uri.replace(host: mirrorHost).toString();
  }

  /// 按策略给出候选地址顺序（第一个为首选）
  ///
  /// 非 HuggingFace 地址（如 VAD 的 GitHub release 直链）永远只有一项，
  /// 不给它瞎配镜像。
  static List<String> candidatesFor(
    String url, {
    DownloadMirrorMode mode = DownloadMirrorMode.auto,
  }) {
    final mirror = mirrorOf(url);
    if (mirror == null) return <String>[url];
    switch (mode) {
      case DownloadMirrorMode.officialOnly:
        return <String>[url];
      case DownloadMirrorMode.mirrorFirst:
        return <String>[mirror, url];
      case DownloadMirrorMode.auto:
        return <String>[url, mirror];
    }
  }

  /// 把底层异常翻译成用户能看懂的话
  ///
  /// 只做「已知形态」的翻译，其余原样返回 —— 猜错原因比不说更糟。
  static String explain(Object? error) {
    final text = error?.toString() ?? '未知错误';
    if (text.contains('Failed host lookup')) {
      final host = _hostFromLookupError(text);
      final which = host == null ? '' : ' $host';
      return '无法解析域名$which（当前网络的 DNS 不允许访问 HuggingFace）。'
          '已自动尝试镜像源 $mirrorHost；若仍失败，可在「下载管理 → 下载源」'
          '切到「优先镜像」后重试。';
    }
    if (text.contains('TimeoutException') ||
        text.contains('timed out') ||
        text.contains('Connection timed out')) {
      return '连接超时：当前网络访问 HuggingFace 不通。'
          '可在「下载管理 → 下载源」切到「优先镜像」后重试。';
    }
    if (text.contains('Connection refused') ||
        text.contains('Network is unreachable') ||
        text.contains('No route to host')) {
      return '网络不可达：请检查 Wi-Fi / 移动数据后重试。';
    }
    if (text.contains('HTTP 404')) {
      return '源站返回 404（文件已下架或地址失效），请反馈该文件名。';
    }
    return text;
  }

  /// 从 `Failed host lookup: 'huggingface.co'` 里抠出域名
  static String? _hostFromLookupError(String text) {
    final m = RegExp(r"host lookup:\s*'([^']+)'").firstMatch(text);
    return m?.group(1);
  }
}
