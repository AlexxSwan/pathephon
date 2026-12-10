// ============================================================================
//  playback_service.dart — v1.0.11+254
//  v0.11.39+233 base + idle exit (20 min без воспроизведения -> exit(0))
// ============================================================================
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show MethodChannel, SystemNavigator, Uint8List;
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/utils/replaygain.dart';
import '../domain/enums/repeat_mode.dart';
import '../domain/models/track.dart';
import 'crash_logger.dart';

abstract class PlaybackService {
  Stream<PlaybackSnapshot> get state;
  Stream<Duration> get positionStream;
  Stream<int> get audioSessionIdStream;

  Future<void> playQueue({required List<Track> tracks, required int startIndex});
  Future<void> playSingle(Track track);
  Future<void> addToQueue(List<Track> tracks);
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> clearQueue();
  Future<void> seekTo(Duration position);
  Future<void> skipToNext();
  Future<void> skipToPrevious();
  Future<void> setShuffle(bool enabled);
  Future<void> setRepeatMode(RepeatMode mode);
  Future<void> setVolume(double volume);
  Future<void> setSpeed(double speed);
  Future<void> setReplayGain(ReplayGainMode mode);
  Future<void> setLoudnessEnabled(bool enabled);
  Future<void> setEqualizerBands(List<double> gainsDb, {required bool enabled});
  Future<void> restoreSavedQueue();
  Map<String, dynamic> getStatistics();
  void saveStatistics();
}

class PlaybackSnapshot {
  const PlaybackSnapshot({
    required this.current, required this.queue, required this.index,
    required this.position, required this.duration, required this.isPlaying,
    required this.isBuffering, required this.shuffle,
    required this.repeatMode, required this.replayGainMode,
    required this.loudnessEnabled, required this.loudnessGainDb,
  });
  final Track? current; final List<Track> queue; final int index;
  final Duration position; final Duration duration;
  final bool isPlaying; final bool isBuffering; final bool shuffle;
  final RepeatMode repeatMode; final ReplayGainMode replayGainMode;
  // Phase 45: RMS-based loudness normalization state.
  final bool loudnessEnabled;       // NRM on/off
  final double? loudnessGainDb;     // applied gain in dB (null = scanning)
  static PlaybackSnapshot empty = PlaybackSnapshot(
    current: null, queue: const [], index: 0, position: Duration.zero,
    duration: Duration.zero, isPlaying: false, isBuffering: false,
    shuffle: false, repeatMode: RepeatMode.off, replayGainMode: ReplayGainMode.off,
    loudnessEnabled: true, loudnessGainDb: null,
  );
}

class JustAudioPlaybackService implements PlaybackService {
  JustAudioPlaybackService(this._prefs) { _init(); }
  final SharedPreferences _prefs;
  static const _queueKey = 'pathephon.queue.v1';
  static const _indexKey = 'pathephon.queue.index.v1';
  static const _positionKey = 'pathephon.queue.position.v1';
  static const _shuffleKey = 'pathephon.shuffle.v1';
  static const _repeatKey = 'pathephon.repeat.v1';
  static const _batteryChannel = MethodChannel('pathephon/battery');

  final _player = AudioPlayer();
  final _initCompleter = Completer<void>();

  static const _nativeChannel = MethodChannel('pathephon/native_media_session');
  static const _tagChannel = MethodChannel('pathephon/tag_reader');

  List<Track> _queue = const [];
  int _index = 0;
  bool _shuffle = false;
  RepeatMode _repeat = RepeatMode.off;
  ReplayGainMode _rg = ReplayGainMode.off;

  Timer? _idleExitTimer;
  static const _idleExitThreshold = Duration(minutes: 10);
  int? _lastDurationMs;
  DateTime _sessionStart = DateTime.now();
  int _sessionTracksPlayed = 0;
  int _sessionPlayTimeMs = 0;
  DateTime? _playStartTime;
  int _allTimePlayMs = 0;
  int _allTimeTracks = 0;
  // Phase 43: track previous playing state to detect false->true transitions.
  // When playback starts/resumes, we call reclaimPriority() to steal
  // MediaSession priority back from MAX (ru.oneme.app).
  bool _wasPlaying = false;
  // Phase 44/45: RMS-based loudness normalization.
  String? _lastLoudnessFilePath;
  static const _loudnessKeyPrefix = 'pathephon.loudness.';
  static const _loudnessTargetDb = -16.0;
  static const _loudnessEnabledKey = 'pathephon.loudness.enabled';
  bool _loudnessEnabled = true;      // persisted in SharedPreferences
  double? _loudnessGainDb;           // last applied gain (for UI display)

  // Phase 51: store audio session ID for LoudnessEnhancer.
  int? _audioSessionId;

  final _stateController = StreamController<PlaybackSnapshot>.broadcast();
  final _sessionIdController = StreamController<int>.broadcast();

  @override
  Stream<PlaybackSnapshot> get state => _stateController.stream;
  @override
  Stream<Duration> get positionStream => _player.positionStream;
  @override
  Stream<int> get audioSessionIdStream => _sessionIdController.stream;

  Future<void> _init() async {
    crashLogger.log('_init() START');
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      await session.setActive(true);
      crashLogger.log('AudioSession OK + active');

      session.interruptionEventStream.listen((event) {
        crashLogger.log('Audio interruption: type=${event.type}, begin=${event.begin}');
      });
      session.devicesChangedEventStream.listen((devices) {
        crashLogger.log('Audio devices changed: ${devices.devicesRemoved.length} removed, ${devices.devicesAdded.length} added');
        for (final d in devices.devicesRemoved) { crashLogger.log('  Device REMOVED: ${d.name}'); }
        for (final d in devices.devicesAdded) { crashLogger.log('  Device ADDED: ${d.name}'); }
      });
    } catch (e, st) {
      crashLogger.error('AudioSession failed', e, st);
    }

    _stateController.add(PlaybackSnapshot.empty);

    _player.playerStateStream.listen((st) {
      if (st.processingState == ProcessingState.completed) {
        crashLogger.log('Track completed, auto-advancing');
        if (_player.hasNext) {
          _player.seekToNext().then((_) {
            _player.play();
            _notifyNativePlaybackState(true);
          });
        } else {
          _player.seek(Duration.zero);
          _notifyNativePlaybackState(false);
        }
        return;
      }
      _emitState(st);
      _savePosition();
      _notifyNativePlaybackState(st.playing);
      // Phase 43: re-claim MediaSession priority when playback starts/resumes.
      // Covers: app start + play, pause -> resume, BT headphone play button.
      // (Track changes are already handled in sequenceStateStream listener.)
      if (st.playing && !_wasPlaying) {
        try {
          _nativeChannel.invokeMethod('reclaimPriority');
          crashLogger.log('reclaimPriority invoked (playback started)');
        } catch (_) {}
      }
      _wasPlaying = st.playing;
    });

    _player.sequenceStateStream.listen((seqState) {
      if (seqState != null && seqState.currentIndex >= 0) {
        if (seqState.currentIndex != _index) {
          _sessionTracksPlayed++;
          _saveQueue();
          // Phase 42: aggressively re-claim MediaSession priority from MAX
          // (ru.oneme.app) on every track change — auto-advance or manual
          // next/prev. The native side toggles isActive false->true, re-sets
          // flags, and re-sets MediaButtonReceiver PendingIntent.
          try {
            _nativeChannel.invokeMethod('reclaimPriority');
          } catch (_) {}
        }
        _index = seqState.currentIndex;
        // Phase 44: apply RMS-based loudness normalization on every track.
        _applyLoudnessNormalization();
        _emitState(_player.playerState);
        _updateMediaItem();
        _notifyNativePlaybackState(_player.playing);
      }
    });

    _player.durationStream.listen((duration) {
      if (duration == null || _queue.isEmpty) return;
      final ms = duration.inMilliseconds;
      if (ms == _lastDurationMs) return;
      _lastDurationMs = ms;
      crashLogger.log('durationStream: ${ms}ms');
      _updateMediaItem();
    });

    _player.androidAudioSessionIdStream.listen((id) {
      if (id != null) {
        _sessionIdController.add(id);
        _audioSessionId = id;
      }
    });

    _allTimePlayMs = _prefs.getInt('pathephon.stats.playtime_ms') ?? 0;
    _allTimeTracks = _prefs.getInt('pathephon.stats.tracks_played') ?? 0;

    _allTimePlayMs = _prefs.getInt('pathephon.stats.playtime_ms') ?? 0;
    _allTimeTracks = _prefs.getInt('pathephon.stats.tracks_played') ?? 0;

    Timer.periodic(const Duration(seconds: 5), (_) {
      if (_queue.isNotEmpty) { _savePosition(); _saveQueue(); _emitState(_player.playerState); saveStatistics(); }
    });

    _nativeChannel.setMethodCallHandler((call) async {
      crashLogger.log('BT event from native: ${call.method}');
      try {
        switch (call.method) {
          case 'play':
          case 'play_pause':
            if (_player.playing) {
              await _player.pause();
            } else {
              await _player.play();
              try {
                final s = await AudioSession.instance;
                await s.setActive(true);
              } catch (_) {}
            }
            break;
          case 'pause': await _player.pause(); break;
          case 'next':  if (_player.hasNext) await _player.seekToNext(); break;
          case 'prev':  if (_player.hasPrevious) await _player.seekToPrevious(); break;
          case 'stop':  await _player.stop(); break;
          case 'fast_forward':
            await _player.seek(_player.position + const Duration(seconds: 10));
            break;
          case 'rewind':
            await _player.seek(_player.position - const Duration(seconds: 10));
            break;
          case 'seek':
            final pos = call.arguments['position'] as int?;
            if (pos != null) await _player.seek(Duration(milliseconds: pos));
            break;
        }
      } catch (e, st) {
        crashLogger.error('BT handler error (${call.method})', e, st);
      }
    });
    crashLogger.log('native channel handler set');

    _notifyNativePlaybackState(false);
    crashLogger.log('initial playbackState pushed');

    // Phase 45: load loudness normalization enabled flag from prefs.
    _loudnessEnabled = _prefs.getBool(_loudnessEnabledKey) ?? true;
    crashLogger.log('loudness normalization: $_loudnessEnabled');

    _initCompleter.complete();
    crashLogger.log('_init() DONE');
  }

  void _notifyNativePlaybackState(bool playing) {
    if (playing && _playStartTime == null) { _playStartTime = DateTime.now(); }
    else if (!playing && _playStartTime != null) { _sessionPlayTimeMs += DateTime.now().difference(_playStartTime!).inMilliseconds; _playStartTime = null; }
    _resetIdleExitTimer(playing);
    try {
      var posMs = _player.position.inMilliseconds;
      final durMs = _player.duration?.inMilliseconds ?? 0;
      if (durMs > 0 && posMs >= durMs) {
        posMs = (durMs - 500).clamp(0, durMs);
      }
      _nativeChannel.invokeMethod('setPlaybackState', {
        'playing': playing,
        'position': posMs,
        'hasNext': _player.hasNext,
        'hasPrev': _player.hasPrevious,
      });
    } catch (_) {}
  }

  /// Idle-exit timer: when playback is not playing, arm a timer that fires
  /// after _idleExitThreshold (20 minutes) and silently closes the app.
  /// When playback resumes (playing=true), the timer is cancelled.
  void _resetIdleExitTimer(bool playing) {
    if (playing) {
      try { _batteryChannel.invokeMethod('cancelIdleExit'); } catch (_) {}
      crashLogger.log('Idle exit cancelled (playback resumed)');
    } else {
      try {
        _batteryChannel.invokeMethod('setIdleExit', {'delayMs': _idleExitThreshold.inMilliseconds});
      } catch (_) {}
      crashLogger.log('Idle exit armed via native (10 min)');
    }
  }

  static final Map<String, Uint8List?> _widgetArtCache = {};
  static final Map<String, String> _widgetCoverCache = {};

  Future<String> _findCoverForWidget(String filePath) async {
    try {
      final dir = File(filePath).parent;
      final dirPath = dir.path;
      final cached = _widgetCoverCache[dirPath];
      if (cached != null && cached.isNotEmpty) return cached;
      if (!dir.existsSync()) return '';
      final entities = await dir.list().toList();
      for (final e in entities) {
        final name = e.uri.pathSegments.last.toLowerCase();
        if (name == 'cover.jpg' || name == 'folder.jpg' ||
            name == 'album.jpg' || name == 'front.jpg' ||
            name == 'cover.png' || name == 'folder.png') {
          final cover = 'file://${e.path}';
          _widgetCoverCache[dirPath] = cover;
          return cover;
        }
      }
    } catch (_) {}
    return '';
  }

  void _updateMediaItem() async {
    if (_queue.isEmpty) return;
    final idx = _player.currentIndex ?? _index;
    if (idx < 0 || idx >= _queue.length) return;
    final t = _queue[idx];
    if (t.artist.isEmpty && t.filePath.isNotEmpty) { _readTagsAndUpdate(t.filePath); return; }
    final durationMs = (t.durationMs > 0) ? t.durationMs : (_player.duration?.inMilliseconds ?? 0);
    try {
      final artUri = t.artUri;
      final mediaItem = <String, dynamic>{
        'title': t.title, 'artist': t.artist.isNotEmpty ? t.artist : 'Pathephon',
        'album': t.album, 'durationMs': durationMs, 'artUri': artUri,
      };
      if (artUri.isEmpty && t.filePath.isNotEmpty) {
        Uint8List? artBytes;
        if (_widgetArtCache.containsKey(t.filePath)) { artBytes = _widgetArtCache[t.filePath]; }
        else { try { artBytes = await _tagChannel.invokeMethod<Uint8List>('readArtwork', {'path': t.filePath}); _widgetArtCache[t.filePath] = artBytes; } catch (_) { _widgetArtCache[t.filePath] = null; } }
        if (artBytes != null) { mediaItem['artBytes'] = artBytes; }
        else { final cover = await _findCoverForWidget(t.filePath); if (cover.isNotEmpty) mediaItem['artUri'] = cover; }
      }
      _nativeChannel.invokeMethod('setMediaItem', mediaItem);
      _notifyNativePlaybackState(_player.playing);
    } catch (_) {}
  }

  // Phase 48: debounce — prevent duplicate readTags calls for the same file.
  String? _lastTagsFilePath;
  DateTime? _lastTagsCallTime;

  Future<void> _readTagsAndUpdate(String filePath) async {
    // Debounce: skip if called for the same file within 3 seconds.
    final now = DateTime.now();
    if (filePath == _lastTagsFilePath && _lastTagsCallTime != null &&
        now.difference(_lastTagsCallTime!) < const Duration(seconds: 3)) {
      return;
    }
    _lastTagsFilePath = filePath;
    _lastTagsCallTime = now;
    try {
      final tags = await _tagChannel.invokeMethod<Map>('readTags', {'path': filePath});
      if (tags == null) return;
      final currentIdx = _player.currentIndex ?? _index;
      if (currentIdx < 0 || currentIdx >= _queue.length) return;
      if (_queue[currentIdx].filePath != filePath) { crashLogger.log('_readTagsAndUpdate: track changed, discarding'); return; }
      final title = tags['title'] as String? ?? '';
      final artist = tags['artist'] as String? ?? '';
      final album = tags['album'] as String? ?? '';
      final durationMs = int.tryParse(tags['durationMs'] as String? ?? '0') ?? 0;
      crashLogger.log('tags loaded: title="$title" artist="$artist" dur=$durationMs');
      final old = _queue[currentIdx];
      final newList = List<Track>.from(_queue);
      newList[currentIdx] = old.copyWith(
        title: title.isNotEmpty ? title : old.title,
        artist: artist.isNotEmpty ? artist : old.artist,
        album: album.isNotEmpty ? album : old.album,
        albumArtist: tags['albumArtist'] as String? ?? old.albumArtist,
        durationMs: durationMs > 0 ? durationMs : old.durationMs,
      );
      _queue = List.unmodifiable(newList);
      _emitState(_player.playerState);
      final artUri = newList[currentIdx].artUri;
      final mediaItem = <String, dynamic>{
        'title': title.isNotEmpty ? title : old.title,
        'artist': artist.isNotEmpty ? artist : 'Pathephon',
        'album': album.isNotEmpty ? album : old.album,
        'durationMs': durationMs > 0 ? durationMs : old.durationMs,
        'artUri': artUri,
      };
      if (artUri.isEmpty) {
        final ab = tags['artBytes'];
        if (ab != null) { mediaItem['artBytes'] = ab; }
        else { final cover = await _findCoverForWidget(filePath); if (cover.isNotEmpty) mediaItem['artUri'] = cover; }
      }
      _nativeChannel.invokeMethod('setMediaItem', mediaItem);
      _notifyNativePlaybackState(_player.playing);
    } catch (e, st) { crashLogger.error('_readTagsAndUpdate failed', e, st); }
  }

  void _emitState(PlayerState st) {
    try {
      final currentIndex = _player.currentIndex ?? _index;
      _index = currentIndex;
      var pos = _player.position;
      final dur = _player.duration ?? Duration.zero;
      if (dur.inMilliseconds > 0 && pos.inMilliseconds >= dur.inMilliseconds) {
        pos = Duration(milliseconds: (dur.inMilliseconds - 500).clamp(0, dur.inMilliseconds));
      }
      _stateController.add(PlaybackSnapshot(
        current: _queue.isEmpty ? null : _queue[currentIndex.clamp(0, _queue.length - 1)],
        queue: _queue, index: currentIndex,
        position: pos, duration: dur,
        isPlaying: st.playing,
        isBuffering: st.processingState == ProcessingState.loading || st.processingState == ProcessingState.buffering,
        shuffle: _shuffle, repeatMode: _repeat, replayGainMode: _rg,
        loudnessEnabled: _loudnessEnabled,
        loudnessGainDb: _loudnessGainDb,
      ));
    } catch (e, st) {
      crashLogger.error('_emitState failed', e, st);
    }
  }

  Future<void> _saveQueue() async {
    try {
      await _prefs.setString(_queueKey, jsonEncode(_queue.map((t) => t.toJson()).toList()));
      await _prefs.setInt(_indexKey, _index);
    } catch (_) {}
  }

  Future<void> _savePosition() async {
    if (_queue.isEmpty) return;
    try { await _prefs.setInt(_positionKey, _player.position.inMilliseconds); } catch (_) {}
  }

  @override
  Future<void> restoreSavedQueue() async {
    try {
      await _initCompleter.future;
      _shuffle = _prefs.getBool(_shuffleKey) ?? false;
      _repeat = RepeatMode.values[_prefs.getInt(_repeatKey) ?? 0];
      try { await _player.setShuffleModeEnabled(_shuffle); } catch (_) {}
      try {
        final am = switch (_repeat) {
          RepeatMode.off => LoopMode.off, RepeatMode.all => LoopMode.all, RepeatMode.one => LoopMode.one,
        };
        await _player.setLoopMode(am);
      } catch (_) {}
      crashLogger.log('Restored: shuffle=$_shuffle, repeat=$_repeat');

      // Phase 46: scan durations for restored tracks in the background.
      _scanDurationsInBackground();

      final raw = _prefs.getString(_queueKey);
      if (raw == null) return;
      final list = jsonDecode(raw) as List;
      final tracks = list.map((j) => Track.fromJson(j as Map<String, dynamic>)).toList(growable: false);
      if (tracks.isEmpty) return;
      _queue = List.unmodifiable(tracks);
      _index = _prefs.getInt(_indexKey) ?? 0;
      final savedPos = Duration(milliseconds: _prefs.getInt(_positionKey) ?? 0);
      final sources = tracks.map(_toSource).toList(growable: false);
      final initial = _index.clamp(0, sources.length - 1);
      await _player.setAudioSource(
        ConcatenatingAudioSource(children: sources, useLazyPreparation: true),
        initialPosition: savedPos, initialIndex: initial,
      );
      _updateMediaItem();
      _notifyNativePlaybackState(false);
      _stateController.add(PlaybackSnapshot(
        current: _queue[initial], queue: _queue, index: initial,
        position: savedPos, duration: _player.duration ?? Duration.zero,
        isPlaying: false, isBuffering: false,
        shuffle: _shuffle, repeatMode: _repeat, replayGainMode: _rg,
        loudnessEnabled: _loudnessEnabled, loudnessGainDb: _loudnessGainDb,
      ));
    } catch (e, st) {
      crashLogger.error('restoreSavedQueue failed', e, st);
    }
  }

  @override
  Future<void> addToQueue(List<Track> tracks) async {
    try {
      if (tracks.isEmpty) return;
      _queue = List.unmodifiable([..._queue, ...tracks]);
      final sources = tracks.map(_toSource).toList();
      final currentSource = _player.audioSource;
      if (currentSource is ConcatenatingAudioSource) {
        for (final s in sources) { await currentSource.add(s); }
      }
      await _saveQueue();
      _scanDurationsInBackground();
    } catch (e, st) {
      crashLogger.error('addToQueue failed', e, st);
    }
  }

  @override
  Future<void> playSingle(Track track) async {
    try { await playQueue(tracks: [track], startIndex: 0); }
    catch (e, st) { crashLogger.error('playSingle failed', e, st); }
  }

  @override
  Future<void> playQueue({required List<Track> tracks, required int startIndex}) async {
    try {
      await _initCompleter.future;
      if (tracks.isEmpty) return;
      _queue = List.unmodifiable(tracks);
      _index = startIndex.clamp(0, tracks.length - 1);
      final sources = tracks.map(_toSource).toList(growable: false);
      final initial = startIndex.clamp(0, sources.length - 1);
      await _player.setAudioSource(
        ConcatenatingAudioSource(children: sources, useLazyPreparation: true),
        initialPosition: Duration.zero, initialIndex: initial,
      );
      await _player.seek(Duration.zero, index: initial);
      _updateMediaItem();
      _notifyNativePlaybackState(false);
      await _player.play();
      try {
        final s = await AudioSession.instance;
        await s.setActive(true);
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 100));
      _notifyNativePlaybackState(true);
      crashLogger.log('playQueue: playing "${tracks[initial].title}"');
      await _saveQueue();
      _scanDurationsInBackground();
      _requestBatteryExemptionIfNeeded();
    } catch (e, st) {
      crashLogger.error('playQueue(startIndex=$startIndex, count=${tracks.length}) FAILED', e, st);
      _stateController.add(PlaybackSnapshot.empty);
      try { _notifyNativePlaybackState(false); } catch (_) {}
    }
  }

  Future<void> _requestBatteryExemptionIfNeeded() async {
    try {
      final alreadyAsked = _prefs.getBool('pathephon.battery_exempt_requested') ?? false;
      if (alreadyAsked) return;
      final isIgnoring = await _batteryChannel.invokeMethod<bool>('isIgnoringBatteryOptimizations') ?? false;
      if (isIgnoring) {
        await _prefs.setBool('pathephon.battery_exempt_requested', true);
        crashLogger.log('Battery optimization already exempt');
        return;
      }
      crashLogger.log('Requesting battery optimization exemption...');
      await _batteryChannel.invokeMethod<bool>('requestIgnoreBatteryOptimizations');
      await _prefs.setBool('pathephon.battery_exempt_requested', true);
      crashLogger.log('Battery optimization exemption requested');
    } catch (e, st) {
      crashLogger.error('_requestBatteryExemptionIfNeeded failed', e, st);
    }
  }

  AudioSource _toSource(Track t) {
    Uri uri;
    if (t.uri.startsWith('file://') || t.uri.startsWith('content://') ||
        t.uri.startsWith('http://') || t.uri.startsWith('https://')) {
      uri = Uri.parse(t.uri);
    } else if (t.filePath.isNotEmpty) {
      uri = Uri.file(t.filePath);
    } else {
      uri = Uri.parse(t.uri);
    }
    return AudioSource.uri(uri);
  }

  @override
  Future<void> play() async {
    try {
      await _initCompleter.future;
      await _player.play();
    } catch (e, st) { crashLogger.error('play() failed', e, st); }
  }

  @override
  Future<void> pause() async {
    try {
      await _initCompleter.future;
      await _player.pause();
      await _savePosition();
      saveStatistics();
      try { await _prefs.setString('pathephon.last_exit', 'clean'); } catch (_) {}
      // Phase 54: re-claim MediaSession priority after pause to prevent
      // MAX (ru.oneme.app) from stealing it. Without this, BT headphone
      // play command goes to MAX instead of Pathephon.
      try {
        _nativeChannel.invokeMethod('reclaimPriority');
        crashLogger.log('reclaimPriority invoked (after UI pause)');
      } catch (_) {}
    } catch (e, st) { crashLogger.error('pause() failed', e, st); }
  }

  @override
  Future<void> stop() async {
    try {
      await _initCompleter.future;
      await _player.pause();
      await _player.seek(Duration.zero);
      await _savePosition();
      _emitState(_player.playerState);
    } catch (e, st) { crashLogger.error('stop() failed', e, st); }
  }

  @override
  Future<void> clearQueue() async {
    try {
      await _initCompleter.future;
      await _player.stop();
      try {
        final s = await AudioSession.instance;
        await s.setActive(false);
      } catch (_) {}
      _queue = const [];
      _index = 0;
      await _prefs.remove(_queueKey);
      await _prefs.remove(_indexKey);
      await _prefs.remove(_positionKey);
      _stateController.add(PlaybackSnapshot.empty);
    } catch (e, st) { crashLogger.error('clearQueue() failed', e, st); }
  }

  @override
  Future<void> seekTo(Duration position) async {
    try {
      await _initCompleter.future;
      await _player.seek(position);
      await _savePosition();
    } catch (e, st) { crashLogger.error('seekTo($position) failed', e, st); }
  }

  @override
  Future<void> skipToNext() async {
    try {
      await _initCompleter.future;
      if (_queue.isEmpty) return;
      if (_player.hasNext) {
        await _player.seekToNext();
        _index = _player.currentIndex ?? _index;
        _updateMediaItem();
        await _saveQueue();
      }
    } catch (e, st) { crashLogger.error('skipToNext() failed', e, st); }
  }

  @override
  Future<void> skipToPrevious() async {
    try {
      await _initCompleter.future;
      if (_queue.isEmpty) return;
      if (_player.hasPrevious) {
        await _player.seekToPrevious();
        _index = _player.currentIndex ?? _index;
        _updateMediaItem();
        await _saveQueue();
      }
    } catch (e, st) { crashLogger.error('skipToPrevious() failed', e, st); }
  }

  @override
  Future<void> setShuffle(bool enabled) async {
    try {
      await _initCompleter.future;
      _shuffle = enabled;
      await _player.setShuffleModeEnabled(enabled);
      try { await _prefs.setBool(_shuffleKey, enabled); } catch (_) {}
    } catch (e, st) { crashLogger.error('setShuffle($enabled) failed', e, st); }
  }

  @override
  Future<void> setRepeatMode(RepeatMode mode) async {
    try {
      await _initCompleter.future;
      _repeat = mode;
      final am = switch (mode) {
        RepeatMode.off => LoopMode.off, RepeatMode.all => LoopMode.all, RepeatMode.one => LoopMode.one,
      };
      await _player.setLoopMode(am);
      try { await _prefs.setInt(_repeatKey, mode.index); } catch (_) {}
    } catch (e, st) { crashLogger.error('setRepeatMode($mode) failed', e, st); }
  }

  @override
  Future<void> setVolume(double volume) async {
    try {
      await _player.setVolume(volume.clamp(0.0, 1.0));
    } catch (e, st) { crashLogger.error('setVolume($volume) failed', e, st); }
  }

  @override
  Future<void> setSpeed(double speed) async {
    try {
      await _player.setSpeed(speed.clamp(0.5, 3.0));
    } catch (e, st) { crashLogger.error('setSpeed($speed) failed', e, st); }
  }

  // ===========================================================================
  // Phase 46: Background duration scanner
  // ===========================================================================
  //
  // When tracks are added to the queue (folder, playlist, restore), their
  // durationMs may be 0 (unknown). This method scans them in the background
  // using readTags (MediaMetadataRetriever) and updates the queue.
  // Processes one track at a time to avoid blocking. Emits state after each
  // update so the UI reflects the new duration immediately.

  bool _isScanningDurations = false;

  void _scanDurationsInBackground() {
    if (_isScanningDurations) return;
    _isScanningDurations = true;
    Future(() async {
      try {
        int scanned = 0;
        for (var i = 0; i < _queue.length; i++) {
          // Re-check bounds — queue might change during scan.
          if (i >= _queue.length) break;
          final track = _queue[i];
          if (track.durationMs > 0) continue; // already has duration

          try {
            final tags = await _tagChannel.invokeMethod<Map>('readTags', {'path': track.filePath});
            if (tags == null) continue;
            final durStr = tags['durationMs'] as String?;
            final dur = int.tryParse(durStr ?? '') ?? 0;
            if (dur > 0 && i < _queue.length) {
              final newList = List<Track>.from(_queue);
              newList[i] = track.copyWith(durationMs: dur);
              _queue = List.unmodifiable(newList);
              _emitState(_player.playerState);
              scanned++;
              // Save queue periodically (not every track — too slow).
              if (scanned % 5 == 0) _saveQueue();
            }
          } catch (e) {
            // Skip this track, continue with the next.
          }
        }
        if (scanned > 0) {
          await _saveQueue();
          crashLogger.log('Duration scan: $scanned tracks updated');
        }
      } catch (e, st) {
        crashLogger.error('Duration background scan failed', e, st);
      } finally {
        _isScanningDurations = false;
      }
    });
  }

  // ===========================================================================
  // Phase 44: RMS-based loudness normalization (automatic, no user intervention)
  // ===========================================================================
  //
  // On every track change:
  //   1. Check SharedPreferences cache for 'pathephon.loudness.<filePath>'.
  //   2. If cached: apply volume correction immediately via _player.setVolume().
  //   3. If not cached: play at volume=1.0 while async-scanning (MediaCodec
  //      decode of ~3 sec from the middle of the track, ~1-2 sec). Store
  //      result. Apply correction.
  //   4. Target RMS = -16 dB. Gain clamped to [-12, +6] dB. Volume clamped
  //      to [0.0, 1.0] (ExoPlayer limit — can't boost above 1.0, so quiet
  //      tracks play at full volume, loud tracks are reduced).
  //
  // Works for ALL files regardless of tags. Works with both skins (retro +
  // Легенда) since it's in the service layer.

  void _applyLoudnessNormalization() {
    if (_queue.isEmpty) return;
    final idx = _player.currentIndex ?? _index;
    if (idx < 0 || idx >= _queue.length) return;
    final filePath = _queue[idx].filePath;
    if (filePath.isEmpty) return;
    if (filePath == _lastLoudnessFilePath) return; // already handling this track
    _lastLoudnessFilePath = filePath;
    _doLoudnessNormalization(filePath);
  }

  Future<void> _doLoudnessNormalization(String filePath) async {
    try {
      // Phase 45: if normalization is disabled, play at full volume.
      if (!_loudnessEnabled) {
        await _player.setVolume(1.0);
        _loudnessGainDb = 0.0;
        _emitState(_player.playerState);
        return;
      }
      final cacheKey = '$_loudnessKeyPrefix$filePath';
      double? rmsDb = _prefs.getDouble(cacheKey);
      if (rmsDb == null) {
        // Not cached — play at default volume while scanning.
        await _player.setVolume(1.0);
        _loudnessGainDb = null; // null = scanning
        _emitState(_player.playerState);
        crashLogger.log('Loudness: scanning "$filePath"...');
        try {
          rmsDb = await _tagChannel.invokeMethod<double>('scanLoudness', {'path': filePath});
        } catch (e) {
          crashLogger.log('Loudness: scan failed for "$filePath": $e');
          rmsDb = null;
        }
        // Phase 46: only cache REAL scan results (not the -20.0 failure sentinel).
        // This way, failed scans will retry on the next play.
        if (rmsDb != null && rmsDb > -19.0) {
          await _prefs.setDouble(cacheKey, rmsDb);
          crashLogger.log('Loudness: cached "$filePath" -> ${rmsDb.toStringAsFixed(1)} dB');
        } else {
          // Scan failed — don't cache, will retry next time.
          rmsDb = -20.0;
          crashLogger.log('Loudness: scan returned failure sentinel, not cached');
        }
      }
      // Check if we're still on the same track (might have changed during scan).
      final currentIdx = _player.currentIndex ?? _index;
      if (currentIdx < 0 || currentIdx >= _queue.length) return;
      if (_queue[currentIdx].filePath != filePath) {
        crashLogger.log('Loudness: track changed during scan, skipping apply');
        return;
      }
      // Phase 46/51: compute gain from the FORMULA.
      // gain = target - rms, clamped to [-12, +6] dB.
      final gainDb = (_loudnessTargetDb - (rmsDb ?? -20.0)).clamp(-12.0, 6.0);
      final volume = math.pow(10.0, gainDb / 20.0).toDouble().clamp(0.0, 1.0);
      await _player.setVolume(volume);
      // Phase 51: if gain > 0, boost quiet tracks via LoudnessEnhancer
      // (setVolume caps at 1.0, enhancer can go above).
      if (_audioSessionId != null) {
        try {
          await _nativeChannel.invokeMethod('setLoudnessGain', {
            'gainDb': gainDb > 0.0 ? gainDb : 0.0,
            'audioSessionId': _audioSessionId,
          });
        } catch (_) {}
      }
      _loudnessGainDb = gainDb;
      // Phase 51: effective volume % = 10^(gain/20) * 100
      final effectivePct = (math.pow(10.0, gainDb / 20.0) * 100).round();
      crashLogger.log('Loudness: "$filePath" rmsDb=${rmsDb.toStringAsFixed(1)} -> gain=${gainDb.toStringAsFixed(1)}dB vol=${volume.toStringAsFixed(2)} enhancer=${gainDb > 0 ? "ON" : "off"} (${effectivePct}%)');
      _emitState(_player.playerState);
    } catch (e, st) {
      crashLogger.error('Loudness normalization failed for "$filePath"', e, st);
    }
  }

  @override
  Future<void> setReplayGain(ReplayGainMode mode) async {
    try {
      _rg = mode;
      if (_queue.isEmpty) return;
      final current = _queue[_index];
      final volume = ReplayGainApplier.selectGain(
        trackGain: current.replayGainTrack,
        albumGain: current.replayGainAlbum,
        mode: mode,
      );
      await _player.setVolume(volume);
    } catch (e, st) { crashLogger.error('setReplayGain($mode) failed', e, st); }
  }

  /// Phase 45: Toggle RMS-based loudness normalization on/off.
  /// Persisted in SharedPreferences. When enabled, re-applies normalization
  /// to the current track. When disabled, sets volume to 1.0.
  @override
  Future<void> setLoudnessEnabled(bool enabled) async {
    try {
      _loudnessEnabled = enabled;
      await _prefs.setBool(_loudnessEnabledKey, enabled);
      crashLogger.log('setLoudnessEnabled: $enabled');
      if (_queue.isEmpty) return;
      if (enabled) {
        // Re-apply normalization to current track.
        _lastLoudnessFilePath = null; // force re-apply
        _applyLoudnessNormalization();
      } else {
        // Disabled: play at full volume + disable enhancer.
        await _player.setVolume(1.0);
        if (_audioSessionId != null) {
          try { await _nativeChannel.invokeMethod('setLoudnessGain', {'gainDb': 0.0, 'audioSessionId': _audioSessionId}); } catch (_) {}
        }
        _loudnessGainDb = 0.0;
        _emitState(_player.playerState);
      }
    } catch (e, st) { crashLogger.error('setLoudnessEnabled($enabled) failed', e, st); }
  }

  @override
  Future<void> setEqualizerBands(List<double> gainsDb, {required bool enabled}) async {}

  Map<String, dynamic> getStatistics() {
    var totalPlayMs = _sessionPlayTimeMs;
    if (_playStartTime != null) { totalPlayMs += DateTime.now().difference(_playStartTime!).inMilliseconds; }
    final allTimeMs = _allTimePlayMs;
    final allTimeTracks = _allTimeTracks;
    return { 'session_play_ms': totalPlayMs, 'session_tracks': _sessionTracksPlayed, 'alltime_play_ms': allTimeMs + totalPlayMs, 'alltime_tracks': allTimeTracks + _sessionTracksPlayed };
  }

  void saveStatistics() {
    try {
      var totalPlayMs = _sessionPlayTimeMs;
      if (_playStartTime != null) { totalPlayMs += DateTime.now().difference(_playStartTime!).inMilliseconds; }
      _prefs.setInt('pathephon.stats.playtime_ms', _allTimePlayMs + totalPlayMs);
      _prefs.setInt('pathephon.stats.tracks_played', _allTimeTracks + _sessionTracksPlayed);
    } catch (_) {}
  }

  void dispose() {
    saveStatistics();
    _stateController.close();
    _sessionIdController.close();
    _player.dispose();
  }
}