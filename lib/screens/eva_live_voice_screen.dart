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
  bool _withNotes = false;
  static const _useYandex =
      String.fromEnvironment(
        'EVA_LIVE_VOICE_PROVIDER',
        defaultValue: 'gemini',
      ) ==
      'yandex';
  static const _provider = _useYandex ? 'Yandex AI Studio' : 'Google Gemini';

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

  void _startCall() {
    final withNotes = _withNotes;
    setState(() => _withNotes = false);
    unawaited(_call.start(withNotes: withNotes));
  }

  void _showInstructions() {
    EvaSheet.show<void>(
      context,
      builder: (context) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const EvaSheetHeader(title: 'Как позвонить Еве'),
              const Text(
                'Нажмите «Начать разговор» и разрешите доступ к микрофону. '
                'Говорите как по телефону. Микрофон можно выключить в любой момент.',
              ),
              const SizedBox(height: 14),
              const Text(
                'Для Premium запланировано 30 минут в месяц, до 5 минут за звонок. '
                'В закрытом пилоте действует отдельный тестовый лимит.',
              ),
              if (!_useYandex) ...[
                const SizedBox(height: 14),
                const Text(
                  'Чтобы продолжить тему в следующий раз, перед звонком включите '
                  '«Подготовить итоги разговора». После завершения можно отредактировать '
                  'и сохранить заметку. Новый итог заменит предыдущий. '
                  'В пилоте у сохранённой заметки нет автоматического срока удаления.',
                ),
                const SizedBox(height: 14),
                const Text(
                  'Ева не хранит аудио и расшифровку звонка. Для итогов фрагменты '
                  'расшифровки передаются в Gemini. Google может хранить эти запросы до 55 дней.',
                ),
              ],
              const SizedBox(height: 20),
              FilledButton.tonal(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Понятно'),
              ),
            ],
          ),
        ),
      ),
    );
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
                    final draft = _call.noteDraft;
                    if (draft != null) {
                      return _EvaNoteEditor(
                        draft: draft,
                        saving: _call.savingNote,
                        error: _call.noteError,
                        save: _call.saveNote,
                        discard: _call.end,
                      );
                    }
                    final busy = phase == EvaLiveVoicePhase.connecting;
                    final summarizing = phase == EvaLiveVoicePhase.summarizing;
                    final starting = phase == EvaLiveVoicePhase.idle;
                    final status = switch (phase) {
                      EvaLiveVoicePhase.idle => 'Ева на связи',
                      EvaLiveVoicePhase.connecting => 'Подключаемся…',
                      EvaLiveVoicePhase.listening =>
                        _call.muted ? 'Микрофон выключен' : 'Ева слушает',
                      EvaLiveVoicePhase.thinking => 'Ева думает…',
                      EvaLiveVoicePhase.speaking => 'Ева говорит',
                      EvaLiveVoicePhase.summarizing => 'Готовим итоги…',
                      EvaLiveVoicePhase.ended => 'Разговор завершён',
                    };
                    final description =
                        _call.notice ??
                        (_call.active && _call.remainingSeconds <= 30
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
                            onPressed: _call.finishCall,
                            icon: const Icon(Icons.call_end_rounded),
                            label: const Text('Завершить звонок'),
                          ),
                        ] else if (busy || summarizing) ...[
                          const CircularProgressIndicator(),
                          const SizedBox(height: 12),
                          TextButton(
                            onPressed: () => _call.end(),
                            child: Text(
                              summarizing ? 'Закрыть без итога' : 'Отменить',
                            ),
                          ),
                        ] else ...[
                          const Text(
                            'Во время звонка приложение передаёт звук с микрофона в $_provider для ответа Евы.',
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 8),
                          if (!_useYandex)
                            SwitchListTile.adaptive(
                              contentPadding: EdgeInsets.zero,
                              value: _withNotes,
                              onChanged: _call.canStart
                                  ? (value) =>
                                        setState(() => _withNotes = value)
                                  : null,
                              title: const Text('Подготовить итоги разговора'),
                              subtitle: const Text(
                                'Для черновика Ева отправит фрагменты расшифровки в Gemini. Google может хранить их до 55 дней. Ева сохранит только итог, который вы подтвердите.',
                              ),
                            ),
                          const SizedBox(height: 12),
                          EvaPrimaryButton(
                            label: starting
                                ? 'Начать разговор'
                                : 'Позвонить снова',
                            icon: Icons.call_outlined,
                            onPressed: _call.canStart ? _startCall : null,
                          ),
                          TextButton.icon(
                            onPressed: _showInstructions,
                            icon: const Icon(Icons.info_outline),
                            label: const Text('Инструкция'),
                          ),
                          if (!starting)
                            TextButton(
                              onPressed: () => Navigator.of(context).maybePop(),
                              child: const Text('Назад'),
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

class _EvaNoteEditor extends StatefulWidget {
  const _EvaNoteEditor({
    required this.draft,
    required this.saving,
    required this.error,
    required this.save,
    required this.discard,
  });

  final String draft;
  final bool saving;
  final String? error;
  final Future<void> Function(String) save;
  final Future<void> Function() discard;

  @override
  State<_EvaNoteEditor> createState() => _EvaNoteEditorState();
}

class _EvaNoteEditorState extends State<_EvaNoteEditor> {
  late String _text = widget.draft;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tooLong = _text.trim().runes.length > evaLiveVoiceNoteLimit;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Итоги разговора', style: theme.textTheme.headlineSmall),
        const SizedBox(height: 8),
        const Text(
          'Ева сможет учесть сохранённый итог в следующем звонке. Хранится один итог. Новое сохранение заменит предыдущий.',
        ),
        const SizedBox(height: 16),
        TextFormField(
          initialValue: widget.draft,
          enabled: !widget.saving,
          minLines: 3,
          maxLines: 9,
          maxLength: evaLiveVoiceNoteLimit,
          textCapitalization: TextCapitalization.sentences,
          onChanged: (value) => setState(() => _text = value),
          decoration: InputDecoration(
            labelText: 'Черновик',
            errorText: tooLong ? 'Сократите итог до 800 символов.' : null,
          ),
        ),
        if (widget.error case final String error) ...[
          const SizedBox(height: 8),
          Text(error, style: TextStyle(color: theme.colorScheme.error)),
        ],
        const SizedBox(height: 20),
        EvaPrimaryButton(
          label: 'Сохранить итоги',
          loading: widget.saving,
          onPressed: widget.saving || normalizeEvaLiveVoiceNote(_text) == null
              ? null
              : () => widget.save(_text),
        ),
        TextButton(
          onPressed: widget.saving ? null : widget.discard,
          child: const Text('Закрыть без сохранения'),
        ),
      ],
    );
  }
}
