import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 片头/片尾跳过点（按剧集 id 存，单位：秒）。
/// - intro：片头结束位置，播放到 intro 之前自动 seek 到 intro。
/// - outro：片尾开始位置（距片尾的秒数或绝对秒数由 UI 决定；这里存绝对位置），
///   播放到该位置后自动进入下一集。
/// 值为 0 或 null 表示未设置（不跳过）。
class SkipSegment {
  const SkipSegment({this.intro = 0, this.outro = 0});

  final double intro;
  final double outro;

  bool get hasIntro => intro > 0;
  bool get hasOutro => outro > 0;

  Map<String, dynamic> toJson() => {'intro': intro, 'outro': outro};

  factory SkipSegment.fromJson(Map<String, dynamic> json) => SkipSegment(
        intro: (json['intro'] as num?)?.toDouble() ?? 0,
        outro: (json['outro'] as num?)?.toDouble() ?? 0,
      );
}

/// 片头片尾跳过点存储。每部剧一组，跨集共用（短剧每集片头时长基本一致）。
class SkipSegmentStore {
  SkipSegmentStore(this._preferences);

  final SharedPreferences _preferences;

  static String _key(String dramaId) => 'skipSegment:$dramaId';

  SkipSegment read(String dramaId) {
    final raw = _preferences.getString(_key(dramaId));
    if (raw == null || raw.isEmpty) return const SkipSegment();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return SkipSegment.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return const SkipSegment();
  }

  Future<void> setIntro(String dramaId, double seconds) async {
    final next = read(dramaId);
    await _preferences.setString(
      _key(dramaId),
      jsonEncode(
        SkipSegment(intro: seconds, outro: next.outro).toJson(),
      ),
    );
  }

  Future<void> setOutro(String dramaId, double seconds) async {
    final next = read(dramaId);
    await _preferences.setString(
      _key(dramaId),
      jsonEncode(
        SkipSegment(intro: next.intro, outro: seconds).toJson(),
      ),
    );
  }

  Future<void> clear(String dramaId) =>
      _preferences.remove(_key(dramaId));
}
