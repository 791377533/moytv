import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'core_bridge.dart';

/// Windows 桌面端的 Python 桥：以子进程方式运行随安装包附带的
/// `python/python.exe windows/py_host.py`，通过 stdin/stdout 的 JSON 行
/// 与宿主通信。协议与移动端 MethodChannel `moyi/pybridge` 对齐，
/// 由 [PyBridge] 在 Windows 分支上调用本类。
///
/// 进程为懒启动单例；所有调用经 [_queue] 串行化（Python 宿主是单线程
/// stdio 循环），保证「写请求 -> 读响应」一一对应。进程崩溃或超时后
/// 自动重启，避免一次蜘蛛异常让整个桥永久失效。
class WindowsPyHost {
  WindowsPyHost._();

  static Process? _process;
  static StreamSubscription<String>? _lines;
  static final Queue<_Pending> _pending = Queue<_Pending>();
  static String? _buffer;
  static Future<Process>? _starting;
  static bool _ready = false;

  /// 状态探测/启动超时。
  static const startTimeout = Duration(seconds: 12);
  static const callTimeout = Duration(seconds: 75);

  /// 供测试注入 python 可执行文件路径；为空时按安装包布局自动定位。
  static String? executableOverride;

  /// 供测试注入 host 脚本路径；为空时按安装包布局自动定位。
  static String? scriptOverride;

  /// 测试缝：清掉进程与在途请求。
  static void resetForTest() {
    _pending.clear();
    _lines?.cancel();
    _lines = null;
    _process?.kill();
    _process = null;
    _starting = null;
    _ready = false;
    _buffer = null;
  }

  /// 定位 python.exe 与 py_host.py。
  /// 安装包布局：`<AppDir>/python/python.exe`、`<AppDir>/python/py_host.py`。
  static (String exe, String script) _paths() {
    if (executableOverride != null && scriptOverride != null) {
      return (executableOverride!, scriptOverride!);
    }
    final exeDir = File(Platform.resolvedExecutable).parent;
    final candidates = <Directory>[
      Directory('${exeDir.path}${Platform.pathSeparator}python'),
      Directory('${Directory.current.path}${Platform.pathSeparator}python'),
    ];
    for (final dir in candidates) {
      final exe = File('${dir.path}${Platform.pathSeparator}python.exe');
      final script = File('${dir.path}${Platform.pathSeparator}py_host.py');
      if (exe.existsSync() && script.existsSync()) {
        return (exe.path, script.path);
      }
    }
    throw AppFailure(
      '安装包未包含 Python 运行时（python/python.exe 缺失）',
    );
  }

  static Future<bool> available() async {
    try {
      await _ensureStarted();
      final resp = await _send({'op': 'status'}, timeout: startTimeout);
      return resp['ok'] == true && resp['available'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<String> pythonVersion() async {
    try {
      final resp = await _send({'op': 'status'}, timeout: startTimeout);
      return resp['python']?.toString() ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<String> validate(String source) async {
    final resp = await _send(
      {'op': 'validate', 'source': source},
      timeout: const Duration(seconds: 35),
    );
    return resp['raw']?.toString() ?? '{}';
  }

  static Future<String> call(String path, Map<String, dynamic> request) async {
    final resp = await _send(
      {'op': 'call', 'path': path, 'request': request},
      timeout: callTimeout,
    );
    return resp['raw']?.toString() ?? '{}';
  }

  static Future<String> dispose(String path) async {
    try {
      final resp = await _send(
        {'op': 'dispose', 'path': path},
        timeout: const Duration(seconds: 10),
      );
      return resp['raw']?.toString() ?? '{}';
    } catch (_) {
      return '{"ok":true}';
    }
  }

  static Future<String> disposeAll() async {
    try {
      final resp = await _send(
        {'op': 'disposeAll'},
        timeout: const Duration(seconds: 10),
      );
      return resp['raw']?.toString() ?? '{}';
    } catch (_) {
      return '{"ok":true}';
    }
  }

  static Future<Process> _ensureStarted() {
    final process = _process;
    if (process != null && !_killed(process)) return Future.value(process);
    final starting = _starting;
    if (starting != null) return starting;
    final future = _start();
    _starting = future;
    return future;
  }

  static bool _killed(Process p) {
    // Process 没有存活标志；退出码为 null 表示仍可能活着。
    // 真正死亡会在 _onLine/stderr 处触发 _invalidate。
    return false;
  }

  static Future<Process> _start() async {
    final paths = _paths();
    final process = await Process.start(
      paths.$1,
      [paths.$2],
      workingDirectory: File(paths.$1).parent.path,
      environment: const {
        'PYTHONIOENCODING': 'utf-8',
        'PYTHONUNBUFFERED': '1',
      },
    );
    _process = process;
    _ready = false;
    _buffer = '';
    _lines?.cancel();
    _lines = utf8.decoder
        .bind(process.stdout)
        .transform(const LineSplitter())
        .listen(_onLine, onError: (_) => _invalidate(), onDone: _invalidate);
    process.stderr.drain<void>();
    process.exitCode.then((_) => _invalidate());

    // 等宿主发来的首行 ready 信号。
    final ready = Completer<void>();
    final timer = Timer(startTimeout, () {
      if (!ready.isCompleted) {
        ready.completeError(AppFailure('Python 宿主启动超时'));
      }
    });
    // 临时监听：首行 ready 由 _onLine 处理并置 _ready。
    _readyWaiter = ready;
    try {
      await ready.future;
      return process;
    } finally {
      timer.cancel();
      _readyWaiter = null;
      _starting = null;
    }
  }

  static Completer<void>? _readyWaiter;

  static void _onLine(String line) {
    final bufferLine = _buffer == null || _buffer!.isEmpty
        ? line
        : _buffer! + line;
    _buffer = null;
    // 首行 ready 信号（不是对请求的回应）。
    if (!_ready) {
      _ready = true;
      _readyWaiter?.complete();
      return;
    }
    Map<String, dynamic> decoded;
    try {
      decoded = Map<String, dynamic>.from(
        jsonDecode(bufferLine) as Map,
      );
    } catch (_) {
      return;
    }
    if (_pending.isEmpty) return;
    final item = _pending.removeFirst();
    if (!item.completer.isCompleted) item.completer.complete(decoded);
  }

  static void _invalidate() {
    _lines?.cancel();
    _lines = null;
    _process = null;
    _ready = false;
    _starting = null;
    _buffer = null;
    final error = AppFailure('Python 宿主进程已退出');
    while (_pending.isNotEmpty) {
      final item = _pending.removeFirst();
      if (!item.completer.isCompleted) item.completer.completeError(error);
    }
  }

  static Future<Map<String, dynamic>> _send(
    Map<String, dynamic> request, {
    required Duration timeout,
  }) async {
    await _ensureStarted();
    final process = _process;
    if (process == null) throw AppFailure('Python 宿主不可用');
    final completer = Completer<Map<String, dynamic>>();
    final item = _Pending(completer, timeout);
    _pending.addLast(item);
    process.stdin.writeln(jsonEncode(request));
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          _pending.remove(item);
          // 超时说明宿主可能卡在蜘蛛里，重启进程恢复干净状态。
          _invalidate();
          throw AppFailure('Python 桥调用超时（${timeout.inSeconds} 秒）');
        },
      );
    } on AppFailure {
      rethrow;
    } catch (error) {
      throw AppFailure('Python 桥调用失败：$error');
    }
  }
}

class _Pending {
  _Pending(this.completer, this.timeout);
  final Completer<Map<String, dynamic>> completer;
  final Duration timeout;
}
