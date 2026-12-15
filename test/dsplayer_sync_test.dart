import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:moyi/dsplayer_sync.dart';

void main() {
  group('DsSnapshot', () {
    test('解析 ds_player 真实结构并往返序列化', () {
      final sample = {
        'version': 2,
        'updatedAt': 1797303540234,
        'favorites': {
          'local_py_红果:7680041923452603454': {
            'site': {
              'key': 'local_py_红果',
              'api': '',
              'ext': '',
              'sourceType': 'py-local',
            },
            'vodId': '7680041923452603454',
            'vodName': '凡人修仙：寿元燃烧逆仙途第四季',
            'vodPic': 'https://p3-novel.byteimg.com/x.jpg',
            'vodRemarks': '全111集',
            'time': 1796208048548,
            'followInfo': {
              'playable': 453,
              'watched': 453,
              'checkedAt': 1797303535383,
            },
          },
        },
        'histories': {},
      };
      final snap = DsSnapshot.parse(jsonEncode(sample));
      expect(snap.version, 2);
      expect(snap.favorites.length, 1);
      final fav = snap.favorites['local_py_红果:7680041923452603454']!;
      expect(fav.vodName, '凡人修仙：寿元燃烧逆仙途第四季');
      expect(fav.playable, 453);
      expect(fav.watched, 453);
      expect(fav.time, 1796208048548);

      final round = DsSnapshot.parse(snap.toJsonString());
      expect(round.favorites.length, 1);
      expect(
        round.favorites['local_py_红果:7680041923452603454']!.vodName,
        fav.vodName,
      );
    });

    test('缺少 favorites 时抛 FormatException', () {
      expect(
        () => DsSnapshot.parse('{"version":2}'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('DsSiteKeyMap', () {
    test('前缀归一与名称匹配', () {
      expect(DsSiteKeyMap.dsName('local_py_红果'), '红果');
      // 中文蜘蛛名是可靠桥梁：ds 的 local_py_红果 <-> 蜘蛛名"红果"。
      expect(DsSiteKeyMap.matches('红果', 'local_py_红果'), isTrue);
      expect(DsSiteKeyMap.matches('local_py_红果', '红果'), isTrue);
      expect(DsSiteKeyMap.matches('路漫漫APP', 'local_py_路漫漫APP'), isTrue);
      expect(DsSiteKeyMap.matches('hongguo', 'local_py_路漫漫APP'), isFalse);
      // 纯拼音与中文无法自动互推，需显式映射表（见 siteName 映射配置）。
      expect(DsSiteKeyMap.matches('py_hongguo', 'local_py_红果'), isFalse);
    });
  });

  group('DsMerge', () {
    Map<String, dynamic> e(int time, [String name = 'x']) => {
      'time': time,
      'vodName': name,
    };

    test('首次同步按并集，冲突取新', () {
      final local = {'a': e(100, 'L'), 'b': e(200)};
      final remote = {'a': e(300, 'R'), 'c': e(150)};
      final merged = DsMerge.merge(null, local, remote);
      expect(merged.keys.toSet(), {'a', 'b', 'c'});
      expect(merged['a']!['vodName'], 'R');
      expect(merged['a']!['time'], 300);
    });

    test('有 base 时传播删除', () {
      final base = {'a': e(100), 'b': e(100)};
      final local = {'a': e(100)}; // 本地删了 b
      final remote = {'a': e(100), 'b': e(100)};
      final merged = DsMerge.merge(base, local, remote);
      expect(merged.containsKey('b'), isFalse);
      expect(merged.containsKey('a'), isTrue);
    });

    test('删除后另一端有新改动则保守保留', () {
      final Map<String, Map<String, dynamic>> base = {'a': e(100)};
      final Map<String, Map<String, dynamic>> local = {}; // 本地删了
      final remote = {'a': e(200)}; // 远端更新了
      final merged = DsMerge.merge(base, local, remote);
      expect(merged.containsKey('a'), isTrue);
      expect(merged['a']!['time'], 200);
    });
  });
}
