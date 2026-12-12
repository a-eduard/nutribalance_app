import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/eva_live_voice_service.dart';
import '../theme/eva_colors.dart';
import '../widgets/eva_ui.dart';
import 'shopping_list_screen.dart';

class EvaLiveVoiceScreen extends StatefulWidget {
  const EvaLiveVoiceScreen({
    super.key,
    required this.endpoint,
    this.showContext = false,
  });

  final Uri endpoint;
  final bool showContext;

  @override
  State<EvaLiveVoiceScreen> createState() => _EvaLiveVoiceScreenState();
}

class _EvaLiveVoiceScreenState extends State<EvaLiveVoiceScreen>
    with WidgetsBindingObserver {
  late final _call = EvaLiveVoiceController(widget.endpoint);
  bool _withNotes = false;
  final _topics = <EvaCallTopic>{};
  late final _preferences = SharedPreferencesAsync();
  StreamSubscription<User?>? _accountSubscription;
  // A new call screen waits for the last selection to be saved by the previous one.
  static Future<void> _topicWrites = Future<void>.value();
  String? _topicOwner;
  bool _loadingTopics = false;

  String _topicsKey(String uid) => 'eva_voice_topics_v1_$uid';
  static const _useYandex =
      String.fromEnvironment(
        'EVA_LIVE_VOICE_PROVIDER',
        defaultValue: 'gemini',
      ) ==
      'yandex';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!_useYandex && Firebase.apps.isNotEmpty) {
      _loadingTopics = true;
      _accountSubscription = FirebaseAuth.instance.authStateChanges().listen(
        _loadTopics,
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false &&
        _call.phase != EvaLiveVoicePhase.ended) {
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
    unawaited(_accountSubscription?.cancel());
    _call.dispose();
    super.dispose();
  }

  Future<void> _loadTopics(User? user) async {
    if (!mounted) return;
    final uid = user?.uid;
    setState(() {
      _topicOwner = uid;
      _topics.clear();
      _withNotes = false;
      _loadingTopics = uid != null;
    });
    if (uid == null) return;
    List<String> names;
    try {
      await _topicWrites;
      names = await _preferences.getStringList(_topicsKey(uid)) ?? const [];
    } catch (_) {
      names = const [];
    }
    if (!mounted || _topicOwner != uid) return;
    setState(() {
      _topics.addAll(
        EvaCallTopic.values.where((topic) => names.contains(topic.name)),
      );
      _loadingTopics = false;
    });
  }

  void _changeTopic(EvaCallTopic topic, bool enabled) {
    final uid = _topicOwner;
    if (_loadingTopics ||
        uid == null ||
        FirebaseAuth.instance.currentUser?.uid != uid) {
      return;
    }
    setState(() {
      if (enabled) {
        _topics.add(topic);
      } else {
        _topics.remove(topic);
      }
    });
    final names = _topics.map((topic) => topic.name).toList();
    _topicWrites = _topicWrites.then((_) async {
      try {
        await _preferences.setStringList(_topicsKey(uid), names);
      } catch (_) {
        if (mounted && _topicOwner == uid) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Не удалось запомнить источники для следующих звонков.',
              ),
            ),
          );
        }
      }
    });
  }

  void _startCall() {
    final selectedAccount =
        _topicOwner != null &&
        _topicOwner == FirebaseAuth.instance.currentUser?.uid;
    final withNotes = selectedAccount && _withNotes;
    final topics = selectedAccount ? Set.of(_topics) : <EvaCallTopic>{};
    setState(() => _withNotes = false);
    unawaited(_call.start(withNotes: withNotes, topics: topics));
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
                'У владельца в пилоте минуты безлимитные. Одно соединение длится до 10 минут, затем можно позвонить снова.',
              ),
              if (!_useYandex) ...[
                const SizedBox(height: 14),
                const Text(
                  'В разделе «Что учитывать» выберите источники. Приложение запомнит выбор на этом устройстве, и его можно изменить перед любым звонком. '
                  'Фрагменты выбранных записей могут передаваться сервису ИИ для ответа. Сервис может хранить запросы до 55 дней. '
                  'Вопрос о рецепте откроет карточку, '
                  'в ней отметьте продукты и нажмите «Добавить выбранное». Голосового согласия недостаточно.',
                ),
                const SizedBox(height: 14),
                const Text(
                  'Для списка косметики в черновике включите итоги перед звонком. '
                  'Чтобы продолжить тему в следующий раз, перед звонком включите '
                  '«Подготовить итоги разговора». После завершения можно отредактировать '
                  'и сохранить заметку. Новый итог заменит предыдущий. '
                  'В пилоте у сохранённой заметки нет автоматического срока удаления.',
                ),
                const SizedBox(height: 14),
                const Text(
                  'Приложение сохраняет только итог, который вы подтвердили. '
                  'Для подготовки итога сервис ИИ получает фрагменты расшифровки и может хранить запросы до 55 дней.',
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
                      return Column(
                        children: [
                          _EvaNoteEditor(
                            draft: draft,
                            saving: _call.savingNote,
                            error: _call.noteError,
                            save: _call.saveNote,
                            discard: _call.discardNote,
                          ),
                          if (_call.recipe != null) _RecipePanel(call: _call),
                        ],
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
                          width: 72,
                          height: 72,
                          decoration: BoxDecoration(
                            gradient: context.eva.hero,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.graphic_eq_rounded,
                            size: 36,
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
                        if (_call.active && _call.unlimited) ...[
                          const SizedBox(height: 8),
                          const Text(
                            'Безлимит минут · аккаунт владельца',
                            textAlign: TextAlign.center,
                          ),
                        ],
                        if (description != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            description,
                            style: theme.textTheme.bodyMedium,
                            textAlign: TextAlign.center,
                          ),
                        ],
                        const SizedBox(height: 16),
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
                          if (_call.recipe != null) _RecipePanel(call: _call),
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
                          if (_call.recipe != null) _RecipePanel(call: _call),
                          const Text(
                            'Во время звонка приложение передаёт звук с микрофона сервису ИИ для ответа Евы.',
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 8),
                          if (!_useYandex) ...[
                            _ContextPicker(
                              initiallyExpanded: widget.showContext,
                              selected: _topics,
                              onChange: !_loadingTopics && _topicOwner != null
                                  ? _changeTopic
                                  : null,
                            ),
                            SwitchListTile.adaptive(
                              contentPadding: EdgeInsets.zero,
                              value: _withNotes,
                              onChanged: _call.canStart
                                  ? (value) =>
                                        setState(() => _withNotes = value)
                                  : null,
                              title: const Text('Подготовить итоги разговора'),
                              subtitle: const Text(
                                'Для черновика сервис ИИ получает фрагменты расшифровки и может хранить запросы до 55 дней. Ева сохранит итог после подтверждения.',
                              ),
                            ),
                          ],
                          const SizedBox(height: 12),
                          EvaPrimaryButton(
                            label: starting
                                ? 'Начать разговор'
                                : 'Позвонить снова',
                            icon: Icons.call_outlined,
                            onPressed: _call.canStart && !_loadingTopics
                                ? _startCall
                                : null,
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

          textCapitalization: TextCapitalization.sentences,
          onChanged: (value) => setState(() => _text = value),
          decoration: InputDecoration(
            labelText: 'Черновик',
            counterText:
                '${_text.trim().runes.length} / $evaLiveVoiceNoteLimit',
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

class _ContextPicker extends StatelessWidget {
  const _ContextPicker({
    required this.selected,
    required this.onChange,
    required this.initiallyExpanded,
  });
  final bool initiallyExpanded;
  final Set<EvaCallTopic> selected;
  final void Function(EvaCallTopic, bool)? onChange;
  static const labels = {
    EvaCallTopic.food: (
      'Питание',
      'Чат, анкета о питании, цели, дневник и сканы продуктов',
    ),
    EvaCallTopic.care: (
      'Косметолог',
      'Чат, полка, анализ кожи, сканы и план ухода',
    ),
    EvaCallTopic.health: (
      'Самочувствие',
      'Чат об анализах, профиль, аллергии, цикл, сон и активность',
    ),
  };

  @override
  Widget build(BuildContext context) {
    final summary = selected.isEmpty
        ? 'Источники не выбраны'
        : selected.map((topic) => labels[topic]!.$1).join(' · ');
    return ExpansionTile(
      initiallyExpanded: initiallyExpanded,
      title: const Text('Что учитывать'),
      subtitle: Text(summary, style: Theme.of(context).textTheme.bodySmall),
      leading: const Icon(Icons.tune_rounded),
      tilePadding: EdgeInsets.zero,
      children: [
        const Text(
          'Выбор сохраняется на этом устройстве. Во время звонка сервис ИИ может получить фрагменты выбранных записей и хранить запросы до 55 дней.',
        ),
        for (final entry in labels.entries)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(entry.value.$1),
            subtitle: Text(entry.value.$2),
            value: selected.contains(entry.key),
            onChanged: onChange == null
                ? null
                : (value) => onChange!(entry.key, value == true),
          ),
      ],
    );
  }
}

class _RecipePanel extends StatelessWidget {
  const _RecipePanel({required this.call});
  final EvaLiveVoiceController call;

  @override
  Widget build(BuildContext context) {
    final recipe = call.recipe!;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: EvaCard(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(recipe.title, style: theme.textTheme.titleLarge),
            Text(
              'Порций — ${recipe.servings}',
              style: theme.textTheme.bodySmall,
            ),
            if (call.checkingIngredients) const LinearProgressIndicator(),
            for (final item in recipe.ingredients) _ingredient(item),
            if (call.hasAmountConflict &&
                call.addedIngredients == null &&
                !call.checkingIngredients)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: call.keepAmounts,
                title: const Text('Оставить прежние количества'),
                subtitle: const Text(
                  'В списке уже есть продукты с другим количеством. Можно добавить только недостающие продукты или пропустить рецепт.',
                ),
                onChanged: call.canChangeIngredients
                    ? (value) => call.confirmAmounts(value == true)
                    : null,
              ),
            if (call.shoppingError case final error?)
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
            if (call.shoppingLookupFailed)
              TextButton(
                onPressed: call.retryShoppingLookup,
                child: const Text('Сверить ещё раз'),
              )
            else if (call.addedIngredients case final total?)
              Text(
                total == 0
                    ? 'Выбранные продукты уже в списке.'
                    : 'Добавлено в список — $total',
                style: theme.textTheme.titleMedium,
              )
            else
              FilledButton(
                onPressed: call.canAddIngredients
                    ? call.addSelectedIngredients
                    : null,
                child: Text(
                  call.addingIngredients ? 'Добавляем…' : 'Добавить выбранное',
                ),
              ),
            if (call.canOpenShoppingList && call.noteDraft == null)
              TextButton(
                onPressed: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const ShoppingListScreen(),
                    ),
                  );
                  if (context.mounted) await call.refreshAfterShopping();
                },
                child: const Text('Открыть список покупок'),
              ),
            TextButton(
              onPressed: call.addingIngredients ? null : call.dismissRecipe,
              child: Text(
                call.addedIngredients == null ? 'Пропустить' : 'Закрыть',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _ingredient(EvaCallIngredient item) {
    final amount = call.shoppingAmount(item);
    final existing = amount == null
        ? ''
        : amount.isEmpty
        ? 'Уже в списке'
        : 'Уже в списке · $amount';
    final conflict = amount != null && amount.trim() != item.amount.trim();
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(item.name),
      subtitle: Text(
        [
          item.amount,
          if (amount != null) existing,
          if (conflict) 'Количество отличается от рецепта',
        ].join('\n'),
      ),
      value: call.ingredientSelected(item),
      onChanged:
          call.canChangeIngredients &&
              amount == null &&
              call.addedIngredients == null
          ? (value) => call.selectIngredient(item, value == true)
          : null,
    );
  }
}
