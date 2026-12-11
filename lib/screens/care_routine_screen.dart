// «Календарь ухода»: Ева один раз раскладывает средства с «Моей полки» по дням недели —
// утро каждый день, вечера разных типов (например, «с кислотой» / «восстановление»), точечные средства,
// маски раз в неделю и что нельзя сочетать. Можно отмечать выполненные шаги на сегодня.
// Данные: users/{uid}/care/routine (пишет сервер, функция careRoutine), users/{uid}/care_log/{yyyy-MM-dd} (отметки).

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../paywall_screen.dart';
import '../services/analytics_service.dart';
import '../theme/eva_colors.dart';
import '../widgets/eva_ui.dart';
import 'ai_chat_screen.dart';
import 'cosmetic_shelf_screen.dart';

class CareRoutineScreen extends StatefulWidget {
  const CareRoutineScreen({super.key});

  @override
  State<CareRoutineScreen> createState() => _CareRoutineScreenState();
}

class _CareRoutineScreenState extends State<CareRoutineScreen> {
  static const List<String> _short = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];
  static const List<String> _long = ['понедельник', 'вторник', 'среда', 'четверг', 'пятница', 'суббота', 'воскресенье'];
  static const List<Color> _eveningColors = [EvaColors.rose, EvaColors.lavender, EvaColors.champagne, EvaColors.sage];

  final String? _uid = FirebaseAuth.instance.currentUser?.uid;
  int _day = DateTime.now().weekday; // 1 — понедельник … 7 — воскресенье
  bool _busy = false;

  DocumentReference<Map<String, dynamic>>? get _routineRef =>
      _uid == null ? null : FirebaseFirestore.instance.collection('users').doc(_uid).collection('care').doc('routine');

  DocumentReference<Map<String, dynamic>>? get _todayLogRef => _uid == null
      ? null
      : FirebaseFirestore.instance.collection('users').doc(_uid).collection('care_log').doc(DateFormat('yyyy-MM-dd').format(DateTime.now()));

  bool get _isToday => _day == DateTime.now().weekday;

  @override
  void initState() {
    super.initState();
    Analytics.event('care_routine_open');
  }

  Future<void> _generate() async {
    if (_busy) return;
    setState(() => _busy = true);
    Analytics.event('care_routine_generate');
    try {
      final res = await FirebaseFunctions.instance
          .httpsCallable('careRoutine', options: HttpsCallableOptions(timeout: const Duration(seconds: 120)))
          .call(<String, dynamic>{});
      final Map data = res.data is Map ? res.data as Map : const {};
      if (!mounted) return;
      if (data['ok'] == true) {
        EvaSnack.show(context, 'Календарь готов ✨', type: EvaSnackType.success);
      } else {
        EvaSnack.show(context, (data['reason'] ?? 'Не получилось составить календарь').toString(), type: EvaSnackType.error);
      }
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      if (e.code == 'resource-exhausted') {
        Navigator.push(context, MaterialPageRoute(builder: (_) => const PaywallScreen(isFromProfile: true, source: 'care_routine')));
      } else {
        EvaSnack.show(context, e.message ?? 'Не получилось составить календарь', type: EvaSnackType.error);
      }
    } catch (_) {
      if (mounted) EvaSnack.show(context, 'Нет соединения. Попробуй ещё раз.', type: EvaSnackType.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggle(String part, int index, bool done) async {
    final ref = _todayLogRef;
    if (ref == null) return;
    Analytics.event('care_step_toggle', {'part': part});
    await ref.set({part: done ? FieldValue.arrayRemove([index]) : FieldValue.arrayUnion([index]), 'at': FieldValue.serverTimestamp()}, SetOptions(merge: true));
  }

  void _askEva(Map<String, dynamic> r) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const AIChatScreen(
          botType: 'cosmetologist',
          initialDisplayMessage: 'Вопрос по моему календарю ухода',
          initialTechnicalPrompt: 'У меня есть календарь ухода из моей полки (его составила ты). Я хочу кое-что уточнить по нему — '
              'спроси, что именно, и отвечай коротко, без таблиц.',
        ),
      ),
    );
  }

  List<Map<String, dynamic>> _maps(dynamic v) => v is List ? v.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList() : const [];
  List<String> _strings(dynamic v) => v is List ? v.map((e) => e.toString()).where((e) => e.isNotEmpty).toList() : const [];

  @override
  Widget build(BuildContext context) {
    final ref = _routineRef;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Календарь ухода'),
        leading: IconButton(icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20), onPressed: () => Navigator.maybePop(context)),
        actions: [
          IconButton(
            tooltip: 'Моя полка',
            icon: const Icon(PhosphorIconsLight.drop),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CosmeticShelfScreen())),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: EvaBackground(
        child: ref == null
            ? const SizedBox.shrink()
            : StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                stream: ref.snapshots(),
                builder: (context, snap) {
                  if (!snap.hasData) return const Center(child: CircularProgressIndicator());
                  final Map<String, dynamic>? r = snap.data!.data();
                  if (r == null) return _empty(context);
                  return _routine(context, r);
                },
              ),
      ),
    );
  }

  // ---------- Пустое состояние ----------
  Widget _empty(BuildContext context) {
    final theme = Theme.of(context);
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: CosmeticShelf.stream(),
      builder: (context, snap) {
        final int count = snap.data?.size ?? 0;
        return ListView(
          padding: const EdgeInsets.fromLTRB(EvaSpace.page, 8, EvaSpace.page, 40),
          children: [
            EvaCard(
              gradient: context.eva.hero,
              border: false,
              padding: const EdgeInsets.all(22),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                EvaOverline('Ева-косметолог', color: Colors.white.withValues(alpha: 0.85)),
                const SizedBox(height: 8),
                Text('Что, когда и в каком порядке', style: theme.textTheme.headlineSmall?.copyWith(color: Colors.white)),
                const SizedBox(height: 8),
                Text(
                  'Ева один раз разложит средства с твоей полки по дням недели: утро, вечера с активами и без, точечные средства и маски. '
                  'А ты просто открываешь «сегодня» и отмечаешь шаги.',
                  style: theme.textTheme.bodyMedium?.copyWith(color: Colors.white.withValues(alpha: 0.92)),
                ),
              ]),
            ),
            const SizedBox(height: 16),
            if (count == 0)
              EvaEmptyState(
                icon: PhosphorIconsLight.drop,
                title: 'Полка пока пустая',
                subtitle: 'Добавь средства, которые есть дома, — и Ева составит календарь из них.',
                actionLabel: 'Открыть «Мою полку»',
                onAction: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CosmeticShelfScreen())),
              )
            else
              EvaPrimaryButton(
                label: _busy ? 'Ева составляет календарь…' : 'Составить календарь из полки ($count)',
                icon: PhosphorIconsLight.calendarCheck,
                loading: _busy,
                onPressed: _busy ? null : _generate,
              ),
          ],
        );
      },
    );
  }

  // ---------- Календарь ----------
  Widget _routine(BuildContext context, Map<String, dynamic> r) {
    final theme = Theme.of(context);
    final morning = _maps(r['morning']);
    final evenings = _maps(r['evenings']);
    final spot = _maps(r['spot']);
    final weekly = _maps(r['weekly']).where((w) => (w['day'] is num ? (w['day'] as num).toInt() : 0) == _day).toList();
    final assessments = _maps(r['assessments']).where((item) => item['status'] != 'use');
    final rules = _strings(r['rules']);
    final missing = _strings(r['missing']);
    final String start = (r['start'] ?? '').toString();

    int eveningIndex(int day) => evenings.indexWhere((e) => (e['days'] is List) && (e['days'] as List).map((x) => x is num ? x.toInt() : 0).contains(day));
    final int ei = eveningIndex(_day);
    final Map<String, dynamic>? evening = ei >= 0 ? evenings[ei] : null;
    final Color eveningColor = _eveningColors[(ei < 0 ? 0 : ei) % _eveningColors.length];

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _todayLogRef?.snapshots(),
      builder: (context, logSnap) {
        final Map<String, dynamic> log = logSnap.data?.data() ?? const {};
        Set<int> doneOf(String k) => (log[k] is List) ? (log[k] as List).map((x) => x is num ? x.toInt() : -1).toSet() : <int>{};
        final Set<int> doneM = _isToday ? doneOf('m') : <int>{};
        final Set<int> doneE = _isToday ? doneOf('e') : <int>{};

        return ListView(
          padding: const EdgeInsets.fromLTRB(EvaSpace.page, 8, EvaSpace.page, 40),
          children: [
            // Шапка
            EvaCard(
              gradient: context.eva.hero,
              border: false,
              padding: const EdgeInsets.all(20),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                EvaOverline(_isToday ? 'Сегодня · ${_long[_day - 1]}' : _long[_day - 1], color: Colors.white.withValues(alpha: 0.85)),
                const SizedBox(height: 6),
                Text(
                  evening == null ? 'Твой уход' : '${(evening['emoji'] ?? '').toString()} ${(evening['name'] ?? 'Вечер').toString()}'.trim(),
                  style: theme.textTheme.headlineSmall?.copyWith(color: Colors.white),
                ),
                if ((r['intro'] ?? '').toString().isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(r['intro'].toString(), style: theme.textTheme.bodyMedium?.copyWith(color: Colors.white.withValues(alpha: 0.92))),
                ],
              ]),
            ),
            const SizedBox(height: 14),

            // Неделя
            Row(children: [
              for (int d = 1; d <= 7; d++)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: _DayChip(
                      label: _short[d - 1],
                      selected: d == _day,
                      today: d == DateTime.now().weekday,
                      dot: _eveningColors[(eveningIndex(d) < 0 ? 0 : eveningIndex(d)) % _eveningColors.length],
                      onTap: () => setState(() => _day = d),
                    ),
                  ),
                ),
            ]),
            if (evenings.length > 1) ...[
              const SizedBox(height: 10),
              Wrap(spacing: 12, runSpacing: 6, children: [
                for (int i = 0; i < evenings.length; i++)
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    Container(width: 8, height: 8, decoration: BoxDecoration(color: _eveningColors[i % _eveningColors.length], shape: BoxShape.circle)),
                    const SizedBox(width: 6),
                    Text((evenings[i]['name'] ?? '').toString(), style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                  ]),
              ]),
            ],
            const SizedBox(height: 16),

            // Утро
            if (morning.isNotEmpty)
              _StepsCard(
                title: 'Утро',
                icon: PhosphorIconsLight.sun,
                color: EvaColors.champagne,
                steps: morning,
                done: doneM,
                checkable: _isToday,
                onToggle: (i) => _toggle('m', i, doneM.contains(i)),
              ),
            if (evening != null)
              _StepsCard(
                title: 'Вечер · ${(evening['name'] ?? '').toString()}',
                icon: PhosphorIconsLight.moon,
                color: eveningColor,
                steps: _maps(evening['steps']),
                done: doneE,
                checkable: _isToday,
                onToggle: (i) => _toggle('e', i, doneE.contains(i)),
              ),

            if (weekly.isNotEmpty)
              _InfoCard(
                title: 'Сегодня ещё',
                icon: PhosphorIconsLight.sparkle,
                color: EvaColors.lavender,
                children: [for (final w in weekly) _ProductLine(product: w['product'].toString(), text: (w['how'] ?? '').toString())],
              ),
            if (spot.isNotEmpty)
              _InfoCard(
                title: 'Точечно, по необходимости',
                icon: PhosphorIconsLight.target,
                color: EvaColors.rose,
                children: [
                  for (final x in spot)
                    _ProductLine(product: x['product'].toString(), text: [x['how'], x['when']].where((e) => (e ?? '').toString().isNotEmpty).join(' · ')),
                ],
              ),
            if (assessments.isNotEmpty)
              _InfoCard(
                title: 'Почему часть средств вне графика',
                icon: PhosphorIconsLight.info,
                color: EvaColors.lavender,
                children: [
                  for (final item in assessments)
                    _ProductLine(
                      product: (item['product'] ?? 'Средство').toString(),
                      text: (item['reason'] ?? '').toString(),
                    ),
                ],
              ),
            if (rules.isNotEmpty)
              _InfoCard(
                title: 'Важно',
                icon: PhosphorIconsLight.warningCircle,
                color: EvaColors.warning,
                children: [for (final t in rules) _Bullet(text: t)],
              ),
            if (start.isNotEmpty)
              _InfoCard(title: 'Как начать', icon: PhosphorIconsLight.plant, color: EvaColors.sage, children: [Text(start, style: theme.textTheme.bodyMedium)]),
            if (missing.isNotEmpty)
              _InfoCard(
                title: 'Чего не хватает',
                icon: PhosphorIconsLight.shoppingBag,
                color: EvaColors.lavender,
                children: [for (final t in missing) _Bullet(text: t)],
              ),

            // Полка изменилась после составления
            StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: CosmeticShelf.stream(),
              builder: (context, s) {
                final int now = s.data?.size ?? -1;
                final int was = r['shelfCount'] is num ? (r['shelfCount'] as num).toInt() : now;
                if (now < 0 || now == was) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: EvaCard(
                    padding: const EdgeInsets.all(14),
                    child: Row(children: [
                      const EvaIconBubble(icon: PhosphorIconsLight.arrowsClockwise, color: EvaColors.rose, size: 38),
                      const SizedBox(width: 12),
                      Expanded(child: Text('Полка изменилась — обнови календарь, чтобы Ева учла новые средства.', style: theme.textTheme.bodyMedium)),
                    ]),
                  ),
                );
              },
            ),
            const SizedBox(height: 4),
            EvaSecondaryButton(
              label: _busy ? 'Ева обновляет календарь…' : 'Обновить по полке',
              icon: PhosphorIconsLight.arrowsClockwise,
              onPressed: _busy ? null : _generate,
            ),
            const SizedBox(height: 10),
            EvaSecondaryButton(label: 'Спросить Еву', icon: PhosphorIconsLight.chatCircleDots, onPressed: () => _askEva(r)),
            const SizedBox(height: 12),
            Text('Косметические советы, не лечение. Если кожа реагирует покраснением или жжением — сделай паузу и покажись дерматологу.',
                textAlign: TextAlign.center, style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ],
        );
      },
    );
  }
}

class _DayChip extends StatelessWidget {
  final String label;
  final bool selected;
  final bool today;
  final Color dot;
  final VoidCallback onTap;
  const _DayChip({required this.label, required this.selected, required this.today, required this.dot, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: selected ? theme.colorScheme.primary : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(16),
          border: today && !selected ? Border.all(color: theme.colorScheme.primary, width: 1.2) : null,
        ),
        child: Column(children: [
          Text(label, style: theme.textTheme.labelLarge?.copyWith(color: selected ? Colors.white : theme.colorScheme.onSurface, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Container(width: 7, height: 7, decoration: BoxDecoration(color: selected ? Colors.white : dot, shape: BoxShape.circle)),
        ]),
      ),
    );
  }
}

class _StepsCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final Color color;
  final List<Map<String, dynamic>> steps;
  final Set<int> done;
  final bool checkable;
  final void Function(int index) onToggle;
  const _StepsCard({
    required this.title,
    required this.icon,
    required this.color,
    required this.steps,
    required this.done,
    required this.checkable,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final int count = steps.length;
    final int doneCount = done.where((i) => i < count).length;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: EvaCard(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            EvaIconBubble(icon: icon, color: color, size: 36),
            const SizedBox(width: 10),
            Expanded(child: Text(title, style: theme.textTheme.titleMedium)),
            if (checkable) EvaPill(text: '$doneCount из $count', color: doneCount == count ? EvaColors.success : color),
          ]),
          const SizedBox(height: 8),
          for (int i = 0; i < count; i++)
            InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: checkable ? () => onToggle(i) : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: done.contains(i) ? EvaColors.success : color.withValues(alpha: 0.14),
                    ),
                    child: done.contains(i)
                        ? const Icon(Icons.check_rounded, size: 18, color: Colors.white)
                        : Text('${i + 1}', style: theme.textTheme.labelLarge?.copyWith(color: color, fontWeight: FontWeight.w700)),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(
                        (steps[i]['product'] ?? '').toString(),
                        style: theme.textTheme.titleSmall?.copyWith(
                          decoration: done.contains(i) ? TextDecoration.lineThrough : null,
                          color: done.contains(i) ? theme.colorScheme.onSurfaceVariant : null,
                        ),
                      ),
                      if ((steps[i]['how'] ?? '').toString().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(steps[i]['how'].toString(), style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                      ],
                      const SizedBox(height: 6),
                      Wrap(spacing: 6, runSpacing: 4, children: [
                        for (final k in ['step', 'amount', 'zone'])
                          if ((steps[i][k] ?? '').toString().isNotEmpty) EvaPill(text: steps[i][k].toString(), color: color),
                      ]),
                    ]),
                  ),
                ]),
              ),
            ),
          if (!checkable)
            Padding(
              padding: const EdgeInsets.only(bottom: 8, top: 2),
              child: Text('Отмечать шаги можно в сам день.', style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            ),
        ]),
      ),
    );
  }
}

class _InfoCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final Color color;
  final List<Widget> children;
  const _InfoCard({required this.title, required this.icon, required this.color, required this.children});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: EvaCard(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            EvaIconBubble(icon: icon, color: color, size: 36),
            const SizedBox(width: 10),
            Expanded(child: Text(title, style: theme.textTheme.titleMedium)),
          ]),
          const SizedBox(height: 10),
          ...children,
        ]),
      ),
    );
  }
}

class _ProductLine extends StatelessWidget {
  final String product;
  final String text;
  const _ProductLine({required this.product, required this.text});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(product, style: theme.textTheme.titleSmall),
        if (text.isNotEmpty) Text(text, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      ]),
    );
  }
}

class _Bullet extends StatelessWidget {
  final String text;
  const _Bullet({required this.text});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(top: 7),
          child: Container(width: 5, height: 5, decoration: BoxDecoration(color: theme.colorScheme.primary, shape: BoxShape.circle)),
        ),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: theme.textTheme.bodyMedium)),
      ]),
    );
  }
}
