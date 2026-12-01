// ============================================================================
//  now_playing_winamp.dart — Winamp with EQ panel + working ADD
//  Compact Winamp layout — minimal padding, small fonts, tight spacing
//  ADD: onAdd callback -> Library tab
//  Title: ПАТЕФОН / ПАТЕФОН СПИСОК
// ============================================================================
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path/path.dart' as p;

import '../../core/theme/winamp_theme.dart';
import '../../core/utils/duration_format.dart';
import '../../domain/enums/repeat_mode.dart';
import '../../domain/models/track.dart';
import '../providers/providers.dart';
import '../../services/equalizer_service.dart';
import '../../services/playback_service.dart';

class NowPlayingWinamp extends ConsumerStatefulWidget {
  const NowPlayingWinamp({
    super.key,
    this.onExit,
    this.onEQ,
    this.onAdd,
  });

  final VoidCallback? onExit;
  final VoidCallback? onEQ;
  final VoidCallback? onAdd;

  @override
  ConsumerState<NowPlayingWinamp> createState() => _NowPlayingWinampState();
}

class _NowPlayingWinampState extends ConsumerState<NowPlayingWinamp> {
  final _playlistScrollController = ScrollController();
  int _lastScrolledIndex = -1;
  Timer? _scrollTimer;
  String _displayTitle = '';
  int _scrollOffset = 0;
  double _volume = 0.7;
  bool _plPanel = true;
  bool _eqPanel = false;
  bool _showRemaining = false; // tap time to toggle elapsed/remaining
  // EQ state — synced with equalizerServiceProvider (REAL native EQ)
  List<double> _eqBands = List.filled(kEqBandCount, 0.0);
  bool _eqEnabled = false;
  String? _selectedPreset;
  StreamSubscription<int>? _eqSessionSub;

  final List<double> _spectrumBars = List.filled(16, 0.0);
  Timer? _spectrumTimer;

  // CPU monitoring (same logic as retro NowPlayingScreen)
  double _cpuPct = 0.0;
  Timer? _cpuTimer;
  int _prevUtime = 0;
  int _prevStime = 0;

  @override
  void initState() {
    super.initState();
    _startSpectrum();
    _startCpuMonitor();
    _initEq();
  }

  @override
  void dispose() {
    _scrollTimer?.cancel();
    _spectrumTimer?.cancel();
    _cpuTimer?.cancel();
    _eqSessionSub?.cancel();
    _playlistScrollController.dispose();
    super.dispose();
  }

  void _startCpuMonitor() {
    _readCpuStat();
    _cpuTimer = Timer.periodic(const Duration(seconds: 3), (_) => _readCpuStat());
  }

  void _readCpuStat() {
    try {
      final stat = File('/proc/self/stat').readAsStringSync();
      final lastParen = stat.lastIndexOf(') ');
      if (lastParen < 0) return;
      final fields = stat.substring(lastParen + 2).split(RegExp(r'\s+'));
      if (fields.length < 13) return;
      final utime = int.parse(fields[11]);
      final stime = int.parse(fields[12]);
      final processJiffies = utime + stime;
      if (_prevUtime > 0 || _prevStime > 0) {
        final processDelta =
            (processJiffies - (_prevUtime + _prevStime)).toDouble();
        final cores =
            Platform.numberOfProcessors.toDouble().clamp(1.0, 16.0);
        final pct = (processDelta / cores).clamp(0.0, 100.0);
        if (mounted) setState(() => _cpuPct = pct);
      }
      _prevUtime = utime;
      _prevStime = stime;
    } catch (_) {}
  }

  /// Initialize EQ: read saved state + hook to audio session
  void _initEq() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final eq = ref.read(equalizerServiceProvider);
      // Read current state from the service (loaded from prefs)
      _eqBands = List.from(eq.currentBands);
      _eqEnabled = eq.isEnabled;
      if (mounted) setState(() {});

      // CRITICAL: hook EQ to the player's audio session id.
      // Without this, EQ has no effect on audio output.
      final playback = ref.read(playbackServiceProvider);
      _eqSessionSub = playback.audioSessionIdStream.listen((sessionId) {
        eq.attachToSession(sessionId);
      });
    });
  }

  void _startSpectrum() {
    _spectrumTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted) return;
      final playing = ref.read(isPlayingProvider);
      setState(() {
        if (playing) {
          for (var i = 0; i < _spectrumBars.length; i++) {
            final r = ((DateTime.now().microsecondsSinceEpoch * (i + 1) * 1103) & 0x7FF) / 0x7FF;
            _spectrumBars[i] = (_spectrumBars[i] * 0.6 + r * 0.4).clamp(0.0, 1.0);
          }
        } else {
          for (var i = 0; i < _spectrumBars.length; i++) {
            _spectrumBars[i] *= 0.8;
          }
        }
      });
    });
  }

  void _startTitleScroll(String title) {
    if (title == _displayTitle) return;
    _displayTitle = title;
    _scrollOffset = 0;
    _scrollTimer?.cancel();
    if (title.length > 28) {
      _scrollTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
        if (!mounted) return;
        setState(() {
          _scrollOffset++;
          if (_scrollOffset > title.length + 5) _scrollOffset = 0;
        });
      });
    }
  }

  String _scrollTitle(String title) {
    if (title.length <= 28) return title;
    final padded = '$title   **   ';
    final start = _scrollOffset % padded.length;
    return (padded.substring(start) + padded).substring(0, 28);
  }

  String _formatTotal(List<Track> queue) {
    int totalMs = 0;
    for (final t in queue) totalMs += t.durationMs;
    final h = totalMs ~/ 3600000;
    final m = (totalMs % 3600000) ~/ 60000;
    final s = (totalMs % 60000) ~/ 1000;
    if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// Set individual band gain via REAL native EQ service
  void _onEqBandChanged(int bandIndex, double gainDb) {
    setState(() => _eqBands[bandIndex] = gainDb.clamp(-15.0, 15.0));
    ref.read(equalizerServiceProvider).setBandGain(bandIndex, gainDb);
  }

  /// Toggle EQ on/off via REAL native EQ service
  void _onEqToggle() {
    setState(() => _eqEnabled = !_eqEnabled);
    ref.read(equalizerServiceProvider).setEnabled(_eqEnabled);
  }

  /// Apply a preset to the REAL native EQ
  void _applyPreset(EqPreset preset) {
    setState(() {
      _selectedPreset = preset.name;
      _eqBands = List.from(preset.gains);
    });
    final eq = ref.read(equalizerServiceProvider);
    for (var i = 0; i < preset.gains.length; i++) {
      eq.setBandGain(i, preset.gains[i]);
    }
  }

  void _addTracks() => widget.onAdd?.call();

  static const _tagChannel = MethodChannel('pathephon/tag_reader');

  /// Show track info dialog (long-press on playlist item).
  /// Calls readTags to get year, genre, and embedded artwork.
  void _showTrackInfo(Track track) async {
    if (!mounted) return;
    Map<String, dynamic>? tags;
    Uint8List? artBytes;
    try {
      final result = await _tagChannel.invokeMethod<Map>('readTags', {'path': track.filePath});
      if (result != null) {
        tags = Map<String, dynamic>.from(result);
        artBytes = tags['artBytes'] as Uint8List?;
      }
    } catch (_) {}
    if (!mounted) return;

    final year = tags?['year'] as String? ?? '';
    final genre = tags?['genre'] as String? ?? '';
    final bitrateRaw = int.tryParse(tags?['bitrate'] as String? ?? '0') ?? 0;
    final bitrateKbps = bitrateRaw > 0 ? '${bitrateRaw ~/ 1000} kbps' : '';

    showDialog<void>(
      context: context,
      builder: (ctx) => LegendaDialog(
        title: '\u0418\u041D\u0424\u041E',
        child: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Artwork
              Center(
                child: Container(
                  width: 100, height: 100,
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    border: Border.all(color: WinampColors.metalMid, width: 1),
                  ),
                  child: _buildDialogArtwork(track, artBytes),
                ),
              ),
              _infoLine('\u041D\u0430\u0437\u0432\u0430\u043D\u0438\u0435', track.title),
              if (track.artist.isNotEmpty)
                _infoLine('\u0410\u0440\u0442\u0438\u0441\u0442', track.artist),
              if (track.album.isNotEmpty)
                _infoLine('\u0410\u043B\u044C\u0431\u043E\u043C', track.album),
              if (year.isNotEmpty)
                _infoLine('\u0413\u043E\u0434', year),
              if (genre.isNotEmpty)
                _infoLine('\u0416\u0430\u043D\u0440', genre),
              if (bitrateKbps.isNotEmpty)
                _infoLine('\u0411\u0438\u0442\u0440\u0435\u0439\u0442', bitrateKbps),
              if (track.durationMs > 0)
                _infoLine('\u0414\u043B\u0438\u0442\u0435\u043B\u044C\u043D\u043E\u0441\u0442\u044C',
                  formatDuration(Duration(milliseconds: track.durationMs))),
              const SizedBox(height: 4),
              // File path
              Text('\u0424\u0430\u0439\u043B:',
                style: lcdStyle(size: 9, color: WinampColors.textMuted)),
              Text(track.filePath.isNotEmpty ? track.filePath : track.uri,
                style: lcdStyle(size: 9, color: WinampColors.textMuted),
                maxLines: 2, overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
        primaryActions: [
          LegendaActionButton(
            label: '\u0417\u0410\u041A\u0420\u042B\u0422\u042C',
            onTap: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
    );
  }

  Widget _buildDialogArtwork(Track track, Uint8List? artBytes) {
    if (artBytes != null) {
      return Image.memory(artBytes, fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Icon(Icons.music_note,
              size: 48, color: WinampColors.lcdDim));
    }
    if (track.artUri.isNotEmpty) {
      return Image.file(File(Uri.parse(track.artUri).toFilePath()),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Icon(Icons.music_note,
              size: 48, color: WinampColors.lcdDim));
    }
    return Icon(Icons.music_note, size: 48, color: WinampColors.lcdDim);
  }

  Widget _infoLine(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: RichText(
        text: TextSpan(
          children: [
            TextSpan(text: '$label: ',
              style: lcdStyle(size: 10, color: WinampColors.textSecondary)),
            TextSpan(text: value,
              style: lcdStyle(size: 10, color: WinampColors.lcdText)),
          ],
        ),
      ),
    );
  }

  /// Show exit confirmation dialog in Легенда style.
  /// Triggered by the X button in the title bar AND by hardware back button.
  void _showExitDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => LegendaDialog(
        title: '\u0412\u042B\u0425\u041E\u0414',
        child: Text(
          '\u0412\u044B\u0439\u0442\u0438 \u0438\u0437 \u043F\u0440\u0438\u043B\u043E\u0436\u0435\u043D\u0438\u044F?',
          style: lcdStyle(size: 12, color: WinampColors.lcdText),
          textAlign: TextAlign.center,
        ),
        primaryActions: [
          LegendaActionButton(
            label: '\u041D\u0415\u0422',
            onTap: () => Navigator.of(ctx).pop(),
          ),
          LegendaActionButton(
            label: '\u0414\u0410',
            onTap: () {
              Navigator.of(ctx).pop();
              SystemNavigator.pop();
            },
          ),
        ],
      ),
    );
  }

  /// Build a single EQ band slider for index [i].
  /// Extracted from the EQ body so the build() method stays readable
  /// (and avoids IIFE syntax which some Dart analyzers choke on).
  Widget _buildEqSlider(int i) {
    final freq = kEqBandFreqs[i];
    final label = freq >= 1000
      ? '${(freq / 1000).toStringAsFixed(freq % 1000 == 0 ? 0 : 1)}k'
      : freq.toStringAsFixed(0);
    return _WinampVSlider(
      label: label,
      value: _eqBands[i],
      range: 15.0,
      width: 24,
      onChanged: (v) => _onEqBandChanged(i, v),
    );
  }

  Future<void> _shareCurrentTrack() async {
    final snap = ref.read(playbackSnapshotProvider).valueOrNull;
    final track = snap?.current;
    if (track == null) return;
    try {
      String? filePath;
      if (track.filePath.isNotEmpty && File(track.filePath).existsSync()) {
        filePath = track.filePath;
      } else if (track.uri.startsWith('file://')) {
        final path = Uri.parse(track.uri).toFilePath();
        if (File(path).existsSync()) filePath = path;
      }
      if (filePath == null) return;
      await Share.shareXFiles([XFile(filePath)],
        subject: p.basename(filePath), text: track.title);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final snap = ref.watch(playbackSnapshotProvider).valueOrNull;
    final pos = ref.watch(playbackPositionProvider).valueOrNull ?? Duration.zero;
    final playback = ref.watch(playbackServiceProvider);
    final isPlaying = snap?.isPlaying ?? false;
    final track = snap?.current;
    final queue = snap?.queue ?? const <Track>[];
    final currentIndex = snap?.index ?? 0;
    final duration = snap?.duration ?? Duration.zero;
    final shuffle = snap?.shuffle ?? false;
    final repeatMode = snap?.repeatMode ?? RepeatMode.off;
    final nrmEnabled = snap?.loudnessEnabled ?? true;
    final nrmGainDb = snap?.loudnessGainDb;

    if (track != null) _startTitleScroll(track.title);

    final remainingMs = (duration.inMilliseconds - pos.inMilliseconds)
        .clamp(0, duration.inMilliseconds);
    final remaining = Duration(milliseconds: remainingMs);

    if (currentIndex != _lastScrolledIndex) {
      _lastScrolledIndex = currentIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_playlistScrollController.hasClients) {
          final rowH = 19.0; // must match itemExtent
          final target = currentIndex * rowH;
          final viewport = _playlistScrollController.position.viewportDimension;
          // ALWAYS center current track, not just when out of view
          _playlistScrollController.animateTo(
            (target - viewport / 2 + rowH / 2)
                .clamp(0.0, _playlistScrollController.position.maxScrollExtent),
            duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
        }
      });
    }

    final titleStr = track?.title ?? '---';
    final artistStr = track?.artist ?? '';

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _showExitDialog();
      },
      child: Scaffold(
        backgroundColor: WinampColors.bgMain,
        body: SafeArea(
          child: Column(children: [
          // ==================== MAIN WINDOW ====================
          Container(
            margin: const EdgeInsets.all(1),
            decoration: BoxDecoration(
              color: WinampColors.bgPanel,
              border: Border.all(color: WinampColors.metalMid, width: 2),
            ),
            child: Column(children: [
              WinampTitleBar(title: '\u041F\u0410\u0422\u0415\u0424\u041E\u041D', onClose: _showExitDialog),
              // LCD display — with album art on left (height +30%: 48 -> 64)
              // FIXED height to break layout cycle: stretch + Column(spaceBetween)
              // without a height constraint causes infinite layout exception.
              Container(
                margin: const EdgeInsets.all(1),
                height: 64,
                decoration: BoxDecoration(
                  color: WinampColors.lcdBg,
                  border: Border.all(color: WinampColors.metalMid, width: 2),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Album art (left, full height of LCD — was 48, now 64, +33%)
                    SizedBox(
                      width: 64, height: 64,
                      child: _WinampArtwork(track: track),
                    ),
                    // LCD content (right of art) — fills full 64px height via stretch
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(child: Text(
                                  artistStr.isNotEmpty
                                    ? '$artistStr - ${_scrollTitle(titleStr)}'
                                    : _scrollTitle(titleStr),
                                  style: lcdStyle(size: 11),
                                  maxLines: 1, overflow: TextOverflow.clip,
                                )),
                                Text('CPU ${_cpuPct.toStringAsFixed(1)}%',
                                  style: lcdStyle(size: 10, color: WinampColors.textSecondary)),
                              ],
                            ),
                            Row(children: [
                              // Time display — tap to toggle elapsed/remaining
                              GestureDetector(
                                onTap: () => setState(() => _showRemaining = !_showRemaining),
                                child: Text(
                                  _showRemaining
                                    ? '-${formatDuration(remaining)}'
                                    : formatDuration(pos),
                                  style: lcdStyle(size: 16),
                                ),
                              ),
                              const Spacer(),
                              Text('STEREO',
                                style: lcdStyle(size: 9,
                                  color: isPlaying ? WinampColors.lcdText : WinampColors.lcdDim)),
                              const SizedBox(width: 4),
                              SizedBox(width: 36, height: 12,
                                child: CustomPaint(painter: _WinampSpectrumPainter(_spectrumBars))),
                            ]),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Seek bar
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 1),
                child: WinampSeekBar(
                  position: pos, duration: duration,
                  onSeek: (d) => playback.seekTo(d), segments: 24),
              ),
              // Volume + Balance
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                child: Row(children: [
                  Text('VOL', style: lcdStyle(size: 8, color: WinampColors.textSecondary)),
                  const SizedBox(width: 2),
                  Expanded(flex: 4, child: _WinampHSlider(
                    value: _volume,
                    onChanged: (v) { setState(() => _volume = v); playback.setVolume(v); })),
                  const SizedBox(width: 4),
                  Text('BAL', style: lcdStyle(size: 8, color: WinampColors.textSecondary)),
                  const SizedBox(width: 2),
                  Expanded(flex: 1, child: _WinampHSlider(value: 0.5, onChanged: (_) {})),
                ]),
              ),
            ]),
          ),

          // ==================== BUTTON BLOCK (Row 1 + Row 2, unified border) ====================
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 1, vertical: 1),
            decoration: BoxDecoration(
              color: WinampColors.bgPanel,
              border: Border.all(color: WinampColors.metalMid, width: 2),
            ),
            child: Column(children: [
              // Row 1: PLAYBACK buttons (5 separate buttons with correct behavior)
              // PREV | PLAY | PAUSE | STOP | NEXT
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    // PREV — skip to previous track
                    WinampBevelButton(
                      size: 44,
                      child: SunkenIcon(icon: Icons.skip_previous, size: 28),
                      onTap: () => playback.skipToPrevious(),
                    ),
                    // PLAY — always shows play triangle, calls play() (works from stop/pause)
                    WinampBevelButton(
                      size: 44,
                      child: SunkenIcon(icon: Icons.play_arrow, size: 28),
                      onTap: () => playback.play(),
                    ),
                    // PAUSE — always shows two bars, calls pause() (works when playing)
                    WinampBevelButton(
                      size: 44,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SunkenShape(width: 7, height: 20),
                          const SizedBox(width: 4),
                          SunkenShape(width: 7, height: 20),
                        ],
                      ),
                      onTap: () => playback.pause(),
                    ),
                    // STOP — always shows square, calls stop() (which pauses + seeks to 0)
                    // Note: stop() already does _player.pause() + _player.seek(Duration.zero) internally
                    // Do NOT call seekTo before stop — it causes a race condition where
                    // the seek event (playing=true) cancels the idle exit that stop's pause arms
                    WinampBevelButton(
                      size: 44,
                      child: SunkenShape(width: 20, height: 20),
                      onTap: () => playback.stop(),
                    ),
                    // NEXT — skip to next track
                    WinampBevelButton(
                      size: 44,
                      child: SunkenIcon(icon: Icons.skip_next, size: 28),
                      onTap: () => playback.skipToNext(),
                    ),
                  ],
                ),
              ),
              // Row 2: EQ PL SHF REP NRM (spaceBetween for full-width distribution)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _WinampToggleButton(label: 'EQ', active: _eqPanel,
                      onTap: () => setState(() => _eqPanel = !_eqPanel)),
                    _WinampToggleButton(label: 'PL', active: _plPanel,
                      onTap: () => setState(() => _plPanel = !_plPanel)),
                    _WinampToggleButton(label: 'SHF', active: shuffle,
                      onTap: () => playback.setShuffle(!shuffle)),
                    _WinampToggleButton(
                      label: repeatMode == RepeatMode.one ? 'R1' : 'REP',
                      active: repeatMode != RepeatMode.off,
                      onTap: () {
                        final next = switch (repeatMode) {
                          RepeatMode.off => RepeatMode.all,
                          RepeatMode.all => RepeatMode.one,
                          RepeatMode.one => RepeatMode.off,
                        };
                        playback.setRepeatMode(next);
                      }),
                    // Phase 45/51/52: NRM button — shows volume % when active.
                    // Color gradation: orange=reduced, green=normal, cyan=boosted.
                    _WinampToggleButton(
                      label: nrmEnabled
                          ? (nrmGainDb != null
                              ? '${(math.pow(10.0, nrmGainDb! / 20.0) * 100).round()}%'
                              : 'NRM~')
                          : 'NRM',
                      active: nrmEnabled,
                      labelColor: nrmEnabled
                          ? (nrmGainDb == null
                              ? Colors.amber                          // scanning
                              : nrmGainDb! < -0.1
                                  ? Colors.orange.shade300           // reduced (loud track)
                                  : nrmGainDb! > 0.1
                                      ? Colors.cyan.shade300          // boosted (quiet track)
                                      : WinampColors.lcdText)          // normal (~100%)
                          : null,
                      onTap: () => playback.setLoudnessEnabled(!nrmEnabled),
                    ),
                  ],
                ),
              ),
            ]),
          ),

          // ==================== EQ PANEL (toggles) ====================
          if (_eqPanel)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 1),
              decoration: BoxDecoration(
                color: WinampColors.bgPanel,
                border: Border.all(color: WinampColors.metalMid, width: 2),
              ),
              child: Column(children: [
                // EQ title bar — double solid lines
                WinampTitleBar(title: '\u042D\u041A\u0412\u0410\u041B\u0410\u0419\u0417\u0415\u0420',
                  trailing: _WinampToggleButton(label: 'ON', active: _eqEnabled,
                    onTap: _onEqToggle)),
                // EQ body: Row 1 (5 sliders full width) + Row 2 (6 presets full width)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  color: WinampColors.lcdBg,
                  child: Column(children: [
                    // Row 1: 5 vertical band sliders, each Expanded (full width, even spacing)
                    Row(
                      children: [
                        for (int i = 0; i < kEqBandCount; i++) ...[
                          if (i > 0) const SizedBox(width: 4),
                          Expanded(child: _buildEqSlider(i)),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    // Row 2: 6 preset buttons in toggle-button style, full width
                    Row(
                      children: [
                        Expanded(child: _WinampPresetButton(label: 'FLAT',
                          active: _selectedPreset == 'Flat',
                          onTap: () => _applyPreset(EqPreset.flat))),
                        const SizedBox(width: 3),
                        Expanded(child: _WinampPresetButton(label: 'BASS',
                          active: _selectedPreset == 'Bass',
                          onTap: () => _applyPreset(EqPreset.bass))),
                        const SizedBox(width: 3),
                        Expanded(child: _WinampPresetButton(label: 'TREB',
                          active: _selectedPreset == 'Treble',
                          onTap: () => _applyPreset(EqPreset.treble))),
                        const SizedBox(width: 3),
                        Expanded(child: _WinampPresetButton(label: 'VOCAL',
                          active: _selectedPreset == 'Vocal',
                          onTap: () => _applyPreset(EqPreset.vocal))),
                        const SizedBox(width: 3),
                        Expanded(child: _WinampPresetButton(label: 'ROCK',
                          active: _selectedPreset == 'Rock',
                          onTap: () => _applyPreset(EqPreset.rock))),
                        const SizedBox(width: 3),
                        Expanded(child: _WinampPresetButton(label: 'POP',
                          active: _selectedPreset == 'Pop',
                          onTap: () => _applyPreset(EqPreset.pop))),
                      ],
                    ),
                  ]),
                ),
              ]),
            ),

          // ==================== PLAYLIST (fills remaining space) ====================
          if (_plPanel)
            Expanded(
              child: Container(
                margin: const EdgeInsets.fromLTRB(2, 0, 2, 0),
                decoration: BoxDecoration(
                  color: WinampColors.bgPanel,
                  border: Border.all(color: WinampColors.metalMid, width: 2)),
                child: Column(children: [
                  // Playlist title bar — double solid lines
                  WinampTitleBar(title: '\u041F\u0410\u0422\u0415\u0424\u041E\u041D \u0421\u041F\u0418\u0421\u041E\u041A'),
                  Expanded(
                    child: Container(
                      color: WinampColors.lcdBg,
                      child: ListView.builder(
                        controller: _playlistScrollController,
                        padding: const EdgeInsets.symmetric(vertical: 1),
                        itemCount: queue.length, itemExtent: 19,
                        itemBuilder: (_, i) {
                          final t = queue[i];
                          final isCurrent = i == currentIndex;
                          final dur = t.durationMs > 0
                            ? formatDuration(Duration(milliseconds: t.durationMs)) : '';
                          return GestureDetector(
                            onTap: () => playback.playQueue(tracks: queue, startIndex: i),
                            onLongPress: () => _showTrackInfo(t),
                            child: Container(
                              color: isCurrent ? WinampColors.lcdText.withOpacity(0.08) : Colors.transparent,
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              child: Row(children: [
                                SizedBox(width: 36, child: Text('${i + 1}',
                                  style: lcdStyle(size: 12,
                                    color: isCurrent ? WinampColors.lcdText : WinampColors.textMuted))),
                                Expanded(child: Text(
                                  t.artist.isNotEmpty ? '${t.artist} - ${t.title}' : t.title,
                                  style: lcdStyle(size: 12,
                                    color: isCurrent ? WinampColors.lcdText : WinampColors.textSecondary),
                                  maxLines: 1, overflow: TextOverflow.ellipsis)),
                                if (dur.isNotEmpty)
                                  Text(dur, style: lcdStyle(size: 12, color: WinampColors.textMuted)),
                              ]),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  // Info box — track count + total duration
                  Container(
                    height: 14,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    decoration: BoxDecoration(
                      color: WinampColors.lcdBg,
                      border: Border(top: BorderSide(color: WinampColors.metalDark, width: 0.5)),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('${queue.length} tracks',
                          style: lcdStyle(size: 8, color: WinampColors.textSecondary)),
                        Text(_formatTotal(queue),
                          style: lcdStyle(size: 8, color: WinampColors.textSecondary)),
                      ],
                    ),
                  ),
                ]),
              ),
            ),
          // When playlist hidden, push action bar to bottom with Spacer
          if (!_plPanel) const Spacer(),

          // ==================== ACTION BAR (ALWAYS visible, 2x size) ====================
          Container(
            height: 52,
            margin: const EdgeInsets.fromLTRB(2, 0, 2, 2),
            decoration: BoxDecoration(
              color: WinampColors.bgPanel,
              border: Border.all(color: WinampColors.metalMid, width: 2)),
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _WinampActionButton(label: 'ADD', onTap: _addTracks),
                _WinampActionButton(label: 'SHR', onTap: _shareCurrentTrack),
                _WinampActionButton(label: 'MISC', onTap: () => widget.onExit?.call()),
              ],
            ),
          ),
        ]),
        ),
      ),
    );
  }
}

// ==================== WIDGETS ====================

class _WinampHSlider extends StatelessWidget {
  const _WinampHSlider({required this.value, required this.onChanged});
  final double value;
  final ValueChanged<double> onChanged;
  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final seg = 20;
      final filled = (value * seg).round();
      return GestureDetector(
        onTapDown: (d) => onChanged(
            (d.localPosition.dx / c.maxWidth).clamp(0.0, 1.0)),
        onHorizontalDragUpdate: (d) => onChanged(
            (d.localPosition.dx / c.maxWidth).clamp(0.0, 1.0)),
        child: Container(
          height: 8,
          decoration: BoxDecoration(
            color: WinampColors.lcdBg,
            border: Border.all(color: WinampColors.metalMid, width: 2),
          ),
          child: Row(
            children: List.generate(seg, (i) {
              return Expanded(
                child: Container(
                  margin: const EdgeInsets.symmetric(
                      horizontal: 0.5, vertical: 1),
                  color: i < filled
                      ? WinampColors.lcdText
                      : WinampColors.lcdDim,
                ),
              );
            }),
          ),
        ),
      );
    });
  }
}

class _WinampVSlider extends StatelessWidget {
  const _WinampVSlider({
    required this.label,
    required this.value,
    required this.onChanged,
    this.range = 15.0,
    this.width = 24,
  });
  final String label;
  final double value; // -range to +range dB
  final ValueChanged<double> onChanged;
  final double range;
  final double width; // LED segment column width (was 12, default 24 now)

  @override
  Widget build(BuildContext context) {
    final normalized = (value + range) / (range * 2);
    final seg = 14;
    final filled = (normalized * seg).round();
    final centerSeg = seg ~/ 2;
    return GestureDetector(
      onTapDown: (d) {
        final box = context.findRenderObject() as RenderBox;
        final local = box.globalToLocal(d.globalPosition);
        final h = box.size.height.clamp(1.0, double.infinity);
        final norm = 1.0 - (local.dy / h).clamp(0.0, 1.0);
        onChanged((norm * range * 2 - range).clamp(-range, range));
      },
      onVerticalDragUpdate: (d) {
        final box = context.findRenderObject() as RenderBox;
        final local = box.globalToLocal(d.globalPosition);
        final h = box.size.height.clamp(1.0, double.infinity);
        final norm = 1.0 - (local.dy / h).clamp(0.0, 1.0);
        onChanged((norm * range * 2 - range).clamp(-range, range));
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // LED segments (vertical) — width now configurable (default 24, was 12)
          Container(
            width: width, height: 56,
            decoration: BoxDecoration(
              color: WinampColors.lcdBg,
              border: Border.all(color: WinampColors.metalMid, width: 2)),
            child: Column(
              children: List.generate(seg, (i) {
                // i=0 is top (+12dB), i=seg-1 is bottom (-12dB)
                final isFilled = i < filled;
                final isCenter = i == centerSeg;
                return Expanded(child: Container(
                  margin: const EdgeInsets.symmetric(vertical: 0.5, horizontal: 1),
                  color: isFilled
                    ? WinampColors.lcdText
                    : (isCenter ? WinampColors.lcdDim.withGreen(0x80) : WinampColors.lcdDim),
                ));
              }).reversed.toList(), // reversed so top = high
            ),
          ),
          const SizedBox(height: 2),
          Text(label, style: lcdStyle(size: 10, color: WinampColors.textMuted)),
        ],
      ),
    );
  }
}

class _WinampToggleButton extends StatelessWidget {
  const _WinampToggleButton({required this.label, required this.active, required this.onTap, this.labelColor});
  final String label; final bool active; final VoidCallback onTap;
  final Color? labelColor; // Phase 52: optional custom color for active state
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 44, height: 28,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: active ? Alignment.bottomCenter : Alignment.topCenter,
            end: active ? Alignment.topCenter : Alignment.bottomCenter,
            colors: [WinampColors.metalLight, WinampColors.metalMid, WinampColors.metalDark]),
          border: Border.all(color: WinampColors.metalDarker, width: 1)),
        child: Center(child: Text(label,
          style: lcdStyle(size: 14,
            color: active ? (labelColor ?? WinampColors.lcdText) : WinampColors.metalDarker)
              .copyWith(fontWeight: FontWeight.bold))),
      ),
    );
  }
}

class _WinampActionButton extends StatelessWidget {
  const _WinampActionButton({required this.label, required this.onTap});
  final String label; final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [WinampColors.metalLight, WinampColors.metalMid, WinampColors.metalDark]),
          border: Border.all(color: WinampColors.metalDarker, width: 1)),
        child: Center(
          child: Text(label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: lcdStyle(size: 14, color: WinampColors.metalDarker)
                .copyWith(fontWeight: FontWeight.bold)),
        ),
      ),
    );
  }
}

/// EQ preset button — same style as _WinampToggleButton (44x28 metallic, bold).
/// Width auto-fills via parent Expanded. Font 11pt with ellipsis so "VOCAL" fits.
class _WinampPresetButton extends StatelessWidget {
  const _WinampPresetButton({required this.label, required this.active, required this.onTap});
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 28,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: active ? Alignment.bottomCenter : Alignment.topCenter,
            end: active ? Alignment.topCenter : Alignment.bottomCenter,
            colors: [WinampColors.metalLight, WinampColors.metalMid, WinampColors.metalDark]),
          border: Border.all(color: WinampColors.metalDarker, width: 1)),
        child: Center(child: Text(label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: lcdStyle(size: 11,
            color: active ? WinampColors.lcdText : WinampColors.metalDarker)
              .copyWith(fontWeight: FontWeight.bold))),
      ),
    );
  }
}

/// Album artwork for Winamp LCD.
/// Tries in order:
///   1. track.artUri (cover.jpg path from folder scan or MediaStore)
///   2. Embedded artwork in the audio file (via native tag reader readArtwork)
///   3. cover.jpg / folder.jpg / album.jpg in same directory
///   4. Fallback (pathephon_fallback.png or graphic_eq icon)
class _WinampArtwork extends StatefulWidget {
  const _WinampArtwork({required this.track});
  final Track? track;

  @override
  State<_WinampArtwork> createState() => _WinampArtworkState();
}

class _WinampArtworkState extends State<_WinampArtwork> {
  static final Map<String, String?> _coverCache = {};
  static final Map<String, Uint8List?> _embeddedArtCache = {};
  static const _tagChannel = MethodChannel('pathephon/tag_reader');

  @override
  Widget build(BuildContext context) {
    final t = widget.track;
    if (t == null) return _fallback();

    // 1. Try artUri (cover.jpg path from folder scan or MediaStore)
    if (t.artUri.isNotEmpty) {
      if (t.artUri.startsWith('file://')) {
        return Image.file(File(Uri.parse(t.artUri).toFilePath()),
            fit: BoxFit.cover, width: 64, height: 64,
            errorBuilder: (_, __, ___) => _fallback());
      }
      return Image.network(t.artUri, fit: BoxFit.cover, width: 64, height: 64,
          errorBuilder: (_, __, ___) => _fallback());
    }

    final fp = t.filePath.isNotEmpty ? t.filePath : null;

    // 2. Try embedded artwork (from audio file tags — ID3 APIC, FLAC picture, etc.)
    if (fp != null && _embeddedArtCache.containsKey(fp)) {
      final cached = _embeddedArtCache[fp];
      if (cached != null) {
        return Image.memory(cached,
            fit: BoxFit.cover, width: 64, height: 64,
            errorBuilder: (_, __, ___) => _fallback());
      }
      // cached null = no embedded art, try cover.jpg next
    } else if (fp != null) {
      _loadEmbeddedArt(fp);
    }

    // 3. Try cover.jpg / folder.jpg in same directory
    if (fp != null && _coverCache.containsKey(fp)) {
      final cached = _coverCache[fp];
      if (cached != null) {
        return Image.file(File(Uri.parse(cached).toFilePath()),
            fit: BoxFit.cover, width: 64, height: 64,
            errorBuilder: (_, __, ___) => _fallback());
      }
      return _fallback();
    }
    if (fp != null && !_coverCache.containsKey(fp)) _findCover(fp);

    return _fallback();
  }

  /// Load embedded artwork from audio file via native tag reader.
  void _loadEmbeddedArt(String filePath) {
    _embeddedArtCache[filePath] = null; // mark as loading
    _tagChannel.invokeMethod<Uint8List>('readArtwork', {'path': filePath}).then((bytes) {
      _embeddedArtCache[filePath] = bytes;
      if (mounted) setState(() {});
    }).catchError((_) {
      _embeddedArtCache[filePath] = null;
      if (mounted) setState(() {});
    });
  }

  void _findCover(String filePath) async {
    try {
      final dir = File(filePath).parent;
      if (dir.existsSync()) {
        final entities = await dir.list().toList();
        for (final e in entities) {
          final name = e.uri.pathSegments.last.toLowerCase();
          if (name == 'cover.jpg' || name == 'folder.jpg' ||
              name == 'album.jpg' || name == 'front.jpg' ||
              name == 'cover.png' || name == 'folder.png') {
            _coverCache[filePath] = 'file://${e.path}';
            if (mounted) setState(() {});
            return;
          }
        }
      }
    } catch (_) {}
    _coverCache[filePath] = null;
  }

  Widget _fallback() {
    return Container(
      color: WinampColors.bgPanel,
      width: 64, height: 64,
      child: Image.asset('assets/pathephon_fallback.png',
          fit: BoxFit.cover, width: 64, height: 64,
          errorBuilder: (_, __, ___) => Icon(Icons.graphic_eq,
              size: 24, color: WinampColors.lcdDim)),
    );
  }
}

class _WinampSpectrumPainter extends CustomPainter {
  final List<double> bars;
  _WinampSpectrumPainter(this.bars);
  @override
  void paint(Canvas canvas, Size size) {
    if (bars.isEmpty) return;
    final barW = size.width / bars.length;
    final paint = Paint()..color = WinampColors.lcdText;
    for (var i = 0; i < bars.length; i++) {
      final h = (bars[i] * size.height).clamp(0.0, size.height);
      canvas.drawRect(Rect.fromLTWH(i * barW + 0.5, size.height - h, barW - 1, h), paint);
    }
  }
  @override
  bool shouldRepaint(_) => true;
}
