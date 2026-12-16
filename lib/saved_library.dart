import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';

import 'app_layout.dart';
import 'catalog_sort.dart';
import 'core_bridge.dart';
import 'drama_actions.dart';
import 'dsplayer_sync.dart';
import 'follow_state.dart';
import 'ios_dialogs.dart';
import 'local_store.dart';
import 'models.dart';
import 'remote_widgets.dart';
import 'source_badge.dart';
import 'widgets.dart';

class SavedLibrary extends StatefulWidget {
  const SavedLibrary({
    super.key,
    required this.repository,
    required this.store,
    required this.history,
    required this.onOpen,
    required this.onContinue,
    this.remoteAutofocus = false,
    this.onExitLeft,
    this.onExitUp,
  });

  final AppRepository repository;
  final LocalStore store;
  final bool history;
  final ValueChanged<Drama> onOpen;
  final ValueChanged<Drama> onContinue;
  final bool remoteAutofocus;
  final VoidCallback? onExitLeft;
  final VoidCallback? onExitUp;

  @override
  State<SavedLibrary> createState() => _SavedLibraryState();
}

class _SavedLibraryState extends State<SavedLibrary> {
  final _search = TextEditingController();
  String _filter = '';
  bool _syncing = false;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    // 用户 2026-12-16 令：打开收藏时自动更新最新剧集。延后一帧，
    // 避免 build 期间改 store / 阻塞首屏；失败的单部静默保留旧集数。
    if (!widget.history) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_refreshFavorites(quiet: true));
      });
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
    );
  }

  /// 从本机选择 favorites.json 导入（ds_player 通用格式）。
  Future<void> _importJson() async {
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json'],
      );
      if (files.isEmpty) return;
      final bytes = await files.first.readAsBytes();
      final snapshot = DsSnapshot.parse(utf8.decode(bytes));
      final added = await widget.store.importDsSnapshot(snapshot);
      _toast('导入完成：新增 $added 部收藏');
    } catch (error) {
      _toast('导入失败：$error');
    }
  }

  /// 导出当前追剧为 ds_player 通用 favorites.json。
  Future<void> _exportJson() async {
    try {
      final json = widget.store.exportDsFavoriteJson();
      final saved = await FilePicker.saveFile(
        fileName: 'favorites.json',
        bytes: Uint8List.fromList(utf8.encode(json)),
        mimeType: 'application/json',
      );
      if (saved != null) _toast('已导出收藏到 $saved');
    } catch (error) {
      _toast('导出失败：$error');
    }
  }

  /// 配置 WebDAV 并立即同步一次。
  Future<void> _webdavSync() async {
    final cfg = await DsWebDavConfig.load();
    final urlCtrl = TextEditingController(text: cfg.url);
    final userCtrl = TextEditingController(text: cfg.user);
    final passCtrl = TextEditingController(text: cfg.password);
    final pathCtrl = TextEditingController(text: cfg.path);
    if (!mounted) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('WebDAV 收藏同步', style: TextStyle(fontSize: 14)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '填写与 ds_player 相同的地址和账号，两端即可共用同一份 favorites.json。',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: urlCtrl,
                decoration: const InputDecoration(
                  labelText: 'WebDAV 地址',
                  hintText: 'https://dav.example.com/remote.php/dav/files/user',
                ),
              ),
              TextField(
                controller: userCtrl,
                decoration: const InputDecoration(labelText: '账号'),
              ),
              TextField(
                controller: passCtrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: '密码'),
              ),
              TextField(
                controller: pathCtrl,
                decoration: const InputDecoration(
                  labelText: '远端路径',
                  hintText: 'dsplayer/favorites.json',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存并同步'),
          ),
        ],
      ),
    );
    if (accepted != true) {
      urlCtrl.dispose();
      userCtrl.dispose();
      passCtrl.dispose();
      pathCtrl.dispose();
      return;
    }
    await DsWebDavConfig.save(
      url: urlCtrl.text,
      user: userCtrl.text,
      password: passCtrl.text,
      path: pathCtrl.text,
    );
    urlCtrl.dispose();
    userCtrl.dispose();
    passCtrl.dispose();
    pathCtrl.dispose();
    await _doSync();
  }

  Future<void> _doSync() async {
    if (_syncing) return;
    final cfg = await DsWebDavConfig.load();
    if (!cfg.configured) {
      _toast('请先在 WebDAV 同步里填写地址和账号');
      return;
    }
    setState(() => _syncing = true);
    final sync = DsWebDavSync(
      url: cfg.url,
      user: cfg.user,
      password: cfg.password,
      path: cfg.path,
    );
    try {
      final local = DsSnapshot.parse(widget.store.exportDsFavoriteJson());
      final result = await sync.sync(
        local: local,
        baseJson: cfg.baseJson,
        onMerged: (merged) async {
          await widget.store.importDsSnapshot(merged);
          await DsWebDavConfig.saveBase(
            jsonEncode({
              'favorites': {
                for (final e in merged.favorites.entries) e.key: e.value.toJson(),
              },
              'histories': merged.histories,
            }),
          );
        },
      );
      _toast(result.toString());
    } catch (error) {
      _toast('同步失败：$error');
    } finally {
      sync.close();
      if (mounted) setState(() => _syncing = false);
    }
  }

  /// 追剧页操作区：导入 / 导出 / WebDAV 同步。
  Widget _syncActions() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    child: Wrap(
      spacing: 8,
      children: [
        OutlinedButton.icon(
          key: const ValueKey('ds-import'),
          onPressed: _importJson,
          icon: const Icon(Icons.file_upload_outlined, size: 18),
          label: const Text('导入收藏'),
        ),
        OutlinedButton.icon(
          key: const ValueKey('ds-export'),
          onPressed: _exportJson,
          icon: const Icon(Icons.file_download_outlined, size: 18),
          label: const Text('导出收藏'),
        ),
        OutlinedButton.icon(
          key: const ValueKey('ds-webdav'),
          onPressed: _syncing ? null : _webdavSync,
          icon: Icon(
            _syncing ? Icons.sync_problem : Icons.cloud_sync_outlined,
            size: 18,
          ),
          label: Text(_syncing ? '同步中…' : 'WebDAV 同步'),
        ),
        // 用户 2026-12-16 令：手动更新全部收藏的最新剧集。
        OutlinedButton.icon(
          key: const ValueKey('ds-refresh'),
          onPressed: _refreshing ? null : () => unawaited(_refreshFavorites()),
          icon: const Icon(Icons.update_rounded, size: 18),
          label: Text(_refreshing ? '更新中…' : '更新'),
        ),
      ],
    ),
  );

  Future<void> _clearHistory() async {
    final epoch = widget.store.profileEpoch;
    final accepted = await confirmAction(
      context,
      title: '清空观看记录？',
      message: '这会删除当前用户的观看进度，追剧状态和手动已看标记会保留。',
      confirm: '清空',
      destructive: true,
    );
    if (accepted && mounted && epoch == widget.store.profileEpoch) {
      await saveUserChange(context, widget.store.clearHistory);
    }
  }

  /// 逐部拉取收藏详情，用最新集数刷新追剧状态（knownEpisodes）。
  /// 详情里 episodes 是最新可播总数；只把「确实变多」的剧写回，
  /// 失败的保留旧数据。quiet=true 时用于打开自动更新，不弹成功提示。
  Future<void> _refreshFavorites({bool quiet = false}) async {
    if (_refreshing || widget.history || !mounted) return;
    final epoch = widget.store.profileEpoch;
    final favorites = widget.store.favorites.toList();
    if (favorites.isEmpty) return;
    setState(() => _refreshing = true);
    var updated = 0;
    try {
      for (final drama in favorites) {
        if (!mounted || epoch != widget.store.profileEpoch) break;
        try {
          final detail = await widget.repository.detail(drama);
          final count = detail.episodes.length;
          if (count <= drama.episodes) continue;
          final fresh = drama.merge(
            Drama(
              id: drama.id,
              source: drama.source,
              title: '',
              episodes: count,
            ),
          );
          await saveUserChange(
            context,
            () => widget.store.refreshDramas([fresh]),
          );
          updated++;
        } catch (_) {
          // 单部拉取失败不影响其它剧，保留旧集数。
        }
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
    if (!quiet && mounted) {
      _toast(updated > 0 ? '已更新 $updated 部剧的最新剧集' : '暂无更新');
    }
  }

  void _actions(Drama drama) => showDramaActions(
    context,
    drama: drama,
    store: widget.store,
    history: widget.history,
    onContinue: () => widget.onContinue(drama),
  );

  /// 追剧卡片三段角标（用户 2026-12-16 令）：
  /// 看到 N 集 → 右下角；更新至 N 集 → 另起一排、在看到上面；
  /// 新 N 集 → 右上角。缺任一段就只显示能确定的段，绝不编造数字。
  ///
  /// 「看到」优先取真实观看记录 [watched.episode]，收藏状态 readEpisodes
  /// 只作兜底——历史导入的 readEpisodes 常与实际播放进度不一致，用户反馈
  ///「实际看到 N 集跟收藏里的不一致」即源于此，统一以实际进度为准。
  ({String? seen, String? known, String? fresh}) _followBadgeParts(
    FollowState? state,
    WatchEntry? watched,
  ) {
    final read = (watched != null && watched.episode > 0)
        ? watched.episode
        : state?.readEpisodes;
    final known = state?.knownEpisodes;
    final seen = read != null && read > 0 ? '看到 $read 集' : null;
    final knownText = known != null && known > 0 ? '更新至 $known 集' : null;
    final fresh =
        known != null && read != null && known > read
            ? '新 ${known - read} 集'
            : null;
    if (seen == null && knownText == null && fresh == null && state != null) {
      return (
        seen: '${state.label}${state.hasUpdates ? ' · ${state.updateLabel}' : ''}',
        known: null,
        fresh: null,
      );
    }
    return (seen: seen, known: knownText, fresh: fresh);
  }

  Widget _badgeChip(String text, {Color? color, double fontSize = 10}) =>
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        decoration: BoxDecoration(
          color: color ?? Colors.black.withValues(alpha: .72),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: Colors.white, fontSize: fontSize),
        ),
      );

  /// 新集数：与 [_followBadgeParts] 同一口径（实际观看进度优先）。
  int _newCount(FollowState? state, WatchEntry? watched) {
    final read = (watched != null && watched.episode > 0)
        ? watched.episode
        : state?.readEpisodes;
    final known = state?.knownEpisodes ?? 0;
    return read != null && known > read ? known - read : 0;
  }

  Widget _followBadges(FollowState? state, WatchEntry? watched) {
    final parts = _followBadgeParts(state, watched);
    if (parts.seen == null && parts.known == null && parts.fresh == null) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    return Positioned.fill(
      child: Stack(
        children: [
          if (parts.fresh != null)
            Positioned(
              top: 6,
              // 躲开右上角的「更多」按钮（约 40 宽）。
              right: 46,
              child: _badgeChip(
                parts.fresh!,
                color: theme.colorScheme.error.withValues(alpha: .92),
              ),
            ),
          if (parts.known != null)
            Positioned(right: 6, bottom: 34, child: _badgeChip(parts.known!)),
          if (parts.seen != null)
            Positioned(right: 6, bottom: 6, child: _badgeChip(parts.seen!)),
        ],
      ),
    );
  }

  Widget _tile(Drama drama, {FocusNode? focusNode, VoidCallback? onFocus}) {
    final watched = widget.store.watched(drama.id);
    final state = widget.store.following(drama.id);
    final followBadges = _followBadges(state, watched);
    final tile = DramaTile(
      key: ValueKey('saved-${drama.id}'),
      drama: drama,
      repository: widget.repository,
      focusNode: focusNode,
      onFocus: onFocus,
      onTap: () => widget.onOpen(drama),
      onMore: () => _actions(drama),
      actions: DramaActionButton(
        drama: drama,
        onPressed: () => _actions(drama),
      ),
      followBadges: followBadges,
      subtitle: watched == null
          ? SourceSite.byId(drama.source).name
          : '第 ${watched.episode} 集 · ${formatPosition(watched.position)}',
    );
    // 源徽标叠在卡片右上角、“更多”按钮下方；IgnorePointer 让点按
    // 原样落到卡片上，点卡进详情的行为不变。
    if (SourceBadge.displayNameFor(drama.source) == null) return tile;
    return Stack(
      children: [
        tile,
        Positioned(
          top: SourceBadge.topOffset,
          right: SourceBadge.rightOffset,
          child: IgnorePointer(child: SourceBadge(sourceId: drama.source)),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.store,
    builder: (context, _) {
      final history = widget.store.history;
      final all = widget.history
          ? history.map((entry) => entry.drama).toList()
          : widget.store.favorites;
      final items = all.where((drama) {
        if (!matchesDramaQuery(drama, _search.text)) return false;
        final state = widget.store.following(drama.id);
        return widget.history ||
            _filter.isEmpty ||
            (_filter == 'updates'
                ? state?.hasUpdates == true ||
                    _newCount(state, widget.store.watched(drama.id)) > 0
                : state?.status.name == _filter);
      }).toList();
      // 用户 2026-12-16 令：有更新的排最上面，按新集数最大降序。
      if (!widget.history) {
        items.sort((a, b) {
          final na = _newCount(
            widget.store.following(a.id),
            widget.store.watched(a.id),
          );
          final nb = _newCount(
            widget.store.following(b.id),
            widget.store.watched(b.id),
          );
          return nb.compareTo(na);
        });
      }
      final ids = items.map((drama) => drama.id).toSet();
      final resume = history
          .where(
            (entry) =>
                ids.contains(entry.drama.id) &&
                (!entry.finished ||
                    entry.drama.episodes <= 0 ||
                    entry.episode < entry.drama.episodes),
          )
          .firstOrNull;
      final header = [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '${widget.history ? '最近观看' : '我的追剧'} · ${all.length}',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              if (widget.history && all.isNotEmpty)
                IconButton(
                  tooltip: '清空观看记录',
                  onPressed: _clearHistory,
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: RemoteTextInput(
            child: TextField(
              key: ValueKey(
                widget.history ? 'history-search' : 'favorites-search',
              ),
              controller: _search,
              onChanged: (_) => setState(() {}),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: widget.history ? '搜索观看记录' : '搜索追剧',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空搜索',
                        onPressed: () => setState(_search.clear),
                        icon: const Icon(Icons.close_rounded),
                      ),
              ),
            ),
          ),
        ),
        if (!widget.history)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                for (final filter in [
                  ('', '全部'),
                  for (final status in FollowStatus.values)
                    (status.name, status.label),
                  ('updates', '有更新'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      key: ValueKey('follow-filter-${filter.$1}'),
                      label: Text(filter.$2),
                      selected: _filter == filter.$1,
                      onSelected: (_) => setState(() => _filter = filter.$1),
                    ),
                  ),
              ],
            ),
          ),
        // ds_player 收藏通用：导入/导出 favorites.json + WebDAV 三路同步。
        if (!widget.history) _syncActions(),
        if (resume != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Card(
              margin: EdgeInsets.zero,
              child: ListTile(
                key: const ValueKey('continue-watching'),
                leading: const Icon(Icons.play_circle_outline),
                title: Text(
                  '继续观看 · ${resume.drama.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '第 ${resume.episode} 集 · ${formatPosition(resume.position)}',
                ),
                onTap: () => widget.onContinue(resume.drama),
              ),
            ),
          ),
      ];
      final empty = StatusPanel(
        title: all.isEmpty
            ? widget.history
                  ? '还没有观看记录'
                  : '还没有追剧'
            : '没有匹配的记录',
        message: all.isEmpty ? '去发现页，挑一部喜欢的短剧。' : '可以更换搜索词或筛选条件。',
        icon: widget.history
            ? Icons.history_rounded
            : Icons.bookmark_border_rounded,
      );
      return LayoutBuilder(
        builder: (context, constraints) {
          if (AppLayout.isTelevision(context)) {
            final columns = ((constraints.maxWidth - 36) / 150).floor().clamp(
              1,
              8,
            );
            final tileWidth =
                (constraints.maxWidth - 36 - (columns - 1) * 14) / columns;
            return Column(
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: constraints.maxHeight * .5,
                  ),
                  child: SingleChildScrollView(child: Column(children: header)),
                ),
                Expanded(
                  child: items.isEmpty
                      ? empty
                      : RemoteGrid(
                          key: ValueKey(
                            'saved-tv-${widget.history}-$_filter-${_search.text}',
                          ),
                          itemKeys: items.map((item) => item.id).toList(),
                          columns: columns,
                          itemExtent:
                              DramaTile.extentFor(context, tileWidth - 14) + 14,
                          autofocus: widget.remoteAutofocus,
                          onExitLeft: widget.onExitLeft,
                          onExitUp: widget.onExitUp,
                          itemBuilder: (_, index, node, onFocus) => _tile(
                            items[index],
                            focusNode: node,
                            onFocus: onFocus,
                          ),
                        ),
                ),
              ],
            );
          }
          final padding = constraints.maxWidth < 600 ? 16.0 : 24.0;
          return CustomScrollView(
            key: PageStorageKey(
              'saved-${widget.history}-$_filter-${_search.text}',
            ),
            slivers: [
              SliverToBoxAdapter(child: Column(children: header)),
              if (items.isEmpty)
                SliverFillRemaining(hasScrollBody: false, child: empty)
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    padding,
                    0,
                    padding,
                    20 + MediaQuery.paddingOf(context).bottom,
                  ),
                  sliver: SliverGrid(
                    gridDelegate: dramaGridDelegate(
                      context,
                      constraints.maxWidth - 2 * padding,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (_, index) => _tile(items[index]),
                      childCount: items.length,
                    ),
                  ),
                ),
            ],
          );
        },
      );
    },
  );
}
