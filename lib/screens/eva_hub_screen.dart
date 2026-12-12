// Вкладка «Ева» — главный экран ИИ-помощниц и инструментов.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../models/shopping_categories.dart';
import '../services/analytics_service.dart';
import '../services/database_service.dart';
import '../services/eva_live_voice_service.dart';
import '../theme/eva_colors.dart';
import '../widgets/dashboard/cycle_nutrition_card.dart';
import '../widgets/eva_ui.dart';
import 'ai_chat_screen.dart';
import 'challenges/challenges_screen.dart';
import 'course/course_content.dart';
import 'course/course_screen.dart';
import 'eva_live_voice_screen.dart';
import 'health_screen.dart';
import 'cosmetic_shelf_screen.dart';
import 'label_scanner_screen.dart';
import 'skin_analysis_screen.dart';
import 'shopping_list_screen.dart';

class EvaHubScreen extends StatelessWidget {
  /// Текущая фаза — для «Меню на сегодня».
  final String phaseType;
  const EvaHubScreen({super.key, this.phaseType = ''});

  void _open(BuildContext context, Widget screen, String event) {
    Analytics.event('eva_hub_tap', {'item': event});
    Navigator.push(context, MaterialPageRoute(builder: (_) => screen));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final voiceEndpoint = EvaLiveVoiceController.configuredEndpoint;
    final dark = theme.brightness == Brightness.dark;
    final user = FirebaseAuth.instance.currentUser;
    final gemini =
        voiceEndpoint != null &&
        const String.fromEnvironment('EVA_LIVE_VOICE_PROVIDER') != 'yandex';
    void shopping() => _open(context, const ShoppingListScreen(), 'shopping');
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: EvaBackground(
        child: SafeArea(
          bottom: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
              EvaSpace.page,
              16,
              EvaSpace.page,
              120,
            ),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Ева',
                      style: theme.textTheme.displaySmall?.copyWith(
                        fontSize: 36,
                      ),
                    ),
                  ),
                  if (gemini)
                    TextButton(
                      onPressed: () => _open(
                        context,
                        EvaLiveVoiceScreen(
                          endpoint: voiceEndpoint,
                          showContext: true,
                        ),
                        'voice_context',
                      ),
                      style: TextButton.styleFrom(
                        foregroundColor: dark
                            ? const Color(0xfff3b5bd)
                            : theme.colorScheme.primary,
                      ),
                      child: const Text('Что знает Ева'),
                    ),
                ],
              ),
              if (voiceEndpoint != null) ...[
                const SizedBox(height: 16),
                _CallCard(
                  onTap: () => _open(
                    context,
                    EvaLiveVoiceScreen(endpoint: voiceEndpoint),
                    'voice_call',
                  ),
                ),
              ],
              const _Heading('Чаты с Евой'),
              EvaCard(
                radius: 21,
                color: dark ? const Color(0xff262126) : null,
                borderColor: dark ? const Color(0xff3b3339) : null,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Column(
                  children: [
                    _ChatRow(
                      '🥗',
                      EvaColors.rose,
                      'Питание',
                      'Меню, рецепты и покупки',
                      () => _open(
                        context,
                        const AIChatScreen(botType: 'dietitian'),
                        'dietitian',
                      ),
                    ),
                    Divider(height: 1, color: context.eva.hairline),
                    _ChatRow(
                      '🪷',
                      EvaColors.lavender,
                      'Косметолог',
                      'Уход, составы и моя полка',
                      () => _open(
                        context,
                        const AIChatScreen(botType: 'cosmetologist'),
                        'cosmetologist',
                      ),
                    ),
                    Divider(height: 1, color: context.eva.hairline),
                    _ChatRow(
                      '🧪',
                      EvaColors.sage,
                      'Анализы и здоровье',
                      'Показатели и самочувствие',
                      () => _open(
                        context,
                        const AIChatScreen(botType: 'analyses'),
                        'analyses',
                      ),
                    ),
                  ],
                ),
              ),
              if (gemini) ...[
                const _Heading('Под рукой'),
                _Pair(
                  _Shortcut(
                    'Покупки',
                    user == null
                        ? const Text('Открыть')
                        : _ShoppingCount(
                            key: ValueKey(user.uid),
                            uid: user.uid,
                          ),
                    shopping,
                  ),
                  _Shortcut('Итог звонка', const Text('Открыть'), () {
                    Analytics.event('eva_hub_tap', {'item': 'voice_note'});
                    showModalBottomSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      useSafeArea: true,
                      showDragHandle: true,
                      builder: (_) => const _SavedNote(),
                    );
                  }),
                ),
              ],
              const _Heading('Программы'),
              const _CourseCard(),
              const SizedBox(height: 12),
              EvaCard(
                onTap: () =>
                    _open(context, const ChallengesScreen(), 'challenges'),
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    const EvaIconBubble(
                      icon: PhosphorIconsLight.trophy,
                      color: EvaColors.luteal,
                      size: 46,
                      iconSize: 24,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Челленджи с подругами',
                            style: theme.textTheme.titleMedium,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Готовые и свои привычки — вместе с подругами',
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
              const _Heading('Инструменты'),
              _Pair(
                _ToolTile(
                  icon: PhosphorIconsLight.scanSmiley,
                  color: EvaColors.lavender,
                  title: 'Анализ кожи',
                  subtitle: 'Селфи — тип кожи и уход',
                  onTap: () => _open(
                    context,
                    const SkinAnalysisScreen(),
                    'skin_analysis',
                  ),
                ),
                _ToolTile(
                  icon: PhosphorIconsLight.scan,
                  color: EvaColors.rose,
                  title: 'Сканер состава',
                  subtitle: 'Продукты и косметика',
                  onTap: () =>
                      _open(context, const LabelScannerScreen(), 'scanner'),
                ),
              ),
              const SizedBox(height: 12),
              _Pair(
                _ToolTile(
                  icon: PhosphorIconsLight.forkKnife,
                  color: EvaColors.follicular,
                  title: 'Меню на сегодня',
                  subtitle: 'Под фазу цикла и норму',
                  onTap: () {
                    Analytics.event('eva_hub_tap', {'item': 'meal_plan'});
                    CycleNutritionCard.askEvaForMenu(context, phaseType);
                  },
                ),
                _ToolTile(
                  icon: PhosphorIconsLight.shoppingBag,
                  color: EvaColors.luteal,
                  title: 'Список покупок',
                  subtitle: 'Из меню и рецептов Евы',
                  onTap: shopping,
                ),
              ),
              const SizedBox(height: 12),
              _Pair(
                _ToolTile(
                  icon: PhosphorIconsLight.drop,
                  color: EvaColors.ovulation,
                  title: 'Моя полка',
                  subtitle: 'Косметика, которая есть дома',
                  onTap: () =>
                      _open(context, const CosmeticShelfScreen(), 'shelf'),
                ),
                _ToolTile(
                  icon: PhosphorIconsLight.personSimpleWalk,
                  color: EvaColors.sage,
                  title: 'Шаги и сон',
                  subtitle: 'Health Connect',
                  onTap: () => _open(context, const HealthScreen(), 'health'),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.title);
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 22, bottom: 10),
    child: Semantics(
      header: true,
      child: Text(
        title,
        style: Theme.of(context).textTheme.titleMedium?.copyWith(
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
      ),
    ),
  );
}

class _CallCard extends StatelessWidget {
  const _CallCard({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      child: EvaCard(
        border: false,
        radius: 24,
        padding: EdgeInsets.zero,
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment(1, .5),
          colors: [Color(0xff803956), Color(0xffae596c), Color(0xffb77a66)],
          stops: [0, .58, 1],
        ),
        onTap: onTap,
        child: Stack(
          children: [
            Positioned(
              right: 0,
              bottom: 12,
              child: Row(
                children: [
                  for (final height in const [
                    10,
                    23,
                    44,
                    21,
                    14,
                    34,
                    51,
                    70,
                    36,
                    23,
                    14,
                    23,
                    35,
                    16,
                    10,
                    19,
                    32,
                    49,
                    32,
                    16,
                    9,
                  ])
                    Container(
                      width: 3,
                      height: height.toDouble(),
                      margin: const EdgeInsets.only(left: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xc7ffd9c9),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Позвонить Еве',
                    style: theme.textTheme.displaySmall?.copyWith(
                      fontSize: 26,
                      height: 1.2,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Обсудить вопрос голосом',
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontSize: 13,
                      color: const Color(0xfffff4f1),
                    ),
                  ),
                  const SizedBox(height: 17),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 11,
                      horizontal: 16,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xffffefeb),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            'Начать разговор',
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: const Color(0xff592638),
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        const Icon(
                          Icons.north_east_rounded,
                          size: 16,
                          color: Color(0xff592638),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatRow extends StatelessWidget {
  const _ChatRow(this.emoji, this.color, this.title, this.subtitle, this.onTap);
  final String emoji, title, subtitle;
  final Color color;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      child: EvaPressable(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 13),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .21),
                  borderRadius: BorderRadius.circular(15),
                ),
                child: ExcludeSemantics(
                  child: Text(
                    emoji,
                    style: const TextStyle(fontSize: 21),
                    textScaler: TextScaler.noScaling,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontSize: 16,
                        height: 1.24,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontSize: 12.5,
                        height: 1.3,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Pair extends StatelessWidget {
  const _Pair(this.first, this.second);
  final Widget first, second;
  @override
  Widget build(BuildContext context) => IntrinsicHeight(
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: first),
        const SizedBox(width: 10),
        Expanded(child: second),
      ],
    ),
  );
}

class _Shortcut extends StatelessWidget {
  const _Shortcut(this.title, this.subtitle, this.onTap);
  final String title;
  final Widget subtitle;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return EvaCard(
      onTap: onTap,
      radius: 18,
      border: false,
      color: theme.brightness == Brightness.dark
          ? const Color(0xff292329)
          : null,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: theme.textTheme.titleMedium?.copyWith(fontSize: 15),
          ),
          const SizedBox(height: 3),
          DefaultTextStyle(
            style: theme.textTheme.bodySmall!.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            child: subtitle,
          ),
        ],
      ),
    );
  }
}

class _ShoppingCount extends StatefulWidget {
  const _ShoppingCount({super.key, required this.uid});
  final String uid;
  @override
  State<_ShoppingCount> createState() => _ShoppingCountState();
}

class _ShoppingCountState extends State<_ShoppingCount> {
  late final _count = DatabaseService()
      .watchShoppingCategories(widget.uid)
      .map((raw) => shoppingCategories(raw).expand(shoppingItems).length)
      .distinct();
  @override
  Widget build(BuildContext context) => StreamBuilder<int>(
    stream: _count,
    builder: (_, snap) =>
        Text(snap.hasData ? 'В списке · ${snap.data}' : 'Открыть'),
  );
}

class _SavedNote extends StatefulWidget {
  const _SavedNote();
  @override
  State<_SavedNote> createState() => _SavedNoteState();
}

class _SavedNoteState extends State<_SavedNote> {
  final _user = FirebaseAuth.instance.currentUser;
  final _auth = FirebaseAuth.instance.authStateChanges();
  late Future<String?> _note = EvaLiveVoiceController.readLastNote(_user!);

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 0, 22, 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Итог звонка', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 16),
            StreamBuilder<User?>(
              stream: _auth,
              initialData: _user,
              builder: (context, account) {
                if (account.hasError ||
                    _user == null ||
                    account.data?.uid != _user.uid) {
                  return const Text(
                    'Войдите в свой аккаунт, чтобы открыть итог звонка.',
                  );
                }
                return FutureBuilder<String?>(
                  future: _note,
                  builder: (context, snap) {
                    if (snap.connectionState != ConnectionState.done) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (snap.hasError) {
                      return Column(
                        children: [
                          const Text(
                            'Не удалось открыть заметку. Проверьте подключение и доступ к пилоту.',
                          ),
                          TextButton(
                            onPressed: () => setState(
                              () => _note = EvaLiveVoiceController.readLastNote(
                                _user,
                              ),
                            ),
                            child: const Text('Повторить'),
                          ),
                        ],
                      );
                    }
                    return Text(
                      snap.data ??
                          'Сохранённых итогов пока нет. Перед звонком включите создание заметки, затем проверьте и сохраните её после разговора.',
                    );
                  },
                );
              },
            ),
            const SizedBox(height: 18),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Закрыть'),
            ),
          ],
        ),
      ),
    );
  }
}

class _ToolTile extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  const _ToolTile({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return EvaCard(
      onTap: onTap,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          EvaIconBubble(icon: icon, color: color, size: 40, iconSize: 20),
          const SizedBox(height: 10),
          Text(title, style: theme.textTheme.titleSmall),
          const SizedBox(height: 2),
          Text(
            subtitle,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// Карточка курса «30 дней с Евой» с прогрессом.
class _CourseCard extends StatelessWidget {
  const _CourseCard();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final uid = FirebaseAuth.instance.currentUser?.uid;
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: uid == null
          ? null
          : FirebaseFirestore.instance.collection('users').doc(uid).snapshots(),
      builder: (context, snap) {
        final s = CourseState.from(snap.data?.data());
        final int? next = s.nextDay;
        final String sub = s.finished
            ? 'Пройден 🏆 Перечитай любимые уроки'
            : s.completed == 0
            ? 'Урок и маленькое задание в день. Первые 3 урока бесплатно'
            : s.doneToday
            ? 'Сегодня пройдено ✓ Следующий урок — завтра'
            : 'Урок $next: ${CourseContent.lessons[(next ?? 1) - 1].title}';
        return EvaCard(
          onTap: () {
            Analytics.event('eva_hub_tap', {'item': 'course'});
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const CourseScreen()),
            );
          },
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text('🌸', style: TextStyle(fontSize: 30)),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Курс «30 дней с Евой»',
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 2),
                        Text(sub, style: theme.textTheme.bodySmall),
                      ],
                    ),
                  ),
                  Text(
                    '${s.completed}/30',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              if (s.completed > 0) ...[
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: s.completed / 30,
                    minHeight: 6,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
