import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';

enum EvaLiveVoicePhase {
  idle,
  connecting,
  listening,
  thinking,
  speaking,
  ended,
}

class EvaLiveVoiceController extends ChangeNotifier {
  EvaLiveVoiceController(this.endpoint) {
    _audio.setMethodCallHandler((call) async {
      if (call.method == 'outputLost') {
        await end('Не удалось продолжить воспроизведение.');
      } else if (call.method == 'focusLost') {
        await end('Разговор прерван другим приложением или системным звонком.');
      }
    });
  }

  static const _endpoint = String.fromEnvironment('EVA_LIVE_VOICE_URL');
  static const _requireAppCheck = bool.fromEnvironment(
    'EVA_LIVE_VOICE_APP_CHECK',
  );
  static const _sampleRate = 44100;
  static const _maxFrameBytes = _sampleRate * 2 ~/ 10;
  static const _audio = MethodChannel('moya_eva/live_voice_audio');

  static Uri? get configuredEndpoint {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
    final uri = Uri.tryParse(_endpoint);
    if (uri == null ||
        uri.scheme != 'wss' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    return uri;
  }

  final Uri endpoint;
  final _recorder = AudioRecorder();
  final _turn = EvaLiveVoiceTurn();
  final _clock = Stopwatch();
  Future<void> _captureWork = Future.value();
  Future<void>? _cleanup;
  StreamSubscription<Uint8List>? _capture;
  StreamSubscription<dynamic>? _socketEvents;
  StreamSubscription<User?>? _authEvents;
  HttpClient? _client;
  WebSocket? _socket;
  Completer<int?>? _ready;
  Timer? _ticker;
  int _generation = 0;
  bool _disposed = false;
  bool muted = false;
  int remainingSeconds = 0;
  String? notice;
  EvaLiveVoicePhase phase = EvaLiveVoicePhase.idle;

  bool get active => switch (phase) {
    EvaLiveVoicePhase.listening ||
    EvaLiveVoicePhase.thinking ||
    EvaLiveVoicePhase.speaking => true,
    _ => false,
  };

  bool get canStart =>
      !_disposed &&
      _cleanup == null &&
      (phase == EvaLiveVoicePhase.idle || phase == EvaLiveVoicePhase.ended);

  bool _current(int generation) => !_disposed && generation == _generation;

  void _update() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start() async {
    if (!canStart) return;
    final generation = ++_generation;
    phase = EvaLiveVoicePhase.connecting;
    remainingSeconds = 0;
    notice = null;
    muted = false;
    _update();

    try {
      final auth = FirebaseAuth.instance;
      final user = auth.currentUser;
      if (user == null) {
        await end('Войдите в аккаунт, чтобы позвонить Еве.');
        return;
      }
      _authEvents = auth.authStateChanges().listen((next) {
        if (_current(generation) && next?.uid != user.uid) {
          unawaited(end('Сессия аккаунта завершилась.'));
        }
      });
      if (!await _recorder.hasPermission()) {
        if (_current(generation)) {
          await end('Разрешите доступ к микрофону в настройках телефона.');
        }
        return;
      }
      if (!_current(generation)) return;

      final token = await user.getIdToken().timeout(const Duration(seconds: 8));
      if (token == null || auth.currentUser?.uid != user.uid) {
        if (_current(generation)) await end('Войдите в аккаунт ещё раз.');
        return;
      }
      final headers = <String, String>{'Authorization': 'Bearer $token'};
      if (_requireAppCheck) {
        final check = await FirebaseAppCheck.instance.getToken().timeout(
          const Duration(seconds: 6),
        );
        if (check == null) throw StateError('Missing App Check token');
        headers['X-Firebase-AppCheck'] = check;
      }
      if (!_current(generation)) return;

      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      _client = client;
      final socket =
          await WebSocket.connect(
                endpoint.toString(),
                headers: headers,
                compression: CompressionOptions.compressionOff,
                customClient: _VoiceHttpClient(client),
              )
              .then((socket) {
                if (!_current(generation)) {
                  unawaited(socket.close());
                  throw StateError('Call closed');
                }
                return socket;
              })
              .timeout(const Duration(seconds: 10));
      if (!_current(generation)) {
        await socket.close();
        return;
      }
      _socket = socket;
      socket.pingInterval = const Duration(seconds: 15);
      final ready = Completer<int?>();
      _ready = ready;
      _socketEvents = socket.listen(
        (event) => _receive(event, generation),
        onError: (Object _) => _disconnected(generation),
        onDone: () => _disconnected(generation),
      );
      final durationMs = await ready.future.timeout(
        const Duration(seconds: 12),
      );
      if (!_current(generation)) return;
      if (durationMs == null) throw StateError('Call not ready');

      await _audio.invokeMethod<void>('open');
      if (!_current(generation)) return;
      phase = EvaLiveVoicePhase.listening;
      final duration = Duration(milliseconds: durationMs);
      _clock
        ..reset()
        ..start();
      remainingSeconds = duration.inSeconds;
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        final remaining = duration - _clock.elapsed;
        remainingSeconds = (remaining.inMilliseconds / 1000).ceil().clamp(
          0,
          duration.inSeconds + 1,
        );
        if (remaining.inMilliseconds <= 0) {
          unawaited(end('Разговор завершён по времени.'));
        } else {
          _update();
        }
      });
      await _syncCapture();
      _update();
    } on WebSocketException catch (error) {
      if (_current(generation)) {
        await end(_handshakeMessage(error.httpStatusCode));
      }
    } catch (_) {
      if (_current(generation)) {
        await end('Не удалось начать разговор. Попробуйте ещё раз.');
      }
    }
  }

  static String _handshakeMessage(int? status) => switch (status) {
    401 => 'Войдите в аккаунт ещё раз.',
    403 => 'Голосовой режим пока недоступен для этого аккаунта.',
    409 => 'У вас уже открыт разговор с Евой.',
    429 => 'Лимит голосовых разговоров исчерпан.',
    _ => 'Не удалось подключиться. Проверьте интернет и попробуйте снова.',
  };

  void _receive(Object? event, int generation) {
    if (!_current(generation)) return;
    if (event is List<int>) {
      if (active &&
          _turn.acceptsAudio &&
          event.isNotEmpty &&
          event.length.isEven) {
        unawaited(_writeAudio(Uint8List.fromList(event), generation));
      }
      return;
    }
    if (event is! String) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(event);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    switch (decoded['type']) {
      case 'ready':
        final duration = decoded['durationMs'];
        final ready = _ready;
        if (ready != null && !ready.isCompleted) {
          ready.complete(
            decoded['sampleRate'] == _sampleRate &&
                    duration is int &&
                    duration > 0 &&
                    duration <= 300000
                ? duration
                : null,
          );
        }
      case 'interrupted':
        if (!active) return;
        _turn.interrupt();
        unawaited(_clearAudio(generation));
        phase = EvaLiveVoicePhase.listening;
      case 'thinking':
        if (active) phase = EvaLiveVoicePhase.thinking;
      case 'response_started':
        if (!active) return;
        _turn.startResponse();
        phase = EvaLiveVoicePhase.speaking;
      case 'response_done':
        if (!active) return;
        final response = _turn.finishResponse();
        if (response != null) unawaited(_finishPlayback(response, generation));
      case 'warning':
        if (active) {
          final left = decoded['remainingMs'];
          if (left is int && left > 0) {
            remainingSeconds = (left / 1000).ceil();
          }
        }
      case 'ended':
      case 'error':
        unawaited(end(_endMessage(decoded['code'])));
    }
    _update();
  }

  static String _endMessage(Object? code) => switch (code) {
    'time_limit' => 'Разговор завершён по времени.',
    'quota' => 'Лимит голосовых разговоров исчерпан.',
    'busy' => 'У вас уже открыт разговор с Евой.',
    'disabled' => 'Голосовой режим сейчас недоступен.',
    _ => 'Связь прервалась. Можно попробовать снова или вернуться в чат.',
  };

  Future<void> _writeAudio(Uint8List pcm, int generation) async {
    try {
      await _audio.invokeMethod<void>('write', pcm);
    } on PlatformException {
      if (_current(generation)) {
        await end('Не удалось продолжить воспроизведение.');
      }
    }
  }

  Future<void> _clearAudio(int generation) async {
    try {
      await _audio.invokeMethod<void>('clear');
    } on PlatformException {
      if (_current(generation)) await end('Не удалось переключить звук.');
    }
  }

  Future<void> _finishPlayback(int response, int generation) async {
    try {
      while (_current(generation) && _turn.isCurrent(response)) {
        final playing = await _audio.invokeMethod<bool>('playing');
        if (!_current(generation) || !_turn.isCurrent(response)) return;
        if (playing != true) {
          if (phase == EvaLiveVoicePhase.speaking) {
            phase = EvaLiveVoicePhase.listening;
            _update();
          }
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    } on PlatformException {
      if (_current(generation)) {
        await end('Не удалось продолжить воспроизведение.');
      }
    }
  }

  Future<void> toggleMute() async {
    if (!active) return;
    muted = !muted;
    _update();
    final generation = _generation;
    try {
      await _syncCapture();
    } catch (_) {
      if (_current(generation)) await end('Микрофон недоступен.');
    }
  }

  Future<void> _syncCapture() {
    final generation = _generation;
    final work = _captureWork.then((_) async {
      if (!_current(generation) || !active || muted) {
        await _stopCapture();
        return;
      }
      if (_capture != null) return;
      final stream = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: _sampleRate,
          numChannels: 1,
          echoCancel: true,
          noiseSuppress: true,
          // Audio focus is owned by the call output for the whole session.
          audioInterruption: AudioInterruptionMode.none,
          androidConfig: AndroidRecordConfig(
            audioSource: AndroidAudioSource.voiceCommunication,
            audioManagerMode: AudioManagerMode.modeInCommunication,
            manageBluetooth: false,
          ),
        ),
      );
      _capture = stream.listen(
        (pcm) => _sendAudio(generation, pcm),
        onError: (Object _) => _microphoneLost(generation),
        onDone: () => _microphoneLost(generation),
      );
      if (!_current(generation) || muted) await _stopCapture();
    });
    _captureWork = work.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return work;
  }

  void _microphoneLost(int generation) {
    if (_current(generation) && active && !muted) {
      unawaited(end('Микрофон недоступен.'));
    }
  }

  void _sendAudio(int generation, Uint8List pcm) {
    final socket = _socket;
    if (!_current(generation) ||
        !active ||
        muted ||
        socket?.readyState != WebSocket.open) {
      return;
    }
    try {
      final bytes = pcm.length & ~1;
      for (var offset = 0; offset < bytes; offset += _maxFrameBytes) {
        final end = (offset + _maxFrameBytes).clamp(0, bytes);
        socket!.add(Uint8List.sublistView(pcm, offset, end));
      }
    } on StateError {
      _disconnected(generation);
    }
  }

  void _disconnected(int generation) {
    if (_current(generation)) unawaited(end(_endMessage(null)));
  }

  Future<void> _stopCapture() async {
    final capture = _capture;
    _capture = null;
    await capture?.cancel();
    if (capture != null) await _recorder.cancel();
  }

  Future<void> end([String? reason]) {
    final cleaning = _cleanup;
    if (cleaning != null) return cleaning;
    final ending = active || phase == EvaLiveVoicePhase.connecting;
    if (!ending) return Future.value();
    _generation++;
    phase = EvaLiveVoicePhase.ended;
    notice = reason;
    _turn.interrupt();
    _clock.stop();
    _ticker?.cancel();
    _ticker = null;
    final pendingReady = _ready;
    _ready = null;
    if (pendingReady != null && !pendingReady.isCompleted) {
      pendingReady.complete(null);
    }
    final client = _client;
    final socket = _socket;
    final events = _socketEvents;
    final account = _authEvents;
    _client = null;
    _socket = null;
    _socketEvents = null;
    _authEvents = null;
    final operation =
        Future.wait<void>([
          _quiet(() async {
            await events?.cancel();
            try {
              await socket?.close().timeout(const Duration(seconds: 1));
            } finally {
              client?.close(force: true);
            }
          }),
          _quiet(() async {
            await account?.cancel();
          }),
          _quiet(() async {
            await _quiet(() => _audio.invokeMethod<void>('clear'));
            await _quiet(_syncCapture);
            await _audio.invokeMethod<void>('close');
          }),
        ]).then<void>((_) {
          _cleanup = null;
          _update();
        });
    _cleanup = operation;
    _update();
    return operation;
  }

  static Future<void> _quiet(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (_) {
      // All call resources are closed independently.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _audio.setMethodCallHandler(null);
    unawaited(end().whenComplete(() => _quiet(_recorder.dispose)));
    super.dispose();
  }
}

class _VoiceHttpClient implements HttpClient {
  const _VoiceHttpClient(this._delegate);

  final HttpClient _delegate;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = await _delegate.openUrl(method, url);
    // The Firebase credentials only belong to the configured gateway.
    return request..followRedirects = false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A response can play until completion or until the user interrupts it.
@visibleForTesting
class EvaLiveVoiceTurn {
  int _response = 0;
  bool acceptsAudio = false;

  void startResponse() {
    _response++;
    acceptsAudio = true;
  }

  void interrupt() {
    acceptsAudio = false;
    _response++;
  }

  int? finishResponse() {
    if (!acceptsAudio) return null;
    acceptsAudio = false;
    return _response;
  }

  bool isCurrent(int response) => _response == response;
}
