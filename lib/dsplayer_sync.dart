/// ds_player 收藏/历史数据兼容层。
///
/// ds_player 的 favorites.json 快照格式：
/// `{"version":2,"updatedAt":<ms>,"favorites":{key:entry},"histories":{key:entry}}`
/// - favorites key = `<site.key>:<vodId>`，entry 含
///   site{key,api,ext,sourceType} / vodId / vodName / vodPic / vodRemarks /
///   time(ms) / followInfo{playable,watched,checkedAt}
///
/// 本文件只做「格式转换 + WebDAV 三路合并」，不直接读写 App 的收藏库；
/// 由调用方（SavedLibrary / LocalStore）负责把合并结果落库。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// ds_player 单条收藏。
class DsFav {
  const DsFav({
    required this.siteKey,
    required this.vodId,
    required this.vodName,
    this.vodPic = '',
    this.vodRemarks = '',
    this.time = 0,
    this.playable = 0,
    this.watched = 0,
    this.checkedAt = 0,
    this.sourceType = 'py-local',
  });

  final String siteKey;
  final String vodId;
  final String vodName;
  final String vodPic;
  final String vodRemarks;
  final int time;
  final int playable;
  final int watched;
  final int checkedAt;
  final String sourceType;

  /// `<site.key>:<vodId>`，ds_player 的收藏主键。
  String get key => '$siteKey:$vodId';

  Map<String, dynamic> toJson() => {
    'site': {
      'key': siteKey,
      'api': '',
      'ext': '',
      'sourceType': sourceType,
    },
    'vodId': vodId,
    'vodName': vodName,
    'vodPic': vodPic,
    'vodRemarks': vodRemarks,
    'time': time,
    'followInfo': {
      'playable': playable,
      'watched': watched,
      'checkedAt': checkedAt,
    },
  };

  factory DsFav.fromJson(Map<String, dynamic> json) {
    final site = json['site'];
    final siteKey = site is Map ? (site['key']?.toString() ?? '') : '';
    final info = json['followInfo'];
    int asInt(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;
    return DsFav(
      siteKey: siteKey,
      vodId: json['vodId']?.toString() ?? '',
      vodName: json['vodName']?.toString() ?? '',
      vodPic: json['vodPic']?.toString() ?? '',
      vodRemarks: json['vodRemarks']?.toString() ?? '',
      time: asInt(json['time']),
      playable: info is Map ? asInt(info['playable']) : 0,
      watched: info is Map ? asInt(info['watched']) : 0,
      checkedAt: info is Map ? asInt(info['checkedAt']) : 0,
      sourceType: site is Map
          ? (site['sourceType']?.toString() ?? 'py-local')
          : 'py-local',
    );
  }
}

/// 一份完整的 ds_player 快照（收藏 + 历史 + 水位信息）。
class DsSnapshot {
  const DsSnapshot({
    this.version = 2,
    this.updatedAt = 0,
    this.favorites = const {},
    this.histories = const {},
  });

  final int version;
  final int updatedAt;
  final Map<String, DsFav> favorites;
  final Map<String, Map<String, dynamic>> histories;

  String toJsonString() => jsonEncode({
    'version': version,
    'updatedAt': updatedAt,
    'favorites': {
      for (final entry in favorites.entries) entry.key: entry.value.toJson(),
    },
    'histories': histories,
  });

  factory DsSnapshot.fromJson(Map<String, dynamic> json) {
    final favs = <String, DsFav>{};
    final rawFav = json['favorites'];
    if (rawFav is Map) {
      rawFav.forEach((key, value) {
        if (value is! Map) return;
        final fav = DsFav.fromJson(Map<String, dynamic>.from(value));
        // 以文件里的 key 为准，保证与 ds_player 完全一致的索引。
        favs[key.toString()] = fav;
      });
    }
    final hists = <String, Map<String, dynamic>>{};
    final rawHist = json['histories'];
    if (rawHist is Map) {
      rawHist.forEach((key, value) {
        if (value is Map) {
          hists[key.toString()] = Map<String, dynamic>.from(value);
        }
      });
    }
    return DsSnapshot(
      version: (json['version'] as num?)?.toInt() ?? 2,
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
      favorites: favs,
      histories: hists,
    );
  }

  factory DsSnapshot.parse(String text) {
    final decoded = jsonDecode(text);
    if (decoded is! Map || decoded['favorites'] is! Map) {
      throw const FormatException('不是有效的 ds_player 收藏快照（缺少 favorites）');
    }
    return DsSnapshot.fromJson(Map<String, dynamic>.from(decoded));
  }
}

/// 站点 key 映射：moytv <-> ds_player。
///
/// moytv 的导入 py 站 key 形如 `py:<slug>`，内置红果为 `hongguo`；
/// ds_player 的站点 key 形如 `local_py_红果`。两边无法凭空互推，
/// 因此这里使用「蜘蛛名」作为桥梁：在 moytv 里为每个导入站保存其蜘蛛名
/// （getName()），ds 侧 `local_py_<名称>` 去掉前缀后按名称匹配。
class DsSiteKeyMap {
  DsSiteKeyMap._();

  /// `local_py_红果` -> `红果`。
  static String dsName(String dsKey) {
    var name = dsKey;
    for (final prefix in const ['local_py_', 'py_', 'local_', 'py:']) {
      if (name.startsWith(prefix)) {
        name = name.substring(prefix.length);
        break;
      }
    }
    return name.replaceAll(':', '').trim();
  }

  /// 判断两个站点是否「同一个」：精确相等，或一边是 local_py_ 前缀、
  /// 去掉前缀后的名称包含/等于另一边（大小写与空白归一）。
  static bool matches(String moytvSite, String dsSite) {
    if (moytvSite == dsSite) return true;
    final a = _norm(moytvSite);
    final b = _norm(dsSite);
    if (a == b) return true;
    final da = _norm(dsName(a));
    final db = _norm(dsName(b));
    if (da.isEmpty || db.isEmpty) return false;
    return da == db || da.contains(db) || db.contains(da);
  }

  static String _norm(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s_\-:]+'), '')
      .trim();
}

/// 三路合并工具（base = 上次同步水位，local / remote = 两端当前快照）。
/// 语义与 ds_player WebDavSyncService._merge 一致：
/// - base 为 null：首次同步按并集，冲突取 time 较新者；
/// - 有 base：删除可传播；某端在删除后又更新则保守保留。
class DsMerge {
  DsMerge._();

  static int timeOf(Map<String, dynamic> m) =>
      (m['time'] as num?)?.toInt() ?? 0;

  static Map<String, dynamic> newer(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
  ) => timeOf(a) >= timeOf(b) ? a : b;

  static Map<String, Map<String, dynamic>> merge(
    Map<String, Map<String, dynamic>>? base,
    Map<String, Map<String, dynamic>> local,
    Map<String, Map<String, dynamic>> remote,
  ) {
    final out = <String, Map<String, dynamic>>{};
    final keys = <String>{...local.keys, ...remote.keys};
    if (base == null) {
      for (final k in keys) {
        final l = local[k];
        final r = remote[k];
        out[k] = (l != null && r != null) ? newer(l, r) : (l ?? r)!;
      }
      return out;
    }
    keys.addAll(base.keys);
    for (final k in keys) {
      final b = base[k];
      final l = local[k];
      final r = remote[k];
      if (l == null && r == null) continue;
      if (b == null) {
        out[k] = (l != null && r != null) ? newer(l, r) : (l ?? r)!;
        continue;
      }
      if (l == null) {
        if (r != null && timeOf(r) > timeOf(b)) out[k] = r;
        continue;
      }
      if (r == null) {
        if (timeOf(l) > timeOf(b)) out[k] = l;
        continue;
      }
      out[k] = newer(l, r);
    }
    return out;
  }
}

/// WebDAV 同步结果摘要。
class DsSyncResult {
  const DsSyncResult({
    required this.pulled,
    required this.dropped,
    required this.pushed,
    required this.total,
    required this.remoteCreated,
  });

  final int pulled;
  final int dropped;
  final int pushed;
  final int total;
  final bool remoteCreated;

  @override
  String toString() =>
      '同步完成：拉取 $pulled，移除 $dropped，上传 $pushed，共 $total'
      '${remoteCreated ? '（已创建远端文件）' : ''}';
}

/// WebDAV 客户端：把一份 ds_player 快照与远端做三路合并。
///
/// [baseJson] 为上次同步成功后的快照 JSON 字符串（只含 favorites/histories），
/// 空串表示首次同步。[local] 为本地当前快照。[onMerged] 在远端 PUT 成功后
/// 回传最终快照，调用方据此更新本地库并保存新的 base 水位。
class DsWebDavSync {
  DsWebDavSync({
    required this.url,
    required this.user,
    required this.password,
    this.path = 'dsplayer/favorites.json',
    http.Client? client,
  }) : _client = client ?? http.Client();

  final String url;
  final String user;
  final String password;
  final String path;
  final http.Client _client;

  String get _auth =>
      'Basic ${base64Encode(utf8.encode('$user:$password'))}';

  Uri _resolve(String base, String rel) {
    final b = Uri.parse(base.trim());
    final segs = <String>[
      ...b.pathSegments.where((s) => s.isNotEmpty),
      ...rel.split('/').where((s) => s.isNotEmpty),
    ];
    return b.replace(pathSegments: segs, query: '', fragment: '');
  }

  List<Uri> _parentDirs(String base, String rel) {
    final b = Uri.parse(base.trim());
    final acc = b.pathSegments.where((s) => s.isNotEmpty).toList();
    final parts = rel.split('/').where((s) => s.isNotEmpty).toList();
    final out = <Uri>[];
    for (var i = 0; i < parts.length - 1; i++) {
      acc.add(parts[i]);
      out.add(b.replace(pathSegments: List<String>.of(acc)));
    }
    return out;
  }

  Map<String, Map<String, dynamic>> _normalize(Object? src) {
    final out = <String, Map<String, dynamic>>{};
    if (src is! Map) return out;
    src.forEach((k, v) {
      if (v is Map) out[k.toString()] = Map<String, dynamic>.from(v);
    });
    return out;
  }

  Future<DsSyncResult> sync({
    required DsSnapshot local,
    required String baseJson,
    required Future<void> Function(DsSnapshot merged) onMerged,
  }) async {
    final target = _resolve(url, path);
    final headers = {'Authorization': _auth};

    // 1) 拉远端
    final remoteFav = <String, Map<String, dynamic>>{};
    final remoteHist = <String, Map<String, dynamic>>{};
    var remoteExists = false;
    final getResp = await _client.get(
      target,
      headers: headers,
    ).timeout(const Duration(seconds: 20));
    final code = getResp.statusCode;
    if (code == 200) {
      remoteExists = true;
      final body = getResp.body.trim();
      if (body.isNotEmpty) {
        final decoded = jsonDecode(body);
        if (decoded is! Map || decoded['favorites'] is! Map) {
          throw const FormatException('远端文件不是收藏快照');
        }
        remoteFav.addAll(_normalize(decoded['favorites']));
        if (decoded['histories'] is Map) {
          remoteHist.addAll(_normalize(decoded['histories']));
        }
      }
    } else if (code == 404 || code == 409) {
      remoteExists = false;
    } else if (code == 401 || code == 403) {
      throw FormatException('WebDAV 账号或密码错误（HTTP $code）');
    } else {
      throw FormatException('读取远端失败（HTTP $code）');
    }

    // 2) 本地 + 水位
    final localFav = <String, Map<String, dynamic>>{
      for (final e in local.favorites.entries) e.key: e.value.toJson(),
    };
    final localHist = local.histories;

    Map<String, Map<String, dynamic>>? baseFav;
    final baseHist = <String, Map<String, dynamic>>{};
    if (baseJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(baseJson);
        if (decoded is Map && decoded['favorites'] is Map) {
          baseFav = _normalize(decoded['favorites']);
          if (decoded['histories'] is Map) {
            baseHist.addAll(_normalize(decoded['histories']));
          }
        }
      } catch (_) {
        baseFav = null;
      }
    }

    final mergedFav = DsMerge.merge(baseFav, localFav, remoteFav);
    final mergedHist = DsMerge.merge(
      baseFav == null ? null : baseHist,
      localHist,
      remoteHist,
    );

    final pulled = mergedFav.keys.where((k) => !localFav.containsKey(k)).length;
    final dropped = localFav.keys.where((k) => !mergedFav.containsKey(k)).length;
    final pushed = mergedFav.keys.where((k) => !remoteFav.containsKey(k)).length;

    final merged = DsSnapshot(
      favorites: {
        for (final e in mergedFav.entries)
          e.key: DsFav.fromJson(e.value),
      },
      histories: mergedHist,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );

    await onMerged(merged);

    // 3) 推远端（409/404 时先 MKCOL 父目录再重试）
    final payload = merged.toJsonString();
    Future<int> putOnce() async {
      final r = await _client.put(
        target,
        headers: {...headers, 'Content-Type': 'application/json; charset=utf-8'},
        body: payload,
      ).timeout(const Duration(seconds: 30));
      return r.statusCode;
    }

    var putCode = await putOnce();
    if (putCode == 409 || putCode == 404) {
      for (final dir in _parentDirs(url, path)) {
        try {
          await _client
              .send(http.Request('MKCOL', dir)..headers.addAll(headers),)
              .timeout(const Duration(seconds: 15));
        } catch (_) {
          // 目录已存在或无权限建目录都忽略，以重试 PUT 结果为准。
        }
      }
      putCode = await putOnce();
    }
    if (putCode == 401 || putCode == 403) {
      throw FormatException('WebDAV 账号或密码错误（HTTP $putCode）');
    }
    if (putCode < 200 || putCode >= 300) {
      throw FormatException('上传远端失败（HTTP $putCode）');
    }

    return DsSyncResult(
      pulled: pulled,
      dropped: dropped,
      pushed: pushed,
      total: mergedFav.length,
      remoteCreated: !remoteExists,
    );
  }

  void close() => _client.close();
}

/// WebDAV 配置持久化（shared_preferences，跨会话保留）。
class DsWebDavConfig {
  DsWebDavConfig._();

  static const _url = 'ds_webdav_url';
  static const _user = 'ds_webdav_user';
  static const _pass = 'ds_webdav_pass';
  static const _path = 'ds_webdav_path';
  static const _base = 'ds_webdav_base';
  static const _last = 'ds_webdav_last_sync';

  static Future<DsWebDavConfigData> load() async {
    final p = await SharedPreferences.getInstance();
    return DsWebDavConfigData(
      url: p.getString(_url) ?? '',
      user: p.getString(_user) ?? '',
      password: p.getString(_pass) ?? '',
      path: p.getString(_path) ?? 'dsplayer/favorites.json',
      baseJson: p.getString(_base) ?? '',
      lastSyncMs: p.getInt(_last) ?? 0,
    );
  }

  static Future<void> save({
    required String url,
    required String user,
    required String password,
    required String path,
  }) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_url, url.trim());
    await p.setString(_user, user.trim());
    await p.setString(_pass, password);
    await p.setString(_path, path.trim().isEmpty ? 'dsplayer/favorites.json' : path.trim());
  }

  static Future<void> saveBase(String baseJson) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_base, baseJson);
    await p.setInt(_last, DateTime.now().millisecondsSinceEpoch);
  }

  static Future<void> clear() async {
    final p = await SharedPreferences.getInstance();
    await p.remove(_url);
    await p.remove(_user);
    await p.remove(_pass);
    await p.remove(_path);
    await p.remove(_base);
    await p.remove(_last);
  }
}

class DsWebDavConfigData {
  const DsWebDavConfigData({
    required this.url,
    required this.user,
    required this.password,
    required this.path,
    this.baseJson = '',
    this.lastSyncMs = 0,
  });

  final String url;
  final String user;
  final String password;
  final String path;
  final String baseJson;
  final int lastSyncMs;

  bool get configured => url.trim().isNotEmpty && user.trim().isNotEmpty;
}
