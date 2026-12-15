from pathlib import Path


def sub(path, old, new):
    p = Path(path)
    text = p.read_text(encoding="utf-8")
    if old not in text:
        raise SystemExit("NOT FOUND in %s: %s" % (path, old[:80]))
    p.write_text(text.replace(old, new, 1), encoding="utf-8")
    print("patched", path)


def drop_block(path, block):
    p = Path(path)
    text = p.read_text(encoding="utf-8")
    if block not in text:
        raise SystemExit("BLOCK NOT FOUND in %s" % path)
    p.write_text(text.replace(block, "", 1), encoding="utf-8")
    print("trimmed", path)


sub(
    "lib/playback_preferences.dart",
    "const playbackSpeeds = [.5, .75, 1.0, 1.25, 1.5, 2.0, 3.0];",
    "const playbackSpeeds = [.5, .75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0];",
)

sub(
    "lib/home_screen.dart",
    """  void _onRailSelected(int index) {\n    switch (index) {\n      case 0:\n        _setZone(HomeZone.library);\n      case 1:\n        _setZone(HomeZone.live);""",
    """  void _onRailSelected(int index) {\n    switch (index) {\n      case 0:\n        // “我的/网盘/小程序/演员库/游戏区”都是片库区内的请求态，_zone 仍是\n        // library。若直接 _setZone(library) 会因同区提前返回、不清请求态，\n        // 导致从“我的”点片库没反应（必须先点直播再点片库）。统一走底部\n        // Tab 的同一口径：先把所有请求态清掉，再 _setZone。\n        _onBottomTab(0);\n      case 1:\n        _setZone(HomeZone.live);""",
)

sub(
    "lib/detail_screen.dart",
    """    final appBar = _embeddedFullscreen\n        ? null\n        : AppBar(\n            // 内嵌播放器打开时只留播放器左上角的常驻返回钮（关播放器\n            // 回海报），顶栏不重复画返回箭头；关闭后恢复顶栏返回。\n            automaticallyImplyLeading: _embeddedIndex == null,\n            toolbarHeight: television ? 64 : null,\n            title: Text(drama.title, overflow: TextOverflow.ellipsis),\n            actions: [\n              RefreshAction(\n                loading: _loading,\n                tooltip: '更新剧集信息',\n                onPressed: allowed ? _load : null,\n              ),\n            ],\n          );""",
    """    final favorited = widget.store.following(drama.id) != null;\n    final appBar = _embeddedFullscreen\n        ? null\n        : AppBar(\n            // 常驻显式返回钮（用户 2026-12-15 令：详情页必须有返回按钮）。\n            // 原来依赖 automaticallyImplyLeading，从全屏流/内嵌态进入时会被\n            // 隐藏，导致详情页无返回键、只能靠系统返回。这里固定画一个。\n            automaticallyImplyLeading: false,\n            leading: IconButton(\n              key: const ValueKey('detail-back'),\n              tooltip: '返回',\n              icon: const Icon(Icons.arrow_back),\n              onPressed: () => Navigator.of(context).maybePop(),\n            ),\n            toolbarHeight: television ? 64 : null,\n            title: Text(drama.title, overflow: TextOverflow.ellipsis),\n            actions: [\n              // 收藏剧集（追剧）：与“我的-追剧”共用 store.toggleFavorite。\n              IconButton(\n                key: const ValueKey('detail-favorite'),\n                tooltip: favorited ? '取消收藏' : '收藏剧集',\n                icon: Icon(\n                  favorited ? Icons.bookmark : Icons.bookmark_border,\n                ),\n                onPressed: allowed\n                    ? () {\n                        unawaited(widget.store.toggleFavorite(drama));\n                        ScaffoldMessenger.of(context).showSnackBar(\n                          SnackBar(\n                            content: Text(\n                              favorited ? '已取消收藏' : '已加入收藏',\n                            ),\n                            duration: const Duration(seconds: 2),\n                          ),\n                        );\n                      }\n                    : null,\n              ),\n              RefreshAction(\n                loading: _loading,\n                tooltip: '更新剧集信息',\n                onPressed: allowed ? _load : null,\n              ),\n            ],\n          );""",
)

drop_block(
    ".github/workflows/build-windows.yml",
    """      - name: 发布到 Release（每次构建覆盖更新固定 tag）\n        uses: softprops/action-gh-release@v2\n        with:\n          tag_name: build-windows-latest\n          name: Windows 构建产物（每次构建覆盖更新）\n          files: |\n            dist/windows/*.exe\n            dist/windows/*.zip\n            dist/windows/SHA256SUMS.txt\n          generate_release_notes: false\n\n      - name: 发布失败日志（便于排查）\n        if: failure()\n        uses: softprops/action-gh-release@v2\n        with:\n          tag_name: build-windows-logs\n          name: Windows 构建失败日志（每次覆盖）\n          files: win-build.log\n""",
)
sub(
    ".github/workflows/build-windows.yml",
    "          if-no-files-found: error\n",
    """          if-no-files-found: error\n\n      # 不发布到 Release（用户 2026-12-15 令）：产物只作为本次运行的\n      # Actions artifact 保留，需要时从 artifact 下载，不对外公开分发。\n\n      - name: 上传失败日志（便于排查）\n        if: failure()\n        uses: actions/upload-artifact@v4\n        with:\n          name: windows-build-logs-${{ github.run_number }}\n          path: win-build.log\n          retention-days: 7\n          if-no-files-found: ignore\n""",
)

sub(
    ".github/workflows/build-android.yml",
    """      - name: 发布到 Release（每次构建都更新固定 tag）\n        uses: softprops/action-gh-release@v2\n        with:\n          tag_name: build-latest\n          name: APK 构建产物（每次构建覆盖更新）\n          files: |\n            dist/android/*.apk\n            dist/android/SHA256SUMS.txt\n          generate_release_notes: false\n\n  ios:""",
    """      # 不发布到 Release（用户 2026-12-15 令）：产物只作为本次运行的\n      # Actions artifact 保留，需要时从 artifact 下载，不对外公开分发。\n\n  ios:""",
)

for cleanup in ("tools/apply_fixes.py", ".github/workflows/apply-fixes.yml"):
    try:
        Path(cleanup).unlink()
        print("removed", cleanup)
    except FileNotFoundError:
        pass

print("ALL FIXES APPLIED")
