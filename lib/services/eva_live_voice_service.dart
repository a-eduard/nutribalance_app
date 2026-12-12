import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';

import 'eva_call_data.dart';

enum EvaCallTopic { food, care, health }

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
  Set<EvaCallTopic> _topics = const {};
  final _contextRequests = <String>{};
  final _cosmetics = <String, String>{};

  EvaCallRecipe? recipe;
  final _selectedIngredients = <String>{};
  Map<String, String>? _shoppingAmounts;
  bool checkingIngredients = false;
  bool addingIngredients = false;
  bool keepAmounts = false;
  bool shoppingLookupFailed = false;
  String? shoppingError;
  int? addedIngredients;
  int _generation = 0;
  bool _withNotes = false;
  bool _disposed = false;
  bool muted = false;
  bool unlimited = false;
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
      !addingIngredients &&
      noteDraft == null &&
      (phase == EvaLiveVoicePhase.idle || phase == EvaLiveVoicePhase.ended);

  bool _current(int generation) => !_disposed && generation == _generation;

  void _update() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start({
    bool withNotes = false,
    Set<EvaCallTopic> topics = const {},
  }) async {
    if (!canStart) return;
    final generation = ++_generation;
    phase = EvaLiveVoicePhase.connecting;
    remainingSeconds = 0;
    notice = null;
    noteError = null;
    muted = false;
    unlimited = false;
    _withNotes = withNotes;
    _topics = Set.unmodifiable(topics);
    _contextRequests.clear();
    _cosmetics.clear();
    _clearRecipe();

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
      headers['X-Eva-Call-Tools'] = '1';
      if (_topics.isNotEmpty) {
        headers['X-Eva-Context'] = _topics.map((topic) => topic.name).join(',');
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
          unawaited(
            _end(reason: 'Разговор завершён по времени.', keepRecipe: true),
          );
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

  static Future<String?> readLastNote(User user) async {
    final endpoint = configuredEndpoint;
    if (endpoint == null) throw StateError('Voice is disabled');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final headers = await _credentials(user);
      if (FirebaseAuth.instance.currentUser?.uid != user.uid) {
        throw StateError('Session changed');
      }
      final request = await client
          .getUrl(endpoint.replace(scheme: 'https', path: '/voice/note'))
          .timeout(const Duration(seconds: 8));
      request.followRedirects = false;
      headers.forEach(request.headers.set);
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode == 204) return null;
      if (response.statusCode != 200) {
        throw const HttpException('Note unavailable');
      }
      final data = jsonDecode(
        await utf8.decoder
            .bind(response)
            .join()
            .timeout(const Duration(seconds: 8)),
      );
      final note = normalizeEvaLiveVoiceNote(data['text']);
      if (note == null || FirebaseAuth.instance.currentUser?.uid != user.uid) {
        throw StateError('Note unavailable');
      }
      return note;
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, String>> _credentials(User user) async {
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
    402 => 'Для звонков Еве нужна действующая подписка Premium.',
    403 => 'Голосовой режим пока недоступен для этого аккаунта.',
    410 => 'Закрытый пилот завершён.',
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
        unlimited = decoded['unlimited'] == true;
        final ready = _ready;
        if (ready != null && !ready.isCompleted) {
          ready.complete(
            decoded['sampleRate'] == _sampleRate &&
                    duration is int &&
                    duration > 0 &&
                    duration <= (unlimited ? 600000 : 300000)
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
      case 'context_request':
        if (active && _ownsCallAccount) {
          unawaited(_answerContext(decoded, generation));
        }
      case 'recipe':
        if (active && _ownsCallAccount) _offerRecipe(decoded);
      case 'cosmetics':
        if (_withNotes &&
            _ownsCallAccount &&
            (active || phase == EvaLiveVoicePhase.summarizing)) {
          _collectCosmetics(decoded['items']);
        }
      case 'note_draft':
        if (phase == EvaLiveVoicePhase.summarizing &&
            _withNotes &&
            _ownsCallAccount) {
          _pendingDraft ??= normalizeEvaLiveVoiceNote(decoded['text']);
        }
      case 'note_unavailable':
        if (phase == EvaLiveVoicePhase.summarizing) _pendingDraft = null;
      case 'ended':
        if (phase == EvaLiveVoicePhase.summarizing) {
          unawaited(_completeNote());
        } else {
          final code = decoded['code'];
          unawaited(
            _end(
              reason: code == 'client_closed' ? null : _endMessage(code),
              keepRecipe: code == 'client_closed' || code == 'time_limit',
            ),
          );
        }
      case 'error':
        unawaited(
          phase == EvaLiveVoicePhase.summarizing
              ? _completeNote()
              : end(_endMessage(decoded['code'])),
        );
    }
    _update();
  }

  static String _endMessage(Object? code) => switch (code) {
    'time_limit' => 'Сеанс завершён. Можно позвонить снова.',
    'pilot_closed' => 'Закрытый пилот завершён.',
    'quota' => 'Лимит голосовых разговоров исчерпан.',
    'busy' => 'У вас уже открыт разговор с Евой.',
    'disabled' => 'Голосовой режим сейчас недоступен.',
    _ => 'Связь прервалась. Можно попробовать снова или вернуться в чат.',
  };

  Future<void> _answerContext(
    Map<String, dynamic> event,
    int generation,
  ) async {
    final id = event['id'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 256 ||
        _contextRequests.length >= 64 ||
        !_contextRequests.add(id)) {
      return;
    }
    final uid = _ownerUid!;
    final topic = event['topic'];
    String? text;
    if (_topics.any((allowed) => allowed.name == topic)) {
      try {
        final source = await loadEvaCallContext(
          uid,
          topic as String,
        ).timeout(const Duration(seconds: 4));
        if (source != null && source.trim().isNotEmpty) {
          text = String.fromCharCodes(source.runes.take(4500));
        }
      } catch (_) {
        // The gateway receives null whenever the allowed source is unavailable.
      }
    }
    final socket = _socket;
    if (!_current(generation) ||
        !active ||
        !_ownsCallAccount ||
        socket?.readyState != WebSocket.open) {
      return;
    }
    try {
      socket!.add(
        jsonEncode({'type': 'context_result', 'id': id, 'text': text}),
      );
    } on StateError {
      _disconnected(generation);
    }
  }

  void _offerRecipe(Map<String, dynamic> event) {
    final next = EvaCallRecipe.fromEvent(event);
    if (next == null || recipe?.signature == next.signature) return;
    recipe = next;
    keepAmounts = false;
    _selectedIngredients
      ..clear()
      ..addAll(next.ingredients.map((item) => item.key));
    _shoppingAmounts = null;
    shoppingError = null;
    shoppingLookupFailed = false;
    addedIngredients = null;
    checkingIngredients = true;
    unawaited(retryShoppingLookup());
  }

  void _clearRecipe() {
    recipe = null;
    _selectedIngredients.clear();
    _shoppingAmounts = null;
    shoppingError = null;
    shoppingLookupFailed = false;
    checkingIngredients = false;
    addedIngredients = null;
  }

  void dismissRecipe() {
    _clearRecipe();
    _update();
  }

  String? shoppingAmount(EvaCallIngredient item) => _shoppingAmounts?[item.key];

  bool ingredientSelected(EvaCallIngredient item) =>
      _selectedIngredients.contains(item.key) && shoppingAmount(item) == null;

  bool get canChangeIngredients =>
      !addingIngredients && !checkingIngredients && _shoppingAmounts != null;

  void selectIngredient(EvaCallIngredient item, bool selected) {
    if (!canChangeIngredients ||
        shoppingAmount(item) != null ||
        recipe?.ingredients.contains(item) != true) {
      return;
    }
    if (selected) {
      _selectedIngredients.add(item.key);
    } else {
      _selectedIngredients.remove(item.key);
    }
    _update();
  }

  bool get hasAmountConflict =>
      recipe?.ingredients.any((item) {
        final current = shoppingAmount(item);
        return current != null && current.trim() != item.amount.trim();
      }) ??
      false;

  void confirmAmounts(bool value) {
    keepAmounts = value;
    _update();
  }

  bool get canAddIngredients =>
      canChangeIngredients &&
      (!hasAmountConflict || keepAmounts) &&
      addedIngredients == null &&
      (recipe?.ingredients.any(ingredientSelected) ?? false);

  bool get canOpenShoppingList =>
      !checkingIngredients &&
      !addingIngredients &&
      phase == EvaLiveVoicePhase.ended &&
      _ownsCallAccount &&
      (addedIngredients != null ||
          (recipe?.ingredients.any((item) => shoppingAmount(item) != null) ??
              false));

  Future<void> refreshAfterShopping() async {
    if (_disposed || !_ownsCallAccount || recipe == null) return;
    addedIngredients = null;
    keepAmounts = false;
    _shoppingAmounts = null;
    await retryShoppingLookup();
  }

  Future<void> retryShoppingLookup() async {
    final shown = recipe;
    if (shown == null || !_ownsCallAccount) return;
    final uid = _ownerUid!;
    checkingIngredients = true;
    shoppingLookupFailed = false;
    shoppingError = null;
    _update();
    try {
      final amounts = await loadEvaCallShoppingAmounts(uid);
      if (identical(recipe, shown) && _ownsCallAccount) {
        _shoppingAmounts = amounts;
      }
    } catch (_) {
      if (identical(recipe, shown) && _ownsCallAccount) {
        shoppingLookupFailed = true;
        shoppingError =
            'Не удалось сверить список покупок. Проверьте соединение и повторите.';
      }
    } finally {
      if (identical(recipe, shown) && _ownsCallAccount) {
        checkingIngredients = false;
        _update();
      }
    }
  }

  Future<void> addSelectedIngredients() async {
    final shown = recipe;
    if (shown == null || !canAddIngredients || !_ownsCallAccount) return;
    final uid = _ownerUid!;
    final selected = shown.ingredients
        .where(ingredientSelected)
        .map((item) => item.toShoppingItem())
        .toList();
    addingIngredients = true;
    shoppingError = null;
    _update();
    try {
      final added = await addEvaCallIngredients(uid, selected);
      if (identical(recipe, shown) && _ownsCallAccount) {
        addedIngredients = added;
      }
    } catch (_) {
      if (identical(recipe, shown) && _ownsCallAccount) {
        shoppingError =
            'Добавление не подтверждено. Проверьте соединение и повторите.';
      }
    } finally {
      addingIngredients = false;
      if (recipe != null && _ownerUid == uid && _ownsCallAccount) {
        if (addedIngredients != null || !identical(recipe, shown)) {
          unawaited(retryShoppingLookup());
        } else {
          _update();
        }
      } else {
        _update();
      }
    }
  }

  void _collectCosmetics(Object? items) {
    if (items is! List || items.length > 8) return;
    for (final item in items) {
      final name = _recipeField(item, 180);
      if (_cosmetics.length == 8) break;
      if (name != null) _cosmetics.putIfAbsent(_shoppingKey(name), () => name);
    }
  }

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
    if (!_withNotes || !_ownsCallAccount) {
      await _end(keepRecipe: _ownsCallAccount);
      return;
    }
    if (socket?.readyState != WebSocket.open) {
      phase = EvaLiveVoicePhase.summarizing;
      await _completeNote();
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

  bool get _ownsCallAccount =>
      !_disposed &&
      _ownerUid != null &&
      FirebaseAuth.instance.currentUser?.uid == _ownerUid;

  Future<void> _completeNote() {
    if (phase != EvaLiveVoicePhase.summarizing) return Future.value();
    final draft = _ownsCallAccount
        ? mergeEvaLiveVoiceNote(_pendingDraft, _cosmetics.values)
        : null;
    return _end(
      reason: draft != null ? null : 'Не удалось подготовить итоги разговора.',
      draft: draft,
      keepRecipe: true,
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

  Future<void> discardNote() => _end(keepRecipe: true);

  Future<void> _end({String? reason, String? draft, bool keepRecipe = false}) {
    _topics = const {};
    _contextRequests.clear();
    _cosmetics.clear();
    if (!keepRecipe) {
      _clearRecipe();
    }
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
    if (!ending) {
      _update();
      return Future.value();
    }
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
    if (!_ownsCallAccount) {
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
      if (!_current(generation) || !_ownsCallAccount) return;
      final request = await client
          .putUrl(endpoint.replace(scheme: 'https', path: '/voice/note'))
          .timeout(const Duration(seconds: 8));
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      headers.forEach(request.headers.set);
      if (!_current(generation) || !_ownsCallAccount) return;
      request.add(utf8.encode(jsonEncode({'text': text})));
      final result = await request.close().timeout(const Duration(seconds: 10));
      if (!_current(generation) || !_ownsCallAccount) return;
      if (result.statusCode != HttpStatus.noContent) {
        throw StateError('Note was not saved');
      }
      noteDraft = null;
      notice = 'Итоги сохранены.';
    } catch (_) {
      if (_current(generation) && _ownsCallAccount) {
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

String _shoppingKey(String value) =>
    value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

String? _recipeField(Object? raw, int limit) {
  if (raw is! String) return null;
  final value = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (value.isEmpty ||
      value.runes.length > limit ||
      RegExp(r'[\x00-\x1F\x7F]').hasMatch(value)) {
    return null;
  }
  return value;
}

class EvaCallIngredient {
  const EvaCallIngredient(this.name, this.amount, this.category);
  final String name;
  final String amount;
  final String category;
  String get key => _shoppingKey(name);
  Map<String, String> toShoppingItem() => {
    'name': name,
    'amount': amount,
    'category': category,
  };
}

class EvaCallRecipe {
  EvaCallRecipe(this.title, this.servings, this.ingredients);
  final String title;
  final int servings;
  final List<EvaCallIngredient> ingredients;
  String get signature => jsonEncode([
    title,
    servings,
    ...ingredients.map((item) => item.toShoppingItem()),
  ]);

  static EvaCallRecipe? fromEvent(Map<String, dynamic> event) {
    final title = _recipeField(event['title'], 120);
    final servings = event['servings'];
    final items = event['items'];
    if (title == null ||
        servings is! int ||
        servings < 1 ||
        servings > 100 ||
        items is! List ||
        items.isEmpty ||
        items.length > 20) {
      return null;
    }
    final result = <String, EvaCallIngredient>{};
    for (final item in items) {
      if (item is! Map) return null;
      final name = _recipeField(item['name'], 120);
      final amount = _recipeField(item['amount'], 80);
      final category = _recipeField(item['category'], 80);
      if (name == null || amount == null || category == null) return null;
      final ingredient = EvaCallIngredient(name, amount, category);
      result.putIfAbsent(ingredient.key, () => ingredient);
    }
    return EvaCallRecipe(
      title,
      servings,
      result.values.toList(growable: false),
    );
  }
}

String? mergeEvaLiveVoiceNote(String? summary, Iterable<String> cosmetics) {
  if (cosmetics.isEmpty) return summary;
  final list = cosmetics.map((name) => '• $name').join('\n');
  return [if (summary != null) summary, 'Что купить\n$list'].join('\n\n');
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
