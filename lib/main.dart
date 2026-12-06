import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;

late final RelaxAudioHandler _audioHandler;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _audioHandler = await AudioService.init(
    builder: () => RelaxAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.relaxplayer.channel.audio',
      androidNotificationChannelName: 'relaxPlayer',
      androidNotificationIcon: 'drawable/ic_stat_relax',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
      androidShowNotificationBadge: false,
      androidNotificationClickStartsActivity: true,
    ),
  );
  await _audioHandler.initAudioSession();
  runApp(const RelaxPlayerApp());
}

// --- Puente nativo para volumen REAL, dispositivo Bluetooth y compartir nativo en Android ---

class AudioOutputInfo {
  final bool isBluetooth;
  final String name;
  final String kind; // bluetooth | wired | speaker

  const AudioOutputInfo({
    this.isBluetooth = false,
    this.name = '',
    this.kind = 'speaker',
  });

  factory AudioOutputInfo.fromMap(dynamic raw) {
    if (raw is Map) {
      return AudioOutputInfo(
        isBluetooth: raw['isBluetooth'] == true,
        name: raw['name']?.toString() ?? '',
        kind: raw['kind']?.toString() ?? 'speaker',
      );
    }
    return const AudioOutputInfo();
  }
}

class SystemVolumeBridge {
  static const MethodChannel _channel = MethodChannel('com.relaxplayer/volume');
  static bool available = false;

  static Future<double?> init({
    required void Function(double level) onHardwareVolumeChanged,
    void Function(AudioOutputInfo output)? onAudioOutputChanged,
    void Function(Map<String, dynamic> event)? onDownloadProgress,
  }) async {
    if (!Platform.isAndroid) return null;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'volumeChanged') {
        final v = (call.arguments as num?)?.toDouble();
        if (v != null) {
          onHardwareVolumeChanged(v.clamp(0.0, 1.0));
        }
      } else if (call.method == 'audioOutputChanged') {
        onAudioOutputChanged?.call(AudioOutputInfo.fromMap(call.arguments));
      } else if (call.method == 'downloadProgress') {
        if (call.arguments is Map) {
          final m = Map<String, dynamic>.from(call.arguments as Map);
          onDownloadProgress?.call(m);
        }
      }
    });
    try {
      final res = await _channel.invokeMethod<num>('getVolume');
      if (res != null) {
        available = true;
        return res.toDouble().clamp(0.0, 1.0);
      }
    } catch (_) {
      available = false;
    }
    return null;
  }

  static Future<bool> setVolume(double v) async {
    if (!Platform.isAndroid || !available) return false;
    try {
      await _channel.invokeMethod('setVolume', {'volume': v.clamp(0.0, 1.0)});
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<AudioOutputInfo> getAudioOutput() async {
    if (!Platform.isAndroid) return const AudioOutputInfo();
    try {
      final res = await _channel.invokeMethod<dynamic>('getAudioOutput');
      return AudioOutputInfo.fromMap(res);
    } catch (_) {
      return const AudioOutputInfo();
    }
  }

  static Future<void> openBluetoothSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('openBluetoothSettings');
    } catch (_) {}
  }

  static Future<bool> shareFile(String path, {required String title, String mime = 'audio/*'}) async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>('shareFile', {
        'path': path,
        'title': title,
        'mime': mime,
      });
      return res == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> shareText(String text, {required String title}) async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>('shareText', {
        'text': text,
        'title': title,
      });
      return res == true;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>> downloadDirectNative({
    required String id,
    required String url,
    required Map<String, String> headers,
    required String destPath,
    int? contentLength,
    bool isGoogleVideo = false,
    bool resumeFromFile = false,
    String stage = 'Descargando',
  }) async {
    if (!Platform.isAndroid) return const {'ok': false, 'error': 'no_android'};
    try {
      final res = await _channel.invokeMethod<dynamic>('downloadDirectNative', {
        'id': id,
        'url': url,
        'headers': headers,
        'destPath': destPath,
        'contentLength': contentLength ?? -1,
        'isGoogleVideo': isGoogleVideo,
        'resumeFromFile': resumeFromFile,
        'stage': stage,
      }).timeout(const Duration(seconds: 75), onTimeout: () {
        unawaited(cancelDownload(id));
        return const {'ok': false, 'error': 'Tiempo límite'};
      });
      if (res is Map) return Map<String, dynamic>.from(res);
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    }
    return const {'ok': false, 'error': 'native_err'};
  }

  static Future<Map<String, dynamic>> downloadHlsNative({
    required String id,
    required String url,
    required Map<String, String> headers,
    required String destPath,
  }) async {
    if (!Platform.isAndroid) return const {'ok': false, 'error': 'no_android'};
    try {
      final res = await _channel.invokeMethod<dynamic>('downloadHlsNative', {
        'id': id,
        'url': url,
        'headers': headers,
        'destPath': destPath,
      }).timeout(const Duration(seconds: 75), onTimeout: () {
        unawaited(cancelDownload(id));
        return const {'ok': false, 'error': 'Tiempo límite HLS'};
      });
      if (res is Map) return Map<String, dynamic>.from(res);
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    }
    return const {'ok': false, 'error': 'native_hls_err'};
  }

  static Future<String?> prepareStreamProxy({
    required String url,
    required Map<String, String> headers,
    required bool isHls,
    String hintExt = 'm4a',
  }) async {
    if (!Platform.isAndroid || url.isEmpty) return null;
    try {
      final res = await _channel.invokeMethod<dynamic>('prepareStreamProxy', {
        'url': url,
        'headers': headers,
        'isHls': isHls,
        'hintExt': hintExt,
      }).timeout(const Duration(seconds: 7), onTimeout: () => null);
      if (res is Map && res['ok'] == true) {
        final localUrl = res['localUrl']?.toString() ?? '';
        if (localUrl.startsWith('http://127.0.0.1:')) return localUrl;
      }
    } catch (_) {}
    return null;
  }

  static Future<void> cancelDownload(String id) async {
    if (!Platform.isAndroid || id.isEmpty) return;
    try {
      await _channel.invokeMethod('cancelDownload', {'id': id});
    } catch (_) {}
  }

  static Future<String?> saveAudioToMusic({
    required String srcPath,
    required String fileName,
    required String mime,
    required String title,
    required String artist,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel.invokeMethod<String>('saveAudioToMusic', {
        'srcPath': srcPath,
        'fileName': fileName,
        'mime': mime,
        'title': title,
        'artist': artist,
      }).timeout(const Duration(seconds: 25), onTimeout: () => null);
      if (res != null && res.isNotEmpty) return res;
    } catch (_) {}
    return null;
  }

  static Future<String?> prepareVideoStreamProxy({
    required String url,
    required Map<String, String> headers,
    required bool isHls,
  }) async {
    if (!Platform.isAndroid || url.isEmpty) return null;
    try {
      final res = await _channel.invokeMethod<dynamic>('prepareVideoStreamProxy', {
        'url': url,
        'headers': headers,
        'isHls': isHls,
      }).timeout(const Duration(seconds: 10), onTimeout: () => null);
      if (res is Map && res['ok'] == true) {
        final localUrl = res['localUrl']?.toString() ?? '';
        if (localUrl.startsWith('http://127.0.0.1:')) return localUrl;
      }
    } catch (_) {}
    return null;
  }

  static Future<Map<String, dynamic>> downloadHlsVideoNative({
    required String id,
    required String url,
    required Map<String, String> headers,
    required String destPath,
  }) async {
    if (!Platform.isAndroid) return const {'ok': false, 'error': 'no_android'};
    try {
      final res = await _channel.invokeMethod<dynamic>('downloadHlsVideoNative', {
        'id': id,
        'url': url,
        'headers': headers,
        'destPath': destPath,
      }).timeout(const Duration(seconds: 180), onTimeout: () {
        unawaited(cancelDownload(id));
        return const {'ok': false, 'error': 'Tiempo límite video'};
      });
      if (res is Map) return Map<String, dynamic>.from(res);
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    }
    return const {'ok': false, 'error': 'native_vhls_err'};
  }

  static Future<String?> saveVideoToMovies({
    required String srcPath,
    required String fileName,
    required String mime,
    required String title,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel.invokeMethod<String>('saveVideoToMovies', {
        'srcPath': srcPath,
        'fileName': fileName,
        'mime': mime,
        'title': title,
      }).timeout(const Duration(seconds: 35), onTimeout: () => null);
      if (res != null && res.isNotEmpty) return res;
    } catch (_) {}
    return null;
  }
}

class _OnlineStreamCandidate {
  final String url;
  final Map<String, String> headers;
  final String sourceLabel;
  final bool isHls;
  final int? contentLength;
  final String? itag;

  const _OnlineStreamCandidate({
    required this.url,
    required this.headers,
    required this.sourceLabel,
    this.isHls = false,
    this.contentLength,
    this.itag,
  });
}

class _DownloadJobState {
  final String downloadId;
  final double progress;
  final int receivedBytes;
  final int totalBytes;
  final int speedBps;
  final String stage;

  const _DownloadJobState({
    required this.downloadId,
    required this.progress,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.speedBps = 0,
    this.stage = 'Conectando',
  });

  String get speedLabel {
    if (speedBps <= 0) return '';
    if (speedBps >= 1024 * 1024) {
      return '${(speedBps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    return '${(speedBps / 1024).round()} KB/s';
  }

  String get sizeLabel {
    if (receivedBytes <= 0) return '';
    final recMb = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
    if (totalBytes > 0) {
      final totMb = (totalBytes / (1024 * 1024)).toStringAsFixed(1);
      return '$recMb/$totMb MB';
    }
    return '$recMb MB';
  }
}

class _RadialMenuAction {
  final IconData icon;
  final String label;
  final Color? iconColor;
  final bool isDestructive;
  final VoidCallback onSelect;

  const _RadialMenuAction({
    required this.icon,
    required this.label,
    this.iconColor,
    this.isDestructive = false,
    required this.onSelect,
  });
}

class _RadialMenuState {
  final MediaTrack track;
  final Offset anchor;
  final Offset ringCenter;
  final Offset fingerPos;
  final List<_RadialMenuAction> actions;
  final List<Offset> buttonCenters;
  final int hoveredIndex;

  const _RadialMenuState({
    required this.track,
    required this.anchor,
    required this.ringCenter,
    required this.fingerPos,
    required this.actions,
    required this.buttonCenters,
    this.hoveredIndex = -1,
  });

  _RadialMenuState copyWith({
    Offset? fingerPos,
    int? hoveredIndex,
  }) {
    return _RadialMenuState(
      track: track,
      anchor: anchor,
      ringCenter: ringCenter,
      fingerPos: fingerPos ?? this.fingerPos,
      actions: actions,
      buttonCenters: buttonCenters,
      hoveredIndex: hoveredIndex ?? this.hoveredIndex,
    );
  }
}

// --- Servicio de audio nativo + Ecualizador Android + Refuerzo de bajos ---

class RelaxAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  static const MediaControl _ctrlPrev = MediaControl(
    androidIcon: 'drawable/ic_media_prev',
    label: 'Anterior',
    action: MediaAction.skipToPrevious,
  );
  static const MediaControl _ctrlPause = MediaControl(
    androidIcon: 'drawable/ic_media_pause',
    label: 'Pausar',
    action: MediaAction.pause,
  );
  static const MediaControl _ctrlPlay = MediaControl(
    androidIcon: 'drawable/ic_media_play',
    label: 'Reproducir',
    action: MediaAction.play,
  );
  static const MediaControl _ctrlNext = MediaControl(
    androidIcon: 'drawable/ic_media_next',
    label: 'Siguiente',
    action: MediaAction.skipToNext,
  );

  // Dos motores independientes con su propio ecualizador para crossfade real sin cortes
  final AndroidEqualizer _eqA = AndroidEqualizer();
  final AndroidLoudnessEnhancer _loudA = AndroidLoudnessEnhancer();
  final AndroidEqualizer _eqB = AndroidEqualizer();
  final AndroidLoudnessEnhancer _loudB = AndroidLoudnessEnhancer();

  late final AudioPlayer _playerA = AudioPlayer(
    audioPipeline: Platform.isAndroid
        ? AudioPipeline(androidAudioEffects: [_loudA, _eqA])
        : null,
    audioLoadConfiguration: AudioLoadConfiguration(
      androidLoadControl: AndroidLoadControl(
        minBufferDuration: const Duration(seconds: 6),
        maxBufferDuration: const Duration(seconds: 24),
        bufferForPlaybackDuration: const Duration(milliseconds: 250),
        bufferForPlaybackAfterRebufferDuration: const Duration(milliseconds: 600),
      ),
    ),
  );
  late final AudioPlayer _playerB = AudioPlayer(
    audioPipeline: Platform.isAndroid
        ? AudioPipeline(androidAudioEffects: [_loudB, _eqB])
        : null,
    audioLoadConfiguration: AudioLoadConfiguration(
      androidLoadControl: AndroidLoadControl(
        minBufferDuration: const Duration(seconds: 6),
        maxBufferDuration: const Duration(seconds: 24),
        bufferForPlaybackDuration: const Duration(milliseconds: 250),
        bufferForPlaybackAfterRebufferDuration: const Duration(milliseconds: 600),
      ),
    ),
  );

  bool _usingA = true;
  AudioPlayer get player => _usingA ? _playerA : _playerB;
  AudioPlayer get _standbyPlayer => _usingA ? _playerB : _playerA;
  AndroidEqualizer get equalizer => _usingA ? _eqA : _eqB;
  AndroidLoudnessEnhancer get loudnessEnhancer => _usingA ? _loudA : _loudB;

  final StreamController<Duration> _posController = StreamController<Duration>.broadcast();
  final StreamController<bool> _playingController = StreamController<bool>.broadcast();

  Stream<Duration> get unifiedPositionStream => _posController.stream;
  Stream<bool> get unifiedPlayingStream => _playingController.stream;

  Future<void> Function()? onSkipNext;
  Future<void> Function()? onSkipPrevious;
  Future<void> Function()? onTrackCompleted;
  Future<void> Function()? onCrossfadeTrigger;
  Future<void> Function()? onPreloadNext;
  Future<void> Function()? onHeadphonesDisconnected;

  bool autoPauseOnDisconnect = true;
  int crossfadeSeconds = 4; // 0 = apagado, 2/4/6/8 segundos

  double _baseVolume = 0.85;
  bool _repeatOne = false;
  bool _completionSent = false;
  bool _preloadSent = false;
  bool _crossfading = false;
  bool _resumeAfterInterruption = false;
  int _fadeToken = 0;
  int _loadGen = 0;
  int _currentQueueIndex = 0;
  Timer? _fadeTimer;

  RelaxAudioHandler() {
    _attachListeners(_playerA, isA: true);
    _attachListeners(_playerB, isA: false);
  }

  void _attachListeners(AudioPlayer p, {required bool isA}) {
    p.playbackEventStream.listen((ev) {
      if (_usingA == isA) _broadcastState(ev);
    });
    p.playingStream.listen((playing) {
      if (_usingA == isA) {
        _playingController.add(playing);
        _broadcastState(p.playbackEvent);
      }
    });
    p.positionStream.listen((pos) {
      if (_usingA != isA) return;
      _posController.add(pos);

      // Pre-cargar siguiente pista en linea unos segundos antes para que el crossfade entre limpio
      final dur = p.duration;
      if (dur != null && dur.inSeconds > 16 && pos.inSeconds >= 3 && !_repeatOne && p.playing) {
        final remaining = dur - pos;
        if (!_preloadSent && remaining <= Duration(seconds: max(12, crossfadeSeconds + 10))) {
          _preloadSent = true;
          onPreloadNext?.call();
        }
        // Disparar transicion suave (Crossfade) cuando faltan X segundos para terminar
        if (crossfadeSeconds > 0 &&
            !_crossfading &&
            dur.inSeconds > crossfadeSeconds + 4 &&
            remaining <= Duration(seconds: crossfadeSeconds) &&
            remaining > const Duration(milliseconds: 350)) {
          _crossfading = true;
          onCrossfadeTrigger?.call();
        }
      }
    });
    p.processingStateStream.listen((state) {
      if (_usingA != isA) return;
      if (state == ProcessingState.completed) {
        if (!_completionSent && !_crossfading) {
          _completionSent = true;
          onTrackCompleted?.call();
        }
      } else if (state == ProcessingState.ready) {
        _completionSent = false;
      }
      _broadcastState(p.playbackEvent);
    });
    p.durationStream.listen((dur) {
      if (_usingA != isA) return;
      final current = mediaItem.value;
      if (current != null && dur != null && dur > Duration.zero && current.duration != dur) {
        mediaItem.add(current.copyWith(duration: dur));
      }
    });
  }

  Future<void> initAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());

      // Pausa automatica al desconectar audifonos con cable o Bluetooth
      session.becomingNoisyEventStream.listen((_) async {
        if (!autoPauseOnDisconnect) return;
        final wasPlaying = player.playing;
        if (wasPlaying) {
          await pause();
        }
        await onHeadphonesDisconnected?.call();
      });

      // Manejo limpio de llamadas o interrupciones del sistema
      session.interruptionEventStream.listen((event) async {
        if (event.begin) {
          if (event.type == AudioInterruptionType.duck) {
            await player.setVolume((_baseVolume * 0.25).clamp(0.0, 1.0));
          } else {
            _resumeAfterInterruption = player.playing;
            if (player.playing) await pause();
          }
        } else {
          if (event.type == AudioInterruptionType.duck) {
            await player.setVolume(_baseVolume);
          } else if (event.type == AudioInterruptionType.pause && _resumeAfterInterruption) {
            _resumeAfterInterruption = false;
            await play();
          }
        }
      });
    } catch (_) {}
  }

  void _cancelCrossfade({bool stopStandby = true}) {
    _fadeToken++;
    _fadeTimer?.cancel();
    _fadeTimer = null;
    _crossfading = false;
    if (stopStandby) {
      unawaited(_standbyPlayer.stop());
    }
  }

  Future<void> setVolumeLive(double v) async {
    _baseVolume = v.clamp(0.0, 1.0);
    if (!_crossfading) {
      await player.setVolume(_baseVolume);
    }
  }

  Future<void> setSpeedLive(double s) async {
    await player.setSpeed(s);
  }

  Future<void> setRepeatOne(bool repeat) async {
    _repeatOne = repeat;
    await player.setLoopMode(repeat ? LoopMode.one : LoopMode.off);
  }

  void resetPositionDisplay() {
    _posController.add(Duration.zero);
  }

  Future<void> applyEqualizerToBoth({
    required bool enabled,
    required double loudnessGain,
    required List<double> bandGains,
  }) async {
    if (!Platform.isAndroid) return;
    for (final pair in [(_eqA, _loudA), (_eqB, _loudB)]) {
      try {
        await pair.$1.setEnabled(enabled);
        await pair.$2.setEnabled(enabled && loudnessGain > 0.01);
        await pair.$2.setTargetGain(loudnessGain);
        if (bandGains.isNotEmpty) {
          final params = await pair.$1.parameters.timeout(const Duration(seconds: 2));
          for (int i = 0; i < params.bands.length && i < bandGains.length; i++) {
            await params.bands[i].setGain(
              bandGains[i].clamp(params.minDecibels, params.maxDecibels),
            );
          }
        }
      } catch (_) {}
    }
  }

  Future<void> playMediaTrack({
    required String path,
    String? localFilePath,
    List<_OnlineStreamCandidate>? onlineStreams,
    required String title,
    required String artist,
    required String album,
    Uri? artUri,
    required List<MediaItem> queueItems,
    required int queueIndex,
    required double volume,
    required double speed,
    required bool repeatOne,
    bool useCrossfade = false,
  }) async {
    final loadToken = ++_loadGen;
    _baseVolume = volume.clamp(0.0, 1.0);
    _repeatOne = repeatOne;
    _completionSent = false;
    _preloadSent = false;
    _currentQueueIndex = queueIndex.clamp(0, max(0, queueItems.length - 1));

    final currentItem = MediaItem(
      id: path,
      title: title,
      artist: artist,
      album: album,
      artUri: artUri,
    );

    Future<Duration?> loadInto(AudioPlayer target) async {
      if (loadToken != _loadGen) return null;
      if (localFilePath != null && localFilePath.isNotEmpty) {
        return target.setFilePath(localFilePath, initialPosition: Duration.zero);
      }
      if (onlineStreams != null && onlineStreams.isNotEmpty) {
        Object? lastErr;
        for (final cand in onlineStreams.take(3)) {
          if (loadToken != _loadGen) return null;
          try {
            if (target.processingState != ProcessingState.idle) {
              try {
                await target.stop().timeout(const Duration(milliseconds: 900));
              } catch (_) {}
            }
            if (loadToken != _loadGen) return null;
            String playUrl = cand.url;
            Map<String, String>? playHeaders = cand.headers.isEmpty ? null : cand.headers;
            if (Platform.isAndroid) {
              final hintExt = cand.sourceLabel.contains('webm')
                  ? 'webm'
                  : (cand.sourceLabel.contains('mp3') ? 'mp3' : 'm4a');
              final proxied = await SystemVolumeBridge.prepareStreamProxy(
                url: cand.url,
                headers: cand.headers,
                isHls: cand.isHls,
                hintExt: hintExt,
              );
              if (loadToken != _loadGen) return null;
              if (proxied != null) {
                playUrl = proxied;
                playHeaders = null;
              }
            }
            return await target
                .setUrl(
                  playUrl,
                  headers: playHeaders,
                  initialPosition: Duration.zero,
                )
                .timeout(const Duration(seconds: 8));
          } catch (e) {
            if (loadToken != _loadGen) return null;
            lastErr = e;
            try {
              await target.stop().timeout(const Duration(milliseconds: 900));
            } catch (_) {}
          }
        }
        if (loadToken != _loadGen) return null;
        throw lastErr ?? Exception('No se pudo abrir el audio en línea');
      }
      return target.setFilePath(path, initialPosition: Duration.zero);
    }

    if (queueItems.isNotEmpty) {
      queue.add(queueItems);
    } else {
      queue.add([currentItem]);
    }
    mediaItem.add(currentItem);

    if (useCrossfade && crossfadeSeconds > 0) {
      final outgoing = player;
      final incoming = _standbyPlayer;
      final token = ++_fadeToken;
      _fadeTimer?.cancel();

      try {
        final dur = await loadInto(incoming);
        if (loadToken != _loadGen) {
          _crossfading = false;
          return;
        }
        if (dur != null && dur > Duration.zero) {
          mediaItem.add(currentItem.copyWith(duration: dur));
        }
        if (incoming.position > const Duration(milliseconds: 250)) {
          await incoming.seek(Duration.zero);
        }
        await incoming.setSpeed(speed);
        await incoming.setLoopMode(repeatOne ? LoopMode.one : LoopMode.off);
        await incoming.setVolume(0.0);

        // Intercambiar motor activo para que la barra y notificacion muestren el tema nuevo
        _usingA = !_usingA;
        _posController.add(Duration.zero);
        _playingController.add(true);
        unawaited(incoming.play());
        _broadcastState(incoming.playbackEvent, forcePlaying: true);

        const totalSteps = 24;
        final stepMs = max(60, (crossfadeSeconds * 1000) ~/ totalSteps);
        int step = 0;

        _fadeTimer = Timer.periodic(Duration(milliseconds: stepMs), (timer) {
          if (token != _fadeToken) {
            timer.cancel();
            return;
          }
          step++;
          final t = (step / totalSteps).clamp(0.0, 1.0);
          unawaited(outgoing.setVolume(_baseVolume * (1.0 - t)));
          unawaited(incoming.setVolume(_baseVolume * t));

          if (step >= totalSteps) {
            timer.cancel();
            _fadeTimer = null;
            _crossfading = false;
            unawaited(outgoing.stop());
            unawaited(outgoing.setVolume(_baseVolume));
          }
        });
        return;
      } catch (_) {
        _crossfading = false;
        rethrow;
      }
    }

    // Cambio manual instantaneo (siempre arranca desde 0:00)
    _cancelCrossfade(stopStandby: true);
    final active = player;
    _posController.add(Duration.zero);
    final dur = await loadInto(active);
    if (loadToken != _loadGen) return;
    if (active.position > const Duration(milliseconds: 250)) {
      await active.seek(Duration.zero);
    }
    if (dur != null && dur > Duration.zero) {
      mediaItem.add(currentItem.copyWith(duration: dur));
    }
    await active.setVolume(_baseVolume);
    await active.setSpeed(speed);
    await active.setLoopMode(repeatOne ? LoopMode.one : LoopMode.off);

    _posController.add(Duration.zero);
    unawaited(active.play());
    _playingController.add(true);
    _broadcastState(active.playbackEvent, forcePlaying: true);
  }

  void updateCurrentMetadata(String path, {String? title, String? artist, Uri? artUri}) {
    final current = mediaItem.value;
    if (current != null && current.id == path) {
      mediaItem.add(
        current.copyWith(
          title: title ?? current.title,
          artist: artist ?? current.artist,
          artUri: artUri ?? current.artUri,
        ),
      );
    }
  }

  void _broadcastState(PlaybackEvent event, {bool? forcePlaying}) {
    final active = player;
    final playing = forcePlaying ?? active.playing;
    const stateMap = <ProcessingState, AudioProcessingState>{
      ProcessingState.idle: AudioProcessingState.idle,
      ProcessingState.loading: AudioProcessingState.loading,
      ProcessingState.buffering: AudioProcessingState.buffering,
      ProcessingState.ready: AudioProcessingState.ready,
      ProcessingState.completed: AudioProcessingState.completed,
    };

    playbackState.add(
      playbackState.value.copyWith(
        controls: [
          _ctrlPrev,
          playing ? _ctrlPause : _ctrlPlay,
          _ctrlNext,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
          MediaAction.play,
          MediaAction.pause,
          MediaAction.playPause,
          MediaAction.skipToNext,
          MediaAction.skipToPrevious,
          MediaAction.stop,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: stateMap[active.processingState] ?? AudioProcessingState.ready,
        playing: playing,
        updatePosition: active.position,
        bufferedPosition: active.bufferedPosition,
        speed: active.speed,
        queueIndex: _currentQueueIndex,
      ),
    );
  }

  @override
  Future<void> play() async {
    await player.setVolume(_baseVolume);
    unawaited(player.play());
    _playingController.add(true);
    _broadcastState(player.playbackEvent, forcePlaying: true);
  }

  void cancelPendingLoad() {
    _loadGen++;
  }

  @override
  Future<void> pause() async {
    _loadGen++;
    _cancelCrossfade(stopStandby: true);
    await player.pause();
    await player.setVolume(_baseVolume);
    _playingController.add(false);
    _broadcastState(player.playbackEvent, forcePlaying: false);
  }

  @override
  Future<void> seek(Duration position) async {
    await player.seek(position);
    _posController.add(position);
    _broadcastState(player.playbackEvent);
  }

  @override
  Future<void> skipToNext() async {
    if (onSkipNext != null) {
      await onSkipNext!();
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (onSkipPrevious != null) {
      await onSkipPrevious!();
    }
  }

  @override
  Future<void> stop() async {
    _loadGen++;
    _cancelCrossfade(stopStandby: true);
    await player.stop();
    await super.stop();
  }
}

// --- Constantes y utilidades ---

const Set<String> kAudioExts = {
  '.mp3', '.wav', '.ogg', '.flac', '.m4a', '.aac', '.opus', '.wma', '.amr',
};

const Set<String> kVideoExts = {
  '.mp4', '.mkv', '.webm', '.mov', '.avi', '.m4v', '.3gp', '.ts',
};

const Map<String, Color> kAccentThemes = {
  'Morado': Color(0xFF9B5DE5),
  'Verde': Color(0xFF1DB954),
  'Naranja': Color(0xFFFF6B35),
  'Azul': Color(0xFF00BBF9),
  'Rosa': Color(0xFFF15BB5),
};

const Map<String, List<double>> kEqPresets = {
  'Plano': [0.0, 0.0, 0.0, 0.0, 0.0],
  'Bass Boost': [0.85, 0.55, 0.05, 0.15, 0.25],
  'Urbano': [0.75, 0.45, -0.05, 0.35, 0.55],
  'Noche': [0.35, 0.25, 0.12, -0.15, -0.25],
  'Vocal': [-0.20, 0.10, 0.55, 0.45, 0.15],
};

const List<double> kSpeedOptions = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
const List<String> kOnlineQuickGenres = [
  'Lofi Chill',
  'Urbano',
  'Reggaetón',
  'Pop',
  'Rock',
  'Electrónica',
  'Acústico',
  'Salsa',
];
const List<String> kWeekDays = ['Lun', 'Mar', 'Mié', 'Jue', 'Vie', 'Sáb', 'Dom'];

const Set<String> kIgnoredDirs = {
  '.thumbnails', '.trash', '.cache', 'cache', 'temp', 'tmp',
  'notifications', 'ringtones', 'alarms', 'stickers', 'obb', 'data', 'android',
};

Color withA(Color c, double opacity) {
  return c.withAlpha((opacity.clamp(0.0, 1.0) * 255).round());
}

Color blendSolid(Color accent, Color bg, double weight) {
  return Color.lerp(bg, accent, weight.clamp(0.0, 1.0)) ?? bg;
}

String formatTime(Duration d) {
  final totalSec = max(0, d.inSeconds);
  final hrs = totalSec ~/ 3600;
  final mins = (totalSec % 3600) ~/ 60;
  final secs = totalSec % 60;
  if (hrs > 0) {
    return '$hrs:${mins.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }
  return '$mins:${secs.toString().padLeft(2, '0')}';
}

String formatFrequency(double hz) {
  if (hz >= 1000) {
    final k = hz / 1000.0;
    return k == k.roundToDouble() ? '${k.toInt()}k' : '${k.toStringAsFixed(1)}k';
  }
  return '${hz.round()}Hz';
}

String fileExtension(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0 || dot == path.length - 1) return '';
  return path.substring(dot).toLowerCase();
}

String fileBaseName(String path) {
  final clean = path.replaceAll('\\', '/');
  final slash = clean.lastIndexOf('/');
  final name = slash >= 0 ? clean.substring(slash + 1) : clean;
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

String parentFolderName(String path) {
  final clean = path.replaceAll('\\', '/');
  final slash = clean.lastIndexOf('/');
  if (slash <= 0) return 'Dispositivo';
  final parent = clean.substring(0, slash);
  final prevSlash = parent.lastIndexOf('/');
  final name = prevSlash >= 0 ? parent.substring(prevSlash + 1) : parent;
  return name.isEmpty ? 'Dispositivo' : name;
}

String pathWithoutExtension(String path) {
  final dot = path.lastIndexOf('.');
  final slash = max(path.lastIndexOf('/'), path.lastIndexOf('\\'));
  if (dot > slash) return path.substring(0, dot);
  return path;
}

// --- Extractor de color dominante puro en Dart (Colores Camaleon sin paquetes extra) ---

class CoverColorExtractor {
  static final Map<String, Color> _cache = {};

  static Future<Color?> extractDominant(String imagePath) async {
    if (_cache.containsKey(imagePath)) return _cache[imagePath];
    try {
      final file = File(imagePath);
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes, targetWidth: 24, targetHeight: 24);
      final frame = await codec.getNextFrame();
      final bd = await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      frame.image.dispose();
      codec.dispose();
      if (bd == null) return null;

      final data = bd.buffer.asUint8List();
      final bucketWeight = List<double>.filled(12, 0.0);
      final bucketR = List<double>.filled(12, 0.0);
      final bucketG = List<double>.filled(12, 0.0);
      final bucketB = List<double>.filled(12, 0.0);

      final mutedWeight = List<double>.filled(12, 0.0);
      final mutedR = List<double>.filled(12, 0.0);
      final mutedG = List<double>.filled(12, 0.0);
      final mutedB = List<double>.filled(12, 0.0);

      int visibleCount = 0;
      int colorfulCount = 0;
      int mutedCount = 0;
      int midMonoCount = 0;
      double allR = 0.0, allG = 0.0, allB = 0.0;
      double midR = 0.0, midG = 0.0, midB = 0.0;

      for (int i = 0; i + 3 < data.length; i += 4) {
        final a = data[i + 3];
        if (a < 64) continue;
        final r = data[i];
        final g = data[i + 1];
        final b = data[i + 2];
        visibleCount++;
        allR += r;
        allG += g;
        allB += b;

        final hsl = HSLColor.fromColor(Color.fromARGB(255, r, g, b));
        if (hsl.lightness >= 0.08 && hsl.lightness <= 0.92) {
          midMonoCount++;
          midR += r;
          midG += g;
          midB += b;
        }

        if (hsl.lightness >= 0.10 && hsl.lightness <= 0.90 && hsl.saturation >= 0.16) {
          colorfulCount++;
          final score = (hsl.saturation * hsl.saturation) * (1.0 - (hsl.lightness - 0.5).abs());
          final idx = ((hsl.hue / 30.0).floor()) % 12;
          bucketWeight[idx] += score;
          bucketR[idx] += r * score;
          bucketG[idx] += g * score;
          bucketB[idx] += b * score;
        } else if (hsl.lightness >= 0.04 && hsl.lightness <= 0.96 && hsl.saturation >= 0.10) {
          mutedCount++;
          final score = hsl.saturation * (1.0 - (hsl.lightness - 0.5).abs() * 0.7);
          final idx = ((hsl.hue / 30.0).floor()) % 12;
          mutedWeight[idx] += score;
          mutedR[idx] += r * score;
          mutedG[idx] += g * score;
          mutedB[idx] += b * score;
        }
      }

      Color chosen;
      final minColorful = max(8, (visibleCount * 0.035).round());
      final minMuted = max(12, (visibleCount * 0.08).round());

      int bestIdx = -1;
      double bestW = 0.0;
      for (int i = 0; i < 12; i++) {
        if (bucketWeight[i] > bestW) {
          bestW = bucketWeight[i];
          bestIdx = i;
        }
      }

      if (bestIdx >= 0 && bestW > 0 && colorfulCount >= minColorful) {
        final avgColor = Color.fromARGB(
          255,
          (bucketR[bestIdx] / bestW).round().clamp(0, 255),
          (bucketG[bestIdx] / bestW).round().clamp(0, 255),
          (bucketB[bestIdx] / bestW).round().clamp(0, 255),
        );
        final normalized = HSLColor.fromColor(avgColor);
        chosen = normalized
            .withSaturation(normalized.saturation.clamp(0.48, 0.84))
            .withLightness(normalized.lightness.clamp(0.44, 0.58))
            .toColor();
      } else {
        int bestMutedIdx = -1;
        double bestMutedW = 0.0;
        for (int i = 0; i < 12; i++) {
          if (mutedWeight[i] > bestMutedW) {
            bestMutedW = mutedWeight[i];
            bestMutedIdx = i;
          }
        }

        if (bestMutedIdx >= 0 && bestMutedW > 0 && mutedCount >= minMuted) {
          final avgMuted = Color.fromARGB(
            255,
            (mutedR[bestMutedIdx] / bestMutedW).round().clamp(0, 255),
            (mutedG[bestMutedIdx] / bestMutedW).round().clamp(0, 255),
            (mutedB[bestMutedIdx] / bestMutedW).round().clamp(0, 255),
          );
          final normMuted = HSLColor.fromColor(avgMuted);
          chosen = normMuted
              .withSaturation(normMuted.saturation.clamp(0.18, 0.52))
              .withLightness(normMuted.lightness.clamp(0.42, 0.58))
              .toColor();
        } else if (visibleCount > 0) {
          // Portada en blanco y negro, escala de grises, negra o blanca:
          // SIEMPRE toma su tono gris/monocromo real (nunca regresa al color predeterminado)
          final useMid = midMonoCount >= max(6, (visibleCount * 0.15).round());
          final denom = (useMid ? midMonoCount : visibleCount).toDouble();
          final avgMono = Color.fromARGB(
            255,
            ((useMid ? midR : allR) / denom).round().clamp(0, 255),
            ((useMid ? midG : allG) / denom).round().clamp(0, 255),
            ((useMid ? midB : allB) / denom).round().clamp(0, 255),
          );
          final monoHsl = HSLColor.fromColor(avgMono);
          final mappedLightness = (0.42 + (monoHsl.lightness.clamp(0.0, 1.0) * 0.22)).clamp(0.42, 0.64);
          chosen = monoHsl
              .withSaturation(monoHsl.saturation.clamp(0.0, 0.12))
              .withLightness(mappedLightness)
              .toColor();
        } else {
          chosen = const Color(0xFF82828A);
        }
      }

      if (_cache.length > 60) _cache.clear();
      _cache[imagePath] = chosen;
      return chosen;
    } catch (_) {
      return const Color(0xFF82828A);
    }
  }

  static void invalidate(String imagePath) {
    _cache.remove(imagePath);
  }
}

// --- Parser de letras sincronizadas (.lrc) y texto plano ---

class LyricLine {
  final Duration? time;
  final String text;

  const LyricLine({this.time, required this.text});
}

class LyricsParser {
  static final RegExp _tagRegex = RegExp(r'\[(\d{1,2}):(\d{2})(?:[\.:](\d{1,3}))?\]');

  static List<LyricLine> parse(String raw) {
    final lines = <LyricLine>[];
    bool hasTimestamps = false;

    for (final rawLine in raw.split('\n')) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) continue;
      final matches = _tagRegex.allMatches(trimmed).toList();
      if (matches.isNotEmpty) {
        hasTimestamps = true;
        final text = trimmed.replaceAll(_tagRegex, '').trim();
        if (text.isEmpty) continue;
        for (final m in matches) {
          final mins = int.tryParse(m.group(1) ?? '0') ?? 0;
          final secs = int.tryParse(m.group(2) ?? '0') ?? 0;
          final fracStr = m.group(3) ?? '0';
          int ms = int.tryParse(fracStr) ?? 0;
          if (fracStr.length == 1) ms *= 100;
          if (fracStr.length == 2) ms *= 10;
          lines.add(
            LyricLine(
              time: Duration(minutes: mins, seconds: secs, milliseconds: ms),
              text: text,
            ),
          );
        }
      } else {
        // Ignorar etiquetas meta [ar:...], [ti:...]
        if (trimmed.startsWith('[') && trimmed.endsWith(']') && trimmed.contains(':')) {
          continue;
        }
        lines.add(LyricLine(text: trimmed));
      }
    }

    if (hasTimestamps) {
      lines.sort((a, b) => (a.time ?? Duration.zero).compareTo(b.time ?? Duration.zero));
    }
    return lines;
  }

  static int activeIndex(List<LyricLine> lines, Duration pos) {
    int idx = -1;
    for (int i = 0; i < lines.length; i++) {
      final t = lines[i].time;
      if (t != null && t <= pos + const Duration(milliseconds: 220)) {
        idx = i;
      }
    }
    return idx;
  }
}

// --- Boton tactil con rebote elastico suave ---

class _SpringPressButton extends StatefulWidget {
  final Widget child;
  final VoidCallback onTap;
  final double pressedScale;

  const _SpringPressButton({
    required this.child,
    required this.onTap,
    this.pressedScale = 0.90,
  });

  @override
  State<_SpringPressButton> createState() => _SpringPressButtonState();
}

class _SpringPressButtonState extends State<_SpringPressButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) {
        setState(() => _pressed = false);
        HapticFeedback.lightImpact();
        widget.onTap();
      },
      onTapCancel: () => setState(() => _pressed = false),
      child: AnimatedScale(
        scale: _pressed ? widget.pressedScale : 1.0,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutBack,
        child: widget.child,
      ),
    );
  }
}

class MediaTrack {
  final String path;
  String title;
  String artist;
  final String folder;
  final String ext;
  final bool isVideo;
  final int modifiedMs;
  String? coverPath;
  bool metadataLoaded;
  final bool isOnline;
  final String? onlineVideoId;
  final String? remoteArtUrl;
  final int? durationMs;

  MediaTrack({
    required this.path,
    required this.title,
    required this.artist,
    required this.folder,
    required this.ext,
    required this.isVideo,
    required this.modifiedMs,
    this.coverPath,
    this.metadataLoaded = false,
    this.isOnline = false,
    this.onlineVideoId,
    this.remoteArtUrl,
    this.durationMs,
  });

  Map<String, dynamic> toJson() => {
        'path': path,
        'title': title,
        'artist': artist,
        'folder': folder,
        'ext': ext,
        'isVideo': isVideo,
        'modifiedMs': modifiedMs,
        'coverPath': coverPath,
        'metadataLoaded': metadataLoaded,
        'isOnline': isOnline,
        'onlineVideoId': onlineVideoId,
        'remoteArtUrl': remoteArtUrl,
        'durationMs': durationMs,
      };

  factory MediaTrack.fromJson(Map<String, dynamic> json) => MediaTrack(
        path: json['path']?.toString() ?? '',
        title: json['title']?.toString() ?? '',
        artist: json['artist']?.toString() ?? 'Dispositivo',
        folder: json['folder']?.toString() ?? 'Dispositivo',
        ext: json['ext']?.toString() ?? '',
        isVideo: json['isVideo'] == true,
        modifiedMs: (json['modifiedMs'] as num?)?.toInt() ?? 0,
        coverPath: json['coverPath']?.toString(),
        metadataLoaded: json['metadataLoaded'] == true,
        isOnline: json['isOnline'] == true,
        onlineVideoId: json['onlineVideoId']?.toString(),
        remoteArtUrl: json['remoteArtUrl']?.toString(),
        durationMs: (json['durationMs'] as num?)?.toInt(),
      );
}


// --- Incrustador y lector puro en Dart de portada, titulo y artista en archivos .M4A / .MP4 ---

class Mp4TagEmbedder {
  static int _readU32(Uint8List b, int o) =>
      ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) & 0xFFFFFFFF;

  static int _readU64(Uint8List b, int o) {
    final hi = _readU32(b, o);
    final lo = _readU32(b, o + 4);
    return (hi * 0x100000000) + lo;
  }

  static void _writeU32(Uint8List b, int o, int v) {
    b[o] = (v >> 24) & 0xFF;
    b[o + 1] = (v >> 16) & 0xFF;
    b[o + 2] = (v >> 8) & 0xFF;
    b[o + 3] = v & 0xFF;
  }

  static void _writeU64(Uint8List b, int o, int v) {
    final hi = (v ~/ 0x100000000) & 0xFFFFFFFF;
    final lo = v & 0xFFFFFFFF;
    _writeU32(b, o, hi);
    _writeU32(b, o + 4, lo);
  }

  static String _boxType(Uint8List b, int o) =>
      String.fromCharCodes(b.sublist(o + 4, o + 8));

  static Uint8List _makeBox(String type4, List<int> payload) {
    final total = 8 + payload.length;
    final out = Uint8List(total);
    _writeU32(out, 0, total);
    final tc = latin1.encode(type4);
    out.setRange(4, 8, tc);
    out.setRange(8, total, payload);
    return out;
  }

  static Uint8List _makeDataAtom(int dataType, List<int> valueBytes) {
    final payload = BytesBuilder(copy: false);
    final hdr = Uint8List(8);
    _writeU32(hdr, 0, dataType); // 1 = UTF-8, 13 = JPEG, 14 = PNG
    payload.add(hdr);
    payload.add(valueBytes);
    return _makeBox('data', payload.toBytes());
  }

  static Uint8List _buildUdtaBox({
    required String title,
    required String artist,
    Uint8List? coverBytes,
  }) {
    final ilstBody = BytesBuilder(copy: false);
    if (title.isNotEmpty) {
      ilstBody.add(_makeBox('\xA9nam', _makeDataAtom(1, utf8.encode(title))));
    }
    if (artist.isNotEmpty) {
      ilstBody.add(_makeBox('\xA9ART', _makeDataAtom(1, utf8.encode(artist))));
    }
    if (coverBytes != null && coverBytes.length > 64) {
      final isPng = coverBytes[0] == 0x89 && coverBytes[1] == 0x50;
      ilstBody.add(_makeBox('covr', _makeDataAtom(isPng ? 14 : 13, coverBytes)));
    }
    final ilst = _makeBox('ilst', ilstBody.toBytes());

    // hdlr box para meta (mdir / appl)
    final hdlrPayload = Uint8List(25);
    hdlrPayload.setRange(8, 12, latin1.encode('mdir'));
    hdlrPayload.setRange(12, 16, latin1.encode('appl'));
    final hdlr = _makeBox('hdlr', hdlrPayload);

    // meta es FullBox: 4 bytes version/flags + hijos
    final metaBody = BytesBuilder(copy: false)
      ..add(Uint8List(4))
      ..add(hdlr)
      ..add(ilst);
    final meta = _makeBox('meta', metaBody.toBytes());
    return _makeBox('udta', meta);
  }

  static const Set<String> _containerBoxes = {
    'moov', 'trak', 'mdia', 'minf', 'stbl', 'moof', 'traf', 'edts',
  };

  static bool _hasAbsoluteTfhdOffset(Uint8List bytes, int start, int end) {
    int pos = start;
    while (pos + 8 <= end) {
      int sz = _readU32(bytes, pos);
      int hdrLen = 8;
      if (sz == 1 && pos + 16 <= end) {
        sz = _readU64(bytes, pos + 8);
        hdrLen = 16;
      } else if (sz == 0) {
        sz = end - pos;
      }
      if (sz < hdrLen || pos + sz > end) break;
      final t = _boxType(bytes, pos);
      if (t == 'tfhd' && pos + hdrLen + 4 <= pos + sz) {
        final flags = _readU32(bytes, pos + hdrLen) & 0x00FFFFFF;
        if ((flags & 0x000001) != 0) return true;
      } else if (_containerBoxes.contains(t)) {
        if (_hasAbsoluteTfhdOffset(bytes, pos + hdrLen, pos + sz)) return true;
      }
      pos += sz;
    }
    return false;
  }

  static void _shiftOffsetsInsideMoov(
    Uint8List moovBytes,
    int start,
    int end,
    int threshold,
    int delta,
  ) {
    int pos = start;
    while (pos + 8 <= end) {
      int sz = _readU32(moovBytes, pos);
      int hdrLen = 8;
      if (sz == 1 && pos + 16 <= end) {
        sz = _readU64(moovBytes, pos + 8);
        hdrLen = 16;
      } else if (sz == 0) {
        sz = end - pos;
      }
      if (sz < hdrLen || pos + sz > end) break;
      final t = _boxType(moovBytes, pos);
      if (t == 'stco' && pos + hdrLen + 8 <= pos + sz) {
        final count = _readU32(moovBytes, pos + hdrLen + 4);
        int entryPos = pos + hdrLen + 8;
        for (int i = 0; i < count && entryPos + 4 <= pos + sz; i++) {
          final off = _readU32(moovBytes, entryPos);
          if (off >= threshold) {
            _writeU32(moovBytes, entryPos, off + delta);
          }
          entryPos += 4;
        }
      } else if (t == 'co64' && pos + hdrLen + 8 <= pos + sz) {
        final count = _readU32(moovBytes, pos + hdrLen + 4);
        int entryPos = pos + hdrLen + 8;
        for (int i = 0; i < count && entryPos + 8 <= pos + sz; i++) {
          final off = _readU64(moovBytes, entryPos);
          if (off >= threshold) {
            _writeU64(moovBytes, entryPos, off + delta);
          }
          entryPos += 8;
        }
      } else if (_containerBoxes.contains(t)) {
        _shiftOffsetsInsideMoov(moovBytes, pos + hdrLen, pos + sz, threshold, delta);
      }
      pos += sz;
    }
  }

  static Future<bool> embedTags({
    required String filePath,
    required String title,
    required String artist,
    String? coverPath,
  }) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) return false;
      final len = await file.length();
      if (len < 64 || len > 35 * 1024 * 1024) return false;

      final bytes = await file.readAsBytes();
      if (_boxType(bytes, 0) != 'ftyp') return false;

      // Seguridad: si hay tfhd con base-data-offset absoluto, no tocar el binario
      if (_hasAbsoluteTfhdOffset(bytes, 0, bytes.length)) return false;

      // Localizar moov en el nivel superior (y saltar si es fMP4 fragmentado con moof)
      int pos = 0;
      int moovStart = -1;
      int moovSize = -1;
      int moovHdr = 8;
      while (pos + 8 <= bytes.length) {
        int sz = _readU32(bytes, pos);
        int hdr = 8;
        if (sz == 1 && pos + 16 <= bytes.length) {
          sz = _readU64(bytes, pos + 8);
          hdr = 16;
        } else if (sz == 0) {
          sz = bytes.length - pos;
        }
        if (sz < hdr || pos + sz > bytes.length) return false;
        final bt = _boxType(bytes, pos);
        if (bt == 'moof') return false;
        if (bt == 'moov') {
          moovStart = pos;
          moovSize = sz;
          moovHdr = hdr;
        }
        pos += sz;
      }
      if (moovStart < 0 || moovHdr != 8) return false;

      Uint8List? coverBytes;
      if (coverPath != null && coverPath.isNotEmpty) {
        final cf = File(coverPath);
        if (await cf.exists()) {
          coverBytes = await cf.readAsBytes();
        }
      }

      final newUdta = _buildUdtaBox(title: title, artist: artist, coverBytes: coverBytes);

      // Reconstruir hijos de moov omitiendo cualquier udta previo
      final moovChildren = BytesBuilder(copy: false);
      int cPos = moovStart + 8;
      final moovEnd = moovStart + moovSize;
      while (cPos + 8 <= moovEnd) {
        int cSz = _readU32(bytes, cPos);
        int cHdr = 8;
        if (cSz == 1 && cPos + 16 <= moovEnd) {
          cSz = _readU64(bytes, cPos + 8);
          cHdr = 16;
        } else if (cSz == 0) {
          cSz = moovEnd - cPos;
        }
        if (cSz < cHdr || cPos + cSz > moovEnd) return false;
        if (_boxType(bytes, cPos) != 'udta') {
          moovChildren.add(bytes.sublist(cPos, cPos + cSz));
        }
        cPos += cSz;
      }
      moovChildren.add(newUdta);

      final newMoov = _makeBox('moov', moovChildren.toBytes());
      final delta = newMoov.length - moovSize;

      if (delta != 0 && moovEnd < bytes.length) {
        _shiftOffsetsInsideMoov(newMoov, 8, newMoov.length, moovEnd, delta);
      }

      final outBuilder = BytesBuilder(copy: false)
        ..add(bytes.sublist(0, moovStart))
        ..add(newMoov)
        ..add(bytes.sublist(moovEnd));
      final outBytes = outBuilder.toBytes();

      // Verificacion estricta de integridad antes de reemplazar
      int checkPos = 0;
      while (checkPos + 8 <= outBytes.length) {
        int sz = _readU32(outBytes, checkPos);
        int hdr = 8;
        if (sz == 1 && checkPos + 16 <= outBytes.length) {
          sz = _readU64(outBytes, checkPos + 8);
          hdr = 16;
        } else if (sz == 0) {
          sz = outBytes.length - checkPos;
        }
        if (sz < hdr || checkPos + sz > outBytes.length) return false;
        checkPos += sz;
      }
      if (checkPos != outBytes.length) return false;

      final tmpFile = File('$filePath.tagtmp');
      await tmpFile.writeAsBytes(outBytes, flush: true);
      await tmpFile.rename(filePath);
      return true;
    } catch (_) {
      try {
        final tmp = File('$filePath.tagtmp');
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      return false;
    }
  }

  static Future<void> readTagsIfPresent(MediaTrack track, String cacheDir) async {
    try {
      final file = File(track.path);
      if (!await file.exists()) return;
      final len = await file.length();
      if (len < 64 || len > 35 * 1024 * 1024) return;
      final bytes = await file.readAsBytes();
      if (_boxType(bytes, 0) != 'ftyp') return;

      void scanIlst(int start, int end) {
        int p = start;
        while (p + 8 <= end) {
          final sz = _readU32(bytes, p);
          if (sz < 8 || p + sz > end) break;
          final t = _boxType(bytes, p);
          // Buscar caja data interna
          int dp = p + 8;
          while (dp + 16 <= p + sz) {
            final dSz = _readU32(bytes, dp);
            if (dSz < 16 || dp + dSz > p + sz) break;
            if (_boxType(bytes, dp) == 'data') {
              final dataType = _readU32(bytes, dp + 8);
              final val = bytes.sublist(dp + 16, dp + dSz);
              if (t == '\xA9nam' && dataType == 1) {
                final txt = utf8.decode(val, allowMalformed: true).trim();
                if (txt.isNotEmpty) track.title = txt;
              } else if (t == '\xA9ART' && dataType == 1) {
                final txt = utf8.decode(val, allowMalformed: true).trim();
                if (txt.isNotEmpty) track.artist = txt;
              } else if (t == 'covr' && track.coverPath == null && val.length > 64) {
                final hash = track.path.hashCode.abs();
                final extImg = (val[0] == 0x89 && val[1] == 0x50) ? 'png' : 'jpg';
                final outFile = File('$cacheDir/cover_$hash.$extImg');
                if (!outFile.existsSync()) {
                  outFile.writeAsBytesSync(val, flush: true);
                }
                track.coverPath = outFile.path;
              }
            }
            dp += dSz;
          }
          p += sz;
        }
      }

      void walkForIlst(int start, int end) {
        int p = start;
        while (p + 8 <= end) {
          int sz = _readU32(bytes, p);
          int hdr = 8;
          if (sz == 1 && p + 16 <= end) {
            sz = _readU64(bytes, p + 8);
            hdr = 16;
          } else if (sz == 0) {
            sz = end - p;
          }
          if (sz < hdr || p + sz > end) break;
          final t = _boxType(bytes, p);
          if (t == 'ilst') {
            scanIlst(p + hdr, p + sz);
          } else if (t == 'meta') {
            walkForIlst(p + hdr + 4, p + sz);
          } else if (t == 'moov' || t == 'udta') {
            walkForIlst(p + hdr, p + sz);
          }
          p += sz;
        }
      }

      walkForIlst(0, bytes.length);
    } catch (_) {}
  }
}

// --- Lector nativo en Dart puro de portadas y etiquetas ID3v2 (MP3) y M4A ---

class Id3Reader {
  static Future<void> loadTrackMetadata(MediaTrack track, String cacheDir) async {
    if (track.metadataLoaded || track.isVideo) return;
    track.metadataLoaded = true;
    if (track.ext == 'M4A' || track.ext == 'MP4') {
      await Mp4TagEmbedder.readTagsIfPresent(track, cacheDir);
      return;
    }
    if (track.ext != 'MP3') return;

    RandomAccessFile? raf;
    try {
      final file = File(track.path);
      if (!await file.exists()) return;
      raf = await file.open();
      final header = await raf.read(10);
      if (header.length < 10) return;
      if (header[0] != 0x49 || header[1] != 0x44 || header[2] != 0x33) return;

      final version = header[3];
      final tagSize = ((header[6] & 0x7F) << 21) |
          ((header[7] & 0x7F) << 14) |
          ((header[8] & 0x7F) << 7) |
          (header[9] & 0x7F);
      if (tagSize <= 0) return;

      final bytesToRead = min(tagSize, 2 * 1024 * 1024);
      final data = await raf.read(bytesToRead);

      int pos = 0;
      while (pos + 10 <= data.length) {
        if (data[pos] == 0) break;
        final frameId = String.fromCharCodes(data.sublist(pos, pos + 4));
        int frameSize;
        if (version == 4) {
          frameSize = ((data[pos + 4] & 0x7F) << 21) |
              ((data[pos + 5] & 0x7F) << 14) |
              ((data[pos + 6] & 0x7F) << 7) |
              (data[pos + 7] & 0x7F);
        } else {
          frameSize = (data[pos + 4] << 24) |
              (data[pos + 5] << 16) |
              (data[pos + 6] << 8) |
              data[pos + 7];
        }
        pos += 10;
        if (frameSize <= 0 || pos + frameSize > data.length) break;

        final payload = data.sublist(pos, pos + frameSize);
        if (frameId == 'TIT2') {
          final txt = _decodeTextFrame(payload);
          if (txt.isNotEmpty) track.title = txt;
        } else if (frameId == 'TPE1') {
          final txt = _decodeTextFrame(payload);
          if (txt.isNotEmpty) track.artist = txt;
        } else if (frameId == 'APIC' && track.coverPath == null) {
          final imgBytes = _extractImageBytes(payload);
          if (imgBytes != null && imgBytes.length > 64) {
            final hash = track.path.hashCode.abs();
            final extImg = (imgBytes[0] == 0x89 && imgBytes[1] == 0x50) ? 'png' : 'jpg';
            final outFile = File('$cacheDir/cover_$hash.$extImg');
            if (!await outFile.exists()) {
              await outFile.writeAsBytes(imgBytes, flush: true);
            }
            track.coverPath = outFile.path;
          }
        }
        pos += frameSize;
      }
    } catch (_) {
      // Conserva nombre del archivo si el MP3 tiene etiquetas danadas
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  static String _decodeTextFrame(Uint8List payload) {
    if (payload.length < 2) return '';
    final enc = payload[0];
    final body = payload.sublist(1);
    try {
      if (enc == 0) {
        return latin1.decode(body).replaceAll('\x00', '').trim();
      } else if (enc == 3) {
        return utf8.decode(body, allowMalformed: true).replaceAll('\x00', '').trim();
      } else if (enc == 1 || enc == 2) {
        int start = 0;
        bool littleEndian = false;
        if (enc == 1 && body.length >= 2) {
          if (body[0] == 0xFF && body[1] == 0xFE) {
            littleEndian = true;
            start = 2;
          } else if (body[0] == 0xFE && body[1] == 0xFF) {
            littleEndian = false;
            start = 2;
          }
        }
        final codeUnits = <int>[];
        for (int i = start; i + 1 < body.length; i += 2) {
          final unit = littleEndian
              ? (body[i] | (body[i + 1] << 8))
              : ((body[i] << 8) | body[i + 1]);
          if (unit == 0) break;
          codeUnits.add(unit);
        }
        return String.fromCharCodes(codeUnits).trim();
      }
    } catch (_) {}
    return '';
  }

  static Uint8List? _extractImageBytes(Uint8List payload) {
    final limit = min(payload.length - 4, 256);
    for (int i = 1; i < limit; i++) {
      if (payload[i] == 0xFF && payload[i + 1] == 0xD8 && payload[i + 2] == 0xFF) {
        return payload.sublist(i);
      }
      if (payload[i] == 0x89 &&
          payload[i + 1] == 0x50 &&
          payload[i + 2] == 0x4E &&
          payload[i + 3] == 0x47) {
        return payload.sublist(i);
      }
    }
    return null;
  }
}

// --- Aplicacion Principal ---

class RelaxPlayerApp extends StatefulWidget {
  const RelaxPlayerApp({super.key});

  @override
  State<RelaxPlayerApp> createState() => _RelaxPlayerAppState();
}

class _RelaxPlayerAppState extends State<RelaxPlayerApp> {
  bool _darkMode = true;
  String _accentName = 'Morado';
  Color? _dynamicAccent;

  @override
  void initState() {
    super.initState();
    _loadThemePrefs();
  }

  Future<void> _loadThemePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _darkMode = prefs.getBool('dark_mode') ?? true;
      _accentName = prefs.getString('accent') ?? 'Morado';
    });
  }

  void _updateTheme({bool? darkMode, String? accentName}) {
    setState(() {
      if (darkMode != null) _darkMode = darkMode;
      if (accentName != null) _accentName = accentName;
    });
  }

  void _updateDynamicAccent(Color? color) {
    if (_dynamicAccent == color) return;
    setState(() => _dynamicAccent = color);
  }

  @override
  Widget build(BuildContext context) {
    final baseAccent = kAccentThemes[_accentName] ?? const Color(0xFF9B5DE5);
    final accent = _dynamicAccent ?? baseAccent;
    final brightness = _darkMode ? Brightness.dark : Brightness.light;
    final bg = _darkMode ? const Color(0xFF0B0B0F) : const Color(0xFFF4F4F8);

    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: _darkMode ? Brightness.light : Brightness.dark,
        systemNavigationBarColor: bg,
        systemNavigationBarIconBrightness: _darkMode ? Brightness.light : Brightness.dark,
      ),
    );

    return MaterialApp(
      title: 'relaxPlayer',
      debugShowCheckedModeBanner: false,
      themeAnimationDuration: const Duration(milliseconds: 420),
      themeAnimationCurve: Curves.easeOutCubic,
      theme: ThemeData(
        useMaterial3: true,
        brightness: brightness,
        fontFamily: 'Poppins',
        scaffoldBackgroundColor: bg,
        colorScheme: ColorScheme.fromSeed(
          seedColor: accent,
          brightness: brightness,
          primary: accent,
        ),
      ),
      home: RelaxHomeScreen(
        darkMode: _darkMode,
        accentName: _accentName,
        onThemeChanged: _updateTheme,
        onDynamicAccentChanged: _updateDynamicAccent,
      ),
    );
  }
}

class RelaxHomeScreen extends StatefulWidget {
  final bool darkMode;
  final String accentName;
  final void Function({bool? darkMode, String? accentName}) onThemeChanged;
  final void Function(Color? color) onDynamicAccentChanged;

  const RelaxHomeScreen({
    super.key,
    required this.darkMode,
    required this.accentName,
    required this.onThemeChanged,
    required this.onDynamicAccentChanged,
  });

  @override
  State<RelaxHomeScreen> createState() => _RelaxHomeScreenState();
}

class _RelaxHomeScreenState extends State<RelaxHomeScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  AudioPlayer get _audioPlayer => _audioHandler.player;
  VideoPlayerController? _videoController;

  late final AnimationController _sheetController;
  late final AnimationController _vinylController;
  late final AnimationController _radialOpenCtrl;
  late final AnimationController _radialFloatCtrl;
  late final PageController _playerPageCtrl;
  late final PageController _tabPageCtrl;
  int _playerPageIndex = 1; // 0: Letras pantalla completa (deslizando a la derecha), 1: Reproductor
  bool _showRemainingTime = true;
  int _lyricsManualScrollUntilMs = 0;

  // Dispositivo Bluetooth / salida de audio actual
  AudioOutputInfo _audioOutput = const AudioOutputInfo();
  final yt.YoutubeExplode _ytClient = yt.YoutubeExplode();
  int _prewarmGen = 0;
  final Map<String, Future<List<_OnlineStreamCandidate>>> _inFlightFastResolve = {};
  final Map<String, List<yt.StreamInfo>> _explodeInfoCache = {};
  Timer? _precacheDelayTimer;
  String? _activePrecacheId;
  bool _precacheBusy = false;
  int _restoredSeekMs = 0;
  final TextEditingController _musicSearchCtrl = TextEditingController();
  final TextEditingController _onlineSearchCtrl = TextEditingController();
  final TextEditingController _videoSearchCtrl = TextEditingController();
  final TextEditingController _pinCtrl = TextEditingController();
  final TextEditingController _newPinCtrl = TextEditingController();
  final ScrollController _lyricsScrollCtrl = ScrollController();

  List<MediaTrack> _allTracks = [];
  List<MediaTrack> _activeAudioQueue = [];
  List<MediaTrack> _activeVideoQueue = [];

  // Buscador de musica en linea + cache de streams
  List<MediaTrack> _onlineResults = [];
  List<String> _recentOnlineSearches = [];
  Map<String, MediaTrack> _savedOnlineTracks = {};
  final Map<String, List<_OnlineStreamCandidate>> _streamCandidatesCache = {};
  final Map<String, int> _streamUrlExpMs = {};
  final Map<String, List<_OnlineStreamCandidate>> _videoCandidatesCache = {};
  final Map<String, int> _videoUrlExpMs = {};
  bool _onlineVideoMode = false;
  bool _searchingOnline = false;
  bool _loadingOnlineTrack = false;
  bool _loadingOnlineVideo = false;
  String? _onlineError;
  String? _lastOnlineDetail;
  String? _ytVisitorData;
  int _playRequestToken = 0;

  MediaTrack? _currentTrack;
  bool _isPlaying = false;
  bool _scanning = false;
  bool _hasLogoAsset = false;
  Uri? _defaultLogoUri;
  String _cacheDir = '';
  String _docsDir = '';

  int _activeTab = 0; // 0: Musica, 1: Buscar, 2: Videos, 3: Privado, 4: Ajustes
  String _musicFilter = 'Todas';
  String _videoFilter = 'Todas';
  String _musicSort = 'recientes';
  String _videoSort = 'recientes';
  String _musicQuery = '';
  String _videoQuery = '';
  String _privateFilter = 'audio';
  bool _vaultUnlocked = false;

  bool _shuffle = false;
  bool _repeat = false;
  double _volume = 0.85;
  double _speed = 1.0;

  // Nuevas preferencias de personalizacion
  bool _chameleonMode = true;
  bool _vinylMode = false;
  bool _autoPauseDisconnect = true;
  int _crossfadeSeconds = 4;
  Color? _dynamicAccent;

  // Ecualizador y refuerzo de bajos
  bool _eqEnabled = false;
  String _eqPreset = 'Plano';
  double _loudnessBoost = 0.0; // 0.0 .. 0.50 (0 a +5 dB)
  List<double> _eqSavedGains = [];

  // Edicion personalizada de canciones y letras (con buscador automatico por titulo)
  Map<String, Map<String, String>> _trackOverrides = {};
  Map<String, String> _customLyrics = {};
  bool _showLyricsPanel = false;
  bool _fetchingLyrics = false;
  String? _lyricsAutoError;
  final Set<String> _lyricsAutoSkipped = {};
  List<LyricLine> _currentLyrics = [];
  int _lastScrolledLyricIdx = -1;

  // Descargas desde el buscador en linea (motor nativo Android multi-hilo + cancelacion)
  final ValueNotifier<Map<String, _DownloadJobState>> _downloadingProgressNotifier =
      ValueNotifier<Map<String, _DownloadJobState>>({});
  Map<String, _DownloadJobState> get _downloadingProgress => _downloadingProgressNotifier.value;
  final Map<String, String> _dlIdToTrackPath = {};
  final Set<String> _cancelledDownloads = {};
  Map<String, String> _downloadedOnlineIds = {};
  Map<String, String> _downloadedOnlineVideoIds = {};

  void _setDownloadState(String path, _DownloadJobState? state) {
    final next = Map<String, _DownloadJobState>.from(_downloadingProgressNotifier.value);
    if (state == null) {
      next.remove(path);
    } else {
      next[path] = state;
    }
    _downloadingProgressNotifier.value = next;
  }

  void _cancelActiveDownload(String trackPath) {
    final job = _downloadingProgress[trackPath];
    if (job == null) return;
    _cancelledDownloads.add(job.downloadId);
    unawaited(SystemVolumeBridge.cancelDownload(job.downloadId));
    _dlIdToTrackPath.remove(job.downloadId);
    _setDownloadState(trackPath, null);
    _showSnack('Descarga cancelada.');
  }

  // Video pantalla completa y gestos
  bool _videoFullscreen = false;
  bool _videoControlsVisible = true;
  double _videoBrightness = 1.0; // 0.15 .. 1.0
  String? _videoHudLabel;
  IconData? _videoHudIcon;
  Timer? _videoHudTimer;
  Timer? _videoControlsTimer;
  double _videoTapDownX = 0.0;
  String _videoDragMode = '';

  // Estado guardado general
  String _pin = '1234';
  Set<String> _favorites = {};
  Set<String> _privatePaths = {};
  Map<String, List<String>> _playlists = {};
  int _totalPlays = 0;
  Map<String, int> _dailySeconds = {for (final d in kWeekDays) d: 0};
  Map<String, int> _trackPlayCounts = {};

  int _sleepRemainingSec = 0;
  Timer? _clockTimer;
  int _statsAccumSec = 0;
  final ValueNotifier<double?> _draggingSeekNotifier = ValueNotifier<double?>(null);
  final ValueNotifier<bool> _sheetOpenNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _sheetFullNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<_RadialMenuState?> _radialMenuNotifier = ValueNotifier<_RadialMenuState?>(null);
  String _extDownloadsDir = '';
  String _extVideosDir = '';

  StreamSubscription<bool>? _playingSub;
  final Random _rng = Random();

  Color get _bg => widget.darkMode ? const Color(0xFF0B0B0F) : const Color(0xFFF4F4F8);
  Color get _surface => widget.darkMode ? const Color(0xFF15151C) : const Color(0xFFFFFFFF);
  Color get _surfaceAlt => widget.darkMode ? const Color(0xFF1E1E28) : const Color(0xFFEAEAF0);
  Color get _text => widget.darkMode ? const Color(0xFFF6F6F9) : const Color(0xFF111118);
  Color get _subtext => widget.darkMode ? const Color(0xFF9E9EAA) : const Color(0xFF5D5D6B);
  Color get _border => widget.darkMode ? const Color(0xFF282836) : const Color(0xFFDCDCE6);
  Color get _baseAccent => kAccentThemes[widget.accentName] ?? const Color(0xFF9B5DE5);
  Color get _accent => (_chameleonMode && _dynamicAccent != null) ? _dynamicAccent! : _baseAccent;
  Color get _playerAccent => _accent;

  double get _bottomScrollClearance {
    final safeBottom = MediaQuery.of(context).padding.bottom;
    return safeBottom + (_currentTrack != null ? 168.0 : 96.0);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sheetController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      reverseDuration: const Duration(milliseconds: 220),
    );
    _sheetController.addListener(_onSheetAnimTick);
    _vinylController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 14),
    );
    _radialOpenCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
      reverseDuration: const Duration(milliseconds: 160),
    );
    _radialFloatCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2800),
    );
    _playerPageCtrl = PageController(initialPage: 1);
    _tabPageCtrl = PageController(initialPage: 0);
    _initEverything();
  }

  void _onSheetAnimTick() {
    final v = _sheetController.value;
    final open = v > 0.005;
    final full = v >= 0.995;
    if (_sheetOpenNotifier.value != open) {
      _sheetOpenNotifier.value = open;
    }
    if (_sheetFullNotifier.value != full) {
      _sheetFullNotifier.value = full;
    }
  }

  Future<void> _initEverything() async {
    final tmp = await getTemporaryDirectory();
    final docs = await getApplicationDocumentsDirectory();
    _cacheDir = tmp.path;
    _docsDir = docs.path;
    if (Platform.isAndroid) {
      try {
        final ext = await getExternalStorageDirectory();
        if (ext != null) {
          _extDownloadsDir = '${ext.path}/Music';
          _extVideosDir = '${ext.path}/Movies';
        }
      } catch (_) {}
    }
    await _prepareLogoAsset();
    await _loadPrefs();
    final hwVol = await SystemVolumeBridge.init(
      onHardwareVolumeChanged: (newLevel) {
        if (!mounted) return;
        if ((_volume - newLevel).abs() > 0.01) {
          setState(() => _volume = newLevel);
        }
      },
      onAudioOutputChanged: (outInfo) {
        if (!mounted) return;
        setState(() => _audioOutput = outInfo);
      },
      onDownloadProgress: (ev) {
        if (!mounted) return;
        final dlId = ev['id']?.toString() ?? '';
        final trackPath = _dlIdToTrackPath[dlId];
        if (trackPath == null || _cancelledDownloads.contains(dlId)) return;
        final prog = (ev['progress'] as num?)?.toDouble() ?? 0.0;
        final rec = (ev['received'] as num?)?.toInt() ?? 0;
        final tot = (ev['total'] as num?)?.toInt() ?? 0;
        final spd = (ev['speedBps'] as num?)?.toInt() ?? 0;
        final stg = ev['stage']?.toString() ?? 'Descargando';
        _setDownloadState(
          trackPath,
          _DownloadJobState(
            downloadId: dlId,
            progress: prog,
            receivedBytes: rec,
            totalBytes: tot,
            speedBps: spd,
            stage: stg,
          ),
        );
      },
    );
    if (hwVol != null && mounted) {
      setState(() => _volume = hwVol);
      await _audioHandler.setVolumeLive(1.0);
    }
    final initialOutput = await SystemVolumeBridge.getAudioOutput();
    if (mounted) {
      setState(() => _audioOutput = initialOutput);
    }
    _bindAudioStreams();
    _startClockTimer();
    await _loadCachedLibrary();
    await _restorePlaybackSession();
    unawaited(_ensureVisitorData());
    // Escanear en segundo plano sin bloquear el arranque ni borrar la lista guardada
    unawaited(_scanDeviceMedia(showToast: false));
  }

  Future<void> _savePlaybackSession() async {
    try {
      final track = _currentTrack;
      if (track == null || track.isVideo) return;
      final prefs = await SharedPreferences.getInstance();
      final posMs = _audioPlayer.position.inMilliseconds;
      await prefs.setString('last_track_json', jsonEncode(track.toJson()));
      await prefs.setInt('last_position_ms', posMs > 1500 ? posMs : 0);
      final qPaths = _activeAudioQueue.take(35).map((t) => t.path).toList();
      await prefs.setStringList('last_queue_paths', qPaths);
    } catch (_) {}
  }

  Future<void> _restorePlaybackSession() async {
    if (_currentTrack != null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('last_track_json');
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final restored = MediaTrack.fromJson(decoded);
      if (restored.path.isEmpty || restored.isVideo) return;
      if (!restored.isOnline && !File(restored.path).existsSync()) return;

      _applyOverrideToTrack(restored);
      final qPaths = prefs.getStringList('last_queue_paths') ?? [];
      final byPath = {for (final t in _getCombinedAudioPool()) t.path: t};
      final q = <MediaTrack>[];
      for (final p in qPaths) {
        final found = byPath[p];
        if (found != null) q.add(found);
      }
      if (!q.any((t) => t.path == restored.path)) {
        q.insert(0, restored);
      }

      if (!mounted) return;
      setState(() {
        _currentTrack = restored;
        _activeAudioQueue = q;
        _isPlaying = false;
        _restoredSeekMs = 0;
      });
      unawaited(_refreshDynamicColorFor(restored));
      unawaited(_loadLyricsForTrack(restored));
      if (restored.isOnline) {
        unawaited(_resolveFastStreamForPlay(restored));
      }
    } catch (_) {}
  }

  double get _effectivePlayerGain => SystemVolumeBridge.available ? 1.0 : _volume;

  void _applyUserVolume(double v, {VideoPlayerController? videoCtrl}) {
    final clamped = v.clamp(0.0, 1.0);
    setState(() => _volume = clamped);
    if (SystemVolumeBridge.available) {
      unawaited(SystemVolumeBridge.setVolume(clamped));
      unawaited(_audioHandler.setVolumeLive(1.0));
      if (videoCtrl != null) {
        unawaited(videoCtrl.setVolume(1.0));
      }
    } else {
      unawaited(_audioHandler.setVolumeLive(clamped));
      if (videoCtrl != null) {
        unawaited(videoCtrl.setVolume(clamped));
      }
    }
  }

  Future<void> _loadCachedLibrary() async {
    if (_docsDir.isEmpty) return;
    try {
      final cacheFile = File('$_docsDir/library_cache.json');
      if (await cacheFile.exists()) {
        final raw = await cacheFile.readAsString();
        final decoded = jsonDecode(raw) as List<dynamic>;
        final loaded = <MediaTrack>[];
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final track = MediaTrack.fromJson(item);
            if (track.path.isNotEmpty) {
              _applyOverrideToTrack(track);
              loaded.add(track);
            }
          }
        }
        if (loaded.isNotEmpty && mounted) {
          setState(() => _allTracks = loaded);
        }
      }
    } catch (_) {}

    try {
      final onlineFile = File('$_docsDir/online_tracks.json');
      if (await onlineFile.exists()) {
        final raw = await onlineFile.readAsString();
        final decoded = jsonDecode(raw) as List<dynamic>;
        final loadedOnline = <String, MediaTrack>{};
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final track = MediaTrack.fromJson(item);
            if (track.path.isNotEmpty && track.isOnline) {
              _applyOverrideToTrack(track);
              loadedOnline[track.path] = track;
            }
          }
        }
        if (loadedOnline.isNotEmpty && mounted) {
          setState(() => _savedOnlineTracks = loadedOnline);
        }
      }
    } catch (_) {}
  }

  Future<void> _saveCachedLibrary(List<MediaTrack> tracks) async {
    if (_docsDir.isEmpty) return;
    try {
      final cacheFile = File('$_docsDir/library_cache.json');
      final encoded = jsonEncode(tracks.map((t) => t.toJson()).toList());
      await cacheFile.writeAsString(encoded, flush: true);
    } catch (_) {}
  }

  Future<void> _saveOnlineTracksCache() async {
    if (_docsDir.isEmpty) return;
    try {
      final onlineFile = File('$_docsDir/online_tracks.json');
      final list = _savedOnlineTracks.values.toList();
      final encoded = jsonEncode(list.map((t) => t.toJson()).toList());
      await onlineFile.writeAsString(encoded, flush: true);
    } catch (_) {}
  }

  void _rememberOnlineTrack(MediaTrack track) {
    if (!track.isOnline) return;
    _savedOnlineTracks[track.path] = track;
    unawaited(_saveOnlineTracksCache());
  }

  Future<void> _prepareLogoAsset() async {
    try {
      final byteData = await rootBundle.load('assets/logo.png');
      final outFile = File('$_cacheDir/relaxplayer_logo.png');
      await outFile.writeAsBytes(byteData.buffer.asUint8List(), flush: true);
      if (mounted) {
        setState(() {
          _hasLogoAsset = true;
          _defaultLogoUri = Uri.file(outFile.path);
        });
      }
    } catch (_) {
      _hasLogoAsset = false;
    }
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final favList = prefs.getStringList('favorites') ?? [];
    final recentOnline = prefs.getStringList('recent_online_searches') ?? [];
    final privList = prefs.getStringList('private_paths') ?? [];
    final plRaw = prefs.getString('playlists');
    final dailyRaw = prefs.getString('daily_seconds');
    final overridesRaw = prefs.getString('track_overrides');
    final lyricsRaw = prefs.getString('custom_lyrics');
    final eqGainsRaw = prefs.getString('eq_gains');
    final countsRaw = prefs.getString('track_play_counts');
    final downloadedRaw = prefs.getString('downloaded_online_ids');
    final downloadedVideoRaw = prefs.getString('downloaded_online_video_ids');

    Map<String, List<String>> parsedPl = {};
    if (plRaw != null) {
      try {
        final decoded = jsonDecode(plRaw) as Map<String, dynamic>;
        for (final entry in decoded.entries) {
          parsedPl[entry.key] = List<String>.from(entry.value as List);
        }
      } catch (_) {}
    }

    Map<String, int> parsedDaily = {for (final d in kWeekDays) d: 0};
    if (dailyRaw != null) {
      try {
        final decoded = jsonDecode(dailyRaw) as Map<String, dynamic>;
        for (final d in kWeekDays) {
          parsedDaily[d] = (decoded[d] as num?)?.toInt() ?? 0;
        }
      } catch (_) {}
    }

    Map<String, Map<String, String>> parsedOverrides = {};
    if (overridesRaw != null) {
      try {
        final decoded = jsonDecode(overridesRaw) as Map<String, dynamic>;
        for (final entry in decoded.entries) {
          final map = Map<String, dynamic>.from(entry.value as Map);
          parsedOverrides[entry.key] = map.map((k, v) => MapEntry(k, v.toString()));
        }
      } catch (_) {}
    }

    Map<String, String> parsedLyrics = {};
    if (lyricsRaw != null) {
      try {
        final decoded = jsonDecode(lyricsRaw) as Map<String, dynamic>;
        for (final entry in decoded.entries) {
          parsedLyrics[entry.key] = entry.value.toString();
        }
      } catch (_) {}
    }

    List<double> parsedEqGains = [];
    if (eqGainsRaw != null) {
      try {
        final decoded = jsonDecode(eqGainsRaw) as List<dynamic>;
        parsedEqGains = decoded.map((e) => (e as num).toDouble()).toList();
      } catch (_) {}
    }

    Map<String, int> parsedPlayCounts = {};
    if (countsRaw != null) {
      try {
        final decoded = jsonDecode(countsRaw) as Map<String, dynamic>;
        for (final entry in decoded.entries) {
          final v = (entry.value as num?)?.toInt() ?? 0;
          if (v > 0) parsedPlayCounts[entry.key] = v;
        }
      } catch (_) {}
    }

    Map<String, String> parsedDownloaded = {};
    if (downloadedRaw != null) {
      try {
        final decoded = jsonDecode(downloadedRaw) as Map<String, dynamic>;
        for (final entry in decoded.entries) {
          final p = entry.value.toString();
          if (p.isNotEmpty && File(p).existsSync()) {
            parsedDownloaded[entry.key] = p;
          }
        }
      } catch (_) {}
    }

    Map<String, String> parsedDownloadedVideos = {};
    if (downloadedVideoRaw != null) {
      try {
        final decoded = jsonDecode(downloadedVideoRaw) as Map<String, dynamic>;
        for (final entry in decoded.entries) {
          final p = entry.value.toString();
          if (p.isNotEmpty && File(p).existsSync()) {
            parsedDownloadedVideos[entry.key] = p;
          }
        }
      } catch (_) {}
    }

    final autoPause = prefs.getBool('auto_pause_disconnect') ?? true;
    final crossfade = prefs.getInt('crossfade_seconds') ?? 4;
    _audioHandler.autoPauseOnDisconnect = autoPause;
    _audioHandler.crossfadeSeconds = crossfade;

    if (!mounted) return;
    setState(() {
      _pin = prefs.getString('pin') ?? '1234';
      _volume = prefs.getDouble('volume') ?? 0.85;
      _chameleonMode = prefs.getBool('chameleon_mode') ?? true;
      _vinylMode = prefs.getBool('vinyl_mode') ?? false;
      _autoPauseDisconnect = autoPause;
      _crossfadeSeconds = crossfade;
      _eqEnabled = prefs.getBool('eq_enabled') ?? false;
      _eqPreset = prefs.getString('eq_preset') ?? 'Plano';
      _loudnessBoost = prefs.getDouble('loudness_boost') ?? 0.0;
      _eqSavedGains = parsedEqGains;
      _favorites = favList.toSet();
      _privatePaths = privList.toSet();
      _playlists = parsedPl;
      _totalPlays = prefs.getInt('total_plays') ?? 0;
      _dailySeconds = parsedDaily;
      _trackPlayCounts = parsedPlayCounts;
      _trackOverrides = parsedOverrides;
      _customLyrics = parsedLyrics;
      _recentOnlineSearches = recentOnline;
      _downloadedOnlineIds = parsedDownloaded;
      _downloadedOnlineVideoIds = parsedDownloadedVideos;
    });
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dark_mode', widget.darkMode);
    await prefs.setString('accent', widget.accentName);
    await prefs.setString('pin', _pin);
    await prefs.setDouble('volume', _volume);
    await prefs.setBool('chameleon_mode', _chameleonMode);
    await prefs.setBool('vinyl_mode', _vinylMode);
    await prefs.setBool('auto_pause_disconnect', _autoPauseDisconnect);
    await prefs.setInt('crossfade_seconds', _crossfadeSeconds);
    await prefs.setBool('eq_enabled', _eqEnabled);
    await prefs.setString('eq_preset', _eqPreset);
    await prefs.setDouble('loudness_boost', _loudnessBoost);
    await prefs.setString('eq_gains', jsonEncode(_eqSavedGains));
    await prefs.setStringList('favorites', _favorites.toList());
    await prefs.setStringList('private_paths', _privatePaths.toList());
    await prefs.setString('playlists', jsonEncode(_playlists));
    await prefs.setInt('total_plays', _totalPlays);
    await prefs.setString('daily_seconds', jsonEncode(_dailySeconds));
    await prefs.setString('track_play_counts', jsonEncode(_trackPlayCounts));
    await prefs.setString('track_overrides', jsonEncode(_trackOverrides));
    await prefs.setString('custom_lyrics', jsonEncode(_customLyrics));
    await prefs.setStringList('recent_online_searches', _recentOnlineSearches);
    await prefs.setString('downloaded_online_ids', jsonEncode(_downloadedOnlineIds));
    await prefs.setString('downloaded_online_video_ids', jsonEncode(_downloadedOnlineVideoIds));
  }

  Future<void> _saveDailyStatsOnly() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('daily_seconds', jsonEncode(_dailySeconds));
    } catch (_) {}
  }

  Future<void> _applySavedEqualizer() async {
    await _audioHandler.applyEqualizerToBoth(
      enabled: _eqEnabled,
      loudnessGain: _loudnessBoost,
      bandGains: _eqSavedGains,
    );
  }

  void _syncVinylAnimation() {
    final shouldSpin = _vinylMode && _isPlaying && _currentTrack != null && !_currentTrack!.isVideo;
    if (shouldSpin) {
      if (!_vinylController.isAnimating) {
        _vinylController.repeat();
      }
    } else {
      if (_vinylController.isAnimating) {
        _vinylController.stop();
      }
    }
  }

  void _bindAudioStreams() {
    _audioHandler.onSkipNext = () async {
      await _nextTrack();
    };
    _audioHandler.onSkipPrevious = () async {
      await _prevTrack();
    };
    _audioHandler.onTrackCompleted = () async {
      await _nextTrack();
    };
    _audioHandler.onCrossfadeTrigger = () async {
      await _nextTrack(useCrossfade: true);
    };
    _audioHandler.onPreloadNext = () async {
      await _preloadNextOnlineTrack();
    };
    _audioHandler.onHeadphonesDisconnected = () async {
      bool pausedAny = false;
      if (_currentTrack?.isVideo == true && _videoController?.value.isPlaying == true) {
        await _videoController?.pause();
        pausedAny = true;
      } else if (_isPlaying) {
        pausedAny = true;
      }
      if (mounted && pausedAny) {
        setState(() => _isPlaying = false);
        _syncVinylAnimation();
        _showSnack('Pausado al desconectar audífonos.');
      }
    };

    _playingSub = _audioHandler.unifiedPlayingStream.listen((playing) {
      if (!mounted) return;
      if (_currentTrack != null && !_currentTrack!.isVideo) {
        if (_isPlaying != playing) {
          setState(() => _isPlaying = playing);
          _syncVinylAnimation();
        }
      }
    });
  }

  void _startClockTimer() {
    _clockTimer?.cancel();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_isPlaying && _currentTrack != null) {
        _statsAccumSec++;
        if (_statsAccumSec >= 10) {
          final dayName = kWeekDays[(DateTime.now().weekday - 1).clamp(0, 6)];
          _dailySeconds[dayName] = (_dailySeconds[dayName] ?? 0) + 10;
          _statsAccumSec = 0;
          unawaited(_saveDailyStatsOnly());
          unawaited(_savePlaybackSession());
        }
      }
      if (_sleepRemainingSec > 0) {
        setState(() => _sleepRemainingSec--);
        if (_sleepRemainingSec == 0 && _isPlaying) {
          _pauseActivePlayback();
          _showSnack('Temporizador finalizado.');
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      unawaited(_savePlaybackSession());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _exitVideoFullscreen(restoreState: false);
    _clockTimer?.cancel();
    _videoHudTimer?.cancel();
    _videoControlsTimer?.cancel();
    _playingSub?.cancel();
    _audioHandler.onSkipNext = null;
    _audioHandler.onSkipPrevious = null;
    _audioHandler.onTrackCompleted = null;
    _audioHandler.onCrossfadeTrigger = null;
    _audioHandler.onPreloadNext = null;
    _audioHandler.onHeadphonesDisconnected = null;
    _precacheDelayTimer?.cancel();
    if (_activePrecacheId != null) {
      unawaited(SystemVolumeBridge.cancelDownload(_activePrecacheId!));
      _activePrecacheId = null;
    }
    _ytClient.close();
    _videoController?.dispose();
    _sheetController.removeListener(_onSheetAnimTick);
    _sheetController.dispose();
    _vinylController.dispose();
    _radialOpenCtrl.dispose();
    _radialFloatCtrl.dispose();
    _playerPageCtrl.dispose();
    _tabPageCtrl.dispose();
    _draggingSeekNotifier.dispose();
    _sheetOpenNotifier.dispose();
    _sheetFullNotifier.dispose();
    _radialMenuNotifier.dispose();
    _downloadingProgressNotifier.dispose();
    _lyricsScrollCtrl.dispose();
    _musicSearchCtrl.dispose();
    _onlineSearchCtrl.dispose();
    _videoSearchCtrl.dispose();
    _pinCtrl.dispose();
    _newPinCtrl.dispose();
    super.dispose();
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg, style: const TextStyle(fontFamily: 'Poppins', fontSize: 13)),
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.fromLTRB(16, 0, 16, _currentTrack != null ? 156 : 92),
        duration: const Duration(seconds: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }

  // --- Aplicar ediciones guardadas por el usuario ---

  void _applyOverrideToTrack(MediaTrack t) {
    final ov = _trackOverrides[t.path];
    if (ov == null) return;
    if ((ov['title'] ?? '').isNotEmpty) t.title = ov['title']!;
    if ((ov['artist'] ?? '').isNotEmpty) t.artist = ov['artist']!;
    final cp = ov['coverPath'] ?? '';
    if (cp.isNotEmpty && File(cp).existsSync()) {
      t.coverPath = cp;
    }
  }

  void _setDynamicAccent(Color? color) {
    final target = _chameleonMode ? color : null;
    if (_dynamicAccent == target) return;
    if (mounted) {
      setState(() => _dynamicAccent = target);
    } else {
      _dynamicAccent = target;
    }
    widget.onDynamicAccentChanged(target);
  }

  Future<void> _refreshDynamicColorFor(MediaTrack track) async {
    if (!_chameleonMode || track.isVideo) {
      _setDynamicAccent(null);
      return;
    }
    final cp = track.coverPath;
    if (cp == null || !File(cp).existsSync()) {
      _setDynamicAccent(null);
      return;
    }
    final extracted = await CoverColorExtractor.extractDominant(cp);
    if (mounted && _currentTrack?.path == track.path) {
      _setDynamicAccent(extracted);
    }
  }

  String _cleanTitleForLyrics(String raw) {
    var s = raw.trim();
    // Quitar extensiones si vinieran en el titulo
    s = s.replaceAll(RegExp(r'\.(mp3|m4a|wav|ogg|flac|aac|opus|mp4|webm)$', caseSensitive: false), '');
    // Quitar parentesis o corchetes con etiquetas tipicas de YouTube/descargas
    s = s.replaceAll(
      RegExp(
        r'[\(\[][^\)\]]*(official|oficial|video|audio|lyric|letra|visualizer|hd|hq|4k|live|vivo|explicit|clean|prod|version|versión|topic|music|mp3|320|kbps|clip|remaster|ft\.|feat\.)[^\)\]]*[\)\]]',
        caseSensitive: false,
      ),
      ' ',
    );
    // Quitar feat. / ft. sueltos al final
    s = s.replaceAll(RegExp(r'\b(feat\.?|ft\.?|featuring)\b.*$', caseSensitive: false), ' ');
    // Quitar simbolos decorativos y espacios repetidos
    s = s.replaceAll(RegExp(r'[|_•·]+'), ' ');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    s = s.replaceAll(RegExp(r'^[-–—\s]+|[-–—\s]+$'), '').trim();
    return s;
  }

  Future<String?> _queryLrclibByTitle(String query, {int? targetDurationSec}) async {
    if (query.trim().length < 2) return null;
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 7);
      final uri = Uri.https('lrclib.net', '/api/search', {'q': query.trim()});
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 7));
      req.headers.set(HttpHeaders.userAgentHeader, 'relaxPlayer/2.5 (Android)');
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final resp = await req.close().timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return null;
      final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 8));
      final decoded = jsonDecode(body);
      if (decoded is! List || decoded.isEmpty) return null;

      String? bestLyrics;
      int bestScore = -999999;

      for (int i = 0; i < decoded.length && i < 20; i++) {
        final item = decoded[i];
        if (item is! Map<String, dynamic>) continue;
        final synced = (item['syncedLyrics']?.toString() ?? '').trim();
        final plain = (item['plainLyrics']?.toString() ?? '').trim();
        if (synced.isEmpty && plain.isEmpty) continue;

        final chosen = synced.isNotEmpty ? synced : plain;
        int score = 0;

        // Priorizar letras sincronizadas tipo karaoke
        if (synced.isNotEmpty) score += 1000;

        // Priorizar los resultados mas famosos / relevantes (primeros de la lista)
        score += (20 - i) * 14;

        // Si conocemos la duracion de la pista, evitar clips muy cortos o mixes de 10 min
        final itemDur = (item['duration'] as num?)?.round();
        if (targetDurationSec != null && targetDurationSec > 20 && itemDur != null && itemDur > 10) {
          final diff = (targetDurationSec - itemDur).abs();
          if (diff <= 6) {
            score += 140;
          } else if (diff <= 15) {
            score += 70;
          } else if (diff > 90) {
            score -= 100;
          }
        }

        if (score > bestScore) {
          bestScore = score;
          bestLyrics = chosen;
        }
      }
      return bestLyrics;
    } catch (_) {
      return null;
    } finally {
      client?.close(force: true);
    }
  }

  Future<void> _autoFetchLyricsForTrack(MediaTrack track, {bool force = false}) async {
    if (track.isVideo) return;
    if (!force && _lyricsAutoSkipped.contains(track.path)) return;
    if (_fetchingLyrics) return;

    if (force) {
      _lyricsAutoSkipped.remove(track.path);
    }

    if (mounted) {
      setState(() {
        _fetchingLyrics = true;
        _lyricsAutoError = null;
      });
    }

    try {
      final cleanFull = _cleanTitleForLyrics(track.title);
      final queries = <String>[];
      if (cleanFull.isNotEmpty) queries.add(cleanFull);

      // Si el titulo tiene formato "Artista - Cancion", probar tambien solo el nombre de la cancion
      final dashParts = cleanFull.split(RegExp(r'\s[-–—]\s'));
      if (dashParts.length >= 2) {
        final songOnly = dashParts.sublist(1).join(' - ').trim();
        if (songOnly.length >= 2 && !queries.contains(songOnly)) {
          queries.add(songOnly);
        }
      }

      if (queries.isEmpty) {
        queries.add(track.title.trim());
      }

      int? targetDurSec;
      if (_currentTrack?.path == track.path && _audioPlayer.duration != null) {
        targetDurSec = _audioPlayer.duration!.inSeconds;
      } else if (track.durationMs != null && track.durationMs! > 0) {
        targetDurSec = track.durationMs! ~/ 1000;
      }

      String? foundLyrics;
      for (final q in queries) {
        foundLyrics = await _queryLrclibByTitle(q, targetDurationSec: targetDurSec);
        if (foundLyrics != null && foundLyrics.isNotEmpty) break;
      }

      if (!mounted || _currentTrack?.path != track.path) return;

      if (foundLyrics != null && foundLyrics.isNotEmpty) {
        final parsed = LyricsParser.parse(foundLyrics);
        setState(() {
          _customLyrics[track.path] = foundLyrics!;
          _currentLyrics = parsed;
          _lastScrolledLyricIdx = -1;
          _fetchingLyrics = false;
          _lyricsAutoError = null;
        });
        unawaited(_savePrefs());
      } else {
        setState(() {
          _fetchingLyrics = false;
          _lyricsAutoError = 'No encontré letra para "${queries.first}". Puedes pegarla o editar el título.';
        });
      }
    } catch (_) {
      if (mounted && _currentTrack?.path == track.path) {
        setState(() {
          _fetchingLyrics = false;
          _lyricsAutoError = 'Sin conexión para buscar la letra ahora.';
        });
      }
    }
  }

  Future<void> _loadLyricsForTrack(MediaTrack track) async {
    String raw = _customLyrics[track.path] ?? '';
    if (raw.isEmpty) {
      try {
        final lrcFile = File('${pathWithoutExtension(track.path)}.lrc');
        if (await lrcFile.exists()) {
          raw = await lrcFile.readAsString();
        }
      } catch (_) {}
    }
    final parsed = raw.trim().isEmpty ? <LyricLine>[] : LyricsParser.parse(raw);
    if (mounted && _currentTrack?.path == track.path) {
      setState(() {
        _currentLyrics = parsed;
        _lastScrolledLyricIdx = -1;
        _lyricsAutoError = null;
        _fetchingLyrics = false;
      });
      if ((_showLyricsPanel || _playerPageIndex == 0) &&
          parsed.isEmpty &&
          !_lyricsAutoSkipped.contains(track.path)) {
        unawaited(_autoFetchLyricsForTrack(track));
      }
    }
  }

  // --- Buscador y streaming de musica en linea (3 capas rapidas + cache temporal) ---

  String? _findCachedOnlineAudioFile(String videoId) {
    if (_cacheDir.isEmpty || videoId.isEmpty) return null;
    for (final ext in ['m4a', 'webm', 'mp4']) {
      final f = File('$_cacheDir/yt_audio_$videoId.$ext');
      if (f.existsSync() && f.lengthSync() > 4096) {
        return f.path;
      }
    }
    return null;
  }

  Future<void> _pruneOnlineAudioCache() async {
    if (_cacheDir.isEmpty) return;
    try {
      final dir = Directory(_cacheDir);
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('yt_audio_') && !f.path.endsWith('.part'))
          .toList();
      if (files.length <= 12) return;
      files.sort((a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()));
      for (int i = 0; i < files.length - 12; i++) {
        try {
          await files[i].delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<String?> _ensureVisitorData() async {
    if (_ytVisitorData != null && _ytVisitorData!.isNotEmpty) {
      return _ytVisitorData;
    }
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 4);
      final req = await client
          .getUrl(Uri.parse('https://www.youtube.com/sw.js_data'))
          .timeout(const Duration(seconds: 4));
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36',
      );
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        final raw = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 4));
        // Buscar token visitorData (formato Cgt... base64 urlsafe)
        final m = RegExp(r'"(Cg[A-Za-z0-9_\-%]{14,})"').firstMatch(raw);
        if (m != null) {
          _ytVisitorData = m.group(1);
          return _ytVisitorData;
        }
      }
    } catch (_) {
    } finally {
      client?.close(force: true);
    }
    return null;
  }

  Future<bool> _probeRangeSlice(
    _OnlineStreamCandidate cand, {
    String? rangeHeader,
    bool checkMagicHeader = true,
  }) async {
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(milliseconds: 2800);
      final req = await client
          .getUrl(Uri.parse(cand.url))
          .timeout(const Duration(milliseconds: 2800));
      cand.headers.forEach((k, v) => req.headers.set(k, v));
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (rangeHeader != null && rangeHeader.isNotEmpty) {
        req.headers.set(HttpHeaders.rangeHeader, rangeHeader);
      }
      final resp = await req.close().timeout(const Duration(milliseconds: 2800));
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        try {
          await resp.drain<void>();
        } catch (_) {}
        return false;
      }

      final ct = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      if (ct.contains('html') || ct.contains('json') || ct.contains('xml') || ct.contains('javascript')) {
        try {
          await resp.drain<void>();
        } catch (_) {}
        return false;
      }

      final firstBytes = <int>[];
      try {
        await for (final chunk in resp.timeout(const Duration(milliseconds: 2500))) {
          firstBytes.addAll(chunk);
          if (firstBytes.length >= 128) break;
        }
      } catch (_) {}

      if (firstBytes.length < 32) return false;
      if (checkMagicHeader && (firstBytes[0] == 0x3C || firstBytes[0] == 0x7B)) {
        return false;
      }
      if (cand.isHls) {
        final head = latin1.decode(firstBytes, allowInvalid: true);
        if (!head.contains('#EXTM3U')) return false;
      } else {
        if (ct.isNotEmpty &&
            !ct.startsWith('audio/') &&
            !ct.startsWith('video/') &&
            ct != 'application/octet-stream') {
          return false;
        }
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  Future<bool> _probeStreamCandidate(
    _OnlineStreamCandidate cand, {
    bool checkTail = false,
  }) async {
    if (cand.isHls) {
      return _probeRangeSlice(cand);
    }

    final uri = Uri.tryParse(cand.url);
    final clen = cand.contentLength ?? int.tryParse(uri?.queryParameters['clen'] ?? '');

    if (checkTail && clen != null && clen > 1300000) {
      // Sondeo doble en paralelo (inicio + final): detecta al instante si YouTube corta el enlace al minuto 1 (403)
      final tailStart = clen - 1024;
      final tailEnd = clen - 1;
      final results = await Future.wait([
        _probeRangeSlice(cand, rangeHeader: 'bytes=0-1023', checkMagicHeader: true),
        _probeRangeSlice(cand, rangeHeader: 'bytes=$tailStart-$tailEnd', checkMagicHeader: false),
      ]);
      return results[0] && results[1];
    }

    return _probeRangeSlice(cand, rangeHeader: 'bytes=0-1023', checkMagicHeader: true);
  }

  Future<List<_OnlineStreamCandidate>> _fetchInnertubeStreams({
    required String videoId,
    required String clientName,
    required String clientVersion,
    required String clientIdHeader,
    required String userAgent,
    required Map<String, dynamic> extraClientFields,
    Map<String, dynamic>? extraContext,
    String? visitorData,
    List<String>? diag,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = timeout;
      final uri = Uri.parse('https://www.youtube.com/youtubei/v1/player?prettyPrint=false');
      final req = await client.postUrl(uri).timeout(timeout);
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
      req.headers.set(HttpHeaders.userAgentHeader, userAgent);
      req.headers.set('X-YouTube-Client-Name', clientIdHeader);
      req.headers.set('X-YouTube-Client-Version', clientVersion);
      if (visitorData != null && visitorData.isNotEmpty) {
        req.headers.set('X-Goog-Visitor-Id', visitorData);
      }

      final clientMap = <String, dynamic>{
        'clientName': clientName,
        'clientVersion': clientVersion,
        'hl': 'es',
        'gl': 'US',
        ...extraClientFields,
      };
      if (visitorData != null && visitorData.isNotEmpty) {
        clientMap['visitorData'] = visitorData;
      }

      final contextMap = <String, dynamic>{
        'client': clientMap,
        if (extraContext != null) ...extraContext,
      };

      final body = jsonEncode({
        'videoId': videoId,
        'context': contextMap,
        'contentCheckOk': true,
        'racyCheckOk': true,
      });
      req.add(utf8.encode(body));

      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        try { await resp.drain<void>(); } catch (_) {}
        diag?.add('$clientName:HTTP${resp.statusCode}');
        return [];
      }
      final raw = await resp.transform(utf8.decoder).join().timeout(timeout);
      final data = jsonDecode(raw);
      if (data is! Map<String, dynamic>) return [];

      final playability = data['playabilityStatus'];
      if (playability is Map<String, dynamic>) {
        final status = playability['status']?.toString() ?? '';
        if (status != 'OK') {
          diag?.add('$clientName:$status');
          return [];
        }
      }

      final streamingData = data['streamingData'];
      if (streamingData is! Map<String, dynamic>) {
        diag?.add('$clientName:noData');
        return [];
      }

      final baseHeaders = <String, String>{'User-Agent': userAgent};
      final mp4Audios = <Map<String, dynamic>>[];
      final otherAudios = <Map<String, dynamic>>[];

      final adaptive = streamingData['adaptiveFormats'];
      if (adaptive is List) {
        for (final item in adaptive) {
          if (item is! Map<String, dynamic>) continue;
          final url = item['url']?.toString() ?? '';
          final mime = (item['mimeType']?.toString() ?? '').toLowerCase();
          if (url.isEmpty || !mime.startsWith('audio/')) continue;
          // Evitar pistas surround (AC-3/EC-3/DTS) que fallan o tardan el doble en celulares Android
          if (mime.contains('ec-3') || mime.contains('ac-3') || mime.contains('dts')) continue;
          if (mime.contains('mp4') && (mime.contains('mp4a') || !mime.contains('codecs='))) {
            mp4Audios.add(item);
          } else if (mime.contains('webm')) {
            otherAudios.add(item);
          }
        }
      }

      int bitrateOf(Map<String, dynamic> m) => (m['bitrate'] as num?)?.toInt() ?? 0;

      int? lenOf(Map<String, dynamic> m) {
        final rawLen = int.tryParse(m['contentLength']?.toString() ?? '');
        if (rawLen != null && rawLen > 0) return rawLen;
        final u = Uri.tryParse(m['url']?.toString() ?? '');
        final qLen = int.tryParse(u?.queryParameters['clen'] ?? '');
        return (qLen != null && qLen > 0) ? qLen : null;
      }

      String? itagOf(Map<String, dynamic> m) {
        final rawTag = m['itag']?.toString() ?? '';
        if (rawTag.isNotEmpty) return rawTag;
        final u = Uri.tryParse(m['url']?.toString() ?? '');
        final qTag = u?.queryParameters['itag'] ?? '';
        return qTag.isNotEmpty ? qTag : null;
      }

      // Priorizar itag 140 (128kbps AAC estandar): arranca rapido, pesa ~3MB y soporta portada incrustada
      int mp4Rank(Map<String, dynamic> m) {
        final tag = itagOf(m);
        if (tag == '140') return 0;
        if (tag == '139') return 1;
        if (tag == '141') return 2;
        final br = bitrateOf(m);
        if (br >= 90000 && br <= 165000) return 1;
        return 3;
      }

      mp4Audios.sort((a, b) {
        final r = mp4Rank(a).compareTo(mp4Rank(b));
        return r != 0 ? r : bitrateOf(a).compareTo(bitrateOf(b));
      });
      otherAudios.sort((a, b) => bitrateOf(a).compareTo(bitrateOf(b)));

      final out = <_OnlineStreamCandidate>[];
      final hlsUrl = streamingData['hlsManifestUrl']?.toString() ?? '';

      // En IOS, los enlaces adaptativos directos suelen pedir PO Token (HTTP 403);
      // usar directamente HLS de IOS que es estable y nunca sufre freno.
      if (clientName != 'IOS' && mp4Audios.isNotEmpty) {
        final bestMp4 = mp4Audios.first;
        out.add(_OnlineStreamCandidate(
          url: bestMp4['url'].toString(),
          headers: baseHeaders,
          sourceLabel: '$clientName-m4a',
          contentLength: lenOf(bestMp4),
          itag: itagOf(bestMp4),
        ));
      }

      if (hlsUrl.isNotEmpty) {
        out.add(_OnlineStreamCandidate(
          url: hlsUrl,
          headers: baseHeaders,
          sourceLabel: '$clientName-hls',
          isHls: true,
        ));
      }

      if (clientName != 'IOS') {
        for (final m in otherAudios.take(1)) {
          out.add(_OnlineStreamCandidate(
            url: m['url'].toString(),
            headers: baseHeaders,
            sourceLabel: '$clientName-webm',
            contentLength: lenOf(m),
            itag: itagOf(m),
          ));
        }
      }

      final formats = streamingData['formats'];
      if (formats is List && formats.isNotEmpty) {
        final muxed = formats
            .whereType<Map<String, dynamic>>()
            .where((m) => (m['url']?.toString() ?? '').isNotEmpty)
            .toList()
          ..sort((a, b) => bitrateOf(a).compareTo(bitrateOf(b)));
        if (muxed.isNotEmpty) {
          out.add(_OnlineStreamCandidate(
            url: muxed.first['url'].toString(),
            headers: baseHeaders,
            sourceLabel: '$clientName-muxed',
            contentLength: lenOf(muxed.first),
            itag: itagOf(muxed.first),
          ));
        }
      }

      if (out.isEmpty) {
        diag?.add('$clientName:cipherOnly');
      }
      return out;
    } catch (_) {
      diag?.add('$clientName:err');
      return [];
    } finally {
      client?.close(force: true);
    }
  }

  Future<List<_OnlineStreamCandidate>> _fetchFromPublicMirrors(
    String videoId,
    List<String> diag,
  ) async {
    const pipedHosts = [
      'https://pipedapi.kavin.rocks',
      'https://api.piped.private.coffee',
      'https://pipedapi.adminforge.de',
      'https://pipedapi.leptons.xyz',
      'https://pipedapi.r4fo.com',
    ];
    const invidiousHosts = [
      'https://inv.nadeko.net',
      'https://yewtu.be',
      'https://invidious.nerdvpn.de',
    ];

    Future<List<_OnlineStreamCandidate>> queryPiped(String host) async {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 4);
        final req = await client
            .getUrl(Uri.parse('$host/streams/$videoId'))
            .timeout(const Duration(seconds: 4));
        req.headers.set(HttpHeaders.userAgentHeader, 'relaxPlayer/2.4');
        final resp = await req.close().timeout(const Duration(seconds: 5));
        if (resp.statusCode != 200) return [];
        final raw = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 5));
        final data = jsonDecode(raw);
        if (data is! Map<String, dynamic>) return [];
        final streams = data['audioStreams'];
        if (streams is! List) return [];
        final parsed = streams
            .whereType<Map<String, dynamic>>()
            .where((m) => (m['url']?.toString() ?? '').startsWith('http'))
            .toList();
        if (parsed.isEmpty) return [];
        parsed.sort((a, b) => ((b['bitrate'] as num?)?.toInt() ?? 0)
            .compareTo(((a['bitrate'] as num?)?.toInt() ?? 0)));
        final mp4s = parsed
            .where((m) => (m['mimeType']?.toString() ?? '').toLowerCase().contains('mp4'))
            .toList();
        final chosen = mp4s.isNotEmpty ? mp4s.take(2).toList() : parsed.take(2).toList();
        return chosen
            .map((m) => _OnlineStreamCandidate(
                  url: m['url'].toString(),
                  headers: const {},
                  sourceLabel: 'piped',
                ))
            .toList();
      } catch (_) {
        return [];
      } finally {
        client?.close(force: true);
      }
    }

    Future<List<_OnlineStreamCandidate>> queryInvidious(String host) async {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 4);
        final req = await client
            .getUrl(Uri.parse('$host/api/v1/videos/$videoId?fields=adaptiveFormats'))
            .timeout(const Duration(seconds: 4));
        req.headers.set(HttpHeaders.userAgentHeader, 'relaxPlayer/2.4');
        final resp = await req.close().timeout(const Duration(seconds: 5));
        if (resp.statusCode != 200) return [];
        final raw = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 5));
        final data = jsonDecode(raw);
        if (data is! Map<String, dynamic>) return [];
        final adaptive = data['adaptiveFormats'];
        if (adaptive is! List) return [];
        final audios = adaptive
            .whereType<Map<String, dynamic>>()
            .where((m) =>
                (m['url']?.toString() ?? '').startsWith('http') &&
                (m['type']?.toString() ?? '').toLowerCase().startsWith('audio/'))
            .toList();
        if (audios.isEmpty) return [];
        // Usar solo el proxy local de Invidious (las URLs directas de Invidious estan atadas a su IP y siempre dan HTTP 403)
        return [
          _OnlineStreamCandidate(
            url: '$host/latest_version?id=$videoId&itag=140&local=true',
            headers: const {'User-Agent': 'relaxPlayer/2.5'},
            sourceLabel: 'invidious-proxy-m4a',
          ),
        ];
      } catch (_) {
        return [];
      } finally {
        client?.close(force: true);
      }
    }

    const cobaltHosts = [
      'https://api.cobalt.tools',
      'https://cobalt-api.kwiatekmiki.com',
    ];

    Future<List<_OnlineStreamCandidate>> queryCobalt(String host) async {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 4);
        final req = await client.postUrl(Uri.parse('$host/')).timeout(const Duration(seconds: 4));
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        req.headers.set(HttpHeaders.userAgentHeader, 'relaxPlayer/2.5');
        req.add(utf8.encode(jsonEncode({
          'url': 'https://www.youtube.com/watch?v=$videoId',
          'downloadMode': 'audio',
          'audioFormat': 'mp3',
        })));
        final resp = await req.close().timeout(const Duration(seconds: 5));
        if (resp.statusCode != 200) return [];
        final raw = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 5));
        final data = jsonDecode(raw);
        if (data is! Map<String, dynamic>) return [];
        final outUrl = data['url']?.toString() ?? '';
        if (!outUrl.startsWith('http')) return [];
        return [
          _OnlineStreamCandidate(
            url: outUrl,
            headers: const {'User-Agent': 'relaxPlayer/2.5'},
            sourceLabel: 'cobalt-mp3',
          ),
        ];
      } catch (_) {
        return [];
      } finally {
        client?.close(force: true);
      }
    }

    final combined = <_OnlineStreamCandidate>[];
    final futures = <Future<void>>[
      for (final h in pipedHosts)
        queryPiped(h).then((list) => combined.addAll(list), onError: (_) {}),
      for (final h in invidiousHosts)
        queryInvidious(h).then((list) => combined.addAll(list), onError: (_) {}),
      for (final h in cobaltHosts)
        queryCobalt(h).then((list) => combined.addAll(list), onError: (_) {}),
    ];
    try {
      await Future.wait(futures).timeout(const Duration(milliseconds: 3500));
    } catch (_) {}
    if (combined.isEmpty) {
      diag.add('mirrors:0');
    }
    return combined;
  }

  Future<List<yt.StreamInfo>> _fetchExplodeAudioInfos(
    String vid, {
    List<String>? diag,
    int maxAttempts = 1,
    Duration timeout = const Duration(seconds: 7),
  }) async {
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      yt.YoutubeExplode? localClient;
      try {
        final client = attempt == 0 ? _ytClient : (localClient = yt.YoutubeExplode());
        final manifest = await client.videos.streamsClient
            .getManifest(vid)
            .timeout(timeout);
        final audioStreams = manifest.audioOnly.toList()
          ..sort((a, b) => a.bitrate.compareTo(b.bitrate));

        final mp4s = audioStreams
            .where((s) => s.container.name.toLowerCase() == 'mp4')
            .toList()
          ..sort((a, b) {
            int rank(yt.StreamInfo s) => s.tag == 140 ? 0 : (s.tag == 139 ? 1 : 2);
            final r = rank(a).compareTo(rank(b));
            return r != 0 ? r : a.bitrate.compareTo(b.bitrate);
          });
        final chosenInfos = <yt.StreamInfo>[];
        if (mp4s.isNotEmpty) {
          chosenInfos.add(mp4s.first);
          if (mp4s.length > 1) chosenInfos.add(mp4s[1]);
        }
        if (audioStreams.isNotEmpty) {
          final alt = audioStreams.firstWhere(
            (s) => !chosenInfos.contains(s),
            orElse: () => audioStreams.first,
          );
          if (!chosenInfos.contains(alt)) chosenInfos.add(alt);
        }
        if (manifest.muxed.isNotEmpty) {
          final muxed = manifest.muxed.toList()
            ..sort((a, b) => a.bitrate.compareTo(b.bitrate));
          chosenInfos.add(muxed.first);
        }
        if (chosenInfos.isNotEmpty) {
          _explodeInfoCache[vid] = chosenInfos;
        }
        return chosenInfos;
      } catch (e) {
        if (attempt == maxAttempts - 1) {
          final msg = e.toString().replaceAll(RegExp(r'\s+'), ' ');
          diag?.add('exp:${msg.length > 26 ? msg.substring(0, 26) : msg}');
        }
      } finally {
        try {
          localClient?.close();
        } catch (_) {}
      }
    }
    return [];
  }

  int _candidatePriority(_OnlineStreamCandidate c) {
    if (!c.isHls && c.sourceLabel.contains('m4a')) return 0;
    if (c.isHls) return 1; // HLS via proxy local OkHttp + remux nativo .m4a (sin tope de 1 min)
    if (c.sourceLabel.contains('cobalt') || c.sourceLabel == 'piped') return 2;
    if (c.sourceLabel.contains('muxed')) return 3;
    if (c.sourceLabel.contains('webm')) return 4;
    return 5;
  }

  List<_OnlineStreamCandidate> _explodeInfosToCandidates(List<yt.StreamInfo> infos) {
    // Sin cabeceras falsas de Chrome: youtube_explode_dart firma sus URLs para su propio cliente
    return infos
        .map((s) => _OnlineStreamCandidate(
              url: s.url.toString(),
              headers: const {},
              sourceLabel: s.container.name.toLowerCase() == 'mp4' ? 'explode-m4a' : 'explode-webm',
              contentLength: s.size.totalBytes > 0 ? s.size.totalBytes : null,
              itag: s.tag.toString(),
            ))
        .toList();
  }

  Future<List<_OnlineStreamCandidate>> _probeWorkingList(
    List<_OnlineStreamCandidate> rawList, {
    bool checkTail = false,
  }) async {
    if (rawList.isEmpty) return const [];
    final targets = rawList.take(2).toList();
    final checks = await Future.wait(
      targets.map((c) => _probeStreamCandidate(c, checkTail: checkTail)),
    );
    final verified = <_OnlineStreamCandidate>[];
    for (int i = 0; i < targets.length; i++) {
      if (checks[i]) verified.add(targets[i]);
    }
    return verified;
  }

  Future<List<_OnlineStreamCandidate>> _resolveFastStreamForPlay(
    MediaTrack track, {
    bool forceFresh = false,
    bool forDownload = false,
  }) async {
    final vid = track.onlineVideoId;
    if (vid == null || vid.isEmpty) return [];
    final cacheKey = forDownload ? '${vid}_dl' : vid;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!forceFresh) {
      final cached = _streamCandidatesCache[cacheKey] ?? (!forDownload ? _streamCandidatesCache['${vid}_dl'] : null);
      final exp = _streamUrlExpMs[cacheKey] ?? (!forDownload ? (_streamUrlExpMs['${vid}_dl'] ?? 0) : 0);
      if (cached != null && cached.isNotEmpty && now < exp) {
        return cached;
      }
      final existing = _inFlightFastResolve[cacheKey];
      if (existing != null) {
        return existing;
      }
    } else {
      _inFlightFastResolve.remove(cacheKey);
    }

    Future<List<_OnlineStreamCandidate>> runRace() async {
      final completer = Completer<List<_OnlineStreamCandidate>>();
      int remaining = 5;
      final collected = <_OnlineStreamCandidate>[];
      final vd = _ytVisitorData ??
          await _ensureVisitorData().timeout(
            const Duration(milliseconds: 1200),
            onTimeout: () => null,
          );

      void recordAndMaybeComplete(List<_OnlineStreamCandidate> verifiedList) {
        if (verifiedList.isNotEmpty) {
          for (final c in verifiedList) {
            if (!collected.any((x) => x.url == c.url)) {
              collected.add(c);
            }
          }
          collected.sort((a, b) => _candidatePriority(a).compareTo(_candidatePriority(b)));
          final snapshot = List<_OnlineStreamCandidate>.from(collected);
          final expTs = DateTime.now().millisecondsSinceEpoch + (45 * 60 * 1000);
          _streamCandidatesCache[cacheKey] = snapshot;
          _streamUrlExpMs[cacheKey] = expTs;
          // Mantener siempre enriquecida la cache principal (incluyendo HLS de respaldo)
          final basePrev = _streamCandidatesCache[vid] ?? const <_OnlineStreamCandidate>[];
          final mergedBase = <_OnlineStreamCandidate>[...snapshot];
          for (final b in basePrev) {
            if (!mergedBase.any((x) => x.url == b.url)) {
              mergedBase.add(b);
            }
          }
          mergedBase.sort((a, b) => _candidatePriority(a).compareTo(_candidatePriority(b)));
          _streamCandidatesCache[vid] = mergedBase;
          _streamUrlExpMs[vid] = expTs;
          if (!completer.isCompleted) {
            completer.complete(snapshot);
          }
        }
        remaining--;
        if (remaining <= 0 && !completer.isCompleted) {
          completer.complete(List<_OnlineStreamCandidate>.from(collected));
        }
      }

      // Corredor 1: VISIONOS (pistas completas 0%-100% y HLS de audio limpio; sigue enriqueciendo cache aun tras ganar otro)
      unawaited(
        _fetchInnertubeStreams(
          videoId: vid,
          clientName: 'VISIONOS',
          clientVersion: '0.1',
          clientIdHeader: '101',
          userAgent:
              'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15',
          extraClientFields: const {
            'deviceMake': 'Apple',
            'deviceModel': 'RealityDevice14,1',
            'osName': 'visionOS',
            'osVersion': '1.3.21O771',
          },
          visitorData: vd,
          timeout: const Duration(milliseconds: 4200),
        ).then((list) async {
          if (list.isEmpty) {
            recordAndMaybeComplete(const []);
            return;
          }
          final okList = await _probeWorkingList(list, checkTail: forDownload);
          recordAndMaybeComplete(okList);
        }, onError: (_) => recordAndMaybeComplete(const [])),
      );

      // Corredor 2: IOS HLS (nunca sufre tope de 1 min; SIEMPRE guarda su HLS en cache como respaldo invencible)
      unawaited(
        _fetchInnertubeStreams(
          videoId: vid,
          clientName: 'IOS',
          clientVersion: '20.10.4',
          clientIdHeader: '5',
          userAgent: 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X)',
          extraClientFields: const {
            'deviceMake': 'Apple',
            'deviceModel': 'iPhone16,2',
            'osName': 'iPhone',
            'osVersion': '18.3.2.22D82',
          },
          visitorData: vd,
          timeout: const Duration(milliseconds: 4200),
        ).then((list) async {
          if (list.isEmpty) {
            recordAndMaybeComplete(const []);
            return;
          }
          final okList = await _probeWorkingList(list, checkTail: false);
          recordAndMaybeComplete(okList);
        }, onError: (_) => recordAndMaybeComplete(const [])),
      );

      // Corredor 3: TV_EMBED con firma PS4
      unawaited(
        _fetchInnertubeStreams(
          videoId: vid,
          clientName: 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
          clientVersion: '2.0',
          clientIdHeader: '85',
          userAgent:
              'Mozilla/5.0 (PlayStation; PlayStation 4/12.02) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.4 Safari/605.1.15',
          extraClientFields: const {},
          extraContext: const {
            'thirdParty': {'embedUrl': 'https://www.youtube.com/'},
          },
          visitorData: vd,
          timeout: const Duration(milliseconds: 4200),
        ).then((list) async {
          if (list.isEmpty || completer.isCompleted) {
            recordAndMaybeComplete(const []);
            return;
          }
          final okList = await _probeWorkingList(list, checkTail: forDownload);
          recordAndMaybeComplete(okList);
        }, onError: (_) => recordAndMaybeComplete(const [])),
      );

      // Corredor 4: youtube_explode_dart (cabeceras limpias + verificado antes de ganar)
      unawaited(
        _fetchExplodeAudioInfos(
          vid,
          maxAttempts: 1,
          timeout: const Duration(milliseconds: 5200),
        ).then((infos) async {
          if (infos.isEmpty || completer.isCompleted) {
            recordAndMaybeComplete(const []);
            return;
          }
          final cands = _explodeInfosToCandidates(infos);
          final okList = await _probeWorkingList(cands, checkTail: forDownload);
          recordAndMaybeComplete(okList);
        }, onError: (_) => recordAndMaybeComplete(const [])),
      );

      // Corredor 5: ANDROID_VR (para descarga exige sondeo doble de cola)
      unawaited(
        _fetchInnertubeStreams(
          videoId: vid,
          clientName: 'ANDROID_VR',
          clientVersion: '1.62.27',
          clientIdHeader: '28',
          userAgent:
              'com.google.android.apps.youtube.vr.oculus/1.62.27 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
          extraClientFields: const {
            'androidSdkVersion': 32,
            'osName': 'Android',
            'osVersion': '12L',
            'deviceMake': 'Oculus',
            'deviceModel': 'Quest 3',
          },
          visitorData: vd,
          timeout: const Duration(milliseconds: 4200),
        ).then((list) async {
          if (list.isEmpty || completer.isCompleted) {
            recordAndMaybeComplete(const []);
            return;
          }
          final okList = await _probeWorkingList(list, checkTail: forDownload);
          recordAndMaybeComplete(okList);
        }, onError: (_) => recordAndMaybeComplete(const [])),
      );

      try {
        return await completer.future.timeout(
          const Duration(milliseconds: 7000),
          onTimeout: () => List<_OnlineStreamCandidate>.from(collected),
        );
      } catch (_) {
        return List<_OnlineStreamCandidate>.from(collected);
      } finally {
        _inFlightFastResolve.remove(cacheKey);
      }
    }

    final future = runRace();
    _inFlightFastResolve[cacheKey] = future;
    return future;
  }

  Future<void> _prewarmOnlineSearchResults(List<MediaTrack> items) async {
    final gen = ++_prewarmGen;
    // Pre-cargar solo el #1 de la busqueda (suave, sin saturar la red ni disparar limites de YouTube)
    if (items.isEmpty) return;
    final first = items.first;
    if (!mounted || gen != _prewarmGen) return;
    final vid = first.onlineVideoId;
    if (vid == null || vid.isEmpty) return;
    if (_isOnlineTrackDownloaded(first)) return;
    if (_findCachedOnlineAudioFile(vid) != null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final cached = _streamCandidatesCache[vid];
    final exp = _streamUrlExpMs[vid] ?? 0;
    if (cached != null && cached.isNotEmpty && now < exp) return;
    try {
      await _resolveFastStreamForPlay(first);
    } catch (_) {}
  }

  // Truco estilo YouTube Music: pre-descargar en silencio la siguiente cancion de la cola
  // para que al cambiar de pista arranque en 0.05 segundos desde el telefono.
  void _cancelBackgroundPrecache() {
    _precacheDelayTimer?.cancel();
    _precacheDelayTimer = null;
    final activeId = _activePrecacheId;
    if (activeId != null) {
      _activePrecacheId = null;
      unawaited(SystemVolumeBridge.cancelDownload(activeId));
    }
    _precacheBusy = false;
  }

  void _scheduleSmartPrecache(MediaTrack currentTrack) {
    _precacheDelayTimer?.cancel();
    if (!currentTrack.isOnline) return;
    _precacheDelayTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted || _currentTrack?.path != currentTrack.path || !_isPlaying) return;
      unawaited(_runSmartBackgroundPrecache(currentTrack));
    });
  }

  Future<void> _runSmartBackgroundPrecache(MediaTrack currentTrack) async {
    if (_precacheBusy || _downloadingProgress.isNotEmpty) return;
    _precacheBusy = true;
    try {
      final targets = <MediaTrack>[];

      // 1) Siguiente cancion en linea en la cola (arranque instantaneo al tocar Siguiente)
      if (!_shuffle && _activeAudioQueue.length >= 2) {
        final curIdx = _activeAudioQueue.indexWhere((t) => t.path == currentTrack.path);
        if (curIdx >= 0) {
          final nextTrack = _activeAudioQueue[(curIdx + 1) % _activeAudioQueue.length];
          if (nextTrack.isOnline && nextTrack.path != currentTrack.path) {
            targets.add(nextTrack);
          }
        }
      }

      // 2) La cancion que suena ahora (si luego tocas Descargar o Repetir, termina en < 1 segundo)
      if (currentTrack.isOnline) {
        targets.add(currentTrack);
      }

      for (final t in targets) {
        if (!mounted || _downloadingProgress.isNotEmpty) return;
        final vid = t.onlineVideoId;
        if (vid == null || vid.isEmpty) continue;
        if (_isOnlineTrackDownloaded(t) || _findCachedOnlineAudioFile(vid) != null) continue;

        final cands = await _resolveFastStreamForPlay(t, forDownload: true);
        if (!mounted || _downloadingProgress.isNotEmpty) return;
        final direct = cands.where((c) => !c.isHls).toList();
        if (direct.isEmpty) continue;

        final chosen = direct.first;
        // Solo pre-cachear pistas ligeras (< 12 MB) para no gastar datos ni espacio
        if (chosen.contentLength != null && chosen.contentLength! > 12 * 1024 * 1024) continue;

        final ext = chosen.sourceLabel.contains('webm') ? 'webm' : 'm4a';
        final finalPath = '$_cacheDir/yt_audio_$vid.$ext';
        final partPath = '$finalPath.part';
        final preId = 'precache_$vid';
        _activePrecacheId = preId;

        if (Platform.isAndroid) {
          final uri = Uri.tryParse(chosen.url);
          final clen = chosen.contentLength ?? int.tryParse(uri?.queryParameters['clen'] ?? '');
          final res = await SystemVolumeBridge.downloadDirectNative(
            id: preId,
            url: chosen.url,
            headers: chosen.headers,
            destPath: partPath,
            contentLength: clen,
            isGoogleVideo: (uri?.host ?? '').contains('googlevideo.com'),
            stage: 'Cache',
          );
          if (_activePrecacheId == preId) _activePrecacheId = null;
          final pf = File(partPath);
          if (res['ok'] == true && await pf.exists() && await pf.length() > 4096) {
            final dest = File(finalPath);
            if (await dest.exists()) await dest.delete();
            await pf.rename(finalPath);
            unawaited(_pruneOnlineAudioCache());
          } else {
            try {
              if (await pf.exists()) await pf.delete();
            } catch (_) {}
          }
        }
        // Solo pre-cachear 1 pista por ciclo para no cargar la red
        break;
      }
    } catch (_) {
    } finally {
      _activePrecacheId = null;
      _precacheBusy = false;
    }
  }

  Future<List<_OnlineStreamCandidate>> _resolveOnlineCandidates(
    MediaTrack track, {
    List<yt.StreamInfo>? explodeFallbackOut,
    bool forceFresh = false,
    bool skipExplodeFallback = false,
    bool forDownload = false,
  }) async {
    final vid = track.onlineVideoId;
    if (vid == null || vid.isEmpty) return [];
    final cacheKey = forDownload ? '${vid}_dl' : vid;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!forceFresh) {
      final cached = _streamCandidatesCache[cacheKey];
      final exp = _streamUrlExpMs[cacheKey] ?? 0;
      if (cached != null && cached.isNotEmpty && now < exp) {
        return cached;
      }
    }

    final diag = <String>[];
    final visitorData = _ytVisitorData ??
        await _ensureVisitorData().timeout(const Duration(milliseconds: 1600), onTimeout: () => null);

    // Respaldo verificado: VISIONOS + TV_EMBED (firma PS4) + IOS HLS + Espejos independientes
    final parallelResults = await Future.wait([
      _fetchInnertubeStreams(
        videoId: vid,
        clientName: 'VISIONOS',
        clientVersion: '0.1',
        clientIdHeader: '101',
        userAgent:
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15',
        extraClientFields: const {
          'deviceMake': 'Apple',
          'deviceModel': 'RealityDevice14,1',
          'osName': 'visionOS',
          'osVersion': '1.3.21O771',
        },
        visitorData: visitorData,
        diag: diag,
        timeout: const Duration(seconds: 4),
      ),
      _fetchInnertubeStreams(
        videoId: vid,
        clientName: 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
        clientVersion: '2.0',
        clientIdHeader: '85',
        userAgent:
            'Mozilla/5.0 (PlayStation; PlayStation 4/12.02) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.4 Safari/605.1.15',
        extraClientFields: const {},
        extraContext: const {
          'thirdParty': {'embedUrl': 'https://www.youtube.com/'},
        },
        visitorData: visitorData,
        diag: diag,
        timeout: const Duration(seconds: 4),
      ),
      _fetchInnertubeStreams(
        videoId: vid,
        clientName: 'IOS',
        clientVersion: '20.10.4',
        clientIdHeader: '5',
        userAgent: 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X)',
        extraClientFields: const {
          'deviceMake': 'Apple',
          'deviceModel': 'iPhone16,2',
          'osName': 'iPhone',
          'osVersion': '18.3.2.22D82',
        },
        visitorData: visitorData,
        diag: diag,
        timeout: const Duration(seconds: 4),
      ),
      _fetchFromPublicMirrors(vid, diag),
    ]);

    final directPool = <_OnlineStreamCandidate>[];
    final hlsPool = <_OnlineStreamCandidate>[];
    final mirrorPool = <_OnlineStreamCandidate>[];

    for (final list in parallelResults) {
      for (final c in list) {
        if (c.isHls) {
          hlsPool.add(c);
        } else if (c.sourceLabel.contains('cobalt') ||
            c.sourceLabel.contains('piped') ||
            c.sourceLabel.contains('invidious')) {
          mirrorPool.add(c);
        } else {
          directPool.add(c);
        }
      }
    }

    directPool.sort((a, b) => _candidatePriority(a).compareTo(_candidatePriority(b)));

    final probeTargets = <_OnlineStreamCandidate>[
      ...directPool.take(4),
      ...hlsPool.take(2),
      ...mirrorPool.take(4),
    ];

    if (probeTargets.isNotEmpty) {
      final probeResults = await Future.wait(
        probeTargets.map((c) => _probeStreamCandidate(c, checkTail: forDownload)),
      );
      final verified = <_OnlineStreamCandidate>[];
      for (int i = 0; i < probeTargets.length; i++) {
        if (probeResults[i]) verified.add(probeTargets[i]);
      }
      if (verified.isNotEmpty) {
        verified.sort((a, b) => _candidatePriority(a).compareTo(_candidatePriority(b)));
        _streamCandidatesCache[cacheKey] = verified;
        _streamUrlExpMs[cacheKey] = now + (45 * 60 * 1000);
        return verified;
      }
      diag.add('probeFail:${probeTargets.length}');
    }

    if (!skipExplodeFallback) {
      final chosenInfos = await _fetchExplodeAudioInfos(
        vid,
        diag: diag,
        maxAttempts: 2,
        timeout: const Duration(seconds: 8),
      );
      if (chosenInfos.isNotEmpty) {
        if (explodeFallbackOut != null) {
          explodeFallbackOut.addAll(chosenInfos);
        }
        final expCandidates = await _probeWorkingList(
          _explodeInfosToCandidates(chosenInfos),
          checkTail: forDownload,
        );
        if (expCandidates.isNotEmpty) {
          _streamCandidatesCache[cacheKey] = expCandidates;
          _streamUrlExpMs[cacheKey] = now + (45 * 60 * 1000);
          return expCandidates;
        }
      }
    }

    if (diag.isNotEmpty) {
      _lastOnlineDetail = diag.join(' | ');
    }
    return [];
  }

  Future<void> _downloadRemoteThumb(MediaTrack track) async {
    if (!track.isOnline) return;
    if (track.coverPath != null && File(track.coverPath!).existsSync()) return;
    final url = track.remoteArtUrl;
    final vid = track.onlineVideoId;
    if (url == null || url.isEmpty || vid == null || _cacheDir.isEmpty) return;

    final outFile = File('$_cacheDir/yt_thumb_$vid.jpg');
    if (await outFile.exists()) {
      track.coverPath = outFile.path;
      _rememberOnlineTrack(track);
      if (mounted && _currentTrack?.path == track.path) {
        setState(() {});
        unawaited(_refreshDynamicColorFor(track));
      }
      return;
    }

    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      if (resp.statusCode == 200) {
        final bytes = <int>[];
        await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
          bytes.addAll(chunk);
          if (bytes.length > 4 * 1024 * 1024) break;
        }
        if (bytes.length > 100) {
          await outFile.writeAsBytes(bytes, flush: true);
          track.coverPath = outFile.path;
          _rememberOnlineTrack(track);
          if (mounted && _currentTrack?.path == track.path) {
            setState(() {});
            _audioHandler.updateCurrentMetadata(
              track.path,
              artUri: Uri.file(outFile.path),
            );
            unawaited(_refreshDynamicColorFor(track));
          }
        }
      }
    } catch (_) {
    } finally {
      client?.close(force: true);
    }
  }

  Future<void> _preloadNextOnlineTrack() async {
    if (_currentTrack == null || _currentTrack!.isVideo || _activeAudioQueue.length < 2) {
      return;
    }
    if (_shuffle) return;
    final curIdx = _activeAudioQueue.indexWhere((t) => t.path == _currentTrack!.path);
    if (curIdx < 0) return;
    final nextTrack = _activeAudioQueue[(curIdx + 1) % _activeAudioQueue.length];
    if (nextTrack.isOnline) {
      unawaited(_downloadRemoteThumb(nextTrack));
      if (_currentTrack != null) {
        unawaited(_runSmartBackgroundPrecache(_currentTrack!));
      }
    }
  }

  Future<void> _searchOnlineMusic(String rawQuery) async {
    final q = rawQuery.trim();
    if (q.isEmpty) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _searchingOnline = true;
      _onlineError = null;
      _recentOnlineSearches.removeWhere((s) => s.toLowerCase() == q.toLowerCase());
      _recentOnlineSearches.insert(0, q);
      if (_recentOnlineSearches.length > 8) {
        _recentOnlineSearches = _recentOnlineSearches.sublist(0, 8);
      }
    });
    unawaited(_savePrefs());

    try {
      final searchList = await _ytClient.search
          .search(q)
          .timeout(const Duration(seconds: 15));
      final items = <MediaTrack>[];
      for (final v in searchList) {
        if (v.isLive) continue;
        final vid = v.id.value;
        final trackPath = 'yt://$vid';
        final existing = _savedOnlineTracks[trackPath];
        final thumbUrl = v.thumbnails.highResUrl.isNotEmpty
            ? v.thumbnails.highResUrl
            : v.thumbnails.mediumResUrl;
        final track = MediaTrack(
          path: trackPath,
          title: existing?.title ?? v.title,
          artist: existing?.artist ?? v.author,
          folder: 'En línea',
          ext: 'ONLINE',
          isVideo: false,
          modifiedMs: DateTime.now().millisecondsSinceEpoch,
          coverPath: existing?.coverPath,
          metadataLoaded: true,
          isOnline: true,
          onlineVideoId: vid,
          remoteArtUrl: thumbUrl,
          durationMs: v.duration?.inMilliseconds,
        );
        _applyOverrideToTrack(track);
        items.add(track);
        if (items.length >= 25) break;
      }
      if (!mounted) return;
      setState(() {
        _onlineResults = items;
        _searchingOnline = false;
        if (items.isEmpty) {
          _onlineError = 'No encontré resultados para "$q".';
        }
      });
      if (items.isNotEmpty) {
        unawaited(_prewarmOnlineSearchResults(items));
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _searchingOnline = false;
        _onlineError = 'Sin conexión o no se pudo buscar ahora. Intenta de nuevo.';
      });
    }
  }

  // --- Descargador de musica desde el buscador (con titulo, artista y portada) ---

  String _sanitizeFileName(String raw) {
    var clean = raw.replaceAll(RegExp(r'[\\/:*?"<>|]+'), ' ');
    clean = clean.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.length > 85) clean = clean.substring(0, 85).trim();
    return clean.isEmpty ? 'cancion_relaxplayer' : clean;
  }

  bool _isOnlineTrackDownloaded(MediaTrack track) {
    final vid = track.onlineVideoId;
    if (vid == null || vid.isEmpty) return false;
    final p = _downloadedOnlineIds[vid];
    return p != null && File(p).existsSync();
  }

  Future<Directory> _resolveDownloadDirectory() async {
    Future<Directory?> tryWritable(String dirPath) async {
      if (dirPath.isEmpty) return null;
      try {
        final d = Directory(dirPath);
        if (!await d.exists()) {
          await d.create(recursive: true);
        }
        final probe = File('${d.path}/.rw_probe_${DateTime.now().millisecondsSinceEpoch}');
        await probe.writeAsString('ok');
        await probe.delete();
        return d;
      } catch (_) {
        return null;
      }
    }

    if (Platform.isAndroid) {
      // 1) Carpeta publica Music/relaxPlayer (sin lanzar Ajustes que corten la descarga)
      final d1 = await tryWritable('/storage/emulated/0/Music/relaxPlayer');
      if (d1 != null) return d1;

      // 2) Carpeta publica Download/relaxPlayer
      final d2 = await tryWritable('/storage/emulated/0/Download/relaxPlayer');
      if (d2 != null) return d2;

      // 3) Carpeta externa propia de la app (siempre escribible en Android 10-15 sin permisos extra)
      if (_extDownloadsDir.isNotEmpty) {
        final d3 = await tryWritable(_extDownloadsDir);
        if (d3 != null) return d3;
      }
    }

    // 4) Respaldo garantizado en documentos internos de la app
    final fallback = Directory('$_docsDir/downloads');
    if (!await fallback.exists()) {
      await fallback.create(recursive: true);
    }
    return fallback;
  }

  Future<String?> _savePermanentCoverForOnline(MediaTrack track, String vid) async {
    if (_docsDir.isEmpty) return null;
    final coversDir = Directory('$_docsDir/custom_covers');
    if (!await coversDir.exists()) {
      await coversDir.create(recursive: true);
    }
    final dest = File('${coversDir.path}/dl_$vid.jpg');
    if (await dest.exists() && await dest.length() > 100) {
      return dest.path;
    }

    if (track.coverPath != null && File(track.coverPath!).existsSync()) {
      try {
        await File(track.coverPath!).copy(dest.path);
        return dest.path;
      } catch (_) {}
    }

    final url = track.remoteArtUrl;
    if (url == null || url.isEmpty) return null;
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);
      final req = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 8));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      if (resp.statusCode == 200) {
        final bytes = <int>[];
        await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
          bytes.addAll(chunk);
          if (bytes.length > 4 * 1024 * 1024) break;
        }
        if (bytes.length > 100) {
          await dest.writeAsBytes(bytes, flush: true);
          return dest.path;
        }
      }
    } catch (_) {
    } finally {
      client?.close(force: true);
    }
    return null;
  }

  Uint8List _extractAudioFromMpegTs(Uint8List tsBytes) {
    final out = BytesBuilder(copy: false);
    final audioPids = <int>{};
    final activeAudioPids = <int>{};
    int offset = 0;

    // Alinear al primer byte de sincronizacion 0x47
    while (offset < tsBytes.length && tsBytes[offset] != 0x47) {
      offset++;
    }

    while (offset + 188 <= tsBytes.length) {
      if (tsBytes[offset] != 0x47) {
        offset++;
        continue;
      }
      final b1 = tsBytes[offset + 1];
      final b2 = tsBytes[offset + 2];
      final b3 = tsBytes[offset + 3];
      final pusi = (b1 & 0x40) != 0;
      final pid = ((b1 & 0x1F) << 8) | b2;
      final hasAdapt = (b3 & 0x20) != 0;
      final hasPayload = (b3 & 0x10) != 0;

      int pStart = offset + 4;
      if (hasAdapt && pStart < offset + 188) {
        final adaptLen = tsBytes[pStart];
        pStart += 1 + adaptLen;
      }

      if (hasPayload && pStart < offset + 188) {
        final pEnd = offset + 188;
        if (pusi) {
          // Verificar cabecera PES: 00 00 01 <stream_id>
          if (pStart + 9 <= pEnd &&
              tsBytes[pStart] == 0x00 &&
              tsBytes[pStart + 1] == 0x00 &&
              tsBytes[pStart + 2] == 0x01) {
            final streamId = tsBytes[pStart + 3];
            if (streamId >= 0xC0 && streamId <= 0xDF) {
              audioPids.add(pid);
              activeAudioPids.add(pid);
              final pesHdrLen = tsBytes[pStart + 8];
              final esStart = pStart + 9 + pesHdrLen;
              if (esStart < pEnd) {
                out.add(tsBytes.sublist(esStart, pEnd));
              }
            } else {
              activeAudioPids.remove(pid);
            }
          }
        } else if (activeAudioPids.contains(pid) || audioPids.contains(pid)) {
          out.add(tsBytes.sublist(pStart, pEnd));
        }
      }
      offset += 188;
    }

    return out.toBytes();
  }

  Future<Uint8List?> _httpFetchBytes(
    HttpClient client,
    Uri uri,
    Map<String, String> headers, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    try {
      final req = await client.getUrl(uri).timeout(timeout);
      headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        try {
          await resp.drain<void>();
        } catch (_) {}
        return null;
      }
      final bb = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(timeout)) {
        bb.add(chunk);
      }
      return bb.toBytes();
    } catch (_) {
      return null;
    }
  }

  Future<String?> _downloadHlsAudioWithProgress(
    _OnlineStreamCandidate cand,
    File partFile,
    void Function(double progress) onProgress,
  ) async {
    HttpClient? client;
    IOSink? sink;
    try {
      final httpClient = HttpClient();
      client = httpClient;
      httpClient.connectionTimeout = const Duration(seconds: 10);
      var currentUri = Uri.parse(cand.url);
      final masterBytes = await _httpFetchBytes(httpClient, currentUri, cand.headers);
      if (masterBytes == null || masterBytes.length < 20) return null;
      var playlistText = utf8.decode(masterBytes, allowMalformed: true);
      if (!playlistText.contains('#EXTM3U')) return null;

      // Si es Master Playlist, elegir la mejor pista de solo-audio (o la variante mas ligera)
      if (playlistText.contains('#EXT-X-MEDIA') || playlistText.contains('#EXT-X-STREAM-INF')) {
        String? chosenAudioUri;
        String? fallbackStreamUri;
        int lowestBw = 999999999;

        final pLines = playlistText.split(RegExp(r'\r?\n'));
        for (int i = 0; i < pLines.length; i++) {
          final line = pLines[i].trim();
          if (line.startsWith('#EXT-X-MEDIA:') && line.contains('TYPE=AUDIO')) {
            final mUri = RegExp(r'URI="([^"]+)"').firstMatch(line);
            if (mUri != null) {
              final u = mUri.group(1)!;
              if (chosenAudioUri == null || line.contains('DEFAULT=YES')) {
                chosenAudioUri = u;
              }
            }
          } else if (line.startsWith('#EXT-X-STREAM-INF:')) {
            final bwMatch = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line);
            final bw = int.tryParse(bwMatch?.group(1) ?? '') ?? 500000;
            // Siguiente linea no vacia que no empiece con #
            for (int j = i + 1; j < pLines.length; j++) {
              final nextLine = pLines[j].trim();
              if (nextLine.isEmpty || nextLine.startsWith('#')) continue;
              if (bw < lowestBw) {
                lowestBw = bw;
                fallbackStreamUri = nextLine;
              }
              break;
            }
          }
        }

        final targetRel = chosenAudioUri ?? fallbackStreamUri;
        if (targetRel == null || targetRel.isEmpty) return null;
        currentUri = currentUri.resolve(targetRel);
        final mediaBytes = await _httpFetchBytes(httpClient, currentUri, cand.headers);
        if (mediaBytes == null || mediaBytes.length < 20) return null;
        playlistText = utf8.decode(mediaBytes, allowMalformed: true);
      }

      // Parsear Media Playlist (#EXT-X-MAP opcional + lista de segmentos)
      Uri? initMapUri;
      final segmentUris = <Uri>[];
      for (final rawLine in playlistText.split(RegExp(r'\r?\n'))) {
        final line = rawLine.trim();
        if (line.isEmpty) continue;
        if (line.startsWith('#EXT-X-MAP:')) {
          final mUri = RegExp(r'URI="([^"]+)"').firstMatch(line);
          if (mUri != null && mUri.group(1)!.isNotEmpty) {
            initMapUri = currentUri.resolve(mUri.group(1)!);
          }
        } else if (!line.startsWith('#')) {
          segmentUris.add(currentUri.resolve(line));
        }
      }

      if (segmentUris.isEmpty) return null;

      final outSink = partFile.openWrite();
      sink = outSink;
      int totalWritten = 0;
      String detectedExt = 'm4a';

      // Si hay segmento de inicializacion fMP4 (#EXT-X-MAP), descargarlo primero
      if (initMapUri != null) {
        final initData = await _httpFetchBytes(httpClient, initMapUri, cand.headers);
        if (initData == null || initData.isEmpty) {
          await outSink.close();
          sink = null;
          return null;
        }
        outSink.add(initData);
        totalWritten += initData.length;
        detectedExt = 'm4a';
      }

      // Descargar segmentos en lotes de 4 en paralelo para velocidad maxima
      const int batchSize = 4;
      bool checkedFormat = initMapUri != null;
      bool isMpegTs = false;

      for (int start = 0; start < segmentUris.length; start += batchSize) {
        final end = min(start + batchSize, segmentUris.length);
        final batch = segmentUris.sublist(start, end);

        final results = await Future.wait(batch.map((segUri) async {
          for (int attempt = 0; attempt < 3; attempt++) {
            final data = await _httpFetchBytes(httpClient, segUri, cand.headers);
            if (data != null && data.isNotEmpty) return data;
          }
          return null;
        }));

        for (final segBytes in results) {
          if (segBytes == null || segBytes.isEmpty) {
            await outSink.close();
            sink = null;
            return null;
          }
          if (!checkedFormat) {
            checkedFormat = true;
            if (segBytes.length >= 188 && segBytes[0] == 0x47) {
              isMpegTs = true;
              detectedExt = 'aac';
            } else if (segBytes.length >= 2 &&
                segBytes[0] == 0xFF &&
                (segBytes[1] & 0xF0) == 0xF0) {
              detectedExt = 'aac';
            } else {
              detectedExt = 'm4a';
            }
          }

          if (isMpegTs) {
            final aacData = _extractAudioFromMpegTs(segBytes);
            if (aacData.isNotEmpty) {
              outSink.add(aacData);
              totalWritten += aacData.length;
            }
          } else {
            outSink.add(segBytes);
            totalWritten += segBytes.length;
          }
        }

        onProgress((end / segmentUris.length).clamp(0.05, 0.96));
      }

      await outSink.flush();
      await outSink.close();
      sink = null;
      if (totalWritten < 4096) return null;
      return detectedExt;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      return null;
    } finally {
      client?.close(force: true);
    }
  }

  Future<bool> _downloadDirectSingleGet(
    _OnlineStreamCandidate cand,
    File partFile,
    void Function(double progress) onProgress, {
    int? estimatedBytes,
  }) async {
    HttpClient? client;
    IOSink? sink;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 12);
      final uri = Uri.parse(cand.url);
      final clenParam = int.tryParse(uri.queryParameters['clen'] ?? '');

      final req = await client.getUrl(uri).timeout(const Duration(seconds: 12));
      cand.headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 14));
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        try {
          await resp.drain<void>();
        } catch (_) {}
        return false;
      }

      final ct = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      if (ct.contains('html') || ct.contains('json') || ct.contains('xml') || ct.contains('javascript')) {
        try {
          await resp.drain<void>();
        } catch (_) {}
        return false;
      }

      final knownTotal = resp.contentLength > 0
          ? resp.contentLength
          : (clenParam != null && clenParam > 0 ? clenParam : estimatedBytes);

      final outSink = partFile.openWrite();
      sink = outSink;
      int received = 0;
      int lastEmitMs = 0;
      bool checkedHead = false;

      await for (final chunk in resp.timeout(const Duration(seconds: 22))) {
        if (!checkedHead && chunk.isNotEmpty) {
          checkedHead = true;
          if (chunk[0] == 0x3C || chunk[0] == 0x7B) {
            await outSink.close();
            sink = null;
            return false;
          }
        }
        outSink.add(chunk);
        received += chunk.length;
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastEmitMs > 180) {
          lastEmitMs = now;
          if (knownTotal != null && knownTotal > 0) {
            onProgress((received / knownTotal).clamp(0.03, 0.96));
          } else {
            // Progreso suave estimado si el servidor no informa tamaño
            onProgress((received / (4 * 1024 * 1024)).clamp(0.04, 0.90));
          }
        }
      }

      await outSink.flush();
      await outSink.close();
      sink = null;
      return received > 4096;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  Future<bool> _downloadUrlWithProgress(
    _OnlineStreamCandidate cand,
    File partFile,
    void Function(double progress) onProgress, {
    int? estimatedBytes,
  }) async {
    final uri = Uri.parse(cand.url);
    final clen = int.tryParse(uri.queryParameters['clen'] ?? '');
    final isGoogleVideo = uri.host.contains('googlevideo.com');

    // Para URLs directas de googlevideo.com con clen conocido, usar &range= en bloques de 1 MB
    // (evita por completo el limite de velocidad de YouTube y los errores de cabecera Range)
    if (isGoogleVideo && clen != null && clen > 4096) {
      HttpClient? client;
      IOSink? sink;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 10);
        const int chunkSize = 1024 * 1024; // 1 MB por bloque
        final outSink = partFile.openWrite();
        sink = outSink;
        int received = 0;
        int lastEmitMs = 0;
        bool checkedHead = false;
        int retries = 0;

        while (received < clen) {
          final endByte = min(received + chunkSize - 1, clen - 1);
          final rawChunkUrl = cand.url.contains('range=')
              ? cand.url
              : '${cand.url}${cand.url.contains('?') ? '&' : '?'}range=$received-$endByte';
          final chunkUri = Uri.parse(rawChunkUrl);

          try {
            final req = await client.getUrl(chunkUri).timeout(const Duration(seconds: 10));
            cand.headers.forEach((k, v) => req.headers.set(k, v));
            req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
            final resp = await req.close().timeout(const Duration(seconds: 12));
            if (resp.statusCode != 200 && resp.statusCode != 206) {
              try {
                await resp.drain<void>();
              } catch (_) {}
              throw Exception('HTTP ${resp.statusCode}');
            }
            final ct = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
            if (ct.contains('html') || ct.contains('json') || ct.contains('xml')) {
              try {
                await resp.drain<void>();
              } catch (_) {}
              throw Exception('Bad content-type');
            }

            final before = received;
            await for (final chunk in resp.timeout(const Duration(seconds: 18))) {
              if (!checkedHead && chunk.isNotEmpty) {
                checkedHead = true;
                if (chunk[0] == 0x3C || chunk[0] == 0x7B) {
                  throw Exception('HTML/JSON payload');
                }
              }
              outSink.add(chunk);
              received += chunk.length;
              final now = DateTime.now().millisecondsSinceEpoch;
              if (now - lastEmitMs > 160) {
                lastEmitMs = now;
                onProgress((received / clen).clamp(0.03, 0.96));
              }
            }
            if (received == before) {
              throw Exception('Empty chunk');
            }
            retries = 0;
          } catch (_) {
            retries++;
            if (retries > 2) {
              await outSink.close();
              sink = null;
              // Si fallo el modo por bloques, limpiar e intentar GET directo completo abajo
              try {
                if (await partFile.exists()) await partFile.delete();
              } catch (_) {}
              break;
            }
          }
        }

        if (sink != null && received >= (clen * 0.95).round()) {
          await outSink.flush();
          await outSink.close();
          sink = null;
          onProgress(0.97);
          return true;
        }
        try {
          await sink?.close();
        } catch (_) {}
        sink = null;
      } catch (_) {
        try {
          await sink?.close();
        } catch (_) {}
      } finally {
        client?.close(force: true);
      }
      try {
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
    }

    // Respaldo / metodo estandar: GET directo completo
    return _downloadDirectSingleGet(
      cand,
      partFile,
      onProgress,
      estimatedBytes: estimatedBytes,
    );
  }

  Future<void> _downloadOnlineTrack(MediaTrack track) async {
    if (!track.isOnline) return;
    final vid = track.onlineVideoId;
    if (vid == null || vid.isEmpty) return;

    if (_downloadingProgress.containsKey(track.path)) {
      _cancelActiveDownload(track.path);
      return;
    }
    if (_isOnlineTrackDownloaded(track)) {
      _showSnack('Esta canción ya está descargada en Música.');
      return;
    }

    // Darle el 100% del internet a la descarga del usuario
    _cancelBackgroundPrecache();

    final ts = DateTime.now().millisecondsSinceEpoch;
    final dlId = 'dl_${vid}_$ts';
    _dlIdToTrackPath[dlId] = track.path;
    _cancelledDownloads.remove(dlId);
    _setDownloadState(
      track.path,
      _DownloadJobState(downloadId: dlId, progress: -1.0, stage: 'Preparando...'),
    );
    _showSnack('Descargando "${track.title}"...');

    final workBase = '${_cacheDir.isNotEmpty ? _cacheDir : _docsDir}/dl_work_${vid}_$ts';
    File? workFile;
    final diagLog = <String>[];

    bool isCancelled() => _cancelledDownloads.contains(dlId);

    void setIndeterminateStage(String stage) {
      if (!mounted || isCancelled()) return;
      _setDownloadState(
        track.path,
        _DownloadJobState(
          downloadId: dlId,
          progress: -1.0,
          receivedBytes: 0,
          totalBytes: 0,
          speedBps: 0,
          stage: stage,
        ),
      );
    }

    try {
      final artistClean = track.artist.trim();
      final titleClean = track.title.trim();
      final baseName = (artistClean.isNotEmpty &&
              !titleClean.toLowerCase().contains(artistClean.toLowerCase()))
          ? _sanitizeFileName('$artistClean - $titleClean')
          : _sanitizeFileName(titleClean);

      final estBytes = (track.durationMs != null && track.durationMs! > 5000)
          ? ((track.durationMs! ~/ 1000) * 16500)
          : null;

      String ext = 'm4a';
      String? copiedFromCache = _findCachedOnlineAudioFile(vid);
      bool ok = false;

      if (copiedFromCache != null) {
        final cExt = fileExtension(copiedFromCache).replaceFirst('.', '');
        if (cExt.isNotEmpty) ext = cExt;
        workFile = File('$workBase.$ext');
        await File(copiedFromCache).copy(workFile.path);
        ok = await workFile.exists() && await workFile.length() > 4096;
        if (ok) {
          _setDownloadState(
            track.path,
            _DownloadJobState(downloadId: dlId, progress: 0.94, stage: 'Guardando...'),
          );
        }
      }

      Future<bool> runDirectClean(_OnlineStreamCandidate cand) async {
        if (isCancelled()) return false;
        setIndeterminateStage('Conectando...');
        ext = cand.sourceLabel.contains('mp3')
            ? 'mp3'
            : (cand.sourceLabel.contains('webm') ? 'webm' : 'm4a');
        final pf = File('$workBase.$ext');
        workFile = pf;

        if (Platform.isAndroid) {
          final uri = Uri.tryParse(cand.url);
          final clen = cand.contentLength ?? int.tryParse(uri?.queryParameters['clen'] ?? '');
          final res = await SystemVolumeBridge.downloadDirectNative(
            id: dlId,
            url: cand.url,
            headers: cand.headers,
            destPath: pf.path,
            contentLength: clen,
            isGoogleVideo: (uri?.host ?? '').contains('googlevideo.com'),
            stage: 'Descargando',
          );
          if (isCancelled()) return false;
          if (res['ok'] == true && await pf.exists() && await pf.length() > 4096) {
            return true;
          }
          diagLog.add('${cand.sourceLabel}:${res['error'] ?? 'fail'}');
        } else {
          final got = await _downloadUrlWithProgress(
            cand,
            pf,
            (p) {
              if (mounted && !isCancelled()) {
                _setDownloadState(
                  track.path,
                  _DownloadJobState(downloadId: dlId, progress: p, stage: 'Descargando'),
                );
              }
            },
            estimatedBytes: estBytes,
          );
          if (got && await pf.exists() && await pf.length() > 4096) return true;
        }

        try {
          if (await pf.exists()) await pf.delete();
        } catch (_) {}
        return false;
      }

      Future<bool> runHls(_OnlineStreamCandidate cand) async {
        if (isCancelled()) return false;
        setIndeterminateStage('Conectando audio...');
        final pf = File('$workBase.hls_tmp');
        workFile = pf;
        if (Platform.isAndroid) {
          final res = await SystemVolumeBridge.downloadHlsNative(
            id: dlId,
            url: cand.url,
            headers: cand.headers,
            destPath: pf.path,
          );
          if (isCancelled()) return false;
          if (res['ok'] == true && await pf.exists() && await pf.length() > 4096) {
            ext = res['ext']?.toString() ?? 'm4a';
            return true;
          }
          diagLog.add('HLS:${res['error'] ?? 'fail'}');
        } else {
          final hlsExt = await _downloadHlsAudioWithProgress(cand, pf, (p) {
            if (mounted && !isCancelled()) {
              _setDownloadState(
                track.path,
                _DownloadJobState(downloadId: dlId, progress: p, stage: 'Descargando'),
              );
            }
          });
          if (hlsExt != null && await pf.exists() && await pf.length() > 4096) {
            ext = hlsExt;
            return true;
          }
        }
        try {
          if (await pf.exists()) await pf.delete();
        } catch (_) {}
        return false;
      }

      Future<bool> runExplodeChunkedStream(yt.StreamInfo chosenInfo) async {
        if (isCancelled()) return false;
        setIndeterminateStage('Respaldo rápido...');
        final container = chosenInfo.container.name.toLowerCase();
        ext = container == 'mp4' ? 'm4a' : (container == 'webm' ? 'webm' : 'mp4');
        final pf = File('$workBase.$ext');
        workFile = pf;
        IOSink? sink;
        try {
          final outSink = pf.openWrite();
          sink = outSink;
          final total = chosenInfo.size.totalBytes;
          int received = 0;
          int lastEmitMs = 0;
          final startedMs = DateTime.now().millisecondsSinceEpoch;
          int winStartMs = startedMs;
          int winBytes = 0;

          final stream = _ytClient.videos.streamsClient.get(chosenInfo);
          await for (final chunk in stream.timeout(const Duration(seconds: 10))) {
            if (isCancelled()) throw Exception('Cancelada');
            outSink.add(chunk);
            received += chunk.length;
            winBytes += chunk.length;
            final now = DateTime.now().millisecondsSinceEpoch;
            if (now - startedMs > 55000) throw Exception('Tiempo límite');
            if (now - lastEmitMs > 180 && mounted) {
              lastEmitMs = now;
              final elapsedSec = max(0.3, (now - startedMs) / 1000.0);
              final spd = (received / elapsedSec).round();
              final p = total > 0
                  ? (received / total).clamp(0.02, 0.96)
                  : (received / (3.8 * 1024 * 1024)).clamp(0.02, 0.90);
              _setDownloadState(
                track.path,
                _DownloadJobState(
                  downloadId: dlId,
                  progress: p,
                  receivedBytes: received,
                  totalBytes: total,
                  speedBps: spd,
                  stage: 'Descargando',
                ),
              );
            }
            if (now - winStartMs >= 8000) {
              if (winBytes < 12288) throw Exception('Frenado');
              winStartMs = now;
              winBytes = 0;
            }
          }
          await outSink.flush();
          await outSink.close();
          sink = null;
          if (received > 4096 && (total <= 0 || received >= (total * 0.95).round())) {
            return true;
          }
          diagLog.add('ytStream:incompleto');
        } catch (e) {
          if (!isCancelled()) {
            final msg = e.toString().replaceAll('Exception: ', '').split('\n').first;
            diagLog.add('ytStream:${msg.length > 22 ? msg.substring(0, 22) : msg}');
          }
          try {
            await sink?.close();
          } catch (_) {}
        }
        try {
          if (await pf.exists()) await pf.delete();
        } catch (_) {}
        return false;
      }

      if (!ok && !isCancelled()) {
        final triedUrls = <String>{};
        final nowMsCheck = DateTime.now().millisecondsSinceEpoch;

        // 0) Reutilizar DE UNA VEZ las rutas que ya estan en cache (por ejemplo, la que ya esta reproduciendo la cancion!)
        final warmPool = <_OnlineStreamCandidate>[];
        void addIfValid(String key) {
          final list = _streamCandidatesCache[key];
          final exp = _streamUrlExpMs[key] ?? 0;
          if (list != null && list.isNotEmpty && nowMsCheck < exp) {
            for (final c in list) {
              if (!warmPool.any((x) => x.url == c.url)) {
                warmPool.add(c);
              }
            }
          }
        }
        addIfValid('${vid}_dl');
        addIfValid(vid);

        // Si ya tenemos ruta directa o HLS de cuando sono la cancion, arrancar al instante (0ms de espera)
        if (warmPool.isNotEmpty) {
          // Primero probar hasta 1 ruta directa buena (evitando ANDROID_VR que suele cortar al minuto 1)
          final warmDirect = warmPool
              .where((c) => !c.isHls && !c.sourceLabel.startsWith('ANDROID_VR'))
              .toList();
          for (final cand in warmDirect.take(1)) {
            triedUrls.add(cand.url);
            if (await runDirectClean(cand)) {
              ok = true;
              break;
            }
            if (isCancelled()) return;
          }

          // Enseguida probar HLS cacheado (ya comprobado en reproduccion, nunca tiene tope de 1 min y se remuxa a .m4a con duracion real)
          if (!ok && !isCancelled()) {
            final warmHls = warmPool.where((c) => c.isHls).toList();
            for (final cand in warmHls.take(2)) {
              triedUrls.add(cand.url);
              if (await runHls(cand)) {
                ok = true;
                break;
              }
              if (isCancelled()) return;
            }
          }
        }

        // 1) Si no habia cache (o fallo), buscar rutas frescas con sondeo doble inicio+cola
        if (!ok && !isCancelled()) {
          setIndeterminateStage('Buscando servidor...');
          final fastCands = await _resolveFastStreamForPlay(
            track,
            forDownload: true,
            forceFresh: warmPool.isNotEmpty,
          );
          if (isCancelled()) return;

          // Tambien recoger cualquier HLS/ruta extra que haya entrado a la cache principal durante la carrera
          final freshPool = <_OnlineStreamCandidate>[...fastCands];
          for (final c in (_streamCandidatesCache[vid] ?? const <_OnlineStreamCandidate>[])) {
            if (!freshPool.any((x) => x.url == c.url)) {
              freshPool.add(c);
            }
          }

          final freshDirect = freshPool
              .where((c) => !c.isHls && !triedUrls.contains(c.url))
              .toList();
          final freshHls = freshPool
              .where((c) => c.isHls && !triedUrls.contains(c.url))
              .toList();

          // A) Descarga directa nativa (corte rapido en 6s si no entra el primer byte)
          for (final cand in freshDirect.take(1)) {
            triedUrls.add(cand.url);
            if (await runDirectClean(cand)) {
              ok = true;
              break;
            }
            if (isCancelled()) return;
          }

          // B) HLS nativo paralelo + remux .m4a con duracion exacta
          if (!ok && !isCancelled() && freshHls.isNotEmpty) {
            for (final cand in freshHls.take(2)) {
              triedUrls.add(cand.url);
              if (await runHls(cand)) {
                ok = true;
                break;
              }
              if (isCancelled()) return;
            }
          }
        }

        // C) Respaldo completo verificado (TV PS4 + HLS iOS/VISIONOS + espejos Cobalt/Piped/Invidious proxy)
        if (!ok && !isCancelled()) {
          setIndeterminateStage('Probando servidor...');
          final fullCands = await _resolveOnlineCandidates(
            track,
            forceFresh: true,
            skipExplodeFallback: true,
            forDownload: true,
          ).timeout(const Duration(seconds: 9), onTimeout: () => <_OnlineStreamCandidate>[]);
          if (isCancelled()) return;

          for (final cand in fullCands.where((c) => c.isHls && !triedUrls.contains(c.url)).take(2)) {
            triedUrls.add(cand.url);
            if (await runHls(cand)) {
              ok = true;
              break;
            }
            if (isCancelled()) return;
          }

          if (!ok && !isCancelled()) {
            for (final cand in fullCands.where((c) => !c.isHls && !triedUrls.contains(c.url)).take(2)) {
              triedUrls.add(cand.url);
              if (await runDirectClean(cand)) {
                ok = true;
                break;
              }
              if (isCancelled()) return;
            }
          }
        }

        // D) Ultimo recurso: motor de bloques de youtube_explode_dart (max 1 intento con tope de 10s sin datos)
        if (!ok && !isCancelled()) {
          var expInfos = _explodeInfoCache[vid] ?? <yt.StreamInfo>[];
          if (expInfos.isEmpty) {
            setIndeterminateStage('Respaldo final...');
            expInfos = await _fetchExplodeAudioInfos(
              vid,
              maxAttempts: 1,
              timeout: const Duration(seconds: 8),
            );
          }
          if (isCancelled()) return;

          for (final info in expInfos.take(1)) {
            if (await runExplodeChunkedStream(info)) {
              ok = true;
              break;
            }
            if (isCancelled()) return;
          }
        }
      }

      if (isCancelled()) {
        final wf = workFile;
        if (wf != null && await wf.exists()) {
          try { await wf.delete(); } catch (_) {}
        }
        return;
      }

      final readyWorkFile = workFile;
      if (!ok || readyWorkFile == null || !await readyWorkFile.exists() || await readyWorkFile.length() <= 4096) {
        final detail = diagLog.isNotEmpty
            ? diagLog.take(3).join(' · ')
            : (_lastOnlineDetail ?? 'Sin servidor disponible');
        throw Exception(detail);
      }

      _setDownloadState(
        track.path,
        _DownloadJobState(downloadId: dlId, progress: 0.97, stage: 'Guardando...'),
      );

      // Descargar portada permanente e incrustar portada + artista + titulo dentro del archivo .m4a (si no es fMP4)
      final savedCover = await _savePermanentCoverForOnline(track, vid);
      final srcPathForTag = readyWorkFile.path;
      if (ext.toLowerCase() == 'm4a' || ext.toLowerCase() == 'mp4') {
        try {
          await Isolate.run(
            () => Mp4TagEmbedder.embedTags(
              filePath: srcPathForTag,
              title: titleClean,
              artist: artistClean,
              coverPath: savedCover,
            ),
          ).timeout(const Duration(seconds: 12), onTimeout: () => false);
        } catch (_) {}
      }

      // Publicar en Music/relaxPlayer real del telefono usando MediaStore nativo (Android 10-15) o escritura directa
      final fileName = '$baseName.$ext';
      final lowerExt = ext.toLowerCase();
      final mime = lowerExt == 'mp3'
          ? 'audio/mpeg'
          : (lowerExt == 'aac'
              ? 'audio/aac'
              : (lowerExt == 'webm' ? 'audio/webm' : 'audio/mp4'));

      final nativePath = await SystemVolumeBridge.saveAudioToMusic(
        srcPath: srcPathForTag,
        fileName: fileName,
        mime: mime,
        title: titleClean,
        artist: artistClean.isNotEmpty ? artistClean : 'relaxPlayer',
      );

      final String savedFinalPath;
      if (nativePath != null && nativePath.isNotEmpty && File(nativePath).existsSync()) {
        savedFinalPath = nativePath;
      } else {
        final dir = await _resolveDownloadDirectory();
        final fallbackPath = '${dir.path}/$fileName';
        final destFile = File(fallbackPath);
        if (await destFile.exists()) {
          await destFile.delete();
        }
        await File(srcPathForTag).copy(fallbackPath);
        savedFinalPath = fallbackPath;
      }

      // Limpiar archivo temporal de trabajo
      try {
        final wf = File(srcPathForTag);
        if (await wf.exists()) await wf.delete();
      } catch (_) {}
      workFile = null;

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final folderName = parentFolderName(savedFinalPath);

      final localTrack = MediaTrack(
        path: savedFinalPath,
        title: titleClean,
        artist: artistClean.isNotEmpty ? artistClean : folderName,
        folder: folderName,
        ext: ext.toUpperCase(),
        isVideo: false,
        modifiedMs: nowMs,
        coverPath: savedCover,
        metadataLoaded: true,
        isOnline: false,
        durationMs: track.durationMs,
      );

      _dlIdToTrackPath.remove(dlId);
      _setDownloadState(track.path, null);
      if (mounted) {
        setState(() {
          _downloadedOnlineIds[vid] = savedFinalPath;
          _trackOverrides[savedFinalPath] = {
            'title': localTrack.title,
            'artist': localTrack.artist,
            'coverPath': savedCover ?? '',
          };
          if (_customLyrics.containsKey(track.path)) {
            _customLyrics[savedFinalPath] = _customLyrics[track.path]!;
          }
          _allTracks.removeWhere((t) => t.path == savedFinalPath);
          _allTracks.insert(0, localTrack);
        });
      }

      await _savePrefs();
      unawaited(_saveCachedLibrary(_allTracks));
      _showSnack('Descargada en $folderName: ${localTrack.title}');
    } catch (e) {
      try {
        final wf = workFile;
        if (wf != null && await wf.exists()) {
          await wf.delete();
        }
      } catch (_) {}
      _dlIdToTrackPath.remove(dlId);
      _setDownloadState(track.path, null);
      if (mounted && !isCancelled()) {
        final msg = e.toString().replaceAll('Exception: ', '').replaceAll(RegExp(r'\s+'), ' ').trim();
        final brief = msg.length > 68 ? msg.substring(0, 68) : msg;
        _showSnack('No se pudo descargar ($brief)');
      }
    }
  }


  MediaTrack _asOnlineVideoTrack(MediaTrack t) {
    return MediaTrack(
      path: t.path,
      title: t.title,
      artist: t.artist,
      folder: t.folder,
      ext: 'VIDEO',
      isVideo: true,
      modifiedMs: t.modifiedMs,
      coverPath: t.coverPath,
      metadataLoaded: true,
      isOnline: true,
      onlineVideoId: t.onlineVideoId,
      remoteArtUrl: t.remoteArtUrl,
      durationMs: t.durationMs,
    );
  }

  bool _isOnlineVideoDownloaded(MediaTrack track) {
    final vid = track.onlineVideoId;
    if (vid == null || vid.isEmpty) return false;
    final p = _downloadedOnlineVideoIds[vid];
    return p != null && File(p).existsSync();
  }

  Future<Directory> _resolveVideoDownloadDirectory() async {
    Future<Directory?> tryWritable(String dirPath) async {
      if (dirPath.isEmpty) return null;
      try {
        final d = Directory(dirPath);
        if (!await d.exists()) {
          await d.create(recursive: true);
        }
        final probe = File('${d.path}/.rw_vprobe_${DateTime.now().millisecondsSinceEpoch}');
        await probe.writeAsString('ok');
        await probe.delete();
        return d;
      } catch (_) {
        return null;
      }
    }

    if (Platform.isAndroid) {
      final d1 = await tryWritable('/storage/emulated/0/Movies/relaxPlayer');
      if (d1 != null) return d1;
      final d2 = await tryWritable('/storage/emulated/0/Download/relaxPlayer');
      if (d2 != null) return d2;
      if (_extVideosDir.isNotEmpty) {
        final d3 = await tryWritable(_extVideosDir);
        if (d3 != null) return d3;
      }
    }

    final fallback = Directory('$_docsDir/videos');
    if (!await fallback.exists()) {
      await fallback.create(recursive: true);
    }
    return fallback;
  }

  Future<List<_OnlineStreamCandidate>> _resolveOnlineVideoCandidates(
    MediaTrack track, {
    bool forceFresh = false,
  }) async {
    final vid = track.onlineVideoId;
    if (vid == null || vid.isEmpty) return [];
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!forceFresh) {
      final cached = _videoCandidatesCache[vid];
      final exp = _videoUrlExpMs[vid] ?? 0;
      if (cached != null && cached.isNotEmpty && now < exp) {
        return cached;
      }
    }

    final vd = _ytVisitorData ??
        await _ensureVisitorData().timeout(
          const Duration(milliseconds: 1400),
          onTimeout: () => null,
        );

    final results = await Future.wait([
      _fetchInnertubeStreams(
        videoId: vid,
        clientName: 'IOS',
        clientVersion: '20.10.4',
        clientIdHeader: '5',
        userAgent: 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X)',
        extraClientFields: const {
          'deviceMake': 'Apple',
          'deviceModel': 'iPhone16,2',
          'osName': 'iPhone',
          'osVersion': '18.3.2.22D82',
        },
        visitorData: vd,
        timeout: const Duration(milliseconds: 4500),
      ),
      _fetchInnertubeStreams(
        videoId: vid,
        clientName: 'VISIONOS',
        clientVersion: '0.1',
        clientIdHeader: '101',
        userAgent:
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15',
        extraClientFields: const {
          'deviceMake': 'Apple',
          'deviceModel': 'RealityDevice14,1',
          'osName': 'visionOS',
          'osVersion': '1.3.21O771',
        },
        visitorData: vd,
        timeout: const Duration(milliseconds: 4500),
      ),
      _fetchInnertubeStreams(
        videoId: vid,
        clientName: 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
        clientVersion: '2.0',
        clientIdHeader: '85',
        userAgent:
            'Mozilla/5.0 (PlayStation; PlayStation 4/12.02) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.4 Safari/605.1.15',
        extraClientFields: const {},
        extraContext: const {
          'thirdParty': {'embedUrl': 'https://www.youtube.com/'},
        },
        visitorData: vd,
        timeout: const Duration(milliseconds: 4500),
      ),
    ]);

    final hlsList = <_OnlineStreamCandidate>[];
    final muxedList = <_OnlineStreamCandidate>[];
    for (final list in results) {
      for (final c in list) {
        if (c.isHls) {
          if (!hlsList.any((x) => x.url == c.url)) hlsList.add(c);
        } else if (c.sourceLabel.contains('muxed')) {
          if (!muxedList.any((x) => x.url == c.url)) muxedList.add(c);
        }
      }
    }

    // Priorizar HLS (H.264 720p + audio via proxy local /vhls/ y remux a .mp4 con duracion real)
    final probeTargets = <_OnlineStreamCandidate>[
      ...hlsList.take(2),
      ...muxedList.take(2),
    ];

    if (probeTargets.isNotEmpty) {
      final checks = await Future.wait(
        probeTargets.map((c) => _probeStreamCandidate(c, checkTail: false)),
      );
      final verified = <_OnlineStreamCandidate>[];
      for (int i = 0; i < probeTargets.length; i++) {
        if (checks[i]) verified.add(probeTargets[i]);
      }
      if (verified.isNotEmpty) {
        _videoCandidatesCache[vid] = verified;
        _videoUrlExpMs[vid] = now + (45 * 60 * 1000);
        return verified;
      }
    }

    // Respaldo con streams muxed de youtube_explode_dart
    try {
      final manifest = await _ytClient.videos.streamsClient
          .getManifest(vid)
          .timeout(const Duration(seconds: 7));
      final muxed = manifest.muxed.toList()
        ..sort((a, b) => b.bitrate.compareTo(a.bitrate));
      final expCands = muxed
          .take(2)
          .map((s) => _OnlineStreamCandidate(
                url: s.url.toString(),
                headers: const {},
                sourceLabel: 'explode-muxed',
                contentLength: s.size.totalBytes > 0 ? s.size.totalBytes : null,
                itag: s.tag.toString(),
              ))
          .toList();
      final verified = await _probeWorkingList(expCands, checkTail: false);
      if (verified.isNotEmpty) {
        _videoCandidatesCache[vid] = verified;
        _videoUrlExpMs[vid] = now + (45 * 60 * 1000);
        return verified;
      }
    } catch (_) {}

    return [];
  }

  Future<void> _showOnlineDownloadOptionsSheet(MediaTrack track) async {
    if (!track.isOnline) return;
    if (_downloadingProgress.containsKey(track.path)) {
      _cancelActiveDownload(track.path);
      return;
    }

    final audioDone = _isOnlineTrackDownloaded(track);
    final videoDone = _isOnlineVideoDownloaded(track);
    final acc = _accent;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => ClipRRect(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 22),
            decoration: BoxDecoration(
              color: withA(_surface, widget.darkMode ? 0.93 : 0.96),
              borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
              border: Border(
                top: BorderSide(color: withA(Colors.white, widget.darkMode ? 0.20 : 0.85)),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: withA(_text, 0.25),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Text(
                  '¿Cómo quieres descargarlo?',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: _text),
                ),
                const SizedBox(height: 4),
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: _subtext),
                ),
                const SizedBox(height: 14),
                Material(
                  color: _surfaceAlt,
                  borderRadius: BorderRadius.circular(16),
                  child: ListTile(
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    leading: Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: withA(acc, 0.18),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        audioDone ? Icons.download_done_rounded : Icons.music_note_rounded,
                        color: acc,
                      ),
                    ),
                    title: Text(
                      audioDone ? 'Audio ya descargado' : 'Descargar solo audio',
                      style: TextStyle(color: _text, fontWeight: FontWeight.w600, fontSize: 14),
                    ),
                    subtitle: Text(
                      'Se guarda en Música (.m4a con portada)',
                      style: TextStyle(color: _subtext, fontSize: 11.5),
                    ),
                    trailing: Icon(Icons.chevron_right_rounded, color: _subtext),
                    onTap: () {
                      Navigator.pop(ctx);
                      _downloadOnlineTrack(track);
                    },
                  ),
                ),
                const SizedBox(height: 10),
                Material(
                  color: _surfaceAlt,
                  borderRadius: BorderRadius.circular(16),
                  child: ListTile(
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    leading: Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: withA(acc, 0.18),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        videoDone ? Icons.download_done_rounded : Icons.videocam_rounded,
                        color: acc,
                      ),
                    ),
                    title: Text(
                      videoDone ? 'Video ya descargado' : 'Descargar video',
                      style: TextStyle(color: _text, fontWeight: FontWeight.w600, fontSize: 14),
                    ),
                    subtitle: Text(
                      'Se guarda en la sección Videos (.mp4 con audio)',
                      style: TextStyle(color: _subtext, fontSize: 11.5),
                    ),
                    trailing: Icon(Icons.chevron_right_rounded, color: _subtext),
                    onTap: () {
                      Navigator.pop(ctx);
                      _downloadOnlineVideoTrack(track);
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _downloadOnlineVideoTrack(MediaTrack track) async {
    if (!track.isOnline) return;
    final vid = track.onlineVideoId;
    if (vid == null || vid.isEmpty) return;

    if (_downloadingProgress.containsKey(track.path)) {
      _cancelActiveDownload(track.path);
      return;
    }
    if (_isOnlineVideoDownloaded(track)) {
      _showSnack('Este video ya está descargado en Videos.');
      return;
    }

    _cancelBackgroundPrecache();

    final ts = DateTime.now().millisecondsSinceEpoch;
    final dlId = 'dlv_${vid}_$ts';
    _dlIdToTrackPath[dlId] = track.path;
    _cancelledDownloads.remove(dlId);
    _setDownloadState(
      track.path,
      _DownloadJobState(downloadId: dlId, progress: -1.0, stage: 'Preparando video...'),
    );
    _showSnack('Descargando video "${track.title}"...');

    final workBase = '${_cacheDir.isNotEmpty ? _cacheDir : _docsDir}/dl_vid_${vid}_$ts';
    File? workFile;
    final diagLog = <String>[];

    bool isCancelled() => _cancelledDownloads.contains(dlId);

    void setStage(String stage) {
      if (!mounted || isCancelled()) return;
      _setDownloadState(
        track.path,
        _DownloadJobState(downloadId: dlId, progress: -1.0, stage: stage),
      );
    }

    try {
      final artistClean = track.artist.trim();
      final titleClean = track.title.trim();
      final baseName = _sanitizeFileName(titleClean);

      setStage('Buscando video...');
      final videoCands = await _resolveOnlineVideoCandidates(track);
      if (isCancelled()) return;

      final hlsCands = videoCands.where((c) => c.isHls).toList();
      final muxedCands = videoCands.where((c) => !c.isHls).toList();
      bool ok = false;

      // 1) HLS Video + Audio nativo directo a .mp4 estándar con duración real
      if (Platform.isAndroid && hlsCands.isNotEmpty) {
        for (final cand in hlsCands.take(2)) {
          if (isCancelled()) return;
          setStage('Conectando video...');
          final pf = File('$workBase.mp4');
          workFile = pf;
          final res = await SystemVolumeBridge.downloadHlsVideoNative(
            id: dlId,
            url: cand.url,
            headers: cand.headers,
            destPath: pf.path,
          );
          if (isCancelled()) return;
          if (res['ok'] == true && await pf.exists() && await pf.length() > 16384) {
            ok = true;
            break;
          }
          diagLog.add('VHLS:${res['error'] ?? 'fail'}');
          try {
            if (await pf.exists()) await pf.delete();
          } catch (_) {}
        }
      }

      // 2) Respaldo directo con stream muxed .mp4
      if (!ok && !isCancelled() && muxedCands.isNotEmpty) {
        for (final cand in muxedCands.take(2)) {
          if (isCancelled()) return;
          setStage('Probando video...');
          final pf = File('$workBase.mp4');
          workFile = pf;
          if (Platform.isAndroid) {
            final uri = Uri.tryParse(cand.url);
            final clen = cand.contentLength ?? int.tryParse(uri?.queryParameters['clen'] ?? '');
            final res = await SystemVolumeBridge.downloadDirectNative(
              id: dlId,
              url: cand.url,
              headers: cand.headers,
              destPath: pf.path,
              contentLength: clen,
              isGoogleVideo: (uri?.host ?? '').contains('googlevideo.com'),
              stage: 'Descargando video',
            );
            if (isCancelled()) return;
            if (res['ok'] == true && await pf.exists() && await pf.length() > 16384) {
              ok = true;
              break;
            }
            diagLog.add('VMUX:${res['error'] ?? 'fail'}');
          }
          try {
            if (await pf.exists()) await pf.delete();
          } catch (_) {}
        }
      }

      if (isCancelled()) {
        final wf = workFile;
        if (wf != null && await wf.exists()) {
          try { await wf.delete(); } catch (_) {}
        }
        return;
      }

      final readyWorkFile = workFile;
      if (!ok || readyWorkFile == null || !await readyWorkFile.exists() || await readyWorkFile.length() <= 16384) {
        final detail = diagLog.isNotEmpty ? diagLog.take(2).join(' · ') : 'No se encontró video descargable';
        throw Exception(detail);
      }

      _setDownloadState(
        track.path,
        _DownloadJobState(downloadId: dlId, progress: 0.97, stage: 'Guardando video...'),
      );

      final fileName = '$baseName.mp4';
      final nativePath = await SystemVolumeBridge.saveVideoToMovies(
        srcPath: readyWorkFile.path,
        fileName: fileName,
        mime: 'video/mp4',
        title: titleClean,
      );

      final String savedFinalPath;
      if (nativePath != null && nativePath.isNotEmpty && File(nativePath).existsSync()) {
        savedFinalPath = nativePath;
      } else {
        final dir = await _resolveVideoDownloadDirectory();
        final fallbackPath = '${dir.path}/$fileName';
        final destFile = File(fallbackPath);
        if (await destFile.exists()) {
          await destFile.delete();
        }
        await readyWorkFile.copy(fallbackPath);
        savedFinalPath = fallbackPath;
      }

      try {
        if (await readyWorkFile.exists()) await readyWorkFile.delete();
      } catch (_) {}
      workFile = null;

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final folderName = parentFolderName(savedFinalPath);

      final localVideo = MediaTrack(
        path: savedFinalPath,
        title: titleClean,
        artist: artistClean.isNotEmpty ? artistClean : folderName,
        folder: folderName,
        ext: 'MP4',
        isVideo: true,
        modifiedMs: nowMs,
        metadataLoaded: true,
        isOnline: false,
        durationMs: track.durationMs,
      );

      _dlIdToTrackPath.remove(dlId);
      _setDownloadState(track.path, null);
      if (mounted) {
        setState(() {
          _downloadedOnlineVideoIds[vid] = savedFinalPath;
          _allTracks.removeWhere((t) => t.path == savedFinalPath);
          _allTracks.insert(0, localVideo);
        });
      }

      await _savePrefs();
      unawaited(_saveCachedLibrary(_allTracks));
      _showSnack('Video guardado en Videos ($folderName): ${localVideo.title}');
    } catch (e) {
      try {
        final wf = workFile;
        if (wf != null && await wf.exists()) {
          await wf.delete();
        }
      } catch (_) {}
      _dlIdToTrackPath.remove(dlId);
      _setDownloadState(track.path, null);
      if (mounted && !isCancelled()) {
        final msg = e.toString().replaceAll('Exception: ', '').replaceAll(RegExp(r'\s+'), ' ').trim();
        final brief = msg.length > 68 ? msg.substring(0, 68) : msg;
        _showSnack('No se pudo descargar el video ($brief)');
      }
    }
  }

  // --- Eliminar archivos reales del dispositivo ---

  Future<void> _confirmDeleteTrack(MediaTrack track) async {
    if (track.isOnline) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: _surface,
        title: Text('Eliminar archivo', style: TextStyle(color: _text, fontWeight: FontWeight.w700, fontSize: 17)),
        content: Text(
          '¿Seguro que quieres borrar "${track.title}" de tu teléfono? Se eliminará del almacenamiento y no se puede deshacer.',
          style: TextStyle(color: _subtext, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('Cancelar', style: TextStyle(color: _subtext)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFE53935)),
            onPressed: () {
              Navigator.pop(ctx);
              _deleteLocalTrackFile(track);
            },
            child: const Text('Eliminar', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteLocalTrackFile(MediaTrack track) async {
    if (track.isOnline) return;
    final wasCurrent = _currentTrack?.path == track.path;

    // Soltar el archivo primero si estaba reproduciendose
    if (wasCurrent) {
      if (track.isVideo) {
        await _disposeVideo();
      } else {
        await _audioHandler.stop();
      }
      if (mounted) {
        setState(() {
          _isPlaying = false;
          _currentTrack = null;
        });
        _setDynamicAccent(null);
        _syncVinylAnimation();
        if (_sheetController.value > 0.01) {
          _closePlayerSheet();
        }
      }
    }

    final file = File(track.path);
    bool deleted = false;
    if (await file.exists()) {
      try {
        await file.delete();
        deleted = true;
      } catch (_) {
        // En Android 11+ borrar archivos creados por otras apps requiere MANAGE_EXTERNAL_STORAGE
        if (Platform.isAndroid) {
          try {
            final st = await Permission.manageExternalStorage.status;
            if (!st.isGranted) {
              await Permission.manageExternalStorage.request();
            }
            if (await file.exists()) {
              await file.delete();
              deleted = true;
            }
          } catch (_) {}
        }
      }
    } else {
      deleted = true;
    }

    if (!deleted) {
      _showSnack('No se pudo borrar. Activa "Acceso a todos los archivos" para relaxPlayer.');
      return;
    }

    if (!mounted) return;
    setState(() {
      _allTracks.removeWhere((t) => t.path == track.path);
      _activeAudioQueue.removeWhere((t) => t.path == track.path);
      _activeVideoQueue.removeWhere((t) => t.path == track.path);
      _favorites.remove(track.path);
      _privatePaths.remove(track.path);
      _trackOverrides.remove(track.path);
      _customLyrics.remove(track.path);
      _trackPlayCounts.remove(track.path);
      for (final list in _playlists.values) {
        list.remove(track.path);
      }
      _downloadedOnlineIds.removeWhere((_, p) => p == track.path);
      _downloadedOnlineVideoIds.removeWhere((_, p) => p == track.path);
    });

    await _savePrefs();
    unawaited(_saveCachedLibrary(_allTracks));
    _showSnack('Eliminado del dispositivo: ${track.title}');
  }

  // --- Permisos y escaneo automatico ---

  Future<void> _requestAndroidPermissions({bool promptIfMissing = true}) async {
    if (!Platform.isAndroid) return;
    for (final perm in [
      Permission.notification,
      Permission.audio,
      Permission.videos,
      Permission.storage,
    ]) {
      try {
        final st = await perm.status;
        if (!st.isGranted && promptIfMissing) {
          await perm.request();
        }
      } catch (_) {}
    }
  }

  Future<void> _scanDeviceMedia({bool showToast = true}) async {
    if (_scanning) return;
    setState(() => _scanning = true);
    if (showToast) _showSnack('Actualizando música y videos...');

    await _requestAndroidPermissions(promptIfMissing: showToast || _allTracks.isEmpty);

    List<MediaTrack> found = await _walkMediaDirectories();

    if (found.isEmpty && Platform.isAndroid) {
      final manageStatus = await Permission.manageExternalStorage.status;
      if (!manageStatus.isGranted && (showToast || _allTracks.isEmpty)) {
        await Permission.manageExternalStorage.request();
        found = await _walkMediaDirectories();
      }
    }

    // Preservar metadatos ya leidos de la cache para no perder portadas/titulos
    final prevByPath = {for (final t in _allTracks) t.path: t};
    for (final t in found) {
      final prev = prevByPath[t.path];
      if (prev != null) {
        if (prev.metadataLoaded) {
          t.title = prev.title;
          t.artist = prev.artist;
          t.coverPath = prev.coverPath;
          t.metadataLoaded = true;
        }
      }
      _applyOverrideToTrack(t);
    }

    if (!mounted) return;
    // Si es un escaneo silencioso al arrancar y devolvio vacio pero ya tenemos cache, no borrar la lista
    if (found.isNotEmpty || showToast) {
      setState(() {
        _allTracks = found;
        _scanning = false;
      });
      unawaited(_saveCachedLibrary(found));
    } else {
      setState(() => _scanning = false);
    }

    if (showToast) {
      final nMus = _getList(isVideo: false, onlyPrivate: false).length;
      final nVid = _getList(isVideo: true, onlyPrivate: false).length;
      _showSnack('Listo: $nMus canciones y $nVid videos.');
    }
  }

  Future<List<MediaTrack>> _walkMediaDirectories() async {
    final roots = <String>[];
    if (_extDownloadsDir.isNotEmpty &&
        Directory(_extDownloadsDir).existsSync() &&
        !roots.contains(_extDownloadsDir)) {
      roots.add(_extDownloadsDir);
    }
    if (_extVideosDir.isNotEmpty &&
        Directory(_extVideosDir).existsSync() &&
        !roots.contains(_extVideosDir)) {
      roots.add(_extVideosDir);
    }
    if (_docsDir.isNotEmpty) {
      final appDl = '$_docsDir/downloads';
      if (Directory(appDl).existsSync() && !roots.contains(appDl)) {
        roots.add(appDl);
      }
      final appVid = '$_docsDir/videos';
      if (Directory(appVid).existsSync() && !roots.contains(appVid)) {
        roots.add(appVid);
      }
    }
    if (Platform.isAndroid) {
      const candidates = [
        '/storage/emulated/0/Music',
        '/storage/emulated/0/Download',
        '/storage/emulated/0/Movies',
        '/storage/emulated/0/DCIM',
        '/storage/emulated/0/Snaptube',
        '/storage/emulated/0/Audio',
        '/storage/emulated/0/Podcasts',
        '/storage/emulated/0/Recordings',
        '/storage/emulated/0/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Audio',
        '/storage/emulated/0/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video',
        '/storage/emulated/0',
      ];
      for (final c in candidates) {
        if (Directory(c).existsSync() && !roots.contains(c)) {
          roots.add(c);
        }
      }
      try {
        final storageDir = Directory('/storage');
        if (storageDir.existsSync()) {
          for (final ent in storageDir.listSync()) {
            if (ent is Directory) {
              final name = ent.path.split('/').last;
              if (name != 'emulated' && name != 'self' && !roots.contains(ent.path)) {
                roots.add(ent.path);
              }
            }
          }
        }
      } catch (_) {}
    }

    final seen = <String>{};
    final tracks = <MediaTrack>[];

    Future<void> walkDir(Directory dir, int depth) async {
      if (depth > 6) return;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is Directory) {
            final name = entity.path.split('/').last;
            if (name.startsWith('.') || kIgnoredDirs.contains(name.toLowerCase())) {
              continue;
            }
            await walkDir(entity, depth + 1);
          } else if (entity is File) {
            final name = entity.path.split('/').last;
            if (name.startsWith('.')) continue;
            final ext = fileExtension(entity.path);
            final isAudio = kAudioExts.contains(ext);
            final isVideo = kVideoExts.contains(ext);
            if (!isAudio && !isVideo) continue;

            final key = entity.path.toLowerCase();
            if (seen.contains(key)) continue;
            seen.add(key);

            int modMs = 0;
            try {
              modMs = (await entity.stat()).modified.millisecondsSinceEpoch;
            } catch (_) {}

            final folder = parentFolderName(entity.path);
            tracks.add(
              MediaTrack(
                path: entity.path,
                title: fileBaseName(entity.path),
                artist: folder,
                folder: folder,
                ext: ext.substring(1).toUpperCase(),
                isVideo: isVideo,
                modifiedMs: modMs,
              ),
            );
          }
        }
      } catch (_) {}
    }

    for (final r in roots) {
      await walkDir(Directory(r), 0);
    }

    return tracks;
  }

  List<MediaTrack> _getList({required bool isVideo, required bool onlyPrivate}) {
    return _allTracks.where((t) {
      if (t.isVideo != isVideo) return false;
      final isPriv = _privatePaths.contains(t.path);
      return onlyPrivate ? isPriv : !isPriv;
    }).toList();
  }

  List<MediaTrack> _sortList(List<MediaTrack> list, String sortMode) {
    final copy = List<MediaTrack>.from(list);
    if (sortMode == 'recientes') {
      copy.sort((a, b) => b.modifiedMs.compareTo(a.modifiedMs));
    } else if (sortMode == 'carpeta') {
      copy.sort((a, b) {
        final fc = a.folder.toLowerCase().compareTo(b.folder.toLowerCase());
        return fc != 0 ? fc : a.title.toLowerCase().compareTo(b.title.toLowerCase());
      });
    } else {
      copy.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    }
    return copy;
  }

  List<MediaTrack> _getCombinedAudioPool() {
    final local = _getList(isVideo: false, onlyPrivate: false);
    final seen = {for (final t in local) t.path};
    final combined = List<MediaTrack>.from(local);
    for (final t in _savedOnlineTracks.values) {
      if (!seen.contains(t.path) && !_privatePaths.contains(t.path)) {
        combined.add(t);
      }
    }
    return combined;
  }

  List<MediaTrack> _getTopTracks({int limit = 25}) {
    final music = _getCombinedAudioPool()
        .where((t) => (_trackPlayCounts[t.path] ?? 0) > 0)
        .toList();
    music.sort((a, b) {
      final ca = _trackPlayCounts[a.path] ?? 0;
      final cb = _trackPlayCounts[b.path] ?? 0;
      if (cb != ca) return cb.compareTo(ca);
      return b.modifiedMs.compareTo(a.modifiedMs);
    });
    return music.length > limit ? music.sublist(0, limit) : music;
  }

  List<MediaTrack> _filteredList(bool isVideo) {
    final filter = isVideo ? _videoFilter : _musicFilter;
    final query = (isVideo ? _videoQuery : _musicQuery).trim().toLowerCase();
    final sort = isVideo ? _videoSort : _musicSort;

    if (!isVideo && filter == 'Top') {
      var top = _getTopTracks(limit: 25);
      if (query.isNotEmpty) {
        top = top
            .where((t) =>
                t.title.toLowerCase().contains(query) ||
                t.artist.toLowerCase().contains(query))
            .toList();
      }
      return top;
    }

    List<MediaTrack> base;
    if (!isVideo && filter.startsWith('PL::')) {
      final plName = filter.substring(4);
      final paths = _playlists[plName] ?? [];
      final byPath = {for (final t in _getCombinedAudioPool()) t.path: t};
      base = [for (final p in paths) if (byPath.containsKey(p)) byPath[p]!];
    } else if (!isVideo && filter == 'Favoritos') {
      base = _getCombinedAudioPool()
          .where((t) => _favorites.contains(t.path))
          .toList();
    } else {
      base = _getList(isVideo: isVideo, onlyPrivate: false).where((t) {
        if (filter == 'Favoritos') return _favorites.contains(t.path);
        if (filter != 'Todas') return t.folder == filter;
        return true;
      }).toList();
    }

    if (query.isNotEmpty) {
      base = base
          .where((t) =>
              t.title.toLowerCase().contains(query) ||
              t.artist.toLowerCase().contains(query))
          .toList();
    }
    return _sortList(base, sort);
  }

  // --- Reproduccion de audio y video ---

  Future<void> _playTrack(
    MediaTrack track,
    List<MediaTrack> queue, {
    bool openSheet = true,
    bool useCrossfade = false,
  }) async {
    _totalPlays++;
    if (!track.isVideo) {
      _trackPlayCounts[track.path] = (_trackPlayCounts[track.path] ?? 0) + 1;
    }
    _savePrefs();

    if (track.isVideo) {
      final reqToken = ++_playRequestToken;
      _cancelBackgroundPrecache();
      await _audioHandler.pause();
      await _disposeVideo();
      _activeVideoQueue = List<MediaTrack>.from(queue.isEmpty ? [track] : queue);
      setState(() {
        _currentTrack = track;
        _loadingOnlineTrack = false;
        _loadingOnlineVideo = track.isOnline;
        _isPlaying = !track.isOnline;
        _showLyricsPanel = false;
        _videoControlsVisible = true;
      });
      _setDynamicAccent(null);
      _syncVinylAnimation();
      if (openSheet) _openPlayerSheet();

      Future<bool> initAndPlayController(VideoPlayerController ctrl) async {
        try {
          await ctrl.initialize().timeout(const Duration(seconds: 14));
          if (reqToken != _playRequestToken || !mounted) {
            await ctrl.dispose();
            return false;
          }
          _videoController = ctrl;
          await ctrl.setVolume(_effectivePlayerGain);
          await ctrl.play();
          ctrl.addListener(() {
            if (!mounted || _videoController != ctrl) return;
            final val = ctrl.value;
            if (val.isInitialized &&
                val.duration > Duration.zero &&
                val.position >= val.duration - const Duration(milliseconds: 250)) {
              _nextTrack();
            } else if (_isPlaying != val.isPlaying) {
              setState(() => _isPlaying = val.isPlaying);
            }
          });
          if (mounted && reqToken == _playRequestToken) {
            setState(() {
              _loadingOnlineVideo = false;
              _isPlaying = true;
            });
          }
          return true;
        } catch (_) {
          try {
            await ctrl.dispose();
          } catch (_) {}
          return false;
        }
      }

      if (!track.isOnline) {
        final ctrl = VideoPlayerController.file(File(track.path));
        final okLocal = await initAndPlayController(ctrl);
        if (!okLocal && mounted && reqToken == _playRequestToken) {
          setState(() {
            _loadingOnlineVideo = false;
            _isPlaying = false;
          });
          _showSnack('No se pudo abrir este video.');
        }
        return;
      }

      // Video en linea: si ya esta descargado en Videos, abrir local en 0ms
      final vid = track.onlineVideoId ?? '';
      final localSaved = _downloadedOnlineVideoIds[vid];
      if (localSaved != null && File(localSaved).existsSync()) {
        final ctrl = VideoPlayerController.file(File(localSaved));
        if (await initAndPlayController(ctrl)) return;
      }

      try {
        final cands = await _resolveOnlineVideoCandidates(track);
        if (reqToken != _playRequestToken) return;
        bool started = false;
        for (final cand in cands.take(3)) {
          if (reqToken != _playRequestToken) return;
          String playUrl = cand.url;
          Map<String, String> playHeaders = cand.headers;
          if (Platform.isAndroid) {
            final proxied = await SystemVolumeBridge.prepareVideoStreamProxy(
              url: cand.url,
              headers: cand.headers,
              isHls: cand.isHls,
            );
            if (reqToken != _playRequestToken) return;
            if (proxied != null) {
              playUrl = proxied;
              playHeaders = const {};
            }
          }
          final ctrl = VideoPlayerController.networkUrl(
            Uri.parse(playUrl),
            httpHeaders: playHeaders,
          );
          if (await initAndPlayController(ctrl)) {
            started = true;
            break;
          }
        }
        if (!started && mounted && reqToken == _playRequestToken) {
          _videoCandidatesCache.remove(vid);
          setState(() {
            _loadingOnlineVideo = false;
            _isPlaying = false;
          });
          _showSnack('No se pudo cargar este video en línea.');
        }
      } catch (_) {
        if (mounted && reqToken == _playRequestToken) {
          setState(() {
            _loadingOnlineVideo = false;
            _isPlaying = false;
          });
          _showSnack('No se pudo cargar este video en línea.');
        }
      }
      return;
    }

    await _exitVideoFullscreen();
    await _disposeVideo();
    final reqToken = ++_playRequestToken;

    if (track.isOnline) {
      _rememberOnlineTrack(track);
      _applyOverrideToTrack(track);
      unawaited(_downloadRemoteThumb(track));
    } else {
      final hadMeta = track.metadataLoaded;
      await Id3Reader.loadTrackMetadata(track, _cacheDir);
      _applyOverrideToTrack(track);
      if (!hadMeta && track.metadataLoaded && _allTracks.isNotEmpty) {
        unawaited(_saveCachedLibrary(_allTracks));
      }
    }

    final validQueue = queue.isEmpty ? [track] : List<MediaTrack>.from(queue);
    _activeAudioQueue = validQueue;
    final curIdx = max(0, validQueue.indexWhere((t) => t.path == track.path));

    if (mounted) {
      setState(() {
        _currentTrack = track;
        _loadingOnlineTrack = track.isOnline;
        _isPlaying = !track.isOnline;
        _draggingSeekNotifier.value = null;
        _lastScrolledLyricIdx = -1;
      });
    }
    _restoredSeekMs = 0;
    _audioHandler.resetPositionDisplay();
    _syncVinylAnimation();
    unawaited(_refreshDynamicColorFor(track));
    unawaited(_loadLyricsForTrack(track));
    if (openSheet) _openPlayerSheet();

    Uri? resolveArt(MediaTrack t) {
      if (t.coverPath != null && File(t.coverPath!).existsSync()) {
        return Uri.file(t.coverPath!);
      }
      if (t.remoteArtUrl != null && t.remoteArtUrl!.isNotEmpty) {
        return Uri.tryParse(t.remoteArtUrl!) ?? _defaultLogoUri;
      }
      return _defaultLogoUri;
    }

    final Uri? art = resolveArt(track);
    final mediaQueue = validQueue.map((t) {
      return MediaItem(
        id: t.path,
        title: t.title,
        artist: t.artist,
        album: t.folder,
        artUri: resolveArt(t),
      );
    }).toList();

    try {
      String? cachedLocalFile;
      List<_OnlineStreamCandidate>? onlineStreams;
      bool usedFastTrack = false;

      if (track.isOnline) {
        final vid = track.onlineVideoId ?? '';
        // 0ms: si ya esta descargada o pre-cacheada en segundo plano (truco YT Music), abrir local al instante!
        final dlPath = _downloadedOnlineIds[vid];
        if (dlPath != null && File(dlPath).existsSync()) {
          cachedLocalFile = dlPath;
        }
        cachedLocalFile ??= _findCachedOnlineAudioFile(vid);

        if (cachedLocalFile == null) {
          // Paso 1 (0.4s - 6.5s): carrera verificada VISIONOS + explode + IOS HLS + ANDROID_VR
          onlineStreams = await _resolveFastStreamForPlay(track);
          if (reqToken != _playRequestToken) return;
          if (onlineStreams.isNotEmpty) {
            usedFastTrack = true;
          } else {
            // Paso 2 (max 7s): respaldo verificado TV PS4 + espejos
            onlineStreams = await _resolveOnlineCandidates(
              track,
              forceFresh: true,
            ).timeout(const Duration(seconds: 7), onTimeout: () => <_OnlineStreamCandidate>[]);
            if (reqToken != _playRequestToken) return;
            if (onlineStreams.isEmpty) {
              throw Exception(_lastOnlineDetail ?? 'No se encontró enlace de audio disponible');
            }
          }
        }
      }

      try {
        await _audioHandler.playMediaTrack(
          path: track.path,
          localFilePath: cachedLocalFile,
          onlineStreams: cachedLocalFile == null ? onlineStreams : null,
          title: track.title,
          artist: track.artist,
          album: track.folder,
          artUri: art,
          queueItems: mediaQueue,
          queueIndex: curIdx,
          volume: _effectivePlayerGain,
          speed: _speed,
          repeatOne: _repeat,
          useCrossfade: useCrossfade,
        );
      } catch (directErr) {
        if (track.isOnline && cachedLocalFile == null && usedFastTrack) {
          if (reqToken != _playRequestToken) return;
          final vid = track.onlineVideoId ?? '';
          _streamCandidatesCache.remove(vid);
          _streamCandidatesCache.remove('${vid}_dl');

          // Un solo respaldo rapido verificado (max 7s) — jamas cascadas infinitas de minutos
          final backupStreams = await _resolveOnlineCandidates(
            track,
            forceFresh: true,
          ).timeout(const Duration(seconds: 7), onTimeout: () => <_OnlineStreamCandidate>[]);
          if (reqToken != _playRequestToken) return;
          if (backupStreams.isEmpty) {
            throw directErr;
          }
          await _audioHandler.playMediaTrack(
            path: track.path,
            onlineStreams: backupStreams,
            title: track.title,
            artist: track.artist,
            album: track.folder,
            artUri: art,
            queueItems: mediaQueue,
            queueIndex: curIdx,
            volume: _effectivePlayerGain,
            speed: _speed,
            repeatOne: _repeat,
            useCrossfade: useCrossfade,
          );
        } else {
          rethrow;
        }
      }

      if (reqToken != _playRequestToken) return;

      _restoredSeekMs = 0;

      if (mounted && reqToken == _playRequestToken) {
        setState(() {
          _loadingOnlineTrack = false;
          _isPlaying = true;
          _lastOnlineDetail = null;
        });
        _syncVinylAnimation();
      }
      unawaited(_applySavedEqualizer());
      unawaited(_savePlaybackSession());
      if (track.isOnline) {
        _scheduleSmartPrecache(track);
      }
    } catch (e) {
      if (track.isOnline && track.onlineVideoId != null) {
        _streamCandidatesCache.remove(track.onlineVideoId);
      }
      _lastOnlineDetail = e.toString();
      if (mounted && reqToken == _playRequestToken) {
        setState(() {
          _loadingOnlineTrack = false;
          _isPlaying = false;
        });
        _syncVinylAnimation();
        final shortReason = _lastOnlineDetail!.replaceAll(RegExp(r'\s+'), ' ').trim();
        _showSnack(
          track.isOnline
              ? 'No se pudo reproducir (${shortReason.length > 52 ? shortReason.substring(0, 52) : shortReason})'
              : 'No se pudo reproducir este archivo.',
        );
      }
    } finally {
      if (mounted && reqToken == _playRequestToken && _loadingOnlineTrack) {
        setState(() => _loadingOnlineTrack = false);
      }
    }
  }

  Future<void> _disposeVideo() async {
    final old = _videoController;
    _videoController = null;
    if (old != null) {
      await old.pause();
      await old.dispose();
    }
  }

  Future<void> _pauseActivePlayback() async {
    if (_currentTrack == null) return;
    if (_currentTrack!.isVideo) {
      await _videoController?.pause();
    } else {
      await _audioHandler.pause();
    }
    if (mounted) {
      setState(() => _isPlaying = false);
      _syncVinylAnimation();
    }
  }

  Future<void> _togglePlayPause() async {
    if (_loadingOnlineTrack || _loadingOnlineVideo) {
      _playRequestToken++;
      _audioHandler.cancelPendingLoad();
      setState(() {
        _loadingOnlineTrack = false;
        _loadingOnlineVideo = false;
        _isPlaying = false;
      });
      _syncVinylAnimation();
      _showSnack('Carga cancelada.');
      return;
    }
    if (_currentTrack == null) {
      final list = _filteredList(_activeTab == 2);
      if (list.isNotEmpty) {
        await _playTrack(list.first, list, openSheet: true);
      }
      return;
    }
    if (_currentTrack!.isVideo) {
      final vc = _videoController;
      if (vc == null || !vc.value.isInitialized) {
        await _playTrack(_currentTrack!, _activeVideoQueue, openSheet: true);
        return;
      }
      if (vc.value.isPlaying) {
        await vc.pause();
      } else {
        await vc.play();
      }
      setState(() => _isPlaying = vc.value.isPlaying);
    } else {
      if (_audioPlayer.playing) {
        await _audioHandler.pause();
        unawaited(_savePlaybackSession());
      } else if (_audioPlayer.processingState == ProcessingState.idle ||
          _audioPlayer.duration == null) {
        await _playTrack(_currentTrack!, _activeAudioQueue, openSheet: true);
      } else {
        await _audioHandler.play();
      }
    }
  }

  Future<void> _nextTrack({bool useCrossfade = false}) async {
    if (_currentTrack == null) return;
    final keepSheet = _sheetController.value > 0.5;

    if (_currentTrack!.isVideo) {
      if (_activeVideoQueue.isEmpty) return;
      final idx = _activeVideoQueue.indexWhere((t) => t.path == _currentTrack!.path);
      final nextIdx = (idx + 1) % _activeVideoQueue.length;
      await _playTrack(_activeVideoQueue[nextIdx], _activeVideoQueue, openSheet: keepSheet);
      return;
    }

    if (_activeAudioQueue.isEmpty) return;
    final curIdx = _activeAudioQueue.indexWhere((t) => t.path == _currentTrack!.path);
    int nextIdx;
    if (_shuffle && _activeAudioQueue.length > 1) {
      do {
        nextIdx = _rng.nextInt(_activeAudioQueue.length);
      } while (nextIdx == curIdx);
    } else {
      nextIdx = (curIdx + 1) % _activeAudioQueue.length;
    }
    await _playTrack(
      _activeAudioQueue[nextIdx],
      _activeAudioQueue,
      openSheet: keepSheet,
      useCrossfade: useCrossfade,
    );
  }

  Future<void> _prevTrack() async {
    if (_currentTrack == null) return;
    final keepSheet = _sheetController.value > 0.5;

    if (_currentTrack!.isVideo) {
      if (_activeVideoQueue.isEmpty) return;
      final idx = _activeVideoQueue.indexWhere((t) => t.path == _currentTrack!.path);
      final prevIdx = (idx - 1 + _activeVideoQueue.length) % _activeVideoQueue.length;
      await _playTrack(_activeVideoQueue[prevIdx], _activeVideoQueue, openSheet: keepSheet);
      return;
    }

    if (_audioPlayer.position.inSeconds > 4) {
      await _audioHandler.seek(Duration.zero);
      return;
    }

    if (_activeAudioQueue.isEmpty) return;
    final curIdx = _activeAudioQueue.indexWhere((t) => t.path == _currentTrack!.path);
    final prevIdx = (curIdx - 1 + _activeAudioQueue.length) % _activeAudioQueue.length;
    await _playTrack(_activeAudioQueue[prevIdx], _activeAudioQueue, openSheet: keepSheet);
  }

  // --- Pantalla completa y gestos de video ---

  Future<void> _enterVideoFullscreen() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    if (mounted) {
      setState(() {
        _videoFullscreen = true;
        _videoControlsVisible = true;
      });
      _scheduleHideVideoControls();
    }
  }

  Future<void> _exitVideoFullscreen({bool restoreState = true}) async {
    if (!_videoFullscreen && restoreState) return;
    _videoControlsTimer?.cancel();
    await SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
    if (restoreState && mounted) {
      setState(() {
        _videoFullscreen = false;
        _videoControlsVisible = true;
      });
    }
  }

  void _scheduleHideVideoControls() {
    _videoControlsTimer?.cancel();
    if (!_videoFullscreen) return;
    _videoControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _videoFullscreen && _isPlaying) {
        setState(() => _videoControlsVisible = false);
      }
    });
  }

  void _showVideoHud(IconData icon, String label) {
    _videoHudTimer?.cancel();
    setState(() {
      _videoHudIcon = icon;
      _videoHudLabel = label;
    });
    _videoHudTimer = Timer(const Duration(milliseconds: 950), () {
      if (mounted) {
        setState(() {
          _videoHudIcon = null;
          _videoHudLabel = null;
        });
      }
    });
  }

  // --- Animacion fluida 60 FPS al subir y bajar ---

  void _openPlayerSheet() {
    if (_currentTrack == null) return;
    _sheetController.animateTo(1.0, curve: Curves.easeOutCubic);
    // Refrescar salida Bluetooth al abrir el reproductor
    unawaited(SystemVolumeBridge.getAudioOutput().then((info) {
      if (mounted) setState(() => _audioOutput = info);
    }));
  }

  void _closePlayerSheet() {
    if (_videoFullscreen) {
      _exitVideoFullscreen();
    }
    if (_currentTrack != null && _currentTrack!.isVideo) {
      if (_loadingOnlineVideo) {
        _playRequestToken++;
      }
      _videoController?.pause();
      setState(() {
        _loadingOnlineVideo = false;
        _isPlaying = false;
      });
    }
    if (_playerPageIndex != 1 && _playerPageCtrl.hasClients) {
      _playerPageCtrl.jumpToPage(1);
      setState(() {
        _playerPageIndex = 1;
        _showLyricsPanel = false;
      });
    }
    _sheetController.animateBack(0.0, curve: Curves.easeInOutCubic);
  }

  void _openFullscreenLyrics() {
    final track = _currentTrack;
    if (track == null || track.isVideo) return;
    setState(() {
      _showLyricsPanel = true;
      _playerPageIndex = 0;
    });
    if (_playerPageCtrl.hasClients) {
      _playerPageCtrl.animateToPage(
        0,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    }
    if (_currentLyrics.isEmpty && !_lyricsAutoSkipped.contains(track.path)) {
      unawaited(_autoFetchLyricsForTrack(track));
    }
  }

  void _returnToPlayerFromLyrics() {
    setState(() {
      _showLyricsPanel = false;
      _playerPageIndex = 1;
    });
    if (_playerPageCtrl.hasClients) {
      _playerPageCtrl.animateToPage(
        1,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
    }
  }

  Future<void> _shareTrack(MediaTrack track) async {
    // Si es local (o si ya esta descargada de online), compartir el archivo real de audio/video
    String? localPath;
    if (!track.isOnline) {
      localPath = track.path;
    } else if (track.onlineVideoId != null) {
      final dl = _downloadedOnlineIds[track.onlineVideoId!];
      if (dl != null && File(dl).existsSync()) {
        localPath = dl;
      }
    }

    if (localPath != null && File(localPath).existsSync()) {
      final mime = track.isVideo ? 'video/*' : 'audio/*';
      final ok = await SystemVolumeBridge.shareFile(
        localPath,
        title: '${track.title} - ${track.artist}',
        mime: mime,
      );
      if (!ok) {
        _showSnack('No se pudo abrir el menú de compartir.');
      }
      return;
    }

    // Si es en linea y aun no se descargo, compartir enlace directo + nombre
    final vid = track.onlineVideoId;
    final link = (vid != null && vid.isNotEmpty)
        ? 'https://youtu.be/$vid'
        : '';
    final text = link.isNotEmpty
        ? '${track.title} - ${track.artist}\n$link'
        : '${track.title} - ${track.artist}';
    final ok = await SystemVolumeBridge.shareText(
      text,
      title: 'Compartir canción',
    );
    if (!ok) {
      _showSnack('No se pudo compartir esta canción.');
    }
  }

  // --- Cola "A continuacion" ---

  void _playNextInQueue(MediaTrack track) {
    if (track.isOnline) _rememberOnlineTrack(track);
    if (track.isVideo) {
      _playTrack(track, _filteredList(true), openSheet: true);
      return;
    }
    if (_currentTrack == null || _currentTrack!.isVideo || _activeAudioQueue.isEmpty) {
      _playTrack(track, [track], openSheet: true);
      return;
    }
    setState(() {
      _activeAudioQueue.removeWhere((t) => t.path == track.path);
      final curIdx = _activeAudioQueue.indexWhere((t) => t.path == _currentTrack!.path);
      final insertAt = (curIdx >= 0 ? curIdx + 1 : 0).clamp(0, _activeAudioQueue.length);
      _activeAudioQueue.insert(insertAt, track);
    });
    _showSnack('Sonará a continuación: ${track.title}');
  }

  void _appendToQueue(MediaTrack track) {
    if (track.isOnline) _rememberOnlineTrack(track);
    if (track.isVideo) return;
    if (_currentTrack == null || _currentTrack!.isVideo || _activeAudioQueue.isEmpty) {
      _playTrack(track, [track], openSheet: true);
      return;
    }
    setState(() {
      _activeAudioQueue.removeWhere((t) => t.path == track.path);
      _activeAudioQueue.add(track);
    });
    _showSnack('Agregada al final de la cola.');
  }

  Future<void> _showQueueBottomSheet() async {
    if (_activeAudioQueue.isEmpty) {
      _showSnack('La cola está vacía.');
      return;
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final dark = widget.darkMode;
            final acc = _playerAccent;
            return ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: Container(
                  height: MediaQuery.of(ctx).size.height * 0.68,
                  decoration: BoxDecoration(
                    color: withA(_surface, dark ? 0.88 : 0.94),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
                    border: Border(
                      top: BorderSide(color: withA(Colors.white, dark ? 0.20 : 0.85), width: 1.2),
                    ),
                  ),
                  child: Column(
                    children: [
                      const SizedBox(height: 10),
                      Container(
                        width: 42,
                        height: 4,
                        decoration: BoxDecoration(
                          color: withA(_text, 0.25),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 14, 16, 10),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('A continuación', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: _text)),
                                Text('${_activeAudioQueue.length} canciones en cola (arrastra para ordenar)', style: TextStyle(fontSize: 11, color: _subtext)),
                              ],
                            ),
                            IconButton(
                              icon: Icon(Icons.close_rounded, color: _subtext),
                              onPressed: () => Navigator.pop(ctx),
                            ),
                          ],
                        ),
                      ),
                      Divider(height: 1, color: _border),
                      Expanded(
                        child: ReorderableListView.builder(
                          buildDefaultDragHandles: false,
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                          itemCount: _activeAudioQueue.length,
                          onReorder: (oldIndex, newIndex) {
                            setState(() {
                              if (newIndex > oldIndex) newIndex -= 1;
                              final item = _activeAudioQueue.removeAt(oldIndex);
                              _activeAudioQueue.insert(newIndex, item);
                            });
                            setSheetState(() {});
                          },
                          itemBuilder: (_, i) {
                            final t = _activeAudioQueue[i];
                            final isCurrent = _currentTrack?.path == t.path;
                            return Container(
                              key: ValueKey('${t.path}_$i'),
                              margin: const EdgeInsets.only(bottom: 6),
                              decoration: BoxDecoration(
                                color: isCurrent ? withA(acc, 0.18) : withA(_surfaceAlt, 0.72),
                                borderRadius: BorderRadius.circular(14),
                                border: isCurrent ? Border.all(color: withA(acc, 0.45)) : null,
                              ),
                              child: ListTile(
                                dense: true,
                                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                                leading: ReorderableDragStartListener(
                                  index: i,
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      isCurrent ? Icons.graphic_eq_rounded : Icons.drag_handle_rounded,
                                      color: isCurrent ? acc : _subtext,
                                    ),
                                  ),
                                ),
                                title: Text(
                                  t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isCurrent ? acc : _text,
                                  ),
                                ),
                                subtitle: Text(
                                  t.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: _subtext),
                                ),
                                trailing: isCurrent
                                    ? null
                                    : IconButton(
                                        icon: Icon(Icons.close_rounded, size: 18, color: _subtext),
                                        onPressed: () {
                                          setState(() => _activeAudioQueue.removeAt(i));
                                          setSheetState(() {});
                                        },
                                      ),
                                onTap: () {
                                  Navigator.pop(ctx);
                                  _playTrack(t, _activeAudioQueue, openSheet: true);
                                },
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  // --- Ecualizador real + Refuerzo de bajos ---

  Future<void> _showEqualizerSheet() async {
    AndroidEqualizerParameters? params;
    if (Platform.isAndroid) {
      try {
        params = await _audioHandler.equalizer.parameters;
      } catch (_) {
        params = null;
      }
    }

    if (!mounted) return;
    if (params == null) {
      _showSnack('Reproduce una canción primero para activar el ecualizador.');
      return;
    }

    final eqParams = params;
    final bandValues = List<double>.generate(
      eqParams.bands.length,
      (i) => eqParams.bands[i].gain.clamp(eqParams.minDecibels, eqParams.maxDecibels),
    );

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final dark = widget.darkMode;
            final acc = _playerAccent;

            Future<void> applyPreset(String presetName) async {
              final weights = kEqPresets[presetName] ?? [0.0, 0.0, 0.0, 0.0, 0.0];
              final span = min(eqParams.maxDecibels.abs(), eqParams.minDecibels.abs()) * 0.65;
              setState(() {
                _eqEnabled = true;
                _eqPreset = presetName;
              });
              setSheetState(() {});
              try {
                await _audioHandler.equalizer.setEnabled(true);
                for (int i = 0; i < eqParams.bands.length; i++) {
                  final w = i < weights.length ? weights[i] : weights.last;
                  final target = (w * span).clamp(eqParams.minDecibels, eqParams.maxDecibels);
                  bandValues[i] = target;
                  await eqParams.bands[i].setGain(target);
                }
                _eqSavedGains = List<double>.from(bandValues);
                if (presetName == 'Bass Boost') {
                  _loudnessBoost = 0.28;
                } else if (presetName == 'Urbano') {
                  _loudnessBoost = 0.20;
                } else if (presetName == 'Plano') {
                  _loudnessBoost = 0.0;
                }
                await _applySavedEqualizer();
                setSheetState(() {});
                _savePrefs();
              } catch (_) {}
            }

            return ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 26),
                  decoration: BoxDecoration(
                    color: withA(_surface, dark ? 0.90 : 0.95),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
                    border: Border(
                      top: BorderSide(color: withA(Colors.white, dark ? 0.20 : 0.85), width: 1.2),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 42,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 14),
                        decoration: BoxDecoration(
                          color: withA(_text, 0.25),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.equalizer_rounded, color: acc, size: 24),
                              const SizedBox(width: 8),
                              Text('Ecualizador', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: _text)),
                            ],
                          ),
                          Switch(
                            value: _eqEnabled,
                            onChanged: (v) async {
                              setState(() => _eqEnabled = v);
                              setSheetState(() {});
                              await _applySavedEqualizer();
                              _savePrefs();
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),

                      // Presets rapidos
                      SizedBox(
                        height: 36,
                        child: ListView(
                          scrollDirection: Axis.horizontal,
                          children: kEqPresets.keys.map((preset) {
                            final selected = _eqEnabled && _eqPreset == preset;
                            return Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(18),
                                onTap: () => applyPreset(preset),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                                  decoration: BoxDecoration(
                                    color: selected ? acc : _surfaceAlt,
                                    borderRadius: BorderRadius.circular(18),
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    preset,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: selected ? Colors.white : _text,
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                      ),
                      const SizedBox(height: 18),

                      // Sliders verticales por banda de frecuencia
                      Opacity(
                        opacity: _eqEnabled ? 1.0 : 0.45,
                        child: SizedBox(
                          height: 180,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: List.generate(eqParams.bands.length, (i) {
                              final band = eqParams.bands[i];
                              final val = bandValues[i];
                              return Expanded(
                                child: Column(
                                  children: [
                                    Text(
                                      '${val >= 0 ? '+' : ''}${val.toStringAsFixed(0)}dB',
                                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: acc),
                                    ),
                                    Expanded(
                                      child: RotatedBox(
                                        quarterTurns: 3,
                                        child: SliderTheme(
                                          data: SliderTheme.of(ctx).copyWith(
                                            trackHeight: 4,
                                            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                                            activeTrackColor: acc,
                                            inactiveTrackColor: _border,
                                            thumbColor: Colors.white,
                                          ),
                                          child: Slider(
                                            min: eqParams.minDecibels,
                                            max: eqParams.maxDecibels,
                                            value: val,
                                            onChanged: !_eqEnabled
                                                ? null
                                                : (v) async {
                                                    setSheetState(() {
                                                      bandValues[i] = v;
                                                      _eqPreset = 'Personal';
                                                    });
                                                    try {
                                                      await band.setGain(v);
                                                    } catch (_) {}
                                                  },
                                            onChangeEnd: (_) {
                                              _eqSavedGains = List<double>.from(bandValues);
                                              _savePrefs();
                                              unawaited(_applySavedEqualizer());
                                            },
                                          ),
                                        ),
                                      ),
                                    ),
                                    Text(
                                      formatFrequency(band.centerFrequency),
                                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: _subtext),
                                    ),
                                  ],
                                ),
                              );
                            }),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),

                      // Barra de refuerzo de potencia / bajos (LoudnessEnhancer)
                      Opacity(
                        opacity: _eqEnabled ? 1.0 : 0.45,
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                          decoration: BoxDecoration(
                            color: _surfaceAlt,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Column(
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Row(
                                    children: [
                                      Icon(Icons.speaker_rounded, size: 16, color: acc),
                                      const SizedBox(width: 6),
                                      Text('Refuerzo de potencia', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: _text)),
                                    ],
                                  ),
                                  Text(
                                    '${(_loudnessBoost / 0.50 * 100).round()}%',
                                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: acc),
                                  ),
                                ],
                              ),
                              Slider(
                                min: 0.0,
                                max: 0.50,
                                value: _loudnessBoost.clamp(0.0, 0.50),
                                activeColor: acc,
                                inactiveColor: _border,
                                onChanged: !_eqEnabled
                                    ? null
                                    : (v) async {
                                        setState(() => _loudnessBoost = v);
                                        setSheetState(() {});
                                        try {
                                          await _audioHandler.loudnessEnhancer.setEnabled(v > 0.01);
                                          await _audioHandler.loudnessEnhancer.setTargetGain(v);
                                        } catch (_) {}
                                      },
                                onChangeEnd: (_) {
                                  _savePrefs();
                                  unawaited(_applySavedEqualizer());
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  // --- Editor rapido de titulo, artista y portada (con galeria) ---

  static const Set<String> _genericArtistNames = {
    'dispositivo',
    'music',
    'música',
    'musica',
    'download',
    'downloads',
    'descargas',
    'snaptube',
    'whatsapp audio',
    'audio',
    'relaxplayer',
    'en línea',
    'en linea',
    'desconocido',
    'unknown',
    'recordings',
    'podcasts',
    'movies',
  };

  Future<List<String>> _searchAutoCoverUrls(String rawTitle, String rawArtist) async {
    final cleanTitle = _cleanTitleForLyrics(rawTitle);
    final rawArtistTrim = rawArtist.trim();
    final cleanArtist = _genericArtistNames.contains(rawArtistTrim.toLowerCase())
        ? ''
        : rawArtistTrim;

    final queries = <String>[];
    if (cleanArtist.isNotEmpty &&
        cleanTitle.isNotEmpty &&
        !cleanTitle.toLowerCase().contains(cleanArtist.toLowerCase())) {
      queries.add('$cleanArtist $cleanTitle');
    }
    if (cleanTitle.isNotEmpty && !queries.contains(cleanTitle)) {
      queries.add(cleanTitle);
    }
    if (queries.isEmpty && rawTitle.trim().isNotEmpty) {
      queries.add(rawTitle.trim());
    }
    if (queries.isEmpty) return [];

    final urls = <String>[];

    // 1) Buscar portadas cuadradas oficiales HD (600x600) en iTunes Search API (gratis y rapidisimo)
    for (final q in queries) {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 5);
        final uri = Uri.https('itunes.apple.com', '/search', {
          'term': q,
          'media': 'music',
          'entity': 'song',
          'limit': '8',
        });
        final req = await client.getUrl(uri).timeout(const Duration(seconds: 5));
        req.headers.set(HttpHeaders.userAgentHeader, 'relaxPlayer/2.5 (Android)');
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        final resp = await req.close().timeout(const Duration(seconds: 6));
        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 6));
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) {
            final results = decoded['results'];
            if (results is List) {
              for (final item in results) {
                if (item is! Map<String, dynamic>) continue;
                final art = (item['artworkUrl100']?.toString() ??
                        item['artworkUrl60']?.toString() ??
                        '')
                    .trim();
                if (art.startsWith('http')) {
                  final hd = art
                      .replaceAll('100x100bb', '600x600bb')
                      .replaceAll('60x60bb', '600x600bb')
                      .replaceAll('100x100', '600x600');
                  if (!urls.contains(hd)) urls.add(hd);
                }
              }
            }
          }
        } else {
          try { await resp.drain<void>(); } catch (_) {}
        }
      } catch (_) {
      } finally {
        client?.close(force: true);
      }
      if (urls.length >= 4) break;
    }

    // 2) Respaldo con portadas de YouTube si iTunes encontro menos de 2 (remixes, temas underground, etc.)
    if (urls.length < 2) {
      try {
        final searchList = await _ytClient.search
            .search(queries.first)
            .timeout(const Duration(seconds: 8));
        for (final v in searchList) {
          final thumb = v.thumbnails.highResUrl.isNotEmpty
              ? v.thumbnails.highResUrl
              : v.thumbnails.mediumResUrl;
          if (thumb.startsWith('http') && !urls.contains(thumb)) {
            urls.add(thumb);
          }
          if (urls.length >= 6) break;
        }
      } catch (_) {}
    }

    return urls;
  }

  Future<String?> _downloadCoverUrlToCustomFile(String url, String trackPath) async {
    if (_docsDir.isEmpty || url.isEmpty) return null;
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 6);
      final req = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 6));
      req.headers.set(HttpHeaders.userAgentHeader, 'relaxPlayer/2.5 (Android)');
      final resp = await req.close().timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) {
        try { await resp.drain<void>(); } catch (_) {}
        return null;
      }
      final bb = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
        bb.add(chunk);
        if (bb.length > 4 * 1024 * 1024) break;
      }
      final bytes = bb.toBytes();
      if (bytes.length < 512) return null;

      final coversDir = Directory('$_docsDir/custom_covers');
      if (!await coversDir.exists()) {
        await coversDir.create(recursive: true);
      }
      final hash = trackPath.hashCode.abs();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final dest = File('${coversDir.path}/cov_${hash}_$ts.jpg');
      await dest.writeAsBytes(bytes, flush: true);
      CoverColorExtractor.invalidate(dest.path);
      return dest.path;
    } catch (_) {
      return null;
    } finally {
      client?.close(force: true);
    }
  }

  Future<void> _showEditTrackSheet(MediaTrack track) async {
    final titleCtrl = TextEditingController(text: track.title);
    final artistCtrl = TextEditingController(text: track.artist);
    String? tempCover = track.coverPath;
    bool searchingCover = false;
    List<String> foundCoverUrls = [];
    int foundCoverIdx = 0;
    String lastCoverQueryKey = '';
    String? coverStatusMsg;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final bottomInset = MediaQuery.of(ctx).viewInsets.bottom;
            final acc = _playerAccent;
            final hasCustomCover = tempCover != null && File(tempCover!).existsSync();

            Future<void> runAutoCoverSearch() async {
              if (searchingCover) return;
              final qTitle = titleCtrl.text.trim().isNotEmpty ? titleCtrl.text.trim() : track.title;
              final qArtist = artistCtrl.text.trim();
              final queryKey = '${qTitle.toLowerCase()}|${qArtist.toLowerCase()}';

              setSheetState(() {
                searchingCover = true;
                coverStatusMsg = 'Buscando portada...';
              });

              try {
                if (queryKey != lastCoverQueryKey || foundCoverUrls.isEmpty) {
                  final urls = await _searchAutoCoverUrls(qTitle, qArtist);
                  foundCoverUrls = urls;
                  foundCoverIdx = 0;
                  lastCoverQueryKey = queryKey;
                } else if (foundCoverUrls.length > 1) {
                  foundCoverIdx = (foundCoverIdx + 1) % foundCoverUrls.length;
                }

                if (foundCoverUrls.isEmpty) {
                  if (ctx.mounted) {
                    setSheetState(() {
                      searchingCover = false;
                      coverStatusMsg = 'No encontré portada. Prueba ajustar el título.';
                    });
                  }
                  return;
                }

                String? downloadedPath;
                int usedIdx = foundCoverIdx;
                for (int tries = 0; tries < min(3, foundCoverUrls.length); tries++) {
                  final idx = (foundCoverIdx + tries) % foundCoverUrls.length;
                  final saved = await _downloadCoverUrlToCustomFile(foundCoverUrls[idx], track.path);
                  if (saved != null) {
                    downloadedPath = saved;
                    usedIdx = idx;
                    break;
                  }
                }

                if (!ctx.mounted) return;
                if (downloadedPath != null) {
                  foundCoverIdx = usedIdx;
                  setSheetState(() {
                    tempCover = downloadedPath;
                    searchingCover = false;
                    coverStatusMsg = foundCoverUrls.length > 1
                        ? 'Portada ${usedIdx + 1}/${foundCoverUrls.length} · toca otra vez para cambiar'
                        : 'Portada encontrada';
                  });
                } else {
                  setSheetState(() {
                    searchingCover = false;
                    coverStatusMsg = 'Sin conexión para bajar la portada ahora.';
                  });
                }
              } catch (_) {
                if (ctx.mounted) {
                  setSheetState(() {
                    searchingCover = false;
                    coverStatusMsg = 'No se pudo buscar portada ahora.';
                  });
                }
              }
            }

            return Padding(
              padding: EdgeInsets.only(bottom: bottomInset),
              child: ClipRRect(
                borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
                    decoration: BoxDecoration(
                      color: withA(_surface, widget.darkMode ? 0.92 : 0.96),
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
                      border: Border(
                        top: BorderSide(color: withA(Colors.white, widget.darkMode ? 0.20 : 0.85), width: 1.2),
                      ),
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 42,
                            height: 4,
                            margin: const EdgeInsets.only(bottom: 14),
                            decoration: BoxDecoration(
                              color: withA(_text, 0.25),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          Text('Editar canción', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: _text)),
                          const SizedBox(height: 14),

                          // Vista previa de portada + buscador automatico + galeria
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Stack(
                                alignment: Alignment.center,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(16),
                                    child: hasCustomCover
                                        ? Image.file(
                                            File(tempCover!),
                                            width: 82,
                                            height: 82,
                                            fit: BoxFit.cover,
                                            gaplessPlayback: true,
                                          )
                                        : Container(
                                            width: 82,
                                            height: 82,
                                            color: _surfaceAlt,
                                            child: Icon(Icons.music_note_rounded, color: acc, size: 34),
                                          ),
                                  ),
                                  if (searchingCover)
                                    Container(
                                      width: 82,
                                      height: 82,
                                      decoration: BoxDecoration(
                                        color: withA(Colors.black, 0.52),
                                        borderRadius: BorderRadius.circular(16),
                                      ),
                                      child: const Center(
                                        child: SizedBox(
                                          width: 24,
                                          height: 24,
                                          child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 6,
                                      children: [
                                        FilledButton.icon(
                                          style: FilledButton.styleFrom(
                                            backgroundColor: acc,
                                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                            visualDensity: VisualDensity.compact,
                                          ),
                                          onPressed: searchingCover ? null : runAutoCoverSearch,
                                          icon: Icon(
                                            foundCoverUrls.length > 1
                                                ? Icons.refresh_rounded
                                                : Icons.auto_awesome_rounded,
                                            size: 16,
                                            color: Colors.white,
                                          ),
                                          label: Text(
                                            foundCoverUrls.length > 1 ? 'Otra portada' : 'Buscar portada',
                                            style: const TextStyle(color: Colors.white, fontSize: 12),
                                          ),
                                        ),
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            side: BorderSide(color: withA(acc, 0.55)),
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                            visualDensity: VisualDensity.compact,
                                          ),
                                          onPressed: searchingCover
                                              ? null
                                              : () async {
                                                  try {
                                                    final picked = await ImagePicker().pickImage(
                                                      source: ImageSource.gallery,
                                                      maxWidth: 900,
                                                      maxHeight: 900,
                                                      imageQuality: 88,
                                                    );
                                                    if (picked != null) {
                                                      final coversDir = Directory('$_docsDir/custom_covers');
                                                      if (!await coversDir.exists()) {
                                                        await coversDir.create(recursive: true);
                                                      }
                                                      final hash = track.path.hashCode.abs();
                                                      final ts = DateTime.now().millisecondsSinceEpoch;
                                                      final dest = File('${coversDir.path}/cov_${hash}_$ts.jpg');
                                                      await File(picked.path).copy(dest.path);
                                                      setSheetState(() {
                                                        tempCover = dest.path;
                                                        coverStatusMsg = 'Portada elegida de galería';
                                                      });
                                                    }
                                                  } catch (_) {
                                                    _showSnack('No se pudo abrir la galería.');
                                                  }
                                                },
                                          icon: Icon(Icons.photo_library_rounded, size: 15, color: acc),
                                          label: Text('Galería', style: TextStyle(color: _text, fontSize: 12)),
                                        ),
                                      ],
                                    ),
                                    if (coverStatusMsg != null) ...[
                                      const SizedBox(height: 5),
                                      Text(
                                        coverStatusMsg!,
                                        style: TextStyle(fontSize: 11, color: acc, fontWeight: FontWeight.w500),
                                      ),
                                    ],
                                    if (hasCustomCover)
                                      Align(
                                        alignment: Alignment.centerLeft,
                                        child: TextButton(
                                          style: TextButton.styleFrom(
                                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                            minimumSize: Size.zero,
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                          ),
                                          onPressed: () => setSheetState(() {
                                            tempCover = '';
                                            coverStatusMsg = null;
                                          }),
                                          child: Text('Quitar portada', style: TextStyle(color: _subtext, fontSize: 11)),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),

                          TextField(
                            controller: titleCtrl,
                            style: TextStyle(color: _text, fontSize: 14),
                            decoration: InputDecoration(
                              labelText: 'Título',
                              labelStyle: TextStyle(color: _subtext),
                              filled: true,
                              fillColor: _surfaceAlt,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(14),
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: artistCtrl,
                            style: TextStyle(color: _text, fontSize: 14),
                            decoration: InputDecoration(
                              labelText: 'Artista',
                              labelStyle: TextStyle(color: _subtext),
                              filled: true,
                              fillColor: _surfaceAlt,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(14),
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),

                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx),
                                child: Text('Cancelar', style: TextStyle(color: _subtext)),
                              ),
                              const SizedBox(width: 8),
                              FilledButton(
                                style: FilledButton.styleFrom(backgroundColor: acc),
                                onPressed: () async {
                                  final newTitle = titleCtrl.text.trim();
                                  final newArtist = artistCtrl.text.trim();
                                  setState(() {
                                    if (newTitle.isNotEmpty) track.title = newTitle;
                                    if (newArtist.isNotEmpty) track.artist = newArtist;
                                    if (tempCover == '') {
                                      track.coverPath = null;
                                    } else if (tempCover != null) {
                                      CoverColorExtractor.invalidate(tempCover!);
                                      track.coverPath = tempCover;
                                    }
                                    _trackOverrides[track.path] = {
                                      'title': track.title,
                                      'artist': track.artist,
                                      'coverPath': track.coverPath ?? '',
                                    };
                                  });
                                  await _savePrefs();
                                  unawaited(_saveCachedLibrary(_allTracks));
                                  if (!track.isOnline &&
                                      (track.ext == 'M4A' || track.ext == 'MP4')) {
                                    final tPath = track.path;
                                    final tTitle = track.title;
                                    final tArtist = track.artist;
                                    final tCover = track.coverPath;
                                    unawaited(
                                      Isolate.run(
                                        () => Mp4TagEmbedder.embedTags(
                                          filePath: tPath,
                                          title: tTitle,
                                          artist: tArtist,
                                          coverPath: tCover,
                                        ),
                                      ).catchError((_) => false),
                                    );
                                  }
                                  if (_currentTrack?.path == track.path) {
                                    if (!identical(_currentTrack, track)) {
                                      setState(() {
                                        _currentTrack!.title = track.title;
                                        _currentTrack!.artist = track.artist;
                                        _currentTrack!.coverPath = track.coverPath;
                                      });
                                    }
                                    final Uri? art = (track.coverPath != null && File(track.coverPath!).existsSync())
                                        ? Uri.file(track.coverPath!)
                                        : _defaultLogoUri;
                                    _audioHandler.updateCurrentMetadata(
                                      track.path,
                                      title: track.title,
                                      artist: track.artist,
                                      artUri: art,
                                    );
                                    await _refreshDynamicColorFor(track);
                                  }
                                  if (ctx.mounted) Navigator.pop(ctx);
                                  _showSnack('Cambios guardados.');
                                },
                                child: const Text('Guardar', style: TextStyle(color: Colors.white)),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  // --- Editor de letra de la cancion (soporta texto plano o formato .lrc sincronizado) ---

  Future<void> _showEditLyricsDialog(MediaTrack track) async {
    String initialText = _customLyrics[track.path] ?? '';
    if (initialText.isEmpty) {
      try {
        final lrc = File('${pathWithoutExtension(track.path)}.lrc');
        if (await lrc.exists()) initialText = await lrc.readAsString();
      } catch (_) {}
    }

    final ctrl = TextEditingController(text: initialText);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: _surface,
        title: Text('Letra de la canción', style: TextStyle(color: _text, fontWeight: FontWeight.w600, fontSize: 17)),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Pega la letra normal o en formato sincronizado [00:15.00] Línea...',
                style: TextStyle(color: _subtext, fontSize: 11),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: ctrl,
                maxLines: 9,
                style: TextStyle(color: _text, fontSize: 13),
                decoration: InputDecoration(
                  hintText: 'Pega aquí la letra...',
                  hintStyle: TextStyle(color: _subtext),
                  filled: true,
                  fillColor: _surfaceAlt,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          if (initialText.isNotEmpty)
            TextButton(
              onPressed: () {
                setState(() {
                  _customLyrics.remove(track.path);
                  _lyricsAutoSkipped.add(track.path);
                  _currentLyrics = [];
                });
                _savePrefs();
                Navigator.pop(ctx);
                _showSnack('Letra eliminada.');
              },
              child: Text('Borrar', style: TextStyle(color: _subtext)),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('Cancelar', style: TextStyle(color: _subtext)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: _playerAccent),
            onPressed: () {
              final raw = ctrl.text.trim();
              setState(() {
                if (raw.isEmpty) {
                  _customLyrics.remove(track.path);
                  _currentLyrics = [];
                } else {
                  _customLyrics[track.path] = raw;
                  _currentLyrics = LyricsParser.parse(raw);
                }
                _lastScrolledLyricIdx = -1;
              });
              _savePrefs();
              Navigator.pop(ctx);
              _showSnack('Letra guardada.');
            },
            child: const Text('Guardar', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  // --- Menu radial estilo Pinterest al mantener presionado ---

  List<_RadialMenuAction> _buildRadialActionsFor(MediaTrack track) {
    final isFav = _favorites.contains(track.path);
    final isPriv = _privatePaths.contains(track.path);
    final actions = <_RadialMenuAction>[];

    if (!track.isVideo) {
      actions.add(
        _RadialMenuAction(
          icon: Icons.playlist_play_rounded,
          label: 'Reproducir siguiente',
          onSelect: () => _playNextInQueue(track),
        ),
      );
      actions.add(
        _RadialMenuAction(
          icon: Icons.queue_music_rounded,
          label: 'Agregar al final de la cola',
          onSelect: () => _appendToQueue(track),
        ),
      );
      actions.add(
        _RadialMenuAction(
          icon: Icons.playlist_add_rounded,
          label: 'Agregar a una lista',
          onSelect: () {
            if (track.isOnline) _rememberOnlineTrack(track);
            _showAddToPlaylistDialog(track.path);
          },
        ),
      );
      if (track.isOnline) {
        final audioDone = _isOnlineTrackDownloaded(track);
        final videoDone = _isOnlineVideoDownloaded(track);
        actions.add(
          _RadialMenuAction(
            icon: Icons.ondemand_video_rounded,
            label: 'Ver video en línea',
            onSelect: () => _playTrack(
              _asOnlineVideoTrack(track),
              [_asOnlineVideoTrack(track)],
              openSheet: true,
            ),
          ),
        );
        actions.add(
          _RadialMenuAction(
            icon: audioDone ? Icons.download_done_rounded : Icons.download_rounded,
            label: audioDone ? 'Audio ya en Música' : 'Descargar solo audio',
            onSelect: () => _downloadOnlineTrack(track),
          ),
        );
        actions.add(
          _RadialMenuAction(
            icon: videoDone ? Icons.download_done_rounded : Icons.videocam_rounded,
            label: videoDone ? 'Video ya en Videos' : 'Descargar video',
            onSelect: () => _downloadOnlineVideoTrack(track),
          ),
        );
      } else {
        actions.add(
          _RadialMenuAction(
            icon: Icons.edit_rounded,
            label: 'Editar canción',
            onSelect: () => _showEditTrackSheet(track),
          ),
        );
      }
    }

    actions.add(
      _RadialMenuAction(
        icon: isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        label: isFav ? 'Quitar de Favoritos' : 'Guardar en Favoritos',
        iconColor: isFav ? _accent : null,
        onSelect: () => _toggleFavorite(track.path, track: track),
      ),
    );

    if (!track.isOnline) {
      actions.add(
        _RadialMenuAction(
          icon: isPriv ? Icons.visibility_rounded : Icons.lock_outline_rounded,
          label: isPriv ? 'Sacar de Zona Privada' : 'Mover a Zona Privada',
          onSelect: () => isPriv ? _removeFromPrivate(track.path) : _moveToPrivate(track.path),
        ),
      );
      actions.add(
        _RadialMenuAction(
          icon: Icons.delete_outline_rounded,
          label: 'Eliminar del dispositivo',
          iconColor: const Color(0xFFFF5252),
          isDestructive: true,
          onSelect: () => _confirmDeleteTrack(track),
        ),
      );
    }

    return actions;
  }

  void _openRadialTrackMenu(MediaTrack track, Offset globalPos) {
    final actions = _buildRadialActionsFor(track);
    if (actions.isEmpty) return;

    final mq = MediaQuery.of(context);
    final size = mq.size;
    final pad = mq.padding;
    final topSafe = pad.top + 132.0; // Espacio reservado arriba para el nombre de la cancion + etiqueta
    final bottomSafe = size.height - pad.bottom - 44.0;
    const edgeMargin = 42.0;

    final n = actions.length;
    late Offset ringCenter;
    final buttonCenters = <Offset>[];

    if (n <= 4) {
      // Arco elegante estilo Pinterest (para videos locales con 3 opciones)
      const double radius = 94.0;
      ringCenter = Offset(
        globalPos.dx.clamp(edgeMargin + 12.0, size.width - edgeMargin - 12.0),
        globalPos.dy.clamp(topSafe + 34.0, bottomSafe - 34.0),
      );
      final horizBias = ((size.width / 2.0 - ringCenter.dx) / max(1.0, size.width / 2.0)).clamp(-1.0, 1.0);
      final openUp = ringCenter.dy > topSafe + radius + 30.0;
      final baseAngle = openUp ? (-pi / 2.0 + horizBias * 0.58) : (pi / 2.0 - horizBias * 0.58);
      const double step = 0.78;
      final startAngle = baseAngle - ((n - 1) * step) / 2.0;

      for (int i = 0; i < n; i++) {
        final a = startAngle + i * step;
        buttonCenters.add(
          Offset(
            ringCenter.dx + cos(a) * radius,
            ringCenter.dy + sin(a) * radius,
          ),
        );
      }
      // Empujar el arco suavemente hacia dentro si algun circulo tocara un borde
      double shiftX = 0.0;
      double shiftY = 0.0;
      for (final p in buttonCenters) {
        if (p.dx < edgeMargin) shiftX = max(shiftX, edgeMargin - p.dx);
        if (p.dx > size.width - edgeMargin) shiftX = min(shiftX, (size.width - edgeMargin) - p.dx);
        if (p.dy < topSafe) shiftY = max(shiftY, topSafe - p.dy);
        if (p.dy > bottomSafe) shiftY = min(shiftY, bottomSafe - p.dy);
      }
      if (shiftX != 0.0 || shiftY != 0.0) {
        for (int i = 0; i < buttonCenters.length; i++) {
          buttonCenters[i] = buttonCenters[i] + Offset(shiftX, shiftY);
        }
      }
    } else {
      // Circulo completo alrededor del toque (para canciones locales y resultados en linea)
      final radius = min(102.0, (size.width - 104.0) / 2.0).clamp(84.0, 102.0);
      final minX = radius + edgeMargin;
      final maxX = size.width - radius - edgeMargin;
      final minY = topSafe + radius + 12.0;
      final maxY = bottomSafe - radius - 8.0;

      final cx = minX <= maxX ? globalPos.dx.clamp(minX, maxX) : size.width / 2.0;
      final cy = minY <= maxY ? globalPos.dy.clamp(minY, maxY) : (topSafe + bottomSafe) / 2.0;
      ringCenter = Offset(cx, cy);

      for (int i = 0; i < n; i++) {
        final a = -pi / 2.0 + (2.0 * pi * i / n);
        buttonCenters.add(
          Offset(
            ringCenter.dx + cos(a) * radius,
            ringCenter.dy + sin(a) * radius,
          ),
        );
      }
    }

    HapticFeedback.mediumImpact();
    _radialMenuNotifier.value = _RadialMenuState(
      track: track,
      anchor: globalPos,
      ringCenter: ringCenter,
      fingerPos: globalPos,
      actions: actions,
      buttonCenters: buttonCenters,
      hoveredIndex: -1,
    );
    _radialOpenCtrl.forward(from: 0.0);
    if (!_radialFloatCtrl.isAnimating) {
      _radialFloatCtrl.repeat();
    }
  }

  int _hitTestRadialButton(_RadialMenuState state, Offset globalPos) {
    int bestIdx = -1;
    double bestDist = 48.0; // Radio comodo de deteccion al arrastrar el dedo
    for (int i = 0; i < state.buttonCenters.length; i++) {
      final d = (globalPos - state.buttonCenters[i]).distance;
      if (d < bestDist) {
        bestDist = d;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  void _updateRadialTrackMenu(Offset globalPos) {
    final state = _radialMenuNotifier.value;
    if (state == null) return;
    final hit = _hitTestRadialButton(state, globalPos);
    if (hit != state.hoveredIndex) {
      if (hit >= 0) {
        HapticFeedback.selectionClick();
      }
    }
    _radialMenuNotifier.value = state.copyWith(
      fingerPos: globalPos,
      hoveredIndex: hit,
    );
  }

  void _endRadialTrackMenu(Offset globalPos) {
    final state = _radialMenuNotifier.value;
    if (state == null) return;
    final hit = _hitTestRadialButton(state, globalPos);
    if (hit >= 0 && hit < state.actions.length) {
      final action = state.actions[hit];
      HapticFeedback.mediumImpact();
      _closeRadialTrackMenu();
      action.onSelect();
      return;
    }
    // Si solto el dedo casi en el mismo sitio sin arrastrar, dejarlo abierto para tocar un circulo o fuera para cerrar
    final moved = (globalPos - state.anchor).distance;
    if (moved < 28.0) {
      _radialMenuNotifier.value = state.copyWith(hoveredIndex: -1);
      return;
    }
    _closeRadialTrackMenu();
  }

  void _closeRadialTrackMenu() {
    if (_radialMenuNotifier.value == null) return;
    _radialFloatCtrl.stop();
    _radialOpenCtrl.reset();
    _radialMenuNotifier.value = null;
  }

  Widget _buildRadialTrackMenuOverlay(_RadialMenuState state) {
    final track = state.track;
    final pad = MediaQuery.of(context).padding;
    final acc = _accent;
    final hoveredAction = (state.hoveredIndex >= 0 && state.hoveredIndex < state.actions.length)
        ? state.actions[state.hoveredIndex]
        : null;

    Widget trackThumb;
    final coverFile = (!track.isVideo && track.coverPath != null) ? File(track.coverPath!) : null;
    if (coverFile != null && coverFile.existsSync()) {
      trackThumb = ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.file(
          coverFile,
          width: 40,
          height: 40,
          fit: BoxFit.cover,
          cacheWidth: 120,
          gaplessPlayback: true,
        ),
      );
    } else if (track.remoteArtUrl != null && track.remoteArtUrl!.isNotEmpty) {
      trackThumb = ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.network(
          track.remoteArtUrl!,
          width: 40,
          height: 40,
          fit: BoxFit.cover,
          cacheWidth: 120,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => Container(
            width: 40,
            height: 40,
            color: withA(acc, 0.24),
            child: Icon(track.isVideo ? Icons.movie_rounded : Icons.music_note_rounded, color: acc, size: 20),
          ),
        ),
      );
    } else {
      trackThumb = Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: withA(acc, 0.24),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(
          track.isVideo ? Icons.play_circle_fill_rounded : Icons.music_note_rounded,
          color: acc,
          size: 22,
        ),
      );
    }

    return Positioned.fill(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _closeRadialTrackMenu,
        onPanStart: (d) => _updateRadialTrackMenu(d.globalPosition),
        onPanUpdate: (d) => _updateRadialTrackMenu(d.globalPosition),
        onPanEnd: (_) {
          final cur = _radialMenuNotifier.value;
          if (cur == null) return;
          if (cur.hoveredIndex >= 0 && cur.hoveredIndex < cur.actions.length) {
            final act = cur.actions[cur.hoveredIndex];
            HapticFeedback.mediumImpact();
            _closeRadialTrackMenu();
            act.onSelect();
          } else {
            _radialMenuNotifier.value = cur.copyWith(hoveredIndex: -1);
          }
        },
        child: AnimatedBuilder(
          animation: Listenable.merge([_radialOpenCtrl, _radialFloatCtrl]),
          builder: (context, _) {
            final openT = Curves.easeOutBack.transform(_radialOpenCtrl.value.clamp(0.0, 1.0));
            final fadeT = Curves.easeOut.transform(_radialOpenCtrl.value.clamp(0.0, 1.0));
            final phase = _radialFloatCtrl.value * 2.0 * pi;

            return Stack(
              children: [
                // Fondo oscurecido elegante tipo Pinterest
                Positioned.fill(
                  child: Container(
                    color: withA(Colors.black, 0.72 * fadeT),
                  ),
                ),

                // Aro sutil donde dejaste presionado el dedo
                Positioned(
                  left: state.anchor.dx - 24,
                  top: state.anchor.dy - 24,
                  child: IgnorePointer(
                    child: Transform.scale(
                      scale: (0.6 + 0.4 * fadeT),
                      child: Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: withA(Colors.white, 0.08 * fadeT),
                          border: Border.all(
                            color: withA(Colors.white, 0.32 * fadeT),
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                // Tarjeta flotante superior para saber exactamente que cancion o video elegiste
                // + etiqueta dinamica que SOLO aparece cuando arrastras el dedo sobre un circulo
                Positioned(
                  left: 16,
                  right: 16,
                  top: pad.top + 12,
                  child: IgnorePointer(
                    child: Opacity(
                      opacity: fadeT,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(18),
                            child: BackdropFilter(
                              filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                                decoration: BoxDecoration(
                                  color: withA(const Color(0xFF1A1A24), 0.86),
                                  borderRadius: BorderRadius.circular(18),
                                  border: Border.all(color: withA(Colors.white, 0.18)),
                                  boxShadow: [
                                    BoxShadow(
                                      color: withA(Colors.black, 0.40),
                                      blurRadius: 18,
                                      offset: const Offset(0, 6),
                                    ),
                                  ],
                                ),
                                child: Row(
                                  children: [
                                    trackThumb,
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            track.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          const SizedBox(height: 1),
                                          Text(
                                            track.isVideo ? '${track.folder} · ${track.ext}' : track.artist,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: withA(Colors.white, 0.70),
                                              fontSize: 11.5,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          AnimatedSwitcher(
                            duration: const Duration(milliseconds: 140),
                            transitionBuilder: (child, anim) => FadeTransition(
                              opacity: anim,
                              child: ScaleTransition(
                                scale: Tween<double>(begin: 0.88, end: 1.0).animate(anim),
                                child: child,
                              ),
                            ),
                            child: hoveredAction != null
                                ? Container(
                                    key: ValueKey<String>(hoveredAction.label),
                                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                                    decoration: BoxDecoration(
                                      color: hoveredAction.isDestructive
                                          ? const Color(0xFFE53935)
                                          : acc,
                                      borderRadius: BorderRadius.circular(20),
                                      boxShadow: [
                                        BoxShadow(
                                          color: withA(
                                            hoveredAction.isDestructive
                                                ? const Color(0xFFE53935)
                                                : acc,
                                            0.50,
                                          ),
                                          blurRadius: 16,
                                          offset: const Offset(0, 4),
                                        ),
                                      ],
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(hoveredAction.icon, size: 16, color: Colors.white),
                                        const SizedBox(width: 7),
                                        Text(
                                          hoveredAction.label,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ],
                                    ),
                                  )
                                : const SizedBox(key: ValueKey<String>('empty_radial_lbl'), height: 34),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // Circulitos flotantes con animacion de despliegue y movimiento organico
                for (int i = 0; i < state.actions.length; i++) ...[
                  () {
                    final act = state.actions[i];
                    final targetPos = state.buttonCenters[i];
                    final isHovered = state.hoveredIndex == i;
                    final stagger = ((_radialOpenCtrl.value - i * 0.035) / 0.72).clamp(0.0, 1.0);
                    final itemT = Curves.easeOutBack.transform(stagger);
                    final curX = ui.lerpDouble(state.anchor.dx, targetPos.dx, itemT)!;
                    final curY = ui.lerpDouble(state.anchor.dy, targetPos.dy, itemT)!;
                    // Movimiento suave tipo burbuja mientras estan abiertos (se detiene en el seleccionado)
                    final bobX = isHovered ? 0.0 : cos(phase + i * 1.1) * 2.2 * fadeT;
                    final bobY = isHovered ? 0.0 : sin(phase + i * 1.3) * 3.0 * fadeT;
                    final btnBg = isHovered
                        ? (act.isDestructive ? const Color(0xFFE53935) : acc)
                        : const Color(0xFF2B2B34);
                    final iconCol = isHovered
                        ? Colors.white
                        : (act.iconColor ?? Colors.white);
                    const double btnSize = 54.0;

                    return Positioned(
                      left: (curX + bobX) - btnSize / 2.0,
                      top: (curY + bobY) - btnSize / 2.0,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          HapticFeedback.mediumImpact();
                          _closeRadialTrackMenu();
                          act.onSelect();
                        },
                        child: AnimatedScale(
                          scale: (isHovered ? 1.24 : (state.hoveredIndex >= 0 ? 0.92 : 1.0)) *
                              (0.25 + 0.75 * openT.clamp(0.0, 1.15)),
                          duration: const Duration(milliseconds: 130),
                          curve: Curves.easeOutCubic,
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 130),
                            width: btnSize,
                            height: btnSize,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: btnBg,
                              border: Border.all(
                                color: isHovered
                                    ? withA(Colors.white, 0.85)
                                    : withA(Colors.white, 0.16),
                                width: isHovered ? 2.0 : 1.1,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: isHovered
                                      ? withA(
                                          act.isDestructive ? const Color(0xFFE53935) : acc,
                                          0.55,
                                        )
                                      : withA(Colors.black, 0.50),
                                  blurRadius: isHovered ? 22 : 14,
                                  offset: const Offset(0, 5),
                                ),
                              ],
                            ),
                            child: Icon(act.icon, color: iconCol, size: 24),
                          ),
                        ),
                      ),
                    );
                  }(),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  // --- Menu de opciones por cancion ---

  Future<void> _showTrackOptionsSheet(MediaTrack track) async {
    final isFav = _favorites.contains(track.path);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => ClipRRect(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 20),
            decoration: BoxDecoration(
              color: withA(_surface, widget.darkMode ? 0.92 : 0.96),
              borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
              border: Border(
                top: BorderSide(color: withA(Colors.white, widget.darkMode ? 0.18 : 0.85)),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(color: withA(_text, 0.25), borderRadius: BorderRadius.circular(2)),
                ),
                ListTile(
                  title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _text, fontWeight: FontWeight.w700, fontSize: 15)),
                  subtitle: Text(track.artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _subtext, fontSize: 12)),
                ),
                Divider(height: 1, color: _border),
                if (!track.isVideo) ...[
                  ListTile(
                    leading: Icon(Icons.playlist_play_rounded, color: _accent),
                    title: Text('Reproducir siguiente', style: TextStyle(color: _text, fontSize: 14)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _playNextInQueue(track);
                    },
                  ),
                  ListTile(
                    leading: Icon(Icons.queue_music_rounded, color: _subtext),
                    title: Text('Agregar al final de la cola', style: TextStyle(color: _text, fontSize: 14)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _appendToQueue(track);
                    },
                  ),
                  ListTile(
                    leading: Icon(Icons.playlist_add_rounded, color: _subtext),
                    title: Text('Agregar a una lista', style: TextStyle(color: _text, fontSize: 14)),
                    onTap: () {
                      if (track.isOnline) _rememberOnlineTrack(track);
                      Navigator.pop(ctx);
                      _showAddToPlaylistDialog(track.path);
                    },
                  ),
                  if (track.isOnline) ...[
                    ListTile(
                      leading: Icon(Icons.ondemand_video_rounded, color: _accent),
                      title: Text('Ver video en línea', style: TextStyle(color: _text, fontSize: 14)),
                      onTap: () {
                        Navigator.pop(ctx);
                        _playTrack(_asOnlineVideoTrack(track), [_asOnlineVideoTrack(track)], openSheet: true);
                      },
                    ),
                    ListTile(
                      leading: Icon(
                        _isOnlineTrackDownloaded(track) ? Icons.download_done_rounded : Icons.download_rounded,
                        color: _accent,
                      ),
                      title: Text(
                        _isOnlineTrackDownloaded(track) ? 'Audio ya en Música' : 'Descargar solo audio (Música)',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        _downloadOnlineTrack(track);
                      },
                    ),
                    ListTile(
                      leading: Icon(
                        _isOnlineVideoDownloaded(track) ? Icons.download_done_rounded : Icons.videocam_rounded,
                        color: _accent,
                      ),
                      title: Text(
                        _isOnlineVideoDownloaded(track) ? 'Video ya en Videos' : 'Descargar video (Videos)',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        _downloadOnlineVideoTrack(track);
                      },
                    ),
                  ],
                  if (!track.isOnline)
                    ListTile(
                      leading: Icon(Icons.edit_rounded, color: _subtext),
                      title: Text('Editar nombre, artista y portada', style: TextStyle(color: _text, fontSize: 14)),
                      onTap: () {
                        Navigator.pop(ctx);
                        _showEditTrackSheet(track);
                      },
                    ),
                ],
                ListTile(
                  leading: Icon(isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded, color: isFav ? _accent : _subtext),
                  title: Text(isFav ? 'Quitar de Favoritos' : 'Guardar en Favoritos', style: TextStyle(color: _text, fontSize: 14)),
                  onTap: () {
                    Navigator.pop(ctx);
                    _toggleFavorite(track.path, track: track);
                  },
                ),
                if (!track.isOnline) ...[
                  ListTile(
                    leading: Icon(Icons.lock_outline_rounded, color: _subtext),
                    title: Text('Mover a Zona Privada', style: TextStyle(color: _text, fontSize: 14)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _moveToPrivate(track.path);
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.delete_outline_rounded, color: Color(0xFFE53935)),
                    title: const Text('Eliminar del dispositivo', style: TextStyle(color: Color(0xFFE53935), fontSize: 14, fontWeight: FontWeight.w600)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _confirmDeleteTrack(track);
                    },
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  // --- Favoritos, playlists, velocidad, temporizador ---

  void _toggleFavorite(String path, {MediaTrack? track}) {
    if (track != null && track.isOnline) _rememberOnlineTrack(track);
    setState(() {
      if (_favorites.contains(path)) {
        _favorites.remove(path);
        _showSnack('Quitado de Favoritos.');
      } else {
        _favorites.add(path);
        _showSnack('Guardado en Favoritos.');
      }
    });
    _savePrefs();
  }

  void _moveToPrivate(String path) {
    setState(() => _privatePaths.add(path));
    _savePrefs();
    _showSnack('Movido a Zona Privada.');
  }

  void _removeFromPrivate(String path) {
    setState(() => _privatePaths.remove(path));
    _savePrefs();
    _showSnack('Devuelto a tu biblioteca.');
  }

  Future<void> _showCreatePlaylistDialog({String? initialTrackPath}) async {
    final ctrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: _surface,
        title: Text('Nueva lista', style: TextStyle(color: _text, fontWeight: FontWeight.w600)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: TextStyle(color: _text),
          decoration: InputDecoration(
            hintText: 'Ej: Noche, Chill, Gym',
            hintStyle: TextStyle(color: _subtext),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('Cancelar', style: TextStyle(color: _subtext)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: _accent),
            onPressed: () {
              final name = ctrl.text.trim();
              if (name.isEmpty) return;
              setState(() {
                _playlists.putIfAbsent(name, () => []);
                if (initialTrackPath != null && !_playlists[name]!.contains(initialTrackPath)) {
                  _playlists[name]!.add(initialTrackPath);
                } else {
                  _musicFilter = 'PL::$name';
                }
              });
              _savePrefs();
              Navigator.pop(ctx);
              _showSnack('Lista "$name" creada.');
            },
            child: const Text('Crear', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  Future<void> _showAddToPlaylistDialog(String trackPath) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final names = _playlists.keys.toList()..sort();
        return AlertDialog(
          backgroundColor: _surface,
          title: Text('Agregar a lista', style: TextStyle(color: _text, fontWeight: FontWeight.w600)),
          content: SizedBox(
            width: 300,
            child: names.isEmpty
                ? Text('Crea tu primera lista abajo.', style: TextStyle(color: _subtext, fontSize: 13))
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: names.length,
                    itemBuilder: (_, i) {
                      final n = names[i];
                      final exists = _playlists[n]!.contains(trackPath);
                      return ListTile(
                        leading: Icon(
                          exists ? Icons.check_circle_rounded : Icons.queue_music_rounded,
                          color: exists ? _accent : _subtext,
                        ),
                        title: Text(n, style: TextStyle(color: _text, fontWeight: FontWeight.w500)),
                        onTap: () {
                          setState(() {
                            if (exists) {
                              _playlists[n]!.remove(trackPath);
                              _showSnack('Quitada de "$n".');
                            } else {
                              _playlists[n]!.add(trackPath);
                              _showSnack('Agregada a "$n".');
                            }
                          });
                          _savePrefs();
                          Navigator.pop(ctx);
                        },
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text('Cerrar', style: TextStyle(color: _subtext)),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: _accent),
              onPressed: () {
                Navigator.pop(ctx);
                _showCreatePlaylistDialog(initialTrackPath: trackPath);
              },
              icon: const Icon(Icons.add_rounded, size: 18, color: Colors.white),
              label: const Text('Nueva', style: TextStyle(color: Colors.white)),
            ),
          ],
        );
      },
    );
  }

  Future<void> _showSpeedDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: _surface,
        title: Text('Velocidad', style: TextStyle(color: _text, fontWeight: FontWeight.w600)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: kSpeedOptions.map((s) {
            final active = (_speed - s).abs() < 0.01;
            return ListTile(
              title: Text(
                '${s == s.roundToDouble() ? s.toInt() : s}x${s == 1.0 ? ' (Normal)' : ''}',
                style: TextStyle(
                  color: active ? _playerAccent : _text,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
              trailing: active ? Icon(Icons.check_rounded, color: _playerAccent) : null,
              onTap: () {
                setState(() => _speed = s);
                _audioHandler.setSpeedLive(s);
                Navigator.pop(ctx);
              },
            );
          }).toList(),
        ),
      ),
    );
  }

  Future<void> _showSleepTimerDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: _surface,
        title: Text('Temporizador', style: TextStyle(color: _text, fontWeight: FontWeight.w600)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [5, 15, 30, 60, 0].map((m) {
            return ListTile(
              title: Text(
                m == 0 ? 'Desactivar' : '$m minutos',
                style: TextStyle(color: _text),
              ),
              onTap: () {
                setState(() => _sleepRemainingSec = m * 60);
                Navigator.pop(ctx);
                _showSnack(m == 0 ? 'Temporizador apagado.' : 'Se pausará en $m min.');
              },
            );
          }).toList(),
        ),
      ),
    );
  }

  // --- Logo, Portada clasica, Disco de Vinilo girando y Panel de Letras ---

  Widget _buildLogoAvatar(double size) {
    if (_hasLogoAsset) {
      return Container(
        width: size,
        height: size,
        padding: const EdgeInsets.all(2),
        decoration: const BoxDecoration(
          color: Colors.white,
          shape: BoxShape.circle,
        ),
        child: ClipOval(
          child: Image.asset(
            'assets/logo.png',
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => Icon(Icons.headphones_rounded, color: _accent, size: size * 0.55),
          ),
        ),
      );
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: withA(_accent, 0.2),
        shape: BoxShape.circle,
      ),
      child: Icon(Icons.headphones_rounded, color: _accent, size: size * 0.55),
    );
  }

  Widget _buildVinylDisc(MediaTrack? track, double size) {
    final acc = _playerAccent;
    final coverFile = (track?.coverPath != null) ? File(track!.coverPath!) : null;
    final labelSize = size * 0.44;

    Widget labelContent;
    if (coverFile != null && coverFile.existsSync()) {
      labelContent = ClipOval(
        child: Image.file(
          coverFile,
          width: labelSize,
          height: labelSize,
          fit: BoxFit.cover,
          cacheWidth: 320,
          gaplessPlayback: true,
        ),
      );
    } else if (track?.remoteArtUrl != null && track!.remoteArtUrl!.isNotEmpty) {
      labelContent = ClipOval(
        child: Image.network(
          track.remoteArtUrl!,
          width: labelSize,
          height: labelSize,
          fit: BoxFit.cover,
          cacheWidth: 320,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => Icon(Icons.headphones_rounded, color: Colors.white, size: labelSize * 0.45),
        ),
      );
    } else if (_hasLogoAsset) {
      labelContent = Container(
        width: labelSize,
        height: labelSize,
        padding: const EdgeInsets.all(6),
        decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
        child: ClipOval(child: Image.asset('assets/logo.png', fit: BoxFit.contain)),
      );
    } else {
      labelContent = Container(
        width: labelSize,
        height: labelSize,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [acc, Color.lerp(acc, Colors.black, 0.35) ?? acc],
          ),
        ),
        child: Icon(Icons.headphones_rounded, color: Colors.white, size: labelSize * 0.45),
      );
    }

    return AnimatedScale(
      scale: _isPlaying ? 1.0 : 0.94,
      duration: const Duration(milliseconds: 340),
      curve: Curves.easeOutCubic,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: withA(acc, _isPlaying ? 0.36 : 0.12),
              blurRadius: _isPlaying ? 34 : 18,
              offset: const Offset(0, 12),
            ),
            BoxShadow(
              color: withA(Colors.black, 0.55),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            RotationTransition(
              turns: _vinylController,
              child: Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const RadialGradient(
                    colors: [
                      Color(0xFF22222A),
                      Color(0xFF101016),
                      Color(0xFF1A1A22),
                      Color(0xFF0A0A0E),
                    ],
                    stops: [0.22, 0.48, 0.72, 1.0],
                  ),
                  border: Border.all(color: withA(Colors.white, 0.14), width: 1.5),
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    // Surcos finos del vinilo
                    for (final factor in [0.88, 0.76, 0.64, 0.54])
                      Container(
                        width: size * factor,
                        height: size * factor,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: withA(Colors.white, 0.06), width: 1),
                        ),
                      ),
                    // Etiqueta central con portada o logo
                    Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: withA(acc, 0.65), width: 2),
                      ),
                      child: labelContent,
                    ),
                    // Orificio central del vinilo
                    Container(
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        color: _bg,
                        shape: BoxShape.circle,
                        border: Border.all(color: withA(Colors.white, 0.35), width: 1.5),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // Brillo diagonal fijo sobre el disco mientras gira
            IgnorePointer(
              child: Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: SweepGradient(
                    colors: [
                      Colors.transparent,
                      withA(Colors.white, 0.10),
                      Colors.transparent,
                      withA(Colors.white, 0.08),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBigCover(MediaTrack? track, double width, {double? height}) {
    final h = height ?? width;
    final acc = _playerAccent;
    final coverFile = (track?.coverPath != null) ? File(track!.coverPath!) : null;
    Widget inner;

    if (coverFile != null && coverFile.existsSync()) {
      inner = ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Image.file(
          coverFile,
          width: width,
          height: h,
          fit: BoxFit.cover,
          cacheWidth: 720,
          gaplessPlayback: true,
        ),
      );
    } else if (track?.remoteArtUrl != null && track!.remoteArtUrl!.isNotEmpty) {
      inner = ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Image.network(
          track.remoteArtUrl!,
          width: width,
          height: h,
          fit: BoxFit.cover,
          cacheWidth: 720,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => Container(
            width: width,
            height: h,
            color: _surfaceAlt,
            child: Icon(Icons.headphones_rounded, size: min(width, h) * 0.36, color: acc),
          ),
        ),
      );
    } else if (_hasLogoAsset) {
      inner = Container(
        width: width,
        height: h,
        padding: EdgeInsets.all(min(width, h) * 0.08),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Image.asset(
          'assets/logo.png',
          fit: BoxFit.contain,
        ),
      );
    } else {
      inner = Container(
        width: width,
        height: h,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              blendSolid(acc, _surfaceAlt, 0.16),
              _surfaceAlt,
            ],
          ),
          border: Border.all(color: withA(Colors.white, widget.darkMode ? 0.12 : 0.6)),
        ),
        child: Icon(Icons.headphones_rounded, size: min(width, h) * 0.36, color: acc),
      );
    }

    return AnimatedScale(
      scale: _isPlaying ? 1.0 : 0.97,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          boxShadow: [
            BoxShadow(
              color: withA(acc, _isPlaying ? 0.38 : 0.14),
              blurRadius: _isPlaying ? 34 : 18,
              spreadRadius: _isPlaying ? -2 : -6,
              offset: const Offset(0, 14),
            ),
            BoxShadow(
              color: withA(Colors.black, widget.darkMode ? 0.45 : 0.16),
              blurRadius: 24,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: inner,
      ),
    );
  }

  // --- Controles de reproduccion con vida y acabado Liquid Glass ---

  Widget _buildGlassCircleButton({
    required IconData icon,
    required VoidCallback onTap,
    double size = 50,
    double iconSize = 26,
    bool active = false,
    bool showActiveDot = false,
    Color? accentOverride,
  }) {
    final dark = widget.darkMode;
    final acc = accentOverride ?? _playerAccent;
    final fg = active
        ? (dark ? Colors.white : acc)
        : (dark ? withA(Colors.white, 0.90) : _text);

    return _SpringPressButton(
      onTap: onTap,
      pressedScale: 0.87,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: active
                    ? [
                        withA(acc, dark ? 0.42 : 0.28),
                        withA(acc, dark ? 0.18 : 0.12),
                      ]
                    : (dark
                        ? [
                            withA(Colors.white, 0.14),
                            withA(Colors.white, 0.04),
                          ]
                        : [
                            withA(Colors.white, 0.90),
                            withA(Colors.white, 0.55),
                          ]),
              ),
              border: Border.all(
                color: active
                    ? withA(acc, 0.65)
                    : (dark ? withA(Colors.white, 0.18) : withA(Colors.black, 0.08)),
                width: 1.15,
              ),
              boxShadow: [
                if (active)
                  BoxShadow(
                    color: withA(acc, 0.34),
                    blurRadius: 16,
                    spreadRadius: -2,
                  ),
                BoxShadow(
                  color: withA(Colors.black, dark ? 0.28 : 0.08),
                  blurRadius: 12,
                  offset: const Offset(0, 5),
                ),
              ],
            ),
            child: Icon(icon, size: iconSize, color: fg),
          ),
          if (showActiveDot) ...[
            const SizedBox(height: 5),
            AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              width: active ? 5 : 0,
              height: active ? 5 : 0,
              decoration: BoxDecoration(
                color: acc,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(color: withA(acc, 0.7), blurRadius: 6),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHeroPlayPauseOrb({double size = 74, double iconSize = 38, Color? accentOverride}) {
    final acc = accentOverride ?? _playerAccent;
    final lightTint = Color.lerp(acc, Colors.white, 0.34) ?? acc;
    final deepTint = Color.lerp(acc, Colors.black, 0.24) ?? acc;

    return _SpringPressButton(
      onTap: _togglePlayPause,
      pressedScale: 0.90,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            stops: const [0.0, 0.42, 1.0],
            colors: [lightTint, acc, deepTint],
          ),
          border: Border.all(
            color: withA(Colors.white, 0.45),
            width: 1.4,
          ),
          boxShadow: [
            BoxShadow(
              color: withA(acc, _isPlaying ? 0.62 : 0.34),
              blurRadius: _isPlaying ? 28 : 16,
              spreadRadius: _isPlaying ? 1 : -2,
              offset: const Offset(0, 8),
            ),
            BoxShadow(
              color: withA(Colors.black, 0.32),
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Positioned(
              top: 4,
              left: size * 0.20,
              right: size * 0.20,
              height: size * 0.28,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(size),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      withA(Colors.white, 0.38),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              switchInCurve: Curves.easeOutBack,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (child, anim) => ScaleTransition(
                scale: Tween<double>(begin: 0.65, end: 1.0).animate(anim),
                child: FadeTransition(opacity: anim, child: child),
              ),
              child: _loadingOnlineTrack
                  ? SizedBox(
                      key: const ValueKey<String>('loading'),
                      width: iconSize * 0.68,
                      height: iconSize * 0.68,
                      child: const CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
                    )
                  : Icon(
                      _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                      key: ValueKey<bool>(_isPlaying),
                      color: Colors.white,
                      size: iconSize,
                    ),
            ),
          ],
        ),
      ),
    );
  }

  // --- Construccion Principal ---

  @override
  Widget build(BuildContext context) {
    final safeBottom = MediaQuery.of(context).padding.bottom;
    final Widget? playerSheet = _currentTrack == null
        ? null
        : RepaintBoundary(
            child: Material(
              color: _bg,
              child: _currentTrack!.isVideo
                  ? _buildVideoPlayerSheet()
                  : _buildMusicPlayerSheet(),
            ),
          );

    return ValueListenableBuilder<bool>(
      valueListenable: _sheetOpenNotifier,
      builder: (context, sheetOpen, child) {
        return ValueListenableBuilder<_RadialMenuState?>(
          valueListenable: _radialMenuNotifier,
          builder: (context, radialState, _) {
            final radialOpen = radialState != null;
            return PopScope(
              canPop: !sheetOpen && !_videoFullscreen && !radialOpen,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop) {
                  if (_radialMenuNotifier.value != null) {
                    _closeRadialTrackMenu();
                  } else if (_videoFullscreen) {
                    _exitVideoFullscreen();
                  } else if (sheetOpen && _playerPageIndex == 0 && _currentTrack?.isVideo != true) {
                    _returnToPlayerFromLyrics();
                  } else if (sheetOpen) {
                    _closePlayerSheet();
                  }
                }
              },
              child: child!,
            );
          },
        );
      },
      child: Scaffold(
        backgroundColor: _bg,
        body: Stack(
          children: [
            // Ocultar el fondo y sus BackdropFilters cuando el reproductor ocupa el 100% de la pantalla
            ValueListenableBuilder<bool>(
              valueListenable: _sheetFullNotifier,
              builder: (context, fullyCovered, bgChild) {
                return Offstage(
                  offstage: fullyCovered && _currentTrack != null,
                  child: TickerMode(
                    enabled: !(fullyCovered && _currentTrack != null),
                    child: bgChild!,
                  ),
                );
              },
              child: Stack(
                children: [
                  SafeArea(
                    bottom: false,
                    child: _buildActiveTabBody(),
                  ),
                  Positioned(
                    left: 14,
                    right: 14,
                    bottom: safeBottom + 12,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_currentTrack != null) _buildMiniPlayerGlass(),
                        if (_currentTrack != null) const SizedBox(height: 10),
                        _buildLiquidGlassBottomNav(),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            // Animacion pura por GPU del reproductor sin reconstruir nada en cada frame
            if (playerSheet != null)
              AnimatedBuilder(
                animation: _sheetController,
                child: playerSheet,
                builder: (context, cachedSheet) {
                  final v = _sheetController.value;
                  if (v <= 0.001) return const SizedBox.shrink();
                  return FractionalTranslation(
                    translation: Offset(0, 1.0 - v),
                    child: cachedSheet,
                  );
                },
              ),

            // Menu radial estilo Pinterest (solo reconstruye esta capa al arrastrar el dedo)
            ValueListenableBuilder<_RadialMenuState?>(
              valueListenable: _radialMenuNotifier,
              builder: (context, radialState, _) {
                if (radialState == null) return const SizedBox.shrink();
                return _buildRadialTrackMenuOverlay(radialState);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _switchToTab(int idx, {bool animate = true}) {
    final target = idx.clamp(0, 4);
    if (_activeTab != target) {
      HapticFeedback.selectionClick();
      FocusScope.of(context).unfocus();
      setState(() => _activeTab = target);
    }
    if (_tabPageCtrl.hasClients) {
      final curPage = (_tabPageCtrl.page ?? _activeTab.toDouble()).round();
      if (curPage != target) {
        if (animate) {
          _tabPageCtrl.animateToPage(
            target,
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
          );
        } else {
          _tabPageCtrl.jumpToPage(target);
        }
      }
    }
  }

  Widget _buildActiveTabBody() {
    return PageView(
      controller: _tabPageCtrl,
      physics: const BouncingScrollPhysics(),
      onPageChanged: (idx) {
        if (_activeTab != idx) {
          HapticFeedback.selectionClick();
          FocusScope.of(context).unfocus();
          setState(() => _activeTab = idx);
        }
      },
      children: [
        _buildMediaListTab(isVideo: false),
        _buildOnlineSearchTab(),
        _buildMediaListTab(isVideo: true),
        _buildPrivateTab(),
        _buildSettingsTab(),
      ],
    );
  }

  // --- Pestana Buscador de Musica en Linea ---

  Widget _buildOnlineSearchTab() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  _buildLogoAvatar(40),
                  const SizedBox(width: 10),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'relaxPlayer',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _accent),
                      ),
                      Text(
                        'En línea',
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: _text),
                      ),
                    ],
                  ),
                ],
              ),
              IconButton(
                icon: Icon(Icons.equalizer_rounded, color: _eqEnabled ? _accent : _subtext, size: 23),
                tooltip: 'Ecualizador',
                onPressed: _showEqualizerSheet,
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Barra de busqueda en linea
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _onlineSearchCtrl,
                  textInputAction: TextInputAction.search,
                  style: TextStyle(color: _text, fontSize: 14),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: _searchOnlineMusic,
                  decoration: InputDecoration(
                    hintText: _onlineVideoMode ? 'Busca cualquier video...' : 'Busca cualquier canción o video...',
                    hintStyle: TextStyle(color: _subtext, fontSize: 13),
                    prefixIcon: Icon(Icons.search_rounded, color: _subtext, size: 20),
                    suffixIcon: _onlineSearchCtrl.text.isNotEmpty
                        ? IconButton(
                            icon: Icon(Icons.close_rounded, color: _subtext, size: 18),
                            onPressed: () {
                              _onlineSearchCtrl.clear();
                              setState(() {
                                _onlineResults = [];
                                _onlineError = null;
                              });
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: _surface,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 11, horizontal: 12),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: _border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: _border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: _accent),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _SpringPressButton(
                onTap: () => _searchOnlineMusic(_onlineSearchCtrl.text),
                child: Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: _accent,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: const Icon(Icons.arrow_forward_rounded, color: Colors.white, size: 22),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Selector rapido: reproducir como Audio (musica) o como Video en linea
          Row(
            children: [
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () {
                    if (_onlineVideoMode) {
                      HapticFeedback.selectionClick();
                      setState(() => _onlineVideoMode = false);
                    }
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    decoration: BoxDecoration(
                      color: !_onlineVideoMode ? _accent : _surface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: !_onlineVideoMode ? _accent : _border,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.headphones_rounded,
                          size: 16,
                          color: !_onlineVideoMode ? Colors.white : _subtext,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Solo audio',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: !_onlineVideoMode ? Colors.white : _text,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () {
                    if (!_onlineVideoMode) {
                      HapticFeedback.selectionClick();
                      setState(() => _onlineVideoMode = true);
                    }
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    decoration: BoxDecoration(
                      color: _onlineVideoMode ? _accent : _surface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: _onlineVideoMode ? _accent : _border,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.ondemand_video_rounded,
                          size: 16,
                          color: _onlineVideoMode ? Colors.white : _subtext,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Ver video',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: _onlineVideoMode ? Colors.white : _text,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          Expanded(
            child: _searchingOnline
                ? Center(
                    child: Padding(
                      padding: EdgeInsets.only(bottom: _bottomScrollClearance),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(color: _accent),
                          const SizedBox(height: 14),
                          Text('Buscando en línea...', style: TextStyle(fontSize: 13, color: _subtext)),
                        ],
                      ),
                    ),
                  )
                : _onlineResults.isEmpty
                    ? ListView(
                        padding: EdgeInsets.only(bottom: _bottomScrollClearance),
                        children: [
                          if (_onlineError != null) ...[
                            Container(
                              padding: const EdgeInsets.all(16),
                              margin: const EdgeInsets.only(bottom: 14),
                              decoration: BoxDecoration(
                                color: _surface,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: withA(_accent, 0.3)),
                              ),
                              child: Row(
                                children: [
                                  Icon(Icons.wifi_off_rounded, color: _accent, size: 24),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(_onlineError!, style: TextStyle(fontSize: 12, color: _text)),
                                  ),
                                ],
                              ),
                            ),
                          ],

                          // Busquedas recientes
                          if (_recentOnlineSearches.isNotEmpty) ...[
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text('Recientes', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _text)),
                                TextButton(
                                  onPressed: () {
                                    setState(() => _recentOnlineSearches.clear());
                                    _savePrefs();
                                  },
                                  child: Text('Limpiar', style: TextStyle(fontSize: 11, color: _subtext)),
                                ),
                              ],
                            ),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: _recentOnlineSearches.map((term) {
                                return InkWell(
                                  borderRadius: BorderRadius.circular(16),
                                  onTap: () {
                                    _onlineSearchCtrl.text = term;
                                    _searchOnlineMusic(term);
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                                    decoration: BoxDecoration(
                                      color: _surface,
                                      borderRadius: BorderRadius.circular(16),
                                      border: Border.all(color: _border),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Icons.history_rounded, size: 14, color: _subtext),
                                        const SizedBox(width: 6),
                                        Text(term, style: TextStyle(fontSize: 12, color: _text)),
                                      ],
                                    ),
                                  ),
                                );
                              }).toList(),
                            ),
                            const SizedBox(height: 18),
                          ],

                          // Explorar por estilo
                          Text('Explorar estilos', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _text)),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: kOnlineQuickGenres.map((genre) {
                              return InkWell(
                                borderRadius: BorderRadius.circular(18),
                                onTap: () {
                                  _onlineSearchCtrl.text = genre;
                                  _searchOnlineMusic(genre);
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: withA(_accent, 0.14),
                                    borderRadius: BorderRadius.circular(18),
                                    border: Border.all(color: withA(_accent, 0.32)),
                                  ),
                                  child: Text(
                                    genre,
                                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: _text),
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                          const SizedBox(height: 22),

                          // Tarjeta informativa limpia
                          Container(
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: _surface,
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: _border),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 44,
                                  height: 44,
                                  decoration: BoxDecoration(
                                    color: withA(_accent, 0.18),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Icon(Icons.public_rounded, color: _accent, size: 22),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text('Escucha sin descargar', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _text)),
                                      const SizedBox(height: 2),
                                      Text(
                                        'Mezcla canciones en línea en la misma cola con tus temas descargados, usando tu ecualizador y crossfade.',
                                        style: TextStyle(fontSize: 11, color: _subtext),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      )
                    : ListView.builder(
                        itemCount: _onlineResults.length,
                        itemExtent: 68,
                        cacheExtent: 340,
                        addAutomaticKeepAlives: false,
                        padding: EdgeInsets.only(bottom: _bottomScrollClearance),
                        itemBuilder: (_, i) {
                          final t = _onlineResults[i];
                          final isCurrent = _currentTrack?.path == t.path;
                          final isFav = _favorites.contains(t.path);
                          final durText = t.durationMs != null && t.durationMs! > 0
                              ? '  ·  ${formatTime(Duration(milliseconds: t.durationMs!))}'
                              : '';

                          return Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: GestureDetector(
                              behavior: HitTestBehavior.translucent,
                              onLongPressStart: (d) => _openRadialTrackMenu(t, d.globalPosition),
                              onLongPressMoveUpdate: (d) => _updateRadialTrackMenu(d.globalPosition),
                              onLongPressEnd: (d) => _endRadialTrackMenu(d.globalPosition),
                              child: Material(
                              color: isCurrent ? withA(_accent, 0.16) : _surface,
                              borderRadius: BorderRadius.circular(12),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: () {
                                  if (_onlineVideoMode) {
                                    final vTrack = _asOnlineVideoTrack(t);
                                    final vQueue = _onlineResults.map(_asOnlineVideoTrack).toList();
                                    _playTrack(vTrack, vQueue, openSheet: true);
                                  } else {
                                    _playTrack(t, _onlineResults, openSheet: true);
                                  }
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  child: Row(
                                    children: [
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(10),
                                        child: (t.remoteArtUrl != null && t.remoteArtUrl!.isNotEmpty)
                                            ? Image.network(
                                                t.remoteArtUrl!,
                                                width: 46,
                                                height: 46,
                                                fit: BoxFit.cover,
                                                cacheWidth: 120,
                                                gaplessPlayback: true,
                                                filterQuality: FilterQuality.low,
                                                errorBuilder: (_, __, ___) => Container(
                                                  width: 46,
                                                  height: 46,
                                                  color: _surfaceAlt,
                                                  child: Icon(Icons.music_note_rounded, color: _accent, size: 22),
                                                ),
                                              )
                                            : Container(
                                                width: 46,
                                                height: 46,
                                                color: _surfaceAlt,
                                                child: Icon(Icons.music_note_rounded, color: _accent, size: 22),
                                              ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              t.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.w600,
                                                color: isCurrent ? _accent : _text,
                                              ),
                                            ),
                                            ValueListenableBuilder<Map<String, _DownloadJobState>>(
                                              valueListenable: _downloadingProgressNotifier,
                                              builder: (_, progMap, __) {
                                                final job = progMap[t.path];
                                                if (job != null) {
                                                  final parts = <String>[
                                                    if (job.progress > 0.0) '${(job.progress * 100).round()}%',
                                                    if (job.progress <= 0.0 || (job.stage.isNotEmpty && job.stage != 'Descargando')) job.stage,
                                                    if (job.sizeLabel.isNotEmpty) job.sizeLabel,
                                                    if (job.speedLabel.isNotEmpty) job.speedLabel,
                                                  ];
                                                  return Text(
                                                    parts.join(' · '),
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 10.5,
                                                      fontWeight: FontWeight.w600,
                                                      color: _accent,
                                                    ),
                                                  );
                                                }
                                                return Text(
                                                  '${t.artist}$durText',
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(fontSize: 11, color: _subtext),
                                                );
                                              },
                                            ),
                                          ],
                                        ),
                                      ),
                                      ValueListenableBuilder<Map<String, _DownloadJobState>>(
                                        valueListenable: _downloadingProgressNotifier,
                                        builder: (_, progMap, __) {
                                          final job = progMap[t.path];
                                          final isDone = _onlineVideoMode
                                              ? _isOnlineVideoDownloaded(t)
                                              : _isOnlineTrackDownloaded(t);
                                          if (job != null) {
                                            final hasPct = job.progress > 0.0;
                                            final pct = hasPct ? '${(job.progress * 100).round()}%' : '...';
                                            return InkWell(
                                              borderRadius: BorderRadius.circular(14),
                                              onTap: () => _cancelActiveDownload(t.path),
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                                                decoration: BoxDecoration(
                                                  color: withA(_accent, 0.16),
                                                  borderRadius: BorderRadius.circular(14),
                                                  border: Border.all(color: withA(_accent, 0.35)),
                                                ),
                                                child: Row(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    SizedBox(
                                                      width: 13,
                                                      height: 13,
                                                      child: CircularProgressIndicator(
                                                        value: hasPct ? job.progress : null,
                                                        strokeWidth: 2.0,
                                                        color: _accent,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 4),
                                                    Text(
                                                      pct,
                                                      style: TextStyle(
                                                        fontSize: 10,
                                                        fontWeight: FontWeight.w700,
                                                        color: _accent,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 2),
                                                    Icon(Icons.close_rounded, size: 13, color: _accent),
                                                  ],
                                                ),
                                              ),
                                            );
                                          }
                                          return IconButton(
                                            visualDensity: VisualDensity.compact,
                                            tooltip: 'Descargar audio o video',
                                            icon: Icon(
                                              isDone ? Icons.download_done_rounded : Icons.download_rounded,
                                              size: 20,
                                              color: isDone ? _accent : _subtext,
                                            ),
                                            onPressed: () => _showOnlineDownloadOptionsSheet(t),
                                          );
                                        },
                                      ),
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(
                                          isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                                          size: 19,
                                          color: isFav ? _accent : _subtext,
                                        ),
                                        onPressed: () => _toggleFavorite(t.path, track: t),
                                      ),
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(Icons.more_vert_rounded, size: 20, color: _subtext),
                                        onPressed: () => _showTrackOptionsSheet(t),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }

  // --- Pestana Musica / Videos ---

  Widget _buildMediaListTab({required bool isVideo}) {
    final sectionTitle = isVideo ? 'Videos' : 'Música';
    final filter = isVideo ? _videoFilter : _musicFilter;
    final sort = isVideo ? _videoSort : _musicSort;
    final searchCtrl = isVideo ? _videoSearchCtrl : _musicSearchCtrl;

    final allInTab = _getList(isVideo: isVideo, onlyPrivate: false);
    final folders = allInTab.map((t) => t.folder).toSet().toList()..sort();
    final plNames = isVideo ? <String>[] : (_playlists.keys.toList()..sort());
    final chips = <String>[
      'Todas',
      'Favoritos',
      if (!isVideo) 'Top',
      ...plNames.map((n) => 'PL::$n'),
      ...folders.take(8),
    ];

    final tracks = _filteredList(isVideo);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  _buildLogoAvatar(40),
                  const SizedBox(width: 10),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'relaxPlayer',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _accent),
                      ),
                      Text(
                        sectionTitle,
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: _text),
                      ),
                    ],
                  ),
                ],
              ),
              Row(
                children: [
                  if (!isVideo)
                    IconButton(
                      icon: Icon(Icons.equalizer_rounded, color: _eqEnabled ? _accent : _subtext, size: 23),
                      tooltip: 'Ecualizador',
                      onPressed: _showEqualizerSheet,
                    ),
                  IconButton(
                    icon: _scanning
                        ? SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2, color: _accent),
                          )
                        : Icon(Icons.refresh_rounded, color: _accent, size: 24),
                    tooltip: 'Actualizar biblioteca',
                    onPressed: () => _scanDeviceMedia(showToast: true),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),

          TextField(
            controller: searchCtrl,
            style: TextStyle(color: _text, fontSize: 14),
            onChanged: (v) {
              setState(() {
                if (isVideo) {
                  _videoQuery = v;
                } else {
                  _musicQuery = v;
                }
              });
            },
            decoration: InputDecoration(
              hintText: isVideo ? 'Buscar video...' : 'Buscar canción o artista...',
              hintStyle: TextStyle(color: _subtext, fontSize: 13),
              prefixIcon: Icon(Icons.search_rounded, color: _subtext, size: 20),
              filled: true,
              fillColor: _surface,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(vertical: 11, horizontal: 12),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: _border),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: _border),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: _accent),
              ),
            ),
          ),
          const SizedBox(height: 10),

          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                ...chips.map((c) {
                  final active = c == filter;
                  final fg = active ? Colors.white : _text;
                  Widget labelWidget;
                  if (c == 'Favoritos') {
                    labelWidget = Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.favorite_rounded, size: 13, color: active ? Colors.white : _accent),
                        const SizedBox(width: 5),
                        Text('Favoritos', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg)),
                      ],
                    );
                  } else if (c == 'Top') {
                    labelWidget = Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.local_fire_department_rounded, size: 14, color: active ? Colors.white : _accent),
                        const SizedBox(width: 4),
                        Text('Top', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg)),
                      ],
                    );
                  } else if (c.startsWith('PL::')) {
                    labelWidget = Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.queue_music_rounded, size: 14, color: active ? Colors.white : _accent),
                        const SizedBox(width: 5),
                        Text(c.substring(4), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg)),
                      ],
                    );
                  } else {
                    labelWidget = Text(c, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg));
                  }

                  return Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(18),
                      onTap: () {
                        setState(() {
                          if (isVideo) {
                            _videoFilter = c;
                          } else {
                            _musicFilter = c;
                          }
                        });
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                        decoration: BoxDecoration(
                          color: active ? _accent : _surfaceAlt,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        alignment: Alignment.center,
                        child: labelWidget,
                      ),
                    ),
                  );
                }),
                if (!isVideo)
                  InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () => _showCreatePlaylistDialog(),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: _surface,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: withA(_accent, 0.5)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.add_rounded, size: 14, color: _accent),
                          const SizedBox(width: 4),
                          Text('Lista', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: _accent)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),

          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                (!isVideo && filter == 'Top')
                    ? 'Top ${tracks.length} más escuchadas'
                    : '${tracks.length} ${isVideo ? 'videos' : 'canciones'}',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _subtext),
              ),
              if (!isVideo && filter == 'Top')
                Text(
                  'Por reproducciones',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _accent),
                )
              else
              Row(
                children: [
                  ('recientes', 'Recientes'),
                  ('az', 'A-Z'),
                  ('carpeta', 'Origen'),
                ].map((pair) {
                  final active = sort == pair.$1;
                  return InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {
                      setState(() {
                        if (isVideo) {
                          _videoSort = pair.$1;
                        } else {
                          _musicSort = pair.$1;
                        }
                      });
                    },
                    child: Container(
                      margin: const EdgeInsets.only(left: 4),
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                      decoration: BoxDecoration(
                        color: active ? withA(_accent, 0.18) : Colors.transparent,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        pair.$2,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                          color: active ? _accent : _subtext,
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
          const SizedBox(height: 6),

          Expanded(
            child: tracks.isEmpty
                ? Center(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(24, 24, 24, _bottomScrollClearance),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _buildLogoAvatar(82),
                          const SizedBox(height: 14),
                          Text(
                            (!isVideo && filter == 'Top')
                                ? 'Aún no tienes un Top'
                                : (_scanning
                                    ? 'Buscando archivos...'
                                    : 'No encontré ${isVideo ? 'videos' : 'canciones'}'),
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: _text),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            (!isVideo && filter == 'Top')
                                ? 'Escucha tus canciones y aquí aparecerán tus más reproducidas.'
                                : 'relaxPlayer lee automáticamente tu Música, Descargas y Videos.',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12, color: _subtext),
                          ),
                          const SizedBox(height: 14),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(backgroundColor: _accent),
                            onPressed: () => _scanDeviceMedia(showToast: true),
                            icon: const Icon(Icons.refresh_rounded, size: 18, color: Colors.white),
                            label: const Text('Volver a escanear', style: TextStyle(color: Colors.white)),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: tracks.length,
                    itemExtent: 64,
                    cacheExtent: 320,
                    addAutomaticKeepAlives: false,
                    padding: EdgeInsets.only(bottom: _bottomScrollClearance),
                    itemBuilder: (_, i) {
                      final t = tracks[i];
                      final isCurrent = _currentTrack?.path == t.path;
                      final isFav = _favorites.contains(t.path);
                      final isTopView = !isVideo && filter == 'Top';
                      final playCnt = _trackPlayCounts[t.path] ?? 0;
                      final hasThumb = !isVideo && t.coverPath != null && t.coverPath!.isNotEmpty;

                      return Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onLongPressStart: (d) => _openRadialTrackMenu(t, d.globalPosition),
                          onLongPressMoveUpdate: (d) => _updateRadialTrackMenu(d.globalPosition),
                          onLongPressEnd: (d) => _endRadialTrackMenu(d.globalPosition),
                          child: Material(
                          color: isCurrent ? withA(_accent, 0.16) : _surface,
                          borderRadius: BorderRadius.circular(12),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => _playTrack(t, tracks, openSheet: true),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              child: Row(
                                children: [
                                  if (isTopView)
                                    Container(
                                      width: 28,
                                      alignment: Alignment.center,
                                      margin: const EdgeInsets.only(right: 6),
                                      child: Text(
                                        '#${i + 1}',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                          color: i < 3 ? _accent : _subtext,
                                        ),
                                      ),
                                    ),
                                  hasThumb
                                      ? ClipRRect(
                                          borderRadius: BorderRadius.circular(10),
                                          child: Image.file(
                                            File(t.coverPath!),
                                            width: 42,
                                            height: 42,
                                            fit: BoxFit.cover,
                                            cacheWidth: 120,
                                            gaplessPlayback: true,
                                            filterQuality: FilterQuality.low,
                                            errorBuilder: (_, __, ___) => Container(
                                              width: 42,
                                              height: 42,
                                              color: _surfaceAlt,
                                              child: Icon(Icons.music_note_rounded, size: 21, color: _subtext),
                                            ),
                                          ),
                                        )
                                      : (!isVideo && t.remoteArtUrl != null && t.remoteArtUrl!.isNotEmpty)
                                          ? ClipRRect(
                                              borderRadius: BorderRadius.circular(10),
                                              child: Image.network(
                                                t.remoteArtUrl!,
                                                width: 42,
                                                height: 42,
                                                fit: BoxFit.cover,
                                                cacheWidth: 120,
                                                gaplessPlayback: true,
                                                filterQuality: FilterQuality.low,
                                                errorBuilder: (_, __, ___) => Container(
                                                  width: 42,
                                                  height: 42,
                                                  color: _surfaceAlt,
                                                  child: Icon(Icons.public_rounded, size: 20, color: _accent),
                                                ),
                                              ),
                                            )
                                          : Container(
                                          width: 42,
                                          height: 42,
                                          decoration: BoxDecoration(
                                            color: isCurrent ? withA(_accent, 0.25) : _surfaceAlt,
                                            borderRadius: BorderRadius.circular(10),
                                          ),
                                          child: Icon(
                                            isCurrent
                                                ? Icons.graphic_eq_rounded
                                                : (isVideo ? Icons.play_circle_fill_rounded : Icons.music_note_rounded),
                                            size: 21,
                                            color: isCurrent ? _accent : _subtext,
                                          ),
                                        ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          t.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: isCurrent ? _accent : _text,
                                          ),
                                        ),
                                        Text(
                                          isVideo
                                              ? '${t.folder} / ${t.ext}'
                                              : (isTopView
                                                  ? '${t.artist}  ·  $playCnt ${playCnt == 1 ? 'vez' : 'veces'}'
                                                  : '${t.artist} / ${t.ext}'),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11, color: _subtext),
                                        ),
                                      ],
                                    ),
                                  ),
                                  IconButton(
                                    icon: Icon(
                                      isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                                      size: 19,
                                      color: isFav ? _accent : _subtext,
                                    ),
                                    onPressed: () => _toggleFavorite(t.path),
                                  ),
                                  IconButton(
                                    icon: Icon(Icons.more_vert_rounded, size: 20, color: _subtext),
                                    onPressed: () => _showTrackOptionsSheet(t),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  // --- Pestana Zona Privada ---

  Widget _buildPrivateTab() {
    if (!_vaultUnlocked) {
      return Center(
        child: Padding(
          padding: EdgeInsets.fromLTRB(28, 28, 28, _bottomScrollClearance),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(color: withA(_accent, 0.16), shape: BoxShape.circle),
                child: Icon(Icons.lock_rounded, size: 32, color: _accent),
              ),
              const SizedBox(height: 14),
              Text('Zona Privada', style: TextStyle(fontSize: 21, fontWeight: FontWeight.w700, color: _text)),
              const SizedBox(height: 14),
              SizedBox(
                width: 230,
                child: TextField(
                  controller: _pinCtrl,
                  obscureText: true,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _text),
                  decoration: InputDecoration(
                    labelText: 'PIN (inicial: 1234)',
                    labelStyle: TextStyle(color: _subtext, fontSize: 12),
                    filled: true,
                    fillColor: _surface,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: _accent),
                onPressed: () {
                  if (_pinCtrl.text.trim() == _pin) {
                    _pinCtrl.clear();
                    setState(() => _vaultUnlocked = true);
                  } else {
                    _showSnack('PIN incorrecto.');
                  }
                },
                child: const Text('Desbloquear', style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ),
      );
    }

    final isVid = _privateFilter == 'video';
    final items = _getList(isVideo: isVid, onlyPrivate: true);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('Zona Privada', style: TextStyle(fontSize: 21, fontWeight: FontWeight.w700, color: _text)),
              TextButton(
                onPressed: () => setState(() => _vaultUnlocked = false),
                child: Text('Bloquear', style: TextStyle(color: _accent, fontWeight: FontWeight.w600)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              ('audio', 'Música'),
              ('video', 'Videos'),
            ].map((pair) {
              final active = _privateFilter == pair.$1;
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: () => setState(() => _privateFilter = pair.$1),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 7),
                    decoration: BoxDecoration(
                      color: active ? _accent : _surfaceAlt,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Text(
                      pair.$2,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: active ? Colors.white : _text,
                      ),
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: items.isEmpty
                ? Center(
                    child: Padding(
                      padding: EdgeInsets.only(bottom: _bottomScrollClearance),
                      child: Text(
                        'No tienes ${isVid ? 'videos' : 'canciones'} ocultos.',
                        style: TextStyle(color: _subtext, fontSize: 13),
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: items.length,
                    padding: EdgeInsets.only(bottom: _bottomScrollClearance),
                    itemBuilder: (_, i) {
                      final t = items[i];
                      return GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onLongPressStart: (d) => _openRadialTrackMenu(t, d.globalPosition),
                        onLongPressMoveUpdate: (d) => _updateRadialTrackMenu(d.globalPosition),
                        onLongPressEnd: (d) => _endRadialTrackMenu(d.globalPosition),
                        child: Card(
                          color: _surface,
                          elevation: 0,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          child: ListTile(
                            leading: Icon(isVid ? Icons.movie_rounded : Icons.music_note_rounded, color: _accent),
                            title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _text, fontSize: 13, fontWeight: FontWeight.w600)),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  icon: Icon(Icons.visibility_rounded, color: _subtext, size: 20),
                                  onPressed: () => _removeFromPrivate(t.path),
                                ),
                                IconButton(
                                  icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFE53935), size: 20),
                                  onPressed: () => _confirmDeleteTrack(t),
                                ),
                              ],
                            ),
                            onTap: () => _playTrack(t, items, openSheet: true),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  // --- Pestana Ajustes ---

  Widget _buildSettingsTab() {
    final maxSec = max(60, _dailySeconds.values.fold<int>(0, max));
    final totalMin = _dailySeconds.values.fold<int>(0, (a, b) => a + b) ~/ 60;
    final nMus = _getList(isVideo: false, onlyPrivate: false).length;
    final nVid = _getList(isVideo: true, onlyPrivate: false).length;
    final top5 = _getTopTracks(limit: 5);

    return ListView(
      padding: EdgeInsets.fromLTRB(16, 12, 16, _bottomScrollClearance),
      children: [
        Row(
          children: [
            _buildLogoAvatar(38),
            const SizedBox(width: 10),
            Text('Ajustes relaxPlayer', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: _text)),
          ],
        ),
        const SizedBox(height: 14),

        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(18)),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('Tu semana', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                  Text(
                    '$totalMin min / $_totalPlays reproducciones',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _accent),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 98,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: kWeekDays.map((d) {
                    final sec = _dailySeconds[d] ?? 0;
                    final h = max(8.0, (sec / maxSec) * 72.0);
                    return Column(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Container(
                          width: 20,
                          height: h,
                          decoration: BoxDecoration(color: _accent, borderRadius: BorderRadius.circular(7)),
                        ),
                        const SizedBox(height: 4),
                        Text(d, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: _subtext)),
                      ],
                    );
                  }).toList(),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Top 5 mas escuchadas (mini ranking personal)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(18)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      Icon(Icons.local_fire_department_rounded, size: 18, color: _accent),
                      const SizedBox(width: 6),
                      Text('Top más escuchadas', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                    ],
                  ),
                  if (top5.isNotEmpty)
                    InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () {
                        setState(() => _musicFilter = 'Top');
                        _switchToTab(0);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: Text('Ver todo', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _accent)),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              if (top5.isEmpty)
                Text(
                  'Escucha algunas canciones y aquí aparecerá tu ranking personal.',
                  style: TextStyle(fontSize: 12, color: _subtext),
                )
              else
                ...List.generate(top5.length, (idx) {
                  final t = top5[idx];
                  final cnt = _trackPlayCounts[t.path] ?? 0;
                  return InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => _playTrack(t, _getTopTracks(limit: 25), openSheet: true),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 26,
                            child: Text(
                              '#${idx + 1}',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: idx < 3 ? _accent : _subtext,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _text),
                                ),
                                Text(
                                  t.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: _subtext),
                                ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: withA(_accent, 0.16),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '$cnt',
                              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: _accent),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Reproduccion inteligente: Transicion suave (Crossfade) + Pausa al desconectar audifonos
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(18)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Pausa al desconectar audífonos', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                        Text('Se detiene sola si quitas el cable o el Bluetooth', style: TextStyle(fontSize: 11, color: _subtext)),
                      ],
                    ),
                  ),
                  Switch(
                    value: _autoPauseDisconnect,
                    onChanged: (v) {
                      setState(() => _autoPauseDisconnect = v);
                      _audioHandler.autoPauseOnDisconnect = v;
                      _savePrefs();
                    },
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('Transición suave (Crossfade)', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                  Text(
                    _crossfadeSeconds == 0 ? 'Apagado' : '${_crossfadeSeconds}s',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: _accent),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                'Mezcla el final de una canción con el inicio de la siguiente',
                style: TextStyle(fontSize: 11, color: _subtext),
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [0, 2, 4, 6, 8].map((sec) {
                  final selected = _crossfadeSeconds == sec;
                  return Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(right: sec == 8 ? 0 : 6),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () {
                          setState(() => _crossfadeSeconds = sec);
                          _audioHandler.crossfadeSeconds = sec;
                          _savePrefs();
                          _showSnack(sec == 0 ? 'Crossfade desactivado.' : 'Crossfade ajustado a ${sec}s.');
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          decoration: BoxDecoration(
                            color: selected ? _accent : _surfaceAlt,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            sec == 0 ? 'Off' : '${sec}s',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: selected ? Colors.white : _text,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Apariencia + Colores Camaleon + Modo Vinilo
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(18)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('Modo oscuro', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                  Switch(
                    value: widget.darkMode,
                    onChanged: (v) {
                      widget.onThemeChanged(darkMode: v);
                      SharedPreferences.getInstance().then((p) => p.setBool('dark_mode', v));
                    },
                  ),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Colores camaleón', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                        Text('Adapta toda la app al color de cada portada', style: TextStyle(fontSize: 11, color: _subtext)),
                      ],
                    ),
                  ),
                  Switch(
                    value: _chameleonMode,
                    onChanged: (v) {
                      setState(() => _chameleonMode = v);
                      if (!v) {
                        _setDynamicAccent(null);
                      }
                      _savePrefs();
                      if (v && _currentTrack != null) {
                        _refreshDynamicColorFor(_currentTrack!);
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Modo disco de vinilo', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                        Text('Muestra un vinilo girando al reproducir', style: TextStyle(fontSize: 11, color: _subtext)),
                      ],
                    ),
                  ),
                  Switch(
                    value: _vinylMode,
                    onChanged: (v) {
                      setState(() => _vinylMode = v);
                      _syncVinylAnimation();
                      _savePrefs();
                    },
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text('Color principal', style: TextStyle(fontSize: 12, color: _subtext)),
              const SizedBox(height: 10),
              Row(
                children: kAccentThemes.entries.map((entry) {
                  final selected = widget.accentName == entry.key;
                  return Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(20),
                      onTap: () {
                        widget.onThemeChanged(accentName: entry.key);
                        SharedPreferences.getInstance().then((p) => p.setString('accent', entry.key));
                      },
                      child: Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: entry.value,
                          shape: BoxShape.circle,
                          border: selected ? Border.all(color: _text, width: 3) : null,
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Acceso rapido al Ecualizador
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(18)),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Ecualizador y bajos', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                  Text(
                    _eqEnabled ? 'Activo ($_eqPreset)' : 'Desactivado',
                    style: TextStyle(fontSize: 11, color: _eqEnabled ? _accent : _subtext),
                  ),
                ],
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: _accent),
                onPressed: _showEqualizerSheet,
                icon: const Icon(Icons.equalizer_rounded, size: 16, color: Colors.white),
                label: const Text('Abrir', style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // PIN
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(18)),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _newPinCtrl,
                  maxLength: 6,
                  style: TextStyle(color: _text, fontSize: 13),
                  decoration: InputDecoration(
                    labelText: 'Cambiar PIN',
                    labelStyle: TextStyle(color: _subtext, fontSize: 12),
                    counterText: '',
                    isDense: true,
                    filled: true,
                    fillColor: _surfaceAlt,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: _accent),
                onPressed: () {
                  final val = _newPinCtrl.text.trim();
                  if (val.length >= 4) {
                    setState(() => _pin = val);
                    _newPinCtrl.clear();
                    _savePrefs();
                    _showSnack('PIN actualizado.');
                  } else {
                    _showSnack('Usa mínimo 4 caracteres.');
                  }
                },
                child: const Text('Guardar', style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Biblioteca
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(18)),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Biblioteca', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _text)),
                  Text('$nMus canciones y $nVid videos detectados', style: TextStyle(fontSize: 11, color: _subtext)),
                ],
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: _accent),
                onPressed: () => _scanDeviceMedia(showToast: true),
                icon: const Icon(Icons.refresh_rounded, size: 16, color: Colors.white),
                label: const Text('Actualizar', style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // --- Mini Reproductor con efecto cristal ---

  Widget _buildMiniPlayerGlass() {
    final track = _currentTrack!;
    final coverFile = (track.coverPath != null) ? File(track.coverPath!) : null;
    final dark = widget.darkMode;
    final acc = _playerAccent;

    Widget thumb;
    if (coverFile != null && coverFile.existsSync()) {
      thumb = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.file(
          coverFile,
          width: 42,
          height: 42,
          fit: BoxFit.cover,
          cacheWidth: 120,
          gaplessPlayback: true,
        ),
      );
    } else if (!track.isVideo && track.remoteArtUrl != null && track.remoteArtUrl!.isNotEmpty) {
      thumb = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.network(
          track.remoteArtUrl!,
          width: 42,
          height: 42,
          fit: BoxFit.cover,
          cacheWidth: 120,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => Container(
            width: 42,
            height: 42,
            color: withA(acc, 0.25),
            child: Icon(Icons.music_note_rounded, color: acc, size: 22),
          ),
        ),
      );
    } else if (!track.isVideo && _hasLogoAsset) {
      thumb = Container(
        width: 42,
        height: 42,
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
        child: Image.asset('assets/logo.png', fit: BoxFit.contain),
      );
    } else {
      thumb = Container(
        width: 42,
        height: 42,
        decoration: BoxDecoration(color: withA(acc, 0.25), borderRadius: BorderRadius.circular(12)),
        child: Icon(track.isVideo ? Icons.movie_rounded : Icons.music_note_rounded, color: acc, size: 22),
      );
    }

    return RepaintBoundary(
      child: Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        boxShadow: [
          BoxShadow(
            color: withA(Colors.black, dark ? 0.42 : 0.12),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: _openPlayerSheet,
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(22),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: dark
                        ? [
                            withA(Colors.white, 0.15),
                            withA(const Color(0xFF1A1A26), 0.72),
                            withA(acc, 0.18),
                          ]
                        : [
                            withA(Colors.white, 0.84),
                            withA(Colors.white, 0.62),
                            withA(acc, 0.12),
                          ],
                  ),
                  border: Border.all(
                    color: dark ? withA(Colors.white, 0.22) : withA(Colors.white, 0.90),
                    width: 1.1,
                  ),
                ),
                child: Row(
                  children: [
                    thumb,
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _text),
                          ),
                          Text(
                            track.isVideo ? 'Video - Toca para ver' : track.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: _subtext),
                          ),
                        ],
                      ),
                    ),
                    _SpringPressButton(
                      onTap: _togglePlayPause,
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              Color.lerp(acc, Colors.white, 0.22) ?? acc,
                              acc,
                            ],
                          ),
                          boxShadow: [
                            BoxShadow(color: withA(acc, 0.40), blurRadius: 10),
                          ],
                        ),
                        child: _loadingOnlineTrack
                            ? const Padding(
                                padding: EdgeInsets.all(9),
                                child: CircularProgressIndicator(strokeWidth: 2.2, color: Colors.white),
                              )
                            : Icon(
                                _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 21,
                              ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _SpringPressButton(
                      onTap: _nextTrack,
                      child: Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: dark ? withA(Colors.white, 0.10) : withA(Colors.black, 0.06),
                        ),
                        child: Icon(Icons.skip_next_rounded, color: _text, size: 20),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }

  // --- Barra de navegacion inferior estilo LIQUID GLASS ---

  Widget _buildLiquidGlassBottomNav() {
    final dark = widget.darkMode;
    const items = [
      (0, Icons.music_note_rounded, 'Música'),
      (1, Icons.search_rounded, 'Buscar'),
      (2, Icons.video_library_rounded, 'Videos'),
      (3, Icons.lock_rounded, 'Privado'),
      (4, Icons.tune_rounded, 'Ajustes'),
    ];

    return RepaintBoundary(
      child: GestureDetector(
        onHorizontalDragEnd: (details) {
          final v = details.primaryVelocity ?? 0.0;
          if (v < -180 && _activeTab < 4) {
            _switchToTab(_activeTab + 1);
          } else if (v > 180 && _activeTab > 0) {
            _switchToTab(_activeTab - 1);
          }
        },
        child: Container(
      height: 68,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(34),
        boxShadow: [
          BoxShadow(
            color: withA(Colors.black, dark ? 0.45 : 0.12),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
          BoxShadow(
            color: withA(_accent, dark ? 0.14 : 0.08),
            blurRadius: 14,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(34),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(34),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                stops: const [0.0, 0.45, 1.0],
                colors: dark
                    ? [
                        withA(Colors.white, 0.18),
                        withA(const Color(0xFF171722), 0.58),
                        withA(_accent, 0.14),
                      ]
                    : [
                        withA(Colors.white, 0.82),
                        withA(Colors.white, 0.52),
                        withA(_accent, 0.12),
                      ],
              ),
              border: Border.all(
                color: dark ? withA(Colors.white, 0.25) : withA(Colors.white, 0.92),
                width: 1.25,
              ),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                const padH = 5.0;
                final innerW = constraints.maxWidth - (padH * 2);
                final tabW = innerW / items.length;

                return Stack(
                  children: [
                    Positioned(
                      top: 0,
                      left: 24,
                      right: 24,
                      height: 1.5,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              Colors.transparent,
                              withA(Colors.white, dark ? 0.50 : 0.95),
                              Colors.transparent,
                            ],
                          ),
                        ),
                      ),
                    ),
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 300),
                      curve: Curves.easeOutCubic,
                      left: padH + (_activeTab * tabW),
                      top: 5,
                      bottom: 5,
                      width: tabW,
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(28),
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: dark
                                ? [withA(_accent, 0.40), withA(_accent, 0.18)]
                                : [withA(Colors.white, 0.90), withA(_accent, 0.20)],
                          ),
                          border: Border.all(
                            color: dark ? withA(Colors.white, 0.30) : withA(Colors.white, 0.95),
                            width: 1.0,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: withA(_accent, dark ? 0.30 : 0.18),
                              blurRadius: 14,
                              spreadRadius: -2,
                            ),
                          ],
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: padH),
                      child: Row(
                        children: items.map((it) {
                          final active = _activeTab == it.$1;
                          final activeColor = dark ? Colors.white : _accent;
                          final inactiveColor = dark ? withA(Colors.white, 0.62) : _subtext;

                          return Expanded(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _switchToTab(it.$1),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  AnimatedScale(
                                    scale: active ? 1.12 : 1.0,
                                    duration: const Duration(milliseconds: 220),
                                    curve: Curves.easeOutBack,
                                    child: Icon(
                                      it.$2,
                                      size: 22,
                                      color: active ? activeColor : inactiveColor,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    it.$3,
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                                      color: active ? activeColor : inactiveColor,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
      ),
      ),
    );
  }

  // --- Menu de tres puntos (...) del Reproductor (EQ, Vinilo, Letras, Cola, Volumen, etc.) ---

  Future<void> _showPlayerMoreMenu(MediaTrack track) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final dark = widget.darkMode;
            final acc = _playerAccent;
            final isDownloaded = track.isOnline && _isOnlineTrackDownloaded(track);

            return ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: Container(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(ctx).size.height * 0.80,
                  ),
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 20),
                  decoration: BoxDecoration(
                    color: withA(_surface, dark ? 0.92 : 0.96),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
                    border: Border(
                      top: BorderSide(color: withA(Colors.white, dark ? 0.20 : 0.85), width: 1.2),
                    ),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 42,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 12),
                          decoration: BoxDecoration(
                            color: withA(_text, 0.25),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        ListTile(
                          dense: true,
                          title: Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: _text, fontWeight: FontWeight.w700, fontSize: 15),
                          ),
                          subtitle: Text(
                            track.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: _subtext, fontSize: 12),
                          ),
                        ),
                        Divider(height: 1, color: _border),
                        const SizedBox(height: 6),

                        // Control de volumen real del telefono dentro del menu
                        Container(
                          margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                          decoration: BoxDecoration(
                            color: _surfaceAlt,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                _volume <= 0.01 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                                size: 19,
                                color: acc,
                              ),
                              Expanded(
                                child: SliderTheme(
                                  data: SliderTheme.of(ctx).copyWith(
                                    trackHeight: 4,
                                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                                    activeTrackColor: acc,
                                    inactiveTrackColor: _border,
                                    thumbColor: acc,
                                  ),
                                  child: Slider(
                                    min: 0.0,
                                    max: 1.0,
                                    value: _volume,
                                    onChanged: (v) {
                                      _applyUserVolume(v);
                                      setSheetState(() {});
                                    },
                                    onChangeEnd: (_) => _savePrefs(),
                                  ),
                                ),
                              ),
                              SizedBox(
                                width: 38,
                                child: Text(
                                  '${(_volume * 100).round()}%',
                                  textAlign: TextAlign.right,
                                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _subtext),
                                ),
                              ),
                            ],
                          ),
                        ),

                        ListTile(
                          leading: Icon(Icons.lyrics_rounded, color: acc),
                          title: Text('Letras', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                          subtitle: Text('También puedes deslizar a la derecha', style: TextStyle(color: _subtext, fontSize: 11)),
                          onTap: () {
                            Navigator.pop(ctx);
                            _openFullscreenLyrics();
                          },
                        ),
                        ListTile(
                          leading: Icon(Icons.equalizer_rounded, color: _eqEnabled ? acc : _subtext),
                          title: Text('Ecualizador', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                          subtitle: Text(_eqEnabled ? 'Activo ($_eqPreset)' : 'Desactivado', style: TextStyle(color: _eqEnabled ? acc : _subtext, fontSize: 11)),
                          onTap: () {
                            Navigator.pop(ctx);
                            _showEqualizerSheet();
                          },
                        ),
                        ListTile(
                          leading: Icon(Icons.album_rounded, color: _vinylMode ? acc : _subtext),
                          title: Text('Modo disco de vinilo', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                          trailing: Switch(
                            value: _vinylMode,
                            activeTrackColor: withA(acc, 0.45),
                            thumbColor: WidgetStateProperty.resolveWith(
                              (states) => states.contains(WidgetState.selected) ? acc : null,
                            ),
                            onChanged: (v) {
                              setState(() => _vinylMode = v);
                              setSheetState(() {});
                              _syncVinylAnimation();
                              _savePrefs();
                            },
                          ),
                          onTap: () {
                            setState(() => _vinylMode = !_vinylMode);
                            setSheetState(() {});
                            _syncVinylAnimation();
                            _savePrefs();
                          },
                        ),
                        ListTile(
                          leading: Icon(Icons.queue_music_rounded, color: _subtext),
                          title: Text('Cola (A continuación)', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                          trailing: Text('${_activeAudioQueue.length}', style: TextStyle(color: _subtext, fontSize: 12, fontWeight: FontWeight.w600)),
                          onTap: () {
                            Navigator.pop(ctx);
                            _showQueueBottomSheet();
                          },
                        ),
                        ListTile(
                          leading: Icon(Icons.speed_rounded, color: _subtext),
                          title: Text('Velocidad', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                          trailing: Text(
                            '${_speed == _speed.roundToDouble() ? _speed.toInt() : _speed}x',
                            style: TextStyle(color: acc, fontSize: 12, fontWeight: FontWeight.w600),
                          ),
                          onTap: () {
                            Navigator.pop(ctx);
                            _showSpeedDialog();
                          },
                        ),
                        ListTile(
                          leading: Icon(Icons.bedtime_outlined, color: _sleepRemainingSec > 0 ? acc : _subtext),
                          title: Text('Temporizador', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                          trailing: _sleepRemainingSec > 0
                              ? Text(
                                  formatTime(Duration(seconds: _sleepRemainingSec)),
                                  style: TextStyle(color: acc, fontSize: 12, fontWeight: FontWeight.w600),
                                )
                              : null,
                          onTap: () {
                            Navigator.pop(ctx);
                            _showSleepTimerDialog();
                          },
                        ),
                        ListTile(
                          leading: Icon(Icons.playlist_add_rounded, color: _subtext),
                          title: Text('Agregar a una lista', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                          onTap: () {
                            if (track.isOnline) _rememberOnlineTrack(track);
                            Navigator.pop(ctx);
                            _showAddToPlaylistDialog(track.path);
                          },
                        ),
                        if (track.isOnline) ...[
                          ListTile(
                            leading: Icon(Icons.ondemand_video_rounded, color: acc),
                            title: Text(
                              'Ver video en línea',
                              style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500),
                            ),
                            onTap: () {
                              Navigator.pop(ctx);
                              _playTrack(_asOnlineVideoTrack(track), [_asOnlineVideoTrack(track)], openSheet: true);
                            },
                          ),
                          ListTile(
                            leading: Icon(
                              isDownloaded ? Icons.download_done_rounded : Icons.download_rounded,
                              color: acc,
                            ),
                            title: Text(
                              isDownloaded ? 'Audio ya en Música' : 'Descargar solo audio (Música)',
                              style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500),
                            ),
                            onTap: () {
                              Navigator.pop(ctx);
                              _downloadOnlineTrack(track);
                            },
                          ),
                          ListTile(
                            leading: Icon(
                              _isOnlineVideoDownloaded(track) ? Icons.download_done_rounded : Icons.videocam_rounded,
                              color: acc,
                            ),
                            title: Text(
                              _isOnlineVideoDownloaded(track) ? 'Video ya en Videos' : 'Descargar video (Videos)',
                              style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500),
                            ),
                            onTap: () {
                              Navigator.pop(ctx);
                              _downloadOnlineVideoTrack(track);
                            },
                          ),
                        ]
                        else ...[
                          ListTile(
                            leading: Icon(Icons.edit_rounded, color: _subtext),
                            title: Text('Editar nombre, artista y portada', style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w500)),
                            onTap: () {
                              Navigator.pop(ctx);
                              _showEditTrackSheet(track);
                            },
                          ),
                          ListTile(
                            leading: const Icon(Icons.delete_outline_rounded, color: Color(0xFFE53935)),
                            title: const Text('Eliminar del dispositivo', style: TextStyle(color: Color(0xFFE53935), fontSize: 14, fontWeight: FontWeight.w600)),
                            onTap: () {
                              Navigator.pop(ctx);
                              _confirmDeleteTrack(track);
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  String _playerContextHeader(MediaTrack track) {
    if (track.isOnline) {
      final q = _onlineSearchCtrl.text.trim();
      if (q.isNotEmpty) return '"$q" en Buscar';
      return 'En línea';
    }
    if (_musicFilter == 'Top') return 'Top más escuchadas';
    if (_musicFilter == 'Favoritos') return 'Favoritos';
    if (_musicFilter.startsWith('PL::')) return _musicFilter.substring(4);
    if (track.folder.isNotEmpty && track.folder != 'Dispositivo') {
      return track.folder;
    }
    return 'relaxPlayer';
  }

  Widget _buildAmbientCoverBackground(MediaTrack track, Color acc, bool dark) {
    final coverFile = (track.coverPath != null) ? File(track.coverPath!) : null;
    Widget? coverBg;
    if (coverFile != null && coverFile.existsSync()) {
      coverBg = Image.file(
        coverFile,
        fit: BoxFit.cover,
        cacheWidth: 64,
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
      );
    } else if (track.remoteArtUrl != null && track.remoteArtUrl!.isNotEmpty) {
      coverBg = Image.network(
        track.remoteArtUrl!,
        fit: BoxFit.cover,
        cacheWidth: 64,
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
        errorBuilder: (_, __, ___) => const SizedBox.shrink(),
      );
    }

    final topColor = blendSolid(acc, dark ? const Color(0xFF0A0A0F) : const Color(0xFFF2F2F7), dark ? 0.52 : 0.28);
    final midColor = blendSolid(acc, dark ? const Color(0xFF0A0A0F) : const Color(0xFFF2F2F7), dark ? 0.22 : 0.12);

    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 360),
            curve: Curves.easeOutCubic,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0.0, 0.56, 1.0],
                colors: [topColor, midColor, _bg],
              ),
            ),
          ),
          if (coverBg != null)
            Opacity(
              opacity: dark ? 0.24 : 0.14,
              child: ImageFiltered(
                imageFilter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: coverBg,
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0.0, 0.58, 1.0],
                colors: [
                  withA(topColor, dark ? 0.42 : 0.55),
                  withA(midColor, dark ? 0.68 : 0.78),
                  withA(_bg, dark ? 0.96 : 0.96),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // --- Pantalla completa del Reproductor de Musica (PageView: 0 = Letras estilo Spotify, 1 = Reproductor) ---

  Widget _buildMusicPlayerSheet() {
    final track = _currentTrack!;
    final acc = _playerAccent;
    final dark = widget.darkMode;

    return Stack(
      fit: StackFit.expand,
      children: [
        _buildAmbientCoverBackground(track, acc, dark),
        PageView(
          controller: _playerPageCtrl,
          physics: const BouncingScrollPhysics(),
          onPageChanged: (idx) {
            setState(() {
              _playerPageIndex = idx;
              _showLyricsPanel = (idx == 0);
            });
            if (idx == 0 && _currentLyrics.isEmpty && !_lyricsAutoSkipped.contains(track.path)) {
              unawaited(_autoFetchLyricsForTrack(track));
            }
          },
          children: [
            _buildFullscreenLyricsPage(track),
            _buildMainPlayerPage(track),
          ],
        ),
      ],
    );
  }

  // --- Pagina 1: Reproductor principal limpio (estilo imagen de referencia + botones actuales) ---

  Widget _buildMainPlayerPage(MediaTrack track) {
    final isFav = _favorites.contains(track.path);
    final acc = _playerAccent;
    final screenH = MediaQuery.of(context).size.height;
    final dark = widget.darkMode;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragUpdate: (details) {
        final delta = details.primaryDelta ?? 0;
        if (delta != 0) {
          _sheetController.value = (_sheetController.value - delta / screenH).clamp(0.0, 1.0);
        }
      },
      onVerticalDragEnd: (details) {
        final vel = details.primaryVelocity ?? 0;
        if (vel > 420 || _sheetController.value < 0.72) {
          _closePlayerSheet();
        } else {
          _openPlayerSheet();
        }
      },
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Column(
            children: [
              // Cabecera: v  |  contexto (o % descarga en vivo)  |  ...
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: Icon(Icons.keyboard_arrow_down_rounded, size: 30, color: _text),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                    onPressed: _closePlayerSheet,
                  ),
                  Expanded(
                    child: ValueListenableBuilder<Map<String, _DownloadJobState>>(
                      valueListenable: _downloadingProgressNotifier,
                      builder: (_, progMap, __) {
                        final job = progMap[track.path];
                        if (job != null) {
                          final hasPct = job.progress > 0.0;
                          final pct = hasPct ? '${(job.progress * 100).round()}%' : '';
                          final spd = job.speedLabel.isNotEmpty ? ' · ${job.speedLabel}' : '';
                          final labelTxt = hasPct ? 'Descargando $pct$spd' : job.stage;
                          return InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: () => _cancelActiveDownload(track.path),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(
                                      value: hasPct ? job.progress : null,
                                      strokeWidth: 2.0,
                                      color: acc,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      labelTxt,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: acc,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Icon(Icons.close_rounded, size: 15, color: acc),
                                ],
                              ),
                            ),
                          );
                        }
                        return Text(
                          _playerContextHeader(track),
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: withA(_text, 0.90),
                          ),
                        );
                      },
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.more_horiz_rounded, size: 26, color: _text),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                    tooltip: 'Más opciones',
                    onPressed: () => _showPlayerMoreMenu(track),
                  ),
                ],
              ),

              const SizedBox(height: 10),

              // Portada protagonista extra grande que ocupa todo el espacio disponible
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final availW = constraints.maxWidth;
                    final availH = constraints.maxHeight;
                    final coverW = availW;
                    final coverH = min(availH, availW * 1.12);
                    final vinylSize = min(availW, availH);

                    return Center(
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 280),
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeIn,
                        child: KeyedSubtree(
                          key: ValueKey('art_${_vinylMode}_${track.path}'),
                          child: _vinylMode
                              ? _buildVinylDisc(track, vinylSize)
                              : _buildBigCover(track, coverW, height: coverH),
                        ),
                      ),
                    );
                  },
                ),
              ),

              const SizedBox(height: 18),

              // Titulo, artista (limpio, sin texto extra debajo) y favorito
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 21,
                            fontWeight: FontWeight.w700,
                            color: _text,
                            letterSpacing: -0.2,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          track.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: _subtext,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  _SpringPressButton(
                    onTap: () => _toggleFavorite(track.path, track: track),
                    pressedScale: 0.85,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                        size: 27,
                        color: isFav ? acc : _subtext,
                      ),
                    ),
                  ),
                ],
              ),

              const SizedBox(height: 14),

              // Barra de progreso con tiempo transcurrido y tiempo restante (-3:36) sin reconstruir la pantalla al arrastrar
              StreamBuilder<Duration>(
                stream: _audioHandler.unifiedPositionStream,
                builder: (context, posSnap) {
                  final rawDur = _audioPlayer.duration;
                  final dur = (rawDur != null && rawDur > Duration.zero)
                      ? rawDur
                      : (track.durationMs != null && track.durationMs! > 0
                          ? Duration(milliseconds: track.durationMs!)
                          : Duration.zero);
                  final pos = posSnap.data ?? Duration.zero;
                  final maxSec = max(1.0, dur.inMilliseconds / 1000.0);

                  return ValueListenableBuilder<double?>(
                    valueListenable: _draggingSeekNotifier,
                    builder: (context, dragVal, _) {
                      final curSec = (dragVal ?? (pos.inMilliseconds / 1000.0)).clamp(0.0, maxSec);
                      final curDur = Duration(milliseconds: (curSec * 1000).round());
                      final remDur = dur > curDur ? dur - curDur : Duration.zero;

                      return Column(
                        children: [
                          SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 4.0,
                              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
                              overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
                              activeTrackColor: acc,
                              inactiveTrackColor: dark ? withA(Colors.white, 0.18) : _border,
                              thumbColor: Colors.white,
                              overlayColor: withA(acc, 0.24),
                            ),
                            child: Slider(
                              min: 0.0,
                              max: maxSec,
                              value: curSec,
                              onChanged: (v) => _draggingSeekNotifier.value = v,
                              onChangeEnd: (v) async {
                                await _audioHandler.seek(Duration(milliseconds: (v * 1000).round()));
                                _draggingSeekNotifier.value = null;
                              },
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  formatTime(curDur),
                                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: _subtext),
                                ),
                                GestureDetector(
                                  onTap: () => setState(() => _showRemainingTime = !_showRemainingTime),
                                  child: Text(
                                    _showRemainingTime && dur > Duration.zero
                                        ? '-${formatTime(remDur)}'
                                        : formatTime(dur),
                                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: _subtext),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),

              const SizedBox(height: 12),

              // Controles principales (tal cual los botones actuales con colores de la cancion)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _buildGlassCircleButton(
                    icon: Icons.shuffle_rounded,
                    size: 42,
                    iconSize: 20,
                    active: _shuffle,
                    showActiveDot: true,
                    onTap: () {
                      setState(() => _shuffle = !_shuffle);
                      _showSnack(_shuffle ? 'Modo aleatorio activado.' : 'Modo aleatorio desactivado.');
                    },
                  ),
                  _buildGlassCircleButton(
                    icon: Icons.skip_previous_rounded,
                    size: 52,
                    iconSize: 28,
                    onTap: _prevTrack,
                  ),
                  _buildHeroPlayPauseOrb(size: 72, iconSize: 38),
                  _buildGlassCircleButton(
                    icon: Icons.skip_next_rounded,
                    size: 52,
                    iconSize: 28,
                    onTap: _nextTrack,
                  ),
                  _buildGlassCircleButton(
                    icon: Icons.repeat_rounded,
                    size: 42,
                    iconSize: 20,
                    active: _repeat,
                    showActiveDot: true,
                    onTap: () {
                      setState(() => _repeat = !_repeat);
                      _audioHandler.setRepeatOne(_repeat);
                      _showSnack(_repeat ? 'Repetir canción activado.' : 'Repetir canción desactivado.');
                    },
                  ),
                ],
              ),

              const SizedBox(height: 16),

              // Fila inferior: Izquierda = Dispositivo Bluetooth conectado | Derecha = SOLO boton Compartir
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(18),
                        onTap: () => SystemVolumeBridge.openBluetoothSettings(),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                          child: _audioOutput.isBluetooth && _audioOutput.name.isNotEmpty
                              ? Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.headphones_rounded, size: 19, color: acc),
                                    const SizedBox(width: 7),
                                    Flexible(
                                      child: Text(
                                        _audioOutput.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          color: acc,
                                        ),
                                      ),
                                    ),
                                  ],
                                )
                              : _audioOutput.kind == 'wired'
                                  ? Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Icons.headset_rounded, size: 18, color: _subtext),
                                        const SizedBox(width: 6),
                                        Text(
                                          'Audífonos',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w500,
                                            color: _subtext,
                                          ),
                                        ),
                                      ],
                                    )
                                  : Icon(
                                      Icons.bluetooth_audio_rounded,
                                      size: 20,
                                      color: withA(_subtext, 0.55),
                                    ),
                        ),
                      ),
                    ),
                  ),
                  _SpringPressButton(
                    onTap: () => _shareTrack(track),
                    pressedScale: 0.88,
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Icon(
                        Icons.ios_share_rounded,
                        size: 23,
                        color: withA(_text, 0.90),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- Pagina 0: Pantalla Completa de Letras estilo Spotify (se accede deslizando a la derecha) ---

  Widget _buildFullscreenLyricsPage(MediaTrack track) {
    final acc = _playerAccent;
    final bgTop = blendSolid(acc, const Color(0xFF0E0E14), 0.72);
    final bgBot = blendSolid(acc, const Color(0xFF0A0A0F), 0.48);
    final screenH = MediaQuery.of(context).size.height;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 420),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [bgTop, bgBot],
        ),
      ),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 8, 22, 14),
          child: Column(
            children: [
              // Cabecera (deslizar hacia abajo minimiza, boton flecha vuelve a la portada)
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onVerticalDragUpdate: (details) {
                  final delta = details.primaryDelta ?? 0;
                  if (delta != 0) {
                    _sheetController.value = (_sheetController.value - delta / screenH).clamp(0.0, 1.0);
                  }
                },
                onVerticalDragEnd: (details) {
                  final vel = details.primaryVelocity ?? 0;
                  if (vel > 420 || _sheetController.value < 0.72) {
                    _closePlayerSheet();
                  } else {
                    _openPlayerSheet();
                  }
                },
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                          Text(
                            track.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: withA(Colors.white, 0.78),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_currentLyrics.isNotEmpty)
                      IconButton(
                        tooltip: 'Borrar letra',
                        icon: Icon(Icons.delete_outline_rounded, size: 21, color: withA(Colors.white, 0.85)),
                        onPressed: () {
                          setState(() {
                            _customLyrics.remove(track.path);
                            _lyricsAutoSkipped.add(track.path);
                            _currentLyrics = [];
                          });
                          _savePrefs();
                          _showSnack('Letra eliminada.');
                        },
                      ),
                    IconButton(
                      tooltip: 'Buscar letra automática',
                      icon: Icon(Icons.search_rounded, size: 22, color: withA(Colors.white, 0.92)),
                      onPressed: _fetchingLyrics ? null : () => _autoFetchLyricsForTrack(track, force: true),
                    ),
                    IconButton(
                      tooltip: 'Editar o pegar letra',
                      icon: Icon(Icons.edit_rounded, size: 20, color: withA(Colors.white, 0.92)),
                      onPressed: () => _showEditLyricsDialog(track),
                    ),
                    IconButton(
                      tooltip: 'Volver al reproductor',
                      icon: const Icon(Icons.arrow_forward_ios_rounded, size: 19, color: Colors.white),
                      onPressed: _returnToPlayerFromLyrics,
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 8),

              // Cuerpo completo de letras grandes sincronizadas estilo Spotify
              Expanded(
                child: _fetchingLyrics
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const CircularProgressIndicator(color: Colors.white, strokeWidth: 3),
                            const SizedBox(height: 16),
                            Text(
                              'Buscando letra por título...',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: withA(Colors.white, 0.92),
                              ),
                            ),
                          ],
                        ),
                      )
                    : _currentLyrics.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.lyrics_outlined, size: 52, color: withA(Colors.white, 0.68)),
                                  const SizedBox(height: 14),
                                  Text(
                                    _lyricsAutoError ?? 'Sin letra guardada todavía',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.white,
                                    ),
                                  ),
                                  const SizedBox(height: 16),
                                  Wrap(
                                    spacing: 10,
                                    runSpacing: 10,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      FilledButton.icon(
                                        style: FilledButton.styleFrom(
                                          backgroundColor: Colors.white,
                                          foregroundColor: const Color(0xFF111118),
                                        ),
                                        onPressed: () => _autoFetchLyricsForTrack(track, force: true),
                                        icon: const Icon(Icons.search_rounded, size: 18),
                                        label: const Text('Buscar letra', style: TextStyle(fontWeight: FontWeight.w600)),
                                      ),
                                      OutlinedButton.icon(
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: Colors.white,
                                          side: BorderSide(color: withA(Colors.white, 0.65)),
                                        ),
                                        onPressed: () => _showEditLyricsDialog(track),
                                        icon: const Icon(Icons.edit_rounded, size: 17),
                                        label: const Text('Pegar letra', style: TextStyle(fontWeight: FontWeight.w600)),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          )
                        : NotificationListener<UserScrollNotification>(
                            onNotification: (n) {
                              _lyricsManualScrollUntilMs =
                                  DateTime.now().millisecondsSinceEpoch + 3500;
                              return false;
                            },
                            child: StreamBuilder<Duration>(
                              stream: _audioHandler.unifiedPositionStream,
                              builder: (context, snap) {
                                final pos = snap.data ?? Duration.zero;
                                final activeIdx = LyricsParser.activeIndex(_currentLyrics, pos);
                                final nowMs = DateTime.now().millisecondsSinceEpoch;

                                if (activeIdx >= 0 &&
                                    activeIdx != _lastScrolledLyricIdx &&
                                    _lyricsScrollCtrl.hasClients &&
                                    nowMs > _lyricsManualScrollUntilMs) {
                                  _lastScrolledLyricIdx = activeIdx;
                                  final targetOffset = max(0.0, (activeIdx * 62.0) - (screenH * 0.22));
                                  final maxScroll = _lyricsScrollCtrl.position.maxScrollExtent;
                                  _lyricsScrollCtrl.animateTo(
                                    targetOffset.clamp(0.0, maxScroll),
                                    duration: const Duration(milliseconds: 420),
                                    curve: Curves.easeOutCubic,
                                  );
                                }

                                return ListView.builder(
                                  controller: _lyricsScrollCtrl,
                                  padding: const EdgeInsets.symmetric(vertical: 28),
                                  itemCount: _currentLyrics.length,
                                  itemBuilder: (_, i) {
                                    final line = _currentLyrics[i];
                                    final isSynced = line.time != null;
                                    final isActive = isSynced && i == activeIdx;
                                    final isPast = isSynced && activeIdx >= 0 && i < activeIdx;

                                    final Color lineColor;
                                    if (!isSynced) {
                                      lineColor = Colors.white;
                                    } else if (isActive) {
                                      lineColor = Colors.white;
                                    } else if (isPast) {
                                      lineColor = withA(Colors.white, 0.40);
                                    } else {
                                      lineColor = withA(Colors.black, 0.56);
                                    }

                                    return GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: isSynced
                                          ? () {
                                              HapticFeedback.selectionClick();
                                              _lyricsManualScrollUntilMs = 0;
                                              _audioHandler.seek(line.time!);
                                            }
                                          : null,
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 10),
                                        child: AnimatedDefaultTextStyle(
                                          duration: const Duration(milliseconds: 240),
                                          curve: Curves.easeOutCubic,
                                          style: TextStyle(
                                            fontFamily: 'Poppins',
                                            fontSize: isActive ? 25 : 22,
                                            height: 1.34,
                                            fontWeight: FontWeight.w700,
                                            color: lineColor,
                                          ),
                                          child: Text(
                                            line.text,
                                            textAlign: TextAlign.left,
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                );
                              },
                            ),
                          ),
              ),

              const SizedBox(height: 6),

              // Barra compacta inferior dentro de Letras (progreso + Play/Pausa)
              StreamBuilder<Duration>(
                stream: _audioHandler.unifiedPositionStream,
                builder: (context, posSnap) {
                  final rawDur = _audioPlayer.duration;
                  final dur = (rawDur != null && rawDur > Duration.zero)
                      ? rawDur
                      : (track.durationMs != null && track.durationMs! > 0
                          ? Duration(milliseconds: track.durationMs!)
                          : Duration.zero);
                  final pos = posSnap.data ?? Duration.zero;
                  final maxSec = max(1.0, dur.inMilliseconds / 1000.0);

                  return ValueListenableBuilder<double?>(
                    valueListenable: _draggingSeekNotifier,
                    builder: (context, dragVal, _) {
                      final curSec = (dragVal ?? (pos.inMilliseconds / 1000.0)).clamp(0.0, maxSec);
                      final curDur = Duration(milliseconds: (curSec * 1000).round());
                      final remDur = dur > curDur ? dur - curDur : Duration.zero;

                      return Column(
                        children: [
                          SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3.5,
                              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                              overlayShape: const RoundSliderOverlayShape(overlayRadius: 13),
                              activeTrackColor: Colors.white,
                              inactiveTrackColor: withA(Colors.white, 0.28),
                              thumbColor: Colors.white,
                              overlayColor: withA(Colors.white, 0.22),
                            ),
                            child: Slider(
                              min: 0.0,
                              max: maxSec,
                              value: curSec,
                              onChanged: (v) => _draggingSeekNotifier.value = v,
                              onChangeEnd: (v) async {
                                await _audioHandler.seek(Duration(milliseconds: (v * 1000).round()));
                                _draggingSeekNotifier.value = null;
                              },
                            ),
                          ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              formatTime(curDur),
                              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: withA(Colors.white, 0.80)),
                            ),
                            Text(
                              dur > Duration.zero ? '-${formatTime(remDur)}' : '0:00',
                              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: withA(Colors.white, 0.80)),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 4),
                      _SpringPressButton(
                        onTap: _togglePlayPause,
                        pressedScale: 0.90,
                        child: Container(
                          width: 56,
                          height: 56,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.white,
                            boxShadow: [
                              BoxShadow(
                                color: withA(Colors.black, 0.26),
                                blurRadius: 14,
                                offset: const Offset(0, 5),
                              ),
                            ],
                          ),
                          child: Icon(
                            _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                            color: const Color(0xFF111118),
                            size: 32,
                          ),
                        ),
                      ),
                        ],
                      );
                    },
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- Reproductor de Video con pantalla completa, doble toque (-10s/+10s) y brillo/volumen al deslizar ---

  Widget _buildVideoGestureSurface(VideoPlayerController? vc, bool initialized) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = max(1.0, constraints.maxWidth);
        final h = max(1.0, constraints.maxHeight);

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => _videoTapDownX = d.localPosition.dx,
          onTap: () {
            if (_videoFullscreen) {
              setState(() => _videoControlsVisible = !_videoControlsVisible);
              if (_videoControlsVisible) _scheduleHideVideoControls();
            } else {
              _togglePlayPause();
            }
          },
          onDoubleTapDown: (d) => _videoTapDownX = d.localPosition.dx,
          onDoubleTap: () {
            if (!initialized || vc == null) return;
            if (_videoTapDownX < w * 0.42) {
              final target = vc.value.position - const Duration(seconds: 10);
              vc.seekTo(target < Duration.zero ? Duration.zero : target);
              HapticFeedback.lightImpact();
              _showVideoHud(Icons.replay_10_rounded, '-10 s');
            } else if (_videoTapDownX > w * 0.58) {
              final target = vc.value.position + const Duration(seconds: 10);
              vc.seekTo(target > vc.value.duration ? vc.value.duration : target);
              HapticFeedback.lightImpact();
              _showVideoHud(Icons.forward_10_rounded, '+10 s');
            } else {
              _togglePlayPause();
            }
          },
          onVerticalDragStart: (d) {
            _videoDragMode = d.localPosition.dx < (w * 0.5) ? 'brightness' : 'volume';
          },
          onVerticalDragUpdate: (d) {
            final delta = -(d.primaryDelta ?? 0) / max(140.0, h * 0.65);
            if (_videoDragMode == 'brightness') {
              final next = (_videoBrightness + delta).clamp(0.15, 1.0);
              setState(() => _videoBrightness = next);
              _showVideoHud(Icons.brightness_6_rounded, 'Brillo ${(next * 100).round()}%');
            } else if (_videoDragMode == 'volume') {
              final next = (_volume + delta).clamp(0.0, 1.0);
              _applyUserVolume(next, videoCtrl: vc);
              _showVideoHud(
                next <= 0.01 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                'Volumen ${(next * 100).round()}%',
              );
            }
          },
          onVerticalDragEnd: (_) {
            if (_videoDragMode == 'volume') _savePrefs();
            _videoDragMode = '';
          },
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: w,
                height: h,
                color: Colors.black,
                alignment: Alignment.center,
                child: initialized && vc != null
                    ? AspectRatio(
                        aspectRatio: vc.value.aspectRatio > 0 ? vc.value.aspectRatio : 16 / 9,
                        child: VideoPlayer(vc),
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(color: _accent),
                          if (_loadingOnlineVideo) ...[
                            const SizedBox(height: 12),
                            const Text(
                              'Cargando video...',
                              style: TextStyle(color: Colors.white70, fontSize: 12),
                            ),
                          ],
                        ],
                      ),
              ),
              // Filtro suave de brillo al deslizar el lado izquierdo
              if (_videoBrightness < 0.99)
                IgnorePointer(
                  child: Container(
                    color: withA(Colors.black, (1.0 - _videoBrightness).clamp(0.0, 0.85)),
                  ),
                ),
              // HUD flotante cristalino para gestos (-10s, +10s, Brillo, Volumen)
              if (_videoHudLabel != null && _videoHudIcon != null)
                IgnorePointer(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(20),
                    child: BackdropFilter(
                      filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
                        decoration: BoxDecoration(
                          color: withA(Colors.black, 0.58),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: withA(Colors.white, 0.25)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(_videoHudIcon, color: Colors.white, size: 22),
                            const SizedBox(width: 8),
                            Text(
                              _videoHudLabel!,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildVideoPlayerSheet() {
    final track = _currentTrack!;
    final isFav = _favorites.contains(track.path);
    final vc = _videoController;
    final initialized = vc != null && vc.value.isInitialized;

    // Modo pantalla completa horizontal inmersiva
    if (_videoFullscreen) {
      return Container(
        color: Colors.black,
        child: Stack(
          children: [
            Positioned.fill(child: _buildVideoGestureSurface(vc, initialized)),
            if (_videoControlsVisible)
              Positioned(
                top: 12,
                left: 16,
                right: 16,
                child: Row(
                  children: [
                    _buildGlassCircleButton(
                      icon: Icons.fullscreen_exit_rounded,
                      size: 40,
                      iconSize: 22,
                      accentOverride: _accent,
                      onTap: _exitVideoFullscreen,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
            if (_videoControlsVisible)
              Positioned(
                left: 16,
                right: 16,
                bottom: 14,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (initialized)
                      VideoProgressIndicator(
                        vc,
                        allowScrubbing: true,
                        colors: VideoProgressColors(
                          playedColor: _accent,
                          bufferedColor: withA(_accent, 0.35),
                          backgroundColor: withA(Colors.white, 0.25),
                        ),
                      ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _buildGlassCircleButton(
                          icon: Icons.skip_previous_rounded,
                          size: 42,
                          iconSize: 24,
                          accentOverride: _accent,
                          onTap: _prevTrack,
                        ),
                        const SizedBox(width: 16),
                        _buildHeroPlayPauseOrb(size: 56, iconSize: 30, accentOverride: _accent),
                        const SizedBox(width: 16),
                        _buildGlassCircleButton(
                          icon: Icons.skip_next_rounded,
                          size: 42,
                          iconSize: 24,
                          accentOverride: _accent,
                          onTap: _nextTrack,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        ),
      );
    }

    // Modo vertical normal con gestos y boton de pantalla completa
    return SafeArea(
      child: Container(
        color: _bg,
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
        child: Column(
          children: [
            Row(
              children: [
                _buildGlassCircleButton(
                  icon: Icons.arrow_back_rounded,
                  size: 40,
                  iconSize: 22,
                  accentOverride: _accent,
                  onTap: _closePlayerSheet,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: _text),
                  ),
                ),
                if (track.isOnline) ...[
                  ValueListenableBuilder<Map<String, _DownloadJobState>>(
                    valueListenable: _downloadingProgressNotifier,
                    builder: (_, progMap, __) {
                      final job = progMap[track.path];
                      if (job != null) {
                        final hasPct = job.progress > 0.0;
                        final pct = hasPct ? '${(job.progress * 100).round()}%' : '...';
                        return InkWell(
                          borderRadius: BorderRadius.circular(18),
                          onTap: () => _cancelActiveDownload(track.path),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                            decoration: BoxDecoration(
                              color: withA(_accent, 0.20),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: withA(_accent, 0.45)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    value: hasPct ? job.progress : null,
                                    strokeWidth: 2.0,
                                    color: _accent,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  pct,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: _accent,
                                  ),
                                ),
                                const SizedBox(width: 3),
                                Icon(Icons.close_rounded, size: 14, color: _accent),
                              ],
                            ),
                          ),
                        );
                      }
                      final vDone = _isOnlineVideoDownloaded(track);
                      return _buildGlassCircleButton(
                        icon: vDone ? Icons.download_done_rounded : Icons.download_rounded,
                        size: 40,
                        iconSize: 20,
                        active: vDone,
                        accentOverride: _accent,
                        onTap: () => _showOnlineDownloadOptionsSheet(track),
                      );
                    },
                  ),
                  const SizedBox(width: 8),
                ],
                _buildGlassCircleButton(
                  icon: isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                  size: 40,
                  iconSize: 20,
                  active: isFav,
                  accentOverride: _accent,
                  onTap: () => _toggleFavorite(track.path, track: track),
                ),
                const SizedBox(width: 8),
                _buildGlassCircleButton(
                  icon: Icons.fullscreen_rounded,
                  size: 40,
                  iconSize: 22,
                  accentOverride: _accent,
                  onTap: _enterVideoFullscreen,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: _buildVideoGestureSurface(vc, initialized),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Doble toque a los lados: -10s / +10s   |   Desliza: Brillo (izq) y Volumen (der)',
              style: TextStyle(fontSize: 10, color: _subtext),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            if (initialized)
              VideoProgressIndicator(
                vc,
                allowScrubbing: true,
                colors: VideoProgressColors(
                  playedColor: _accent,
                  bufferedColor: withA(_accent, 0.3),
                  backgroundColor: _border,
                ),
              ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _buildGlassCircleButton(
                  icon: Icons.skip_previous_rounded,
                  size: 46,
                  iconSize: 26,
                  accentOverride: _accent,
                  onTap: _prevTrack,
                ),
                _buildGlassCircleButton(
                  icon: Icons.replay_10_rounded,
                  size: 42,
                  iconSize: 22,
                  accentOverride: _accent,
                  onTap: () {
                    if (!initialized) return;
                    final target = vc.value.position - const Duration(seconds: 10);
                    vc.seekTo(target < Duration.zero ? Duration.zero : target);
                  },
                ),
                _buildHeroPlayPauseOrb(size: 64, iconSize: 34, accentOverride: _accent),
                _buildGlassCircleButton(
                  icon: Icons.forward_10_rounded,
                  size: 42,
                  iconSize: 22,
                  accentOverride: _accent,
                  onTap: () {
                    if (!initialized) return;
                    final target = vc.value.position + const Duration(seconds: 10);
                    vc.seekTo(target > vc.value.duration ? vc.value.duration : target);
                  },
                ),
                _buildGlassCircleButton(
                  icon: Icons.skip_next_rounded,
                  size: 46,
                  iconSize: 26,
                  accentOverride: _accent,
                  onTap: _nextTrack,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Icon(Icons.volume_down_rounded, size: 19, color: _subtext),
                Expanded(
                  child: Slider(
                    min: 0.0,
                    max: 1.0,
                    value: _volume,
                    activeColor: _accent,
                    inactiveColor: _border,
                    onChanged: (v) {
                      _applyUserVolume(v, videoCtrl: vc);
                    },
                    onChangeEnd: (_) => _savePrefs(),
                  ),
                ),
                SizedBox(
                  width: 36,
                  child: Text(
                    '${(_volume * 100).round()}%',
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _subtext),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
