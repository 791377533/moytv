# -*- coding: utf-8 -*-
"""Windows Python 桥宿主：stdio JSON 行协议。

由 Flutter 桌面端以子进程方式启动（`python.exe py_host.py`）。
每行读入一个 JSON 请求，输出一行 JSON 响应（flush），协议与
Dart 侧 PyBridge 的 MethodChannel 调用一一对应：

  {"op":"status"}                       -> {"ok":true,"python":"3.11.9"}
  {"op":"validate","source":"..."}      -> validate_source_json 的结果字符串
  {"op":"call","path":"...","request":{...}}
                                        -> handle(path, jsonEncode(request)) 的结果
  {"op":"dispose","path":"..."}         -> dispose(path)
  {"op":"disposeAll"}                   -> dispose_all()

蜘蛛逻辑全部在 py_spider_host.py（与 Android/iOS 同一份），本文件只做
传输层，不碰蜘蛛执行细节。
"""
import json
import os
import sys
import traceback

# py_spider_host.py 与本文件同目录（打包时一起放进 bundle/python/）。
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import py_spider_host as H  # noqa: E402


def respond(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main():
    respond({"ok": True, "ready": True})
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            op = req.get("op", "")
            if op == "status":
                respond({
                    "ok": True,
                    "available": True,
                    "python": ".".join(str(v) for v in sys.version_info[:3]),
                })
            elif op == "validate":
                raw = H.validate_source_json(req.get("source", ""))
                respond({"ok": True, "raw": raw})
            elif op == "call":
                path = req.get("path", "")
                request = req.get("request", {})
                raw = H.handle(path, json.dumps(request, ensure_ascii=False))
                respond({"ok": True, "raw": raw})
            elif op == "dispose":
                raw = H.dispose(req.get("path", ""))
                respond({"ok": True, "raw": raw})
            elif op == "disposeAll":
                raw = H.dispose_all()
                respond({"ok": True, "raw": raw})
            elif op == "ping":
                respond({"ok": True, "pong": True})
            else:
                respond({"ok": False, "error": "未知操作: %s" % op})
        except Exception as error:  # noqa: BLE001
            respond({
                "ok": False,
                "error": "".join(
                    traceback.format_exception_only(type(error), error)
                ).strip(),
            })


if __name__ == "__main__":
    main()
