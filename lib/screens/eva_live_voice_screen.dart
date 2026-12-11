import 'dart:async';

import 'package:flutter/material.dart';

import '../services/eva_live_voice_service.dart';
import '../theme/eva_colors.dart';
import '../widgets/eva_ui.dart';

class EvaLiveVoiceScreen extends StatefulWidget {
  const EvaLiveVoiceScreen({super.key, required this.endpoint});

  final Uri endpoint;

  @override
  State<EvaLiveVoiceScreen> createState() => _EvaLiveVoiceScreenState();
}

class _EvaLiveVoiceScreenState extends State<EvaLiveVoiceScreen>
    with WidgetsBindingObserver {
  late final _call = EvaLiveVoiceController(widget.endpoint);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) {
      unawaited(_call.end('Разговор завершён при переходе на другой экран.'));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_call.end('Разговор завершён, когда приложение ушло в фон.'));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _call.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Разговор с Евой')),
      body: EvaBackground(
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 340),
                child: ListenableBuilder(
                  listenable: _call,
                  builder: (context, _) {
                    final phase = _call.phase;
                    final busy = phase == EvaLiveVoicePhase.connecting;
                    final starting = phase == EvaLiveVoicePhase.idle;
                    final status = switch (phase) {
                      EvaLiveVoicePhase.idle => 'Ева на связи',
                      EvaLiveVoicePhase.connecting => 'Подключаемся…',
                      EvaLiveVoicePhase.listening =>
                        _call.muted ? 'Микрофон выключен' : 'Ева слушает',
                      EvaLiveVoicePhase.thinking => 'Ева думает…',
                      EvaLiveVoicePhase.speaking => 'Ева говорит',
                      EvaLiveVoicePhase.ended => 'Разговор завершён',
                    };
                    final description =
                        _call.notice ??
                        (starting
                            ? 'Во время звонка приложение передаёт звук с микрофона в Yandex AI Studio для ответа Евы.'
                            : _call.active && _call.remainingSeconds <= 30
                            ? 'До конца звонка ${_call.remainingSeconds} с.'
                            : null);
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 96,
                          height: 96,
                          decoration: BoxDecoration(
                            gradient: context.eva.hero,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.graphic_eq_rounded,
                            size: 46,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 24),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            status,
                            style: theme.textTheme.headlineSmall,
                            textAlign: TextAlign.center,
                          ),
                        ),
                        if (description != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            description,
                            style: theme.textTheme.bodyMedium,
                            textAlign: TextAlign.center,
                          ),
                        ],
                        const SizedBox(height: 28),
                        if (_call.active) ...[
                          FilledButton.tonalIcon(
                            onPressed: _call.toggleMute,
                            icon: Icon(
                              _call.muted
                                  ? Icons.mic_off_outlined
                                  : Icons.mic_none_rounded,
                            ),
                            label: Text(
                              _call.muted
                                  ? 'Включить микрофон'
                                  : 'Выключить микрофон',
                            ),
                          ),
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            onPressed: () => _call.end(),
                            icon: const Icon(Icons.call_end_rounded),
                            label: const Text('Завершить звонок'),
                          ),
                        ] else if (busy) ...[
                          const CircularProgressIndicator(),
                          const SizedBox(height: 12),
                          TextButton(
                            onPressed: () => _call.end(),
                            child: const Text('Отменить'),
                          ),
                        ] else ...[
                          EvaPrimaryButton(
                            label: starting
                                ? 'Начать разговор'
                                : 'Позвонить снова',
                            icon: Icons.call_outlined,
                            onPressed: _call.canStart ? _call.start : null,
                          ),
                          if (!starting)
                            TextButton(
                              onPressed: () => Navigator.of(context).maybePop(),
                              child: const Text('Вернуться в чат'),
                            ),
                        ],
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
}
