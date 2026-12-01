// ============================================================================
//  now_playing_screen.dart
//  v0.11.16+210:
//   - DJ mode ПОЛНОСТЬЮ УБРАН
//   - Вместо DJ — кнопка "Поделиться" (отправка файла текущего трека)
//   - CPU area chart (gradient + smoothing) — без изменений
//   - Remaining time на seek bar — без изменений
//   - Status dialog (accordion) — без изменений
// ============================================================================
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path/path.dart' as p;

import '../../core/l10n/generated/app_localizations.dart';
import '../../core/theme/retro_theme.dart';
import '../../core/utils/duration_format.dart';
import '../../domain/models/track.dart';
import '../providers/providers.dart';
import '../../services/crash_logger.dart';
import '../../services/playback_service.dart';
import '../widgets/playback_controls.dart';
import '../providers/skin_provider.dart';
import 'now_playing_winamp.dart';

class NowPlayingScreen extends ConsumerStatefulWidget {
  const NowPlayingScreen({super.key});
  @override
  ConsumerState<NowPlayingScreen> createState() => _NowPlayingScreenState();
}

class _NowPlayingScreenState extends ConsumerState<NowPlayingScreen> {
  bool _showPlaylist = true;
  final _playlistScrollController = ScrollController();
  int _lastScrolledIndex = -1;

  final DateTime _appStartTime = DateTime.now();

  final _cpuController = StreamController<double>.broadcast();
  final List<double> _cpuHistory = List.filled(30, 0.0);
  Timer? _cpuTimer;
  int _prevUtime = 0;
  int _prevStime = 0;

  @override
  void initState() { super.initState(); _startCpuMonitor(); }

  @override
  void dispose() {
    _cpuTimer?.cancel();
    _cpuController.close();
    _playlistScrollController.dispose();
    super.dispose();
  }

  void _startCpuMonitor() {
    _readCpuStat();
    _cpuTimer = Timer.periodic(const Duration(seconds: 3), (_) => _readCpuStat());
  }

    void _readCpuStat() {
    try {
      // /proc/self/stat — jiffies нашего процесса (utime + stime)
      final stat = File('/proc/self/stat').readAsStringSync();
      final lastParen = stat.lastIndexOf(') ');
      if (lastParen < 0) return;
      final fields = stat.substring(lastParen + 2).split(RegExp(r'\s+'));
      if (fields.length < 13) return;
      final utime = int.parse(fields[11]);
      final stime = int.parse(fields[12]);
      final processJiffies = utime + stime;

      if (_prevUtime > 0 || _prevStime > 0) {
        final processDelta = (processJiffies - (_prevUtime + _prevStime)).toDouble();
        // Нормализуем по числу ядер: processDelta это jiffies на ОДНОМ ядре за 1 сек.
        // clk_tck = 100 на ARM64 → 100 jiffies/sec = 100% одного ядра.
        // Делим на число ядер чтобы получить % от ВСЕГО CPU.
        // На 8-ядерном телефоне: 30 jiffies → 30/8 = 3.75% (реальная нагрузка).
        final cores = Platform.numberOfProcessors.toDouble().clamp(1.0, 16.0);
        final pct = (processDelta / cores).clamp(0.0, 100.0);
        _cpuController.add(pct);
        for (var i = 0; i < _cpuHistory.length - 1; i++) {
          _cpuHistory[i] = _cpuHistory[i + 1];
        }
        _cpuHistory[_cpuHistory.length - 1] = pct;
      }
      _prevUtime = utime;
      _prevStime = stime;
    } catch (_) {}
  }
  Color _cpuColor(double pct) {
    final p = pct.clamp(0.0, 100.0);
    if (p <= 50) {
      return Color.lerp(const Color(0xFF4CAF50), const Color(0xFFFFC107), p / 50)!;
    } else {
      return Color.lerp(const Color(0xFFFFC107), const Color(0xFFF44336), (p - 50) / 50)!;
    }
  }

  Map<String, int>? _readMemInfo() {
    try {
      final status = File('/proc/self/status').readAsStringSync();
      final rssMatch = RegExp(r'VmRSS:\s+(\d+)\s+kB').firstMatch(status);
      final vmsizeMatch = RegExp(r'VmSize:\s+(\d+)\s+kB').firstMatch(status);
      final threadsMatch = RegExp(r'Threads:\s+(\d+)').firstMatch(status);
      return {
        'rss': rssMatch != null ? int.parse(rssMatch.group(1)!) : 0,
        'vmsize': vmsizeMatch != null ? int.parse(vmsizeMatch.group(1)!) : 0,
        'threads': threadsMatch != null ? int.parse(threadsMatch.group(1)!) : 0,
      };
    } catch (_) { return null; }
  }

  Duration _readUptime() => DateTime.now().difference(_appStartTime);

  String _formatDuration(Duration d) {
    if (d.inHours > 0) return '${d.inHours}ч ${d.inMinutes.remainder(60)}м';
    if (d.inMinutes > 0) return '${d.inMinutes}м ${d.inSeconds.remainder(60)}с';
    return '${d.inSeconds}с';
  }

  void _showStatusDialog() {
    final mem = _readMemInfo();
    final uptime = _readUptime();
    final snap = ref.read(playbackSnapshotProvider).valueOrNull;
    final pos = ref.read(playbackPositionProvider).valueOrNull ?? Duration.zero;
    final currentTrack = snap?.current;
    final queueSize = snap?.queue.length ?? 0;
    final currentIndex = snap?.index ?? 0;
    final duration = snap?.duration ?? Duration.zero;
    final isPlaying = snap?.isPlaying ?? false;
    final p = Preset.of(context);
    final cpuHistoryCopy = List<double>.from(_cpuHistory);
    final uptimeStr = _formatDuration(uptime);

    showDialog<void>(
      context: context,
      builder: (ctx) => _StatusDialog(
        mem: mem, uptimeStr: uptimeStr, currentTrack: currentTrack,
        queueSize: queueSize, currentIndex: currentIndex,
        position: pos, duration: duration, isPlaying: isPlaying,
        cpuHistory: cpuHistoryCopy, themePreset: p,
      ),
    );
  }

  Future<void> _shareCurrentTrack() async {
    final snap = ref.read(playbackSnapshotProvider).valueOrNull;
    final track = snap?.current;
    if (track == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Нет текущего трека')),
      );
      return;
    }
    try {
      String? filePath;
      if (track.filePath.isNotEmpty && File(track.filePath).existsSync()) {
        filePath = track.filePath;
      } else if (track.uri.startsWith('file://')) {
        final path = Uri.parse(track.uri).toFilePath();
        if (File(path).existsSync()) filePath = path;
      }

      if (filePath == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Файл недоступен: ${track.title}')),
          );
        }
        return;
      }

      final fileName = p.basename(filePath);
      await Share.shareXFiles(
        [XFile(filePath)],
        subject: fileName,
        text: track.title,
      );
    } catch (e, st) {
      crashLogger.error('_shareCurrentTrack failed', e, st);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Ошибка отправки: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final skin = ref.watch(skinProvider);
    if (skin == 'winamp') return const NowPlayingWinamp();
    final l = AppLocalizations.of(context);
    final p = Preset.of(context);
    final snap = ref.watch(playbackSnapshotProvider).valueOrNull;
    // position removed from main build (causes 5x/sec rebuilds → GPU 90%)
    final playback = ref.watch(playbackServiceProvider);
    ref.watch(isPlayingProvider);

    final track = snap?.current;
    final queue = snap?.queue ?? const <Track>[];
    final currentIndex = snap?.index ?? 0;
    final duration = snap?.duration ?? Duration.zero;
    final nrmEnabled = snap?.loudnessEnabled ?? true;
    final nrmGainDb = snap?.loudnessGainDb;

    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // Share button (LEFT)
                GestureDetector(
                  onTap: _shareCurrentTrack,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: p.brass.withOpacity(0.5),
                        width: 1),
                    ),
                    child: Icon(Icons.ios_share, size: 14, color: p.brass),
                  ),
                ),
                // CPU badge (CENTER)
                StreamBuilder<double>(
                  stream: _cpuController.stream,
                  initialData: 0.0,
                  builder: (context, snapshot) {
                    final pct = snapshot.data ?? 0.0;
                    final color = _cpuColor(pct);
                    return GestureDetector(
                      onTap: _showStatusDialog,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        decoration: BoxDecoration(
                          color: color.withOpacity(0.15),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: color, width: 1),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.memory, size: 12, color: color),
                            const SizedBox(width: 3),
                            Text('${pct.toStringAsFixed(2)}%',
                              style: TextStyle(color: color, fontSize: 11,
                                fontWeight: FontWeight.bold,
                                fontFamily: 'monospace', height: 1.0)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
                // Playlist toggle (RIGHT)
                IconButton(
                  icon: Icon(_showPlaylist ? Icons.queue_music : Icons.queue_music_outlined),
                  tooltip: _showPlaylist ? 'Скрыть очередь' : 'Показать очередь',
                  color: _showPlaylist ? p.accentHot : p.textMuted,
                  onPressed: () => setState(() => _showPlaylist = !_showPlaylist),
                ),
                // Phase 45/51/52: NRM toggle with color gradation.
                // orange=reduced (loud), green=normal, cyan=boosted (quiet).
                GestureDetector(
                  onTap: () => playback.setLoudnessEnabled(!nrmEnabled),
                  child: Tooltip(
                    message: nrmEnabled
                        ? (nrmGainDb != null
                            ? 'Нормализация: ${(math.pow(10.0, nrmGainDb! / 20.0) * 100).round()}%'
                            : 'Нормализация: сканирование...')
                        : 'Нормализация выключена',
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          nrmEnabled ? Icons.equalizer : Icons.equalizer_outlined,
                          size: 20,
                          color: nrmEnabled
                              ? (nrmGainDb == null
                                  ? Colors.amber
                                  : nrmGainDb! < -0.1
                                      ? Colors.orange.shade400
                                      : nrmGainDb! > 0.1
                                          ? Colors.cyan.shade300
                                          : p.accentHot)
                              : p.textMuted,
                        ),
                        if (nrmEnabled) ...[
                          const SizedBox(height: 2),
                          Text(
                            nrmGainDb != null
                                ? '${(math.pow(10.0, nrmGainDb! / 20.0) * 100).round()}%'
                                : '---',
                            style: TextStyle(
                              fontSize: 9,
                              color: nrmEnabled
                                  ? (nrmGainDb == null
                                      ? Colors.amber
                                      : nrmGainDb! < -0.1
                                          ? Colors.orange.shade400
                                          : nrmGainDb! > 0.1
                                              ? Colors.cyan.shade300
                                              : p.accentHot)
                                  : p.textMuted,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Center(
                child: Text(l.nowPlayingTitle, style: Theme.of(context).textTheme.titleMedium),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              flex: _showPlaylist ? 3 : 5,
              child: Center(
                child: AspectRatio(
                  aspectRatio: 1,
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border.all(color: p.brass, width: 3),
                      boxShadow: [],
                    ),
                    child: RepaintBoundary(child: _ArtworkImage(track: track)),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(track?.title ?? '\u2014', style: Theme.of(context).textTheme.titleLarge,
                textAlign: TextAlign.center, maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 2),
            Text([track?.artist, track?.album].whereType<String>().join(' \u00B7 '),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: p.textSecondary),
                textAlign: TextAlign.center, maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 8),
            _SeekBar(duration: duration, playback: playback, theme: p),
            const SizedBox(height: 8),
            const PlaybackControls(),
            const SizedBox(height: 12),
            if (_showPlaylist)
              Expanded(flex: 2, child: _buildPlaylist(queue, currentIndex, playback, p)),
          ]),
        ),
      ),
    );
  }

  static const _infoChannel = MethodChannel('pathephon/tag_reader');

  void _showTrackInfo(Track track) async {
    if (!mounted) return;
    Map<String, dynamic>? tags;
    Uint8List? artBytes;
    try {
      final result = await _infoChannel.invokeMethod<Map>('readTags', {'path': track.filePath});
      if (result != null) { tags = Map<String, dynamic>.from(result); artBytes = tags['artBytes'] as Uint8List?; }
    } catch (_) {}
    if (!mounted) return;
    final p = Preset.of(context);
    final year = tags?['year'] as String? ?? '';
    final genre = tags?['genre'] as String? ?? '';
    final br = int.tryParse(tags?['bitrate'] as String? ?? '0') ?? 0;
    final brStr = br > 0 ? '${br ~/ 1000} kbps' : '';
    showDialog<void>(context: context, builder: (ctx) => AlertDialog(
      backgroundColor: p.surfaceVariant,
      title: Text('Info', style: TextStyle(color: p.accent, fontSize: 16)),
      content: SizedBox(width: double.maxFinite, child: SingleChildScrollView(child: Column(
        mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (artBytes != null) Center(child: Container(width: 100, height: 100, margin: EdgeInsets.only(bottom: 12),
            child: Image.memory(artBytes, fit: BoxFit.cover, errorBuilder: (_, __, ___) => Icon(Icons.music_note, size: 48, color: p.brass))))
          else if (track.artUri.isNotEmpty) Center(child: Container(width: 100, height: 100, margin: EdgeInsets.only(bottom: 12),
            child: Image.file(File(Uri.parse(track.artUri).toFilePath()), fit: BoxFit.cover, errorBuilder: (_, __, ___) => Icon(Icons.music_note, size: 48, color: p.brass)))),
          _rl(p, 'Title', track.title),
          if (track.artist.isNotEmpty) _rl(p, 'Artist', track.artist),
          if (track.album.isNotEmpty) _rl(p, 'Album', track.album),
          if (year.isNotEmpty) _rl(p, 'Year', year),
          if (genre.isNotEmpty) _rl(p, 'Genre', genre),
          if (brStr.isNotEmpty) _rl(p, 'Bitrate', brStr),
          if (track.durationMs > 0) _rl(p, 'Duration', formatDuration(Duration(milliseconds: track.durationMs))),
          SizedBox(height: 8),
          Text('File:', style: TextStyle(color: p.textMuted, fontSize: 11)),
          Text(track.filePath.isNotEmpty ? track.filePath : track.uri, style: TextStyle(color: p.textMuted, fontSize: 10), maxLines: 3, overflow: TextOverflow.ellipsis),
        ]))),
      actions: [TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text('Close', style: TextStyle(color: p.brass)))],
    ));
  }

  Widget _rl(ThemePreset p, String label, String value) {
    return Padding(padding: EdgeInsets.only(bottom: 3),
      child: RichText(text: TextSpan(children: [
        TextSpan(text: '$label: ', style: TextStyle(color: p.textSecondary, fontSize: 12)),
        TextSpan(text: value, style: TextStyle(color: p.textPrimary, fontSize: 12)),
      ])));
  }

  Widget _buildPlaylist(List<Track> queue, int currentIndex, PlaybackService playback, ThemePreset p) {
    if (queue.isEmpty) {
      return Center(child: Text('\u041E\u0447\u0435\u0440\u0435\u0434\u044C \u043F\u0443\u0441\u0442\u0430', style: TextStyle(color: p.textMuted)));
    }
    if (currentIndex != _lastScrolledIndex) {
      _lastScrolledIndex = currentIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_playlistScrollController.hasClients) {
          final target = currentIndex * 44.0;
          final viewport = _playlistScrollController.position.viewportDimension;
          final offset = _playlistScrollController.offset;
          if (target < offset || target > offset + viewport - 44) {
            _playlistScrollController.animateTo(
              (target - viewport / 2 + 22).clamp(0.0, _playlistScrollController.position.maxScrollExtent),
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut,
            );
          }
        }
      });
    }
    return Container(
      decoration: BoxDecoration(
        color: p.background,
        border: Border.all(color: p.brass.withOpacity(0.3), width: 1),
        borderRadius: BorderRadius.circular(4),
      ),
      child: ListView.builder(
        controller: _playlistScrollController,
        padding: EdgeInsets.zero, itemCount: queue.length, itemExtent: 44,
        itemBuilder: (_, i) {
          final t = queue[i];
          final isCurrent = i == currentIndex;
          return InkWell(
            onTap: () {
              if (isCurrent) {
                _showFilePathDialog(t, p);
              } else {
                playback.playQueue(tracks: queue, startIndex: i);
              }
            },
            onLongPress: () => _showTrackInfo(t),
            child: Container(
              color: isCurrent ? p.accentHot.withOpacity(0.15) : Colors.transparent,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Row(children: [
                SizedBox(width: 44, child: isCurrent
                    ? Icon(Icons.play_arrow, size: 20, color: p.accentHot)
                    : Text('${i + 1}', style: TextStyle(color: p.textMuted, fontSize: 13, fontFamily: 'monospace'), textAlign: TextAlign.end)),
                const SizedBox(width: 8),
                Expanded(child: Column(
                  mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: isCurrent ? p.accentHot : p.textPrimary,
                            fontWeight: isCurrent ? FontWeight.bold : FontWeight.normal, fontSize: 14, height: 1.15)),
                    if (t.artist.isNotEmpty)
                      Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: p.textSecondary, fontSize: 11, height: 1.15)),
                  ],
                )),
                const SizedBox(width: 8),
                if (t.durationMs > 0)
                  Text(formatDuration(Duration(milliseconds: t.durationMs)), style: TextStyle(color: p.textMuted, fontSize: 11)),
              ]),
            ),
          );
        },
      ),
    );
  }

  void _showFilePathDialog(Track t, ThemePreset p) {
    final path = t.filePath.isNotEmpty ? t.filePath : t.uri;
    final cleanPath = path.startsWith('file://') ? Uri.parse(path).toFilePath() : path;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.surfaceVariant,
        title: Text(t.title, style: TextStyle(color: p.accent, fontSize: 16)),
        content: SingleChildScrollView(child: SelectableText(cleanPath, style: TextStyle(color: p.textPrimary, fontSize: 12, fontFamily: 'monospace'))),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text('Закрыть', style: TextStyle(color: p.brass))),
        ],
      ),
    );
  }
}

/// Изолированный seek bar — перестраивается 5x/sec, но НЕ затрагивает остальной экран.
class _SeekBar extends ConsumerWidget {
  const _SeekBar({required this.duration, required this.playback, required this.theme});
  final Duration duration;
  final PlaybackService playback;
  final ThemePreset theme;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pos = ref.watch(playbackPositionProvider).valueOrNull ?? Duration.zero;
    final remainingMs = (duration.inMilliseconds - pos.inMilliseconds).clamp(0, duration.inMilliseconds);
    final remaining = Duration(milliseconds: remainingMs);
    return Row(children: [
      Text(formatDuration(pos), style: Theme.of(context).textTheme.labelSmall),
      Expanded(child: Slider(
        min: 0,
        max: duration.inMilliseconds.toDouble().clamp(1.0, double.infinity),
        value: pos.inMilliseconds.toDouble().clamp(0, duration.inMilliseconds.toDouble()),
        onChanged: (v) => playback.seekTo(Duration(milliseconds: v.toInt())),
      )),
      Text('-${formatDuration(remaining)}', style: Theme.of(context).textTheme.labelSmall),
    ]);
  }
}

class _StatusDialog extends StatefulWidget {
  const _StatusDialog({
    required this.mem, required this.uptimeStr, required this.currentTrack,
    required this.queueSize, required this.currentIndex, required this.position,
    required this.duration, required this.isPlaying, required this.cpuHistory,
    required this.themePreset,
  });

  final Map<String, int>? mem;
  final String uptimeStr;
  final Track? currentTrack;
  final int queueSize;
  final int currentIndex;
  final Duration position;
  final Duration duration;
  final bool isPlaying;
  final List<double> cpuHistory;
  final ThemePreset themePreset;

  @override
  State<_StatusDialog> createState() => _StatusDialogState();
}

class _StatusDialogState extends State<_StatusDialog> {
  String? _expandedSection = 'CPU';
  bool _isExpanded(String s) => _expandedSection == s;
  void _toggle(String s) {
    setState(() => _expandedSection = _expandedSection == s ? null : s);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.themePreset;
    return AlertDialog(
      backgroundColor: p.surfaceVariant,
      title: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(children: [
            Icon(Icons.monitor_heart, color: p.accentHot, size: 20),
            const SizedBox(width: 8),
            Text('Состояние', style: TextStyle(color: p.accent, fontSize: 16)),
          ]),
          Text(widget.uptimeStr,
            style: TextStyle(color: p.textMuted, fontSize: 12,
              fontFamily: 'monospace', fontWeight: FontWeight.bold)),
        ],
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildSection('CPU', p, _buildCpuContent(p)),
              _buildSection('Память', p, _buildMemContent(p)),
              _buildSection('Воспроизведение', p, _buildPlaybackContent(p)),
              _buildSection('Лог', p, _buildLogContent(p)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () async {
          try {
            final logPath = crashLogger.publicLogPath;
            if (logPath != null && File(logPath).existsSync()) {
              await Share.shareXFiles([XFile(logPath)], subject: 'Pathephon crash log');
            } else {
              final log = await crashLogger.readLog();
              await Share.share(log, subject: 'Pathephon crash log');
            }
          } catch (e) {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Ошибка: $e')));
            }
          }
        }, child: Text('Поделиться логом', style: TextStyle(color: p.accentHot))),
        TextButton(onPressed: () async {
          try {
            await crashLogger.clear();
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Лог очищен')));
            }
          } catch (_) {}
        }, child: Text('Очистить лог', style: TextStyle(color: p.textMuted))),
        TextButton(onPressed: () => Navigator.of(context).pop(),
          child: Text('Закрыть', style: TextStyle(color: p.brass))),
      ],
    );
  }

  Widget _buildSection(String title, ThemePreset p, Widget content) {
    final isExpanded = _isExpanded(title);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      InkWell(
        onTap: () => _toggle(title),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          decoration: BoxDecoration(
            color: p.background,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: isExpanded ? p.accentHot.withOpacity(0.5) : p.brass.withOpacity(0.2),
              width: 1),
          ),
          child: Row(children: [
            Icon(isExpanded ? Icons.expand_less : Icons.expand_more,
              color: isExpanded ? p.accentHot : p.textMuted, size: 18),
            const SizedBox(width: 8),
            Text(title, style: TextStyle(
              color: isExpanded ? p.accentHot : p.brass,
              fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.0)),
          ]),
        ),
      ),
      if (isExpanded) ...[const SizedBox(height: 4), content],
      const SizedBox(height: 6),
    ]);
  }

  Widget _buildCpuContent(ThemePreset p) {
    return Container(
      height: 100,
      width: double.infinity,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: p.background, borderRadius: BorderRadius.circular(4)),
      child: CustomPaint(
        size: Size.infinite,
        painter: _CpuAreaChartPainter(history: widget.cpuHistory, color: p.accentHot),
      ),
    );
  }

  Widget _buildMemContent(ThemePreset p) {
    final mem = widget.mem;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: p.background, borderRadius: BorderRadius.circular(4)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (mem != null) ...[
          _memRow('RSS', '${(mem['rss']! / 1024).toStringAsFixed(1)} МБ',
            'Резидентная — физически занято в ОЗУ', p),
          const SizedBox(height: 6),
          _memRow('Виртуальная', '${(mem['vmsize']! / 1024).toStringAsFixed(1)} МБ',
            'Адресное пространство (включая memory-mapped)', p),
          const SizedBox(height: 6),
          _memRow('Потоки', '${mem['threads']!}',
            'Параллельных потоков: UI, audio, BT и др.', p),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: p.surfaceVariant.withOpacity(0.3),
              borderRadius: BorderRadius.circular(3),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline, size: 11, color: p.textMuted),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    'RSS — реальное потребление. Виртуальная всегда больше '
                    '(содержит APK, .so-библиотеки и зарезервированные регионы).',
                    style: TextStyle(
                      color: p.textMuted,
                      fontSize: 9,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ] else
          _memRow('RSS', '—', 'Недоступно', p),
      ]),
    );
  }

  Widget _buildPlaybackContent(ThemePreset p) {
    final t = widget.currentTrack;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(color: p.background, borderRadius: BorderRadius.circular(4)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _infoRow('Состояние', widget.isPlaying ? '▶ Играет' : '⏸ Пауза', p),
        if (t != null) ...[
          _infoRow('Трек', t.title, p, maxLines: 1),
          if (t.artist.isNotEmpty) _infoRow('Исполнитель', t.artist, p, maxLines: 1),
        ] else _infoRow('Трек', '—', p),
        _infoRow('Позиция', formatDuration(widget.position), p),
        _infoRow('Длительность', formatDuration(widget.duration), p),
        _infoRow('Очередь', '${widget.queueSize} треков (текущий #${widget.currentIndex + 1})', p),
      ]),
    );
  }

  Widget _buildLogContent(ThemePreset p) {
    return FutureBuilder<String>(
      future: crashLogger.readLog(),
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return Container(padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(color: p.background, borderRadius: BorderRadius.circular(4)),
            child: Text('загрузка...', style: TextStyle(color: p.textMuted, fontSize: 11)));
        }
        final lines = snapshot.data!.split('\n').where((l) => l.trim().isNotEmpty).toList();
        final last10 = lines.length > 10 ? lines.sublist(lines.length - 10) : lines;
        if (last10.isEmpty) {
          return Container(padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(color: p.background, borderRadius: BorderRadius.circular(4)),
            child: Text('(пусто)', style: TextStyle(color: p.textMuted, fontSize: 11)));
        }
        return Container(
          constraints: const BoxConstraints(maxHeight: 200),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(color: p.background, borderRadius: BorderRadius.circular(4)),
          child: SingleChildScrollView(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start,
              children: last10.map((l) => Text(l,
                style: TextStyle(color: p.textSecondary, fontSize: 10, fontFamily: 'monospace', height: 1.3),
                maxLines: 2, overflow: TextOverflow.ellipsis)).toList(),
            ),
          ),
        );
      },
    );
  }

  Widget _infoRow(String label, String value, ThemePreset p, {int? maxLines}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 100, child: Text(label, style: TextStyle(color: p.textMuted, fontSize: 11))),
        Expanded(child: Text(value,
          style: TextStyle(color: p.textPrimary, fontSize: 11, fontFamily: 'monospace'),
          maxLines: maxLines, overflow: maxLines != null ? TextOverflow.ellipsis : null)),
      ]),
    );
  }

  Widget _memRow(String label, String value, String description, ThemePreset p) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 90,
          child: Text(label,
            style: TextStyle(
              color: p.brass,
              fontSize: 11,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(value,
                style: TextStyle(
                  color: p.textPrimary,
                  fontSize: 13,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 1),
              Text(description,
                style: TextStyle(
                  color: p.textMuted,
                  fontSize: 9,
                  height: 1.2,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CpuAreaChartPainter extends CustomPainter {
  final List<double> history;
  final Color color;
  _CpuAreaChartPainter({required this.history, required this.color});

  /// Адаптивный максимум шкалы: max(max_history * 1.3, 5.0)
  /// Минимум 5% чтобы при простое график не был плоским.
  double get chartMax {
    if (history.isEmpty) return 10.0;
    final maxVal = history.reduce((a, b) => a > b ? a : b);
    return (maxVal * 1.3).clamp(5.0, 100.0);
  }

  Color _colorFor(double pct) {
    final p = pct.clamp(0.0, 100.0);
    if (p <= 50) {
      return Color.lerp(
        const Color(0xFF4CAF50),
        const Color(0xFFFFC107),
        p / 50.0,
      )!;
    } else {
      return Color.lerp(
        const Color(0xFFFFC107),
        const Color(0xFFF44336),
        (p - 50.0) / 50.0,
      )!;
    }
  }

  void _drawSmoothSegment(Path path, Offset p0, Offset p1, Offset p2, Offset p3) {
    const tension = 0.5;
    final cp1 = Offset(
      p1.dx + (p2.dx - p0.dx) / 6 * tension,
      p1.dy + (p2.dy - p0.dy) / 6 * tension,
    );
    final cp2 = Offset(
      p2.dx - (p3.dx - p1.dx) / 6 * tension,
      p2.dy - (p3.dy - p1.dy) / 6 * tension,
    );
    path.cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, p2.dx, p2.dy);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (history.isEmpty) return;

    final gridPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7
      ..color = color.withOpacity(0.25);

    final cMax = chartMax;
    for (final fraction in [0.2, 0.4, 0.6, 0.8, 1.0]) {
      final pctVal = cMax * fraction;
      final y = size.height - fraction * size.height;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);

      final label = cMax < 20
          ? pctVal.toStringAsFixed(1)
          : pctVal.round().toString();
      for (final isLeft in [true, false]) {
        final tp = TextPainter(
          text: TextSpan(text: label,
            style: TextStyle(color: color.withOpacity(0.55), fontSize: 8, fontFamily: 'monospace')),
          textDirection: TextDirection.ltr,
        );
        tp.layout();
        final labelY = (y == 0) ? 0.0 : (y - 4.0).clamp(0.0, size.height - 8.0);
        final x = isLeft ? 1.0 : size.width - tp.width - 1;
        tp.paint(canvas, Offset(x, labelY));
      }
    }

    final stepX = size.width / (history.length - 1 > 0 ? history.length - 1 : 1);

    final points = <Offset>[];
    for (var i = 0; i < history.length; i++) {
      final pct = history[i].clamp(0.0, 100.0);
      final x = i * stepX;
      final y = size.height - (pct / cMax) * size.height;
      points.add(Offset(x, y));
    }

    final areaPath = Path();
    areaPath.moveTo(0, size.height);
    areaPath.lineTo(points[0].dx, points[0].dy);

    for (var i = 0; i < points.length - 1; i++) {
      final p0 = i > 0 ? points[i - 1] : points[i];
      final p1 = points[i];
      final p2 = points[i + 1];
      final p3 = i < points.length - 2 ? points[i + 2] : points[i + 1];
      _drawSmoothSegment(areaPath, p0, p1, p2, p3);
    }

    areaPath.lineTo(points.last.dx, size.height);
    areaPath.close();

    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          const Color(0xFFF44336).withOpacity(0.55),
          const Color(0xFFFFC107).withOpacity(0.35),
          const Color(0xFF4CAF50).withOpacity(0.20),
        ],
        stops: [0.0, 0.5, 1.0],
      ).createShader(rect);
    canvas.drawPath(areaPath, fillPaint);

    for (var i = 0; i < points.length - 1; i++) {
      final p0 = i > 0 ? points[i - 1] : points[i];
      final p1 = points[i];
      final p2 = points[i + 1];
      final p3 = i < points.length - 2 ? points[i + 2] : points[i + 1];

      final segPath = Path();
      segPath.moveTo(p1.dx, p1.dy);
      _drawSmoothSegment(segPath, p0, p1, p2, p3);

      final avgPct = ((history[i] + history[i + 1]) / 2).clamp(0.0, 100.0);
      final segColor = _colorFor(avgPct);

      final segPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..color = segColor
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      canvas.drawPath(segPath, segPaint);
    }

    if (history.isNotEmpty) {
      final lastPct = history.last.clamp(0.0, 100.0);
      final lastX = (history.length - 1) * stepX;
      final lastY = size.height - (lastPct / 100) * size.height;
      final dotColor = _colorFor(lastPct);
      canvas.drawCircle(
        Offset(lastX, lastY),
        3.5,
        Paint()..color = dotColor.withOpacity(0.3),
      );
      canvas.drawCircle(
        Offset(lastX, lastY),
        2.0,
        Paint()..color = dotColor,
      );
    }
  }

  @override
  bool shouldRepaint(_CpuAreaChartPainter old) =>
      old.history.length != history.length ||
      (old.history.isNotEmpty && history.isNotEmpty && old.history.last != history.last);
}

class _ArtworkImage extends ConsumerStatefulWidget {
  const _ArtworkImage({required this.track});
  final Track? track;
  @override
  ConsumerState<_ArtworkImage> createState() => _ArtworkImageState();
}
class _ArtworkImageState extends ConsumerState<_ArtworkImage> {
  static final Map<String, String?> _coverCache = {};
  static final Map<String, Uint8List?> _embeddedArtCache = {};
  static const _tagChannel = MethodChannel('pathephon/tag_reader');
  void _loadEmbeddedArt(String filePath) {
    if (_embeddedArtCache.containsKey(filePath)) return;
    _embeddedArtCache[filePath] = null;
    _tagChannel.invokeMethod<Uint8List>('readArtwork', {'path': filePath}).then((bytes) {
      _embeddedArtCache[filePath] = bytes;
      if (mounted) setState(() {});
    }).catchError((_) { _embeddedArtCache[filePath] = null; if (mounted) setState(() {}); });
  }

  Future<String?> _findCoverInDir(String? filePath) async {
    if (filePath == null || filePath.isEmpty) return null;
    if (_coverCache.containsKey(filePath)) return _coverCache[filePath];
    String? result;
    try {
      final file = File(filePath);
      final dir = file.parent;
      if (dir.existsSync()) {
        final entities = await dir.list(recursive: false, followLinks: false).toList();
        for (final e in entities) {
          final name = e.uri.pathSegments.last.toLowerCase();
          if (name == 'cover.jpg' || name == 'folder.jpg' ||
              name == 'album.jpg' || name == 'front.jpg' ||
              name == 'cover.png' || name == 'folder.png' ||
              name == 'album.png' || name == 'front.png') {
            result = 'file://${e.path}';
            break;
          }
        }
      }
    } catch (_) {}
    _coverCache[filePath] = result;
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final p = Preset.of(context);
    final t = widget.track;
    if (t == null) return _appIconFallback(p);
    String? artUri = t.artUri;
    if (artUri.isEmpty) {
      final fp = t.filePath.isNotEmpty ? t.filePath : null;
      if (fp != null && _embeddedArtCache.containsKey(fp)) {
        final embeddedArt = _embeddedArtCache[fp];
        if (embeddedArt != null) { return Image.memory(embeddedArt, fit: BoxFit.cover, cacheWidth: 600, cacheHeight: 600, errorBuilder: (_, e, __) => _appIconFallback(p)); }
      } else if (fp != null) { _loadEmbeddedArt(fp); }
      if (fp != null && _coverCache.containsKey(fp)) {
        final cached = _coverCache[fp];
        if (cached != null && cached.isNotEmpty) {
          return Image.file(File(Uri.parse(cached).toFilePath()),
              fit: BoxFit.cover, cacheWidth: 600, cacheHeight: 600, errorBuilder: (_, e, __) => _appIconFallback(p));
        }
        return _appIconFallback(p);
      }
      _findCoverInDir(fp);
      return _appIconFallback(p);
    }
    final ms = ref.read(mediaStoreSourceProvider);
    final cachedBytes = ms.getCoverBytes(artUri);
    if (cachedBytes != null) {
      return Image.memory(cachedBytes, fit: BoxFit.cover, cacheWidth: 600, cacheHeight: 600, errorBuilder: (_, e, __) => _appIconFallback(p));
    }
    if (artUri.startsWith('file://')) {
      return Image.file(File(Uri.parse(artUri).toFilePath()), fit: BoxFit.cover, cacheWidth: 600, cacheHeight: 600, errorBuilder: (_, e, __) => _appIconFallback(p));
    }
    return Image.network(artUri, fit: BoxFit.cover, cacheWidth: 600, cacheHeight: 600, errorBuilder: (_, e, __) => _appIconFallback(p));
  }

  Widget _appIconFallback(ThemePreset p) {
    return Container(
      color: p.surfaceVariant,
      alignment: Alignment.center,
      child: Image.asset('assets/pathephon_fallback.png', fit: BoxFit.cover, cacheWidth: 600, cacheHeight: 600, width: double.infinity, height: double.infinity,
          errorBuilder: (_, e, __) => Icon(Icons.album, size: 100, color: p.brass)),
    );
  }
}