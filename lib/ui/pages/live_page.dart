import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/live/live_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/source_manager.dart';
import '../theme/cupo_theme.dart';
import '../widgets/tv_focusable.dart';
import 'player_page.dart';
import '../widgets/cupo_dialogs.dart';

/// Live TV tab: playlists auto-detected from cat configs (`lives` / 直播站)
/// plus user-imported M3U/TXT URLs (persisted locally). Channels play
/// through the regular VOD player with the channel list as its episode
/// drawer, so D-Pad channel switching reuses the existing OSD.
class LivePage extends StatefulWidget {
  const LivePage({super.key, required this.sourceManager});

  final SourceManager sourceManager;

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  String _selectedSourceUrl = '';
  String _selectedGroup = '';
  List<LiveChannel> _channels = const [];
  bool _loading = false;
  String _error = '';
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    widget.sourceManager.addListener(_onManagerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureLoaded());
  }

  @override
  void dispose() {
    widget.sourceManager.removeListener(_onManagerChanged);
    super.dispose();
  }

  void _onManagerChanged() {
    if (!mounted) return;
    setState(() {});
    _ensureLoaded();
  }

  LiveSourceConfig? get _selectedSource {
    final sources = widget.sourceManager.liveSources;
    for (final s in sources) {
      if (s.url == _selectedSourceUrl) return s;
    }
    return sources.firstOrNull;
  }

  void _ensureLoaded() {
    final source = _selectedSource;
    if (source == null) return;
    if (_selectedSourceUrl != source.url) {
      _selectedSourceUrl = source.url;
      _loadChannels(source);
    }
  }

  Future<void> _loadChannels(LiveSourceConfig source) async {
    final seq = ++_loadSeq;
    setState(() {
      _loading = true;
      _error = '';
      _selectedGroup = '';
    });
    try {
      final channels = await widget.sourceManager.fetchLiveChannels(source);
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _channels = channels;
        _loading = false;
        _error = channels.isEmpty ? '该直播源未解析到频道，请检查链接是否为 m3u/txt 播放列表。' : '';
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _channels = const [];
        _loading = false;
        _error = '直播源加载失败：$e';
      });
    }
  }

  List<String> get _groups {
    final seen = <String>{};
    return [
      for (final ch in _channels)
        if (ch.group.isNotEmpty && seen.add(ch.group)) ch.group,
    ];
  }

  List<LiveChannel> get _visibleChannels => _selectedGroup.isEmpty
      ? _channels
      : _channels.where((c) => c.group == _selectedGroup).toList();

  Future<void> _playChannel(LiveChannel channel) async {
    final source = _selectedSource;
    var groupChannels = _visibleChannels;
    var index = groupChannels.indexOf(channel);
    if (channel.isSpiderChannel) {
      // Spider live channel: resolve detail->play first, then hand
      // the player a direct stream (episode drawer = this channel).
      setState(() {
        _loading = true;
        _error = '';
      });
      try {
        final url = await widget.sourceManager.resolveLiveChannelUrl(channel);
        if (!mounted) return;
        final resolved = LiveChannel(
          name: channel.name,
          url: url,
          group: channel.group,
          logoUrl: channel.logoUrl,
        );
        groupChannels = [resolved];
        index = 0;
        channel = resolved;
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = '频道「${channel.name}」解析失败：$e';
        });
        return;
      }
      setState(() => _loading = false);
    }
    final vod = VodItem(
      id: 'live_${channel.url.hashCode}',
      siteKey: 'only_live',
      siteName: source?.name ?? '直播',
      title: channel.name,
      posterUrl: channel.logoUrl,
      remarks: channel.group,
      playSources: [
        PlaySource(
          name: source?.name ?? '直播',
          episodes: [
            for (final ch in groupChannels)
              PlayEpisode(name: ch.name, url: ch.url),
          ],
        ),
      ],
    );
    await Navigator.of(context).push(
      PlayerPage.route(
        PlayerPage.vod(
          sourceManager: widget.sourceManager,
          vod: vod,
          initialEpisodeIndex: index < 0 ? 0 : index,
        ),
      ),
    );
  }

  Future<void> _showImportDialog() async {
    final nameController = TextEditingController();
    final urlController = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => CupoAlertDialog(
        title: const Text('导入直播源'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: '名称（可选）',
                  hintText: '如：我的直播',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('live_import_url_field'),
                controller: urlController,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'm3u / txt 播放列表链接',
                  hintText: 'https://example.com/live.m3u',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('live_import_confirm_btn'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    final url = urlController.text.trim();
    final name = nameController.text.trim();
    nameController.dispose();
    urlController.dispose();
    if (confirmed != true || !mounted) return;
    if (url.isEmpty) { setState(()=>_error='链接为空，未导入。请粘贴 m3u/txt 直播列表链接。'); return; }
    if (!url.startsWith('http://') && !url.startsWith('https://')) { setState(()=>_error='链接格式不对，未导入。需以 http:// 或 https:// 开头。'); return; }
    // Validate by fetching once before persisting.
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final probe = LiveSourceConfig(name: name, url: url);
      final channels = await widget.sourceManager.fetchLiveChannels(probe);
      if (!mounted) return;
      if (channels.isEmpty) {
        setState(() {
          _loading = false;
          _error = '该链接未解析到频道，未导入。请确认是 m3u/txt 直播列表。';
        });
        return;
      }
      await widget.sourceManager.addLiveSource(name, url);
      if (!mounted) return;
      setState(() {
        _selectedSourceUrl = url;
        _channels = channels;
        _loading = false;
        _selectedGroup = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '直播源导入失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final viewPadding = MediaQuery.paddingOf(context);
    final hPad = isWide ? 32.0 : 16.0;
    final sources = widget.sourceManager.liveSources;
    final selected = _selectedSource;
    final columns = isWide
        ? (MediaQuery.sizeOf(context).width >= 1240 ? 6 : 5)
        : 3;

    return CustomScrollView(
      key: const PageStorageKey('cupo_live_scroll'),
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            hPad,
            18 + viewPadding.top,
            hPad + viewPadding.right,
            0,
          ),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.live_tv_rounded,
                      color: CupoColors.red,
                      size: 24,
                    ),
                    const SizedBox(width: 10),
                    const Text(
                      '直播',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        sources.isEmpty
                            ? '暂无直播源，点下方导入'
                            : '${sources.length} 个直播源 · ${_channels.length} 个频道',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
                if (sources.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        CupoFocusPill(key:const ValueKey('live_add_source_pill'), label:'＋ 导入', selected:false, autoSelectOnFocus:false, fontSize:13, onSelect:_showImportDialog),
                        const SizedBox(width: 8),
                        for (final source in sources) ...[
                          CupoFocusPill(
                            key: ValueKey('live_source_${source.url}'),
                            label: source.name,
                            selected: source.url == selected?.url,
                            autoSelectOnFocus: false,
                            fontSize: 13,
                            leading: Icon(
                              source.origin == LiveSourceOrigin.manual
                                  ? Icons.playlist_play_rounded
                                  : Icons.live_tv_rounded,
                              size: 15,
                              color: CupoColors.gold,
                            ),
                            trailing: source.origin == LiveSourceOrigin.manual
                                ? GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () async {
                                      await widget.sourceManager
                                          .removeLiveSource(source.url);
                                      if (mounted &&
                                          _selectedSourceUrl == source.url) {
                                        setState(() {
                                          _selectedSourceUrl = '';
                                          _channels = const [];
                                        });
                                        _ensureLoaded();
                                      }
                                    },
                                    child: const Padding(
                                      padding: EdgeInsets.all(2),
                                      child: Icon(
                                        Icons.close_rounded,
                                        size: 14,
                                        color: CupoColors.textMuted,
                                      ),
                                    ),
                                  )
                                : null,
                            onSelect: () {
                              setState(() => _selectedSourceUrl = source.url);
                              _loadChannels(source);
                            },
                          ),
                          const SizedBox(width: 8),
                        ],
                      ],
                    ),
                  ),
                ],
                if (_groups.length > 1) ...[
                  const SizedBox(height: 10),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        CupoFocusPill(
                          key: const ValueKey('live_group_all'),
                          label: '全部 (${_channels.length})',
                          selected: _selectedGroup.isEmpty,
                          autoSelectOnFocus: false,
                          fontSize: 12.5,
                          onSelect: () => setState(() => _selectedGroup = ''),
                        ),
                        for (final group in _groups) ...[
                          const SizedBox(width: 8),
                          CupoFocusPill(
                            key: ValueKey('live_group_$group'),
                            label:
                                '$group (${_channels.where((c) => c.group == group).length})',
                            selected: _selectedGroup == group,
                            autoSelectOnFocus: false,
                            fontSize: 12.5,
                            onSelect: () =>
                                setState(() => _selectedGroup = group),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 14),
              ],
            ),
          ),
        ),
        if (_loading)
          const SliverFillRemaining(hasScrollBody:false, child: Center(child: Column(mainAxisSize:MainAxisSize.min, children:[CircularProgressIndicator(color:CupoColors.red), SizedBox(height:12), Text('正在导入/加载直播源…', style:TextStyle(color:CupoColors.textSecondary))])))
        else if (_error.isNotEmpty && sources.isEmpty)
          SliverFillRemaining(hasScrollBody:false, child: Center(child: Padding(padding:EdgeInsets.all(hPad), child: Column(mainAxisSize:MainAxisSize.min, children:[Text(_error, textAlign:TextAlign.center, style:const TextStyle(color:CupoColors.red, fontSize:14)), const SizedBox(height:16), FilledButton.icon(key:const ValueKey('live_empty_import_btn'), onPressed:_showImportDialog, icon:const Icon(Icons.add_rounded,size:18), label:const Text('导入 m3u 直播源'))]))))
        else if (sources.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, viewPadding.bottom),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.live_tv_rounded,
                      size: 48,
                      color: CupoColors.textMuted,
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      '暂无直播源',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '导入 m3u/txt 直播列表链接即可观看。',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 13.5,
                        height: 1.55,
                      ),
                    ),
                    const SizedBox(height: 18),
                    FilledButton.icon(
                      key: const ValueKey('live_empty_import_btn'),
                      onPressed: _showImportDialog,
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('导入 m3u 直播源'),
                    ),
                  ],
                ),
              ),
            ),
          )
        else if (_loading)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: CircularProgressIndicator(color: CupoColors.red),
            ),
          )
        else if (_error.isNotEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, viewPadding.bottom),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _error,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 13.5,
                      ),
                    ),
                    const SizedBox(height: 14),
                    OutlinedButton.icon(
                      onPressed: selected == null
                          ? null
                          : () => _loadChannels(selected),
                      icon: const Icon(Icons.refresh_rounded, size: 17),
                      label: const Text('重试'),
                    ),
                  ],
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              hPad,
              0,
              hPad + viewPadding.right,
              32 + viewPadding.bottom,
            ),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 1.55,
              ),
              delegate: SliverChildBuilderDelegate((_, idx) {
                final channel = _visibleChannels[idx];
                return CupoFocusableBox(
                  key: ValueKey('live_channel_${channel.name}_$idx'),
                  onTap: () => _playChannel(channel),
                  builder: (_, focused, hovered) => AnimatedContainer(
                    duration: const Duration(milliseconds: 140),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: focused || hovered
                          ? CupoColors.surfaceElevated
                          : CupoColors.surface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: focused ? Colors.white : CupoColors.hairline,
                        width: focused ? 1.8 : 1,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: const BoxDecoration(
                                color: CupoColors.red,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                channel.group.isEmpty ? '直播' : channel.group,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CupoColors.textMuted,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          channel.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: focused
                                ? Colors.white
                                : CupoColors.textPrimary,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            height: 1.25,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }, childCount: _visibleChannels.length),
            ),
          ),
      ],
    );
  }
}
