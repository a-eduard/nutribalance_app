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
  summarizing,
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
  Future<void>? _audioCleanup;
  Future<void>? _cleanup;
  StreamSubscription<Uint8List>? _capture;
  StreamSubscription<dynamic>? _socketEvents;
  StreamSubscription<User?>? _authEvents;
  HttpClient? _client;
  HttpClient? _noteClient;
  WebSocket? _socket;
  Completer<int?>? _ready;
  Timer? _ticker;
  Timer? _noteTimer;
  String? _ownerUid;
  String? _pendingDraft;
  int _generation = 0;
  bool _withNotes = false;
  bool _disposed = false;
  bool muted = false;
  int remainingSeconds = 0;
  String? noteDraft;
  String? noteError;
  bool savingNote = false;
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
      noteDraft == null &&
      (phase == EvaLiveVoicePhase.idle || phase == EvaLiveVoicePhase.ended);

  bool _current(int generation) => !_disposed && generation == _generation;

  void _update() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start({bool withNotes = false}) async {
    if (!canStart) return;
    final generation = ++_generation;
    phase = EvaLiveVoicePhase.connecting;
    remainingSeconds = 0;
    notice = null;
    noteError = null;
    muted = false;
    _withNotes = withNotes;
    _audioCleanup = null;
    _pendingDraft = null;
    _update();

    try {
      final auth = FirebaseAuth.instance;
      final user = auth.currentUser;
      if (user == null) {
        await end('Войдите в аккаунт, чтобы позвонить Еве.');
        return;
      }
      _ownerUid = user.uid;
      _authEvents ??= auth.authStateChanges().listen((next) {
        final ownerUid = _ownerUid;
        if (!_disposed && ownerUid != null && next?.uid != ownerUid) {
          _ownerUid = null;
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

      final headers = await _credentials(user);
      if (auth.currentUser?.uid != user.uid) {
        if (_current(generation)) await end('Войдите в аккаунт ещё раз.');
        return;
      }
      if (withNotes) headers['X-Eva-Call-Notes'] = '1';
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

  Future<Map<String, String>> _credentials(User user) async {
    final token = await user.getIdToken().timeout(const Duration(seconds: 8));
    if (token == null) throw StateError('Missing ID token');
    final headers = <String, String>{'Authorization': 'Bearer $token'};
    if (_requireAppCheck) {
      final check = await FirebaseAppCheck.instance.getToken().timeout(
        const Duration(seconds: 6),
      );
      if (check == null) throw StateError('Missing App Check token');
      headers['X-Firebase-AppCheck'] = check;
    }
    return headers;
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
      case 'note_draft':
        if (phase == EvaLiveVoicePhase.summarizing && _withNotes && _ownsNote) {
          _pendingDraft ??= normalizeEvaLiveVoiceNote(decoded['text']);
        }
      case 'note_unavailable':
        if (phase == EvaLiveVoicePhase.summarizing) _pendingDraft = null;
      case 'ended':
        if (phase == EvaLiveVoicePhase.summarizing) {
          unawaited(_completeNote());
        } else {
          unawaited(end(_endMessage(decoded['code'])));
        }
      case 'error':
        unawaited(
          phase == EvaLiveVoicePhase.summarizing
              ? end('Не удалось подготовить итоги разговора.')
              : end(_endMessage(decoded['code'])),
        );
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
    if (!_current(generation)) return;
    unawaited(
      phase == EvaLiveVoicePhase.summarizing
          ? _completeNote()
          : end(_endMessage(null)),
    );
  }

  Future<void> _stopCapture() async {
    final capture = _capture;
    _capture = null;
    await capture?.cancel();
    if (capture != null) await _recorder.cancel();
  }

  Future<void> finishCall() async {
    if (!active) return;
    final socket = _socket;
    if (!_withNotes || !_ownsNote || socket?.readyState != WebSocket.open) {
      await end();
      return;
    }
    phase = EvaLiveVoicePhase.summarizing;
    muted = true;
    _stopCallClock();
    _turn.interrupt();
    unawaited(_stopAudio());
    _noteTimer = Timer(const Duration(seconds: 12), () {
      unawaited(_completeNote());
    });
    _update();
    try {
      socket!.add(jsonEncode({'type': 'end'}));
    } on StateError {
      await _completeNote();
    }
  }

  bool get _ownsNote =>
      _ownerUid != null && FirebaseAuth.instance.currentUser?.uid == _ownerUid;

  Future<void> _completeNote() {
    if (phase != EvaLiveVoicePhase.summarizing) return Future.value();
    final draft = _ownsNote ? _pendingDraft : null;
    return _end(
      reason: draft != null ? null : 'Не удалось подготовить итоги разговора.',
      draft: draft,
    );
  }

  void _stopCallClock() {
    _clock.stop();
    _ticker?.cancel();
    _ticker = null;
  }

  Future<void> _stopAudio() => _audioCleanup ??= _quiet(() async {
    await Future.wait<void>([
      _quiet(() => _audio.invokeMethod<void>('clear')),
      _quiet(_syncCapture),
    ]);
    await _audio.invokeMethod<void>('close');
  });

  Future<void> end([String? reason]) => _end(reason: reason);

  Future<void> _end({String? reason, String? draft}) {
    final discardDraft = draft == null && (noteDraft != null || savingNote);
    if (discardDraft) {
      _generation++;
      _noteClient?.close(force: true);
      noteDraft = null;
      noteError = null;
      savingNote = false;
      if (reason != null) notice = reason;
      _update();
    }
    final cleaning = _cleanup;
    if (cleaning != null) return cleaning;
    final ending =
        active ||
        phase == EvaLiveVoicePhase.connecting ||
        phase == EvaLiveVoicePhase.summarizing;
    if (!ending) return Future.value();
    _generation++;
    phase = EvaLiveVoicePhase.ended;
    notice = reason;
    noteDraft = draft;
    _pendingDraft = null;
    _noteTimer?.cancel();
    _noteTimer = null;
    _turn.interrupt();
    _stopCallClock();
    final pendingReady = _ready;
    _ready = null;
    if (pendingReady != null && !pendingReady.isCompleted) {
      pendingReady.complete(null);
    }
    final client = _client;
    final socket = _socket;
    final events = _socketEvents;
    _client = null;
    _socket = null;
    _socketEvents = null;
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
          _stopAudio(),
        ]).then<void>((_) {
          _cleanup = null;
          _update();
        });
    _cleanup = operation;
    _update();
    return operation;
  }

  Future<void> saveNote(String raw) async {
    final text = normalizeEvaLiveVoiceNote(raw);
    if (savingNote || noteDraft == null || text == null) return;
    if (!_ownsNote) {
      await end('Сессия аккаунта завершилась.');
      return;
    }
    final user = FirebaseAuth.instance.currentUser!;
    final generation = _generation;
    savingNote = true;
    noteError = null;
    _update();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    _noteClient = client;
    try {
      final headers = await _credentials(user);
      if (!_current(generation) || !_ownsNote) return;
      final request = await client
          .putUrl(endpoint.replace(scheme: 'https', path: '/voice/note'))
          .timeout(const Duration(seconds: 8));
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      headers.forEach(request.headers.set);
      if (!_current(generation) || !_ownsNote) return;
      request.add(utf8.encode(jsonEncode({'text': text})));
      final result = await request.close().timeout(const Duration(seconds: 10));
      if (!_current(generation) || !_ownsNote) return;
      if (result.statusCode != HttpStatus.noContent) {
        throw StateError('Note was not saved');
      }
      noteDraft = null;
      notice = 'Итоги сохранены.';
    } catch (_) {
      if (_current(generation) && _ownsNote) {
        noteError = 'Не удалось сохранить итоги. Попробуйте ещё раз.';
      }
    } finally {
      client.close(force: true);
      if (identical(_noteClient, client)) _noteClient = null;
      if (_current(generation)) {
        savingNote = false;
        _update();
      }
    }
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
    unawaited(
      _quiet(() async {
        await _authEvents?.cancel();
      }),
    );
    unawaited(end().whenComplete(() => _quiet(_recorder.dispose)));
    super.dispose();
  }
}

const evaLiveVoiceNoteLimit = 800;

String? normalizeEvaLiveVoiceNote(Object? raw) {
  if (raw is! String) return null;
  final text = raw.trim();
  return text.isEmpty || text.runes.length > evaLiveVoiceNoteLimit
      ? null
      : text;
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
