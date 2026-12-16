import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class ParseInterface {
  const ParseInterface({
    required this.id,
    required this.name,
    required this.url,
    this.source = '',
    this.enabled = true,
    this.jsonApi = false,
    this.headers = const {},
  });

  final String id;
  final String name;

  /// 解析接口前缀模板：可含 `{url}` 占位符；不含时按 TVBox 惯例把原始
  /// 播放页地址直接拼在模板之后。
  final String url;

  final String source;

  final bool enabled;

  /// JSON 型解析接口（配置里 type:1）：返回 JSON 而不是待嗅探的网页，
  /// 只走 Go 解析管线（resolveViaParseAPIs 会从 JSON 里取地址），
  /// 不直接拼给播放器（见 [applySelectedParse]）。
  final bool jsonApi;

  /// 配置自带的逐条请求头（如 type:1 条目里的 header 对象），
  /// Go 管线发解析请求时带上。
  final Map<String, String> headers;

  factory ParseInterface.fromJson(Map<String, dynamic> json) => ParseInterface(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    url: json['url'] as String? ?? '',
    source: json['source'] as String? ?? '',
    enabled: json['enabled'] as bool? ?? true,
    jsonApi: json['jsonApi'] as bool? ?? false,
    headers: {
      for (final entry in (json['headers'] as Map? ?? const {}).entries)
        entry.key.toString(): entry.value.toString(),
    },
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    if (source.isNotEmpty) 'source': source,
    'enabled': enabled,
    if (jsonApi) 'jsonApi': true,
    if (headers.isNotEmpty) 'headers': headers,
  };

  String apply(String rawUrl) {
    if (url.contains('{url}')) {
      return url.replaceAll('{url}', Uri.encodeComponent(rawUrl));
    }
    return '$url$rawUrl';
  }
}

class ParseInterfaceStore {
  static const _listKey = 'parse_interfaces';
  static const _selectedKey = 'parse_interface_selected';

  static Future<List<ParseInterface>> load() async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_listKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final rows = jsonDecode(raw) as List;
      return [
        for (final row in rows)
          if (row is Map)
            ParseInterface.fromJson(Map<String, dynamic>.from(row)),
      ].where((item) => item.url.isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> save(List<ParseInterface> items) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      _listKey,
      jsonEncode([for (final item in items) item.toJson()]),
    );
  }

  static Future<List<ParseInterface>> loadEnabled() async {
    final items = await load();
    return [
      for (final item in items)
        if (item.enabled) item,
    ];
  }

  static Future<String> loadSelectedId() async {
    final preferences = await SharedPreferences.getInstance();
    return preferences.getString(_selectedKey) ?? '';
  }

  static Future<void> saveSelectedId(String id) async {
    final preferences = await SharedPreferences.getInstance();
    if (id.isEmpty) {
      await preferences.remove(_selectedKey);
    } else {
      await preferences.setString(_selectedKey, id);
    }
  }

  static Future<ParseInterface?> loadSelected() async {
    final selectedId = await loadSelectedId();
    if (selectedId.isEmpty) return null;
    for (final item in await load()) {
      if (item.id == selectedId) return item;
    }
    return null;
  }
}

final _mediaExtensionPattern = RegExp(
  // 媒体后缀后面可能是 ?query、#fragment、&param（部分源把参数用 & 直连
  // 在扩展名后，如 ...11.m3u8&t=hls&ct=1）、或路径继续（/seg.ts）。这些都
  // 是可直接交给播放器的媒体地址，不该被当成网页去嗅探。
  r'\.(m3u8|mpd|mp4|m4v|mov|flv|mkv|webm|avi|rmvb|m4s|ts|mp3|m4a|aac|flac|wav|ogg)([?&#/]|$)',
  caseSensitive: false,
);

/// 常见的「无扩展名但就是媒体直链」的 CDN 域名/路径特征。
/// 典型：字节/西瓜/抖音的 video/tos 分片地址，末尾没有 .mp4 后缀，
/// 但 Content-Type 是视频。这类地址必须直接进播放器而非网页嗅探。
final _directCdnPattern = RegExp(
  r'(capcut\.com|byteimg\.com|bytecdn\.|ixigua\.com|douyin\.com|'
  r'tiktok\.com|/video/tos/|/tos-alisg/|/obj/tos-)',
  caseSensitive: false,
);

bool looksLikeDirectMedia(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null &&
      (uri.host == '127.0.0.1' ||
          uri.host == 'localhost' ||
          uri.host == '::1')) {
    return true;
  }
  final head = url.split('#').first;
  if (_mediaExtensionPattern.hasMatch(head)) return true;
  // 明确的媒体 CDN 直链（无扩展名）。只在路径看起来像媒体资源时认，
  // 避免把普通网页也误判成直链。
  if (_directCdnPattern.hasMatch(head)) {
    final path = uri?.path.toLowerCase() ?? '';
    if (path.contains('/video/') ||
        path.contains('/tos/') ||
        path.contains('/obj/') ||
        path.contains('/media/')) {
      return true;
    }
  }
  return false;
}

bool looksLikeWebPage(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  return !looksLikeDirectMedia(url);
}

String? applySelectedParse({
  required String url,
  required bool needsParse,
  required ParseInterface? selected,
}) {
  if (selected == null || url.isEmpty) return null;
  // JSON 型解析返回的是 JSON 文本，不是可播放/可嗅探的页面地址，
  // 不能直接拼给播放器；这类接口只走 Go 解析管线（resolveParse）。
  if (selected.jsonApi) return null;
  if (!needsParse && !looksLikeWebPage(url)) return null;
  return selected.apply(url);
}
