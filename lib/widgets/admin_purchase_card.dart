import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'eva_ui.dart';

/// Счета и права Premium имеют разные единицы измерения.
class AdminPurchaseCard extends StatelessWidget {
  const AdminPurchaseCard({super.key, required this.stats});

  final Map<String, dynamic> stats;

  static const _plans = {
    'eva_sub_1_month': 'Месяц · старый тариф',
    'eva_sub_1_month_promo': 'Месяц · старый промотариф',
    'eva_sub_1_year': 'Год · старый тариф',
    'eva_sub_1_year_promo': 'Год · старый промотариф',
    'eva_pro_month': 'Месяц',
    'eva_pro_month_promo': 'Месяц · промо',
    'eva_pro_year': 'Год',
    'eva_pro_year_promo': 'Год · промо',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final caption = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final number = NumberFormat.decimalPattern('ru');
    String count(Object? n) =>
        n is num && n.isFinite && n >= 0 && n == n.toInt()
        ? number.format(n)
        : '—';
    Widget metric(String field, String label) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(count(stats[field]), style: theme.textTheme.headlineSmall),
          Text(label, style: caption),
        ],
      ),
    );
    Widget line(String label, Object? value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(child: Text(label, style: theme.textTheme.bodyMedium)),
          const SizedBox(width: 8),
          Text(count(value), style: theme.textTheme.titleSmall),
        ],
      ),
    );

    final products = stats['byProduct'];
    final legacy = stats.isNotEmpty && stats['schemaVersion'] != 2;
    return EvaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const EvaOverline('Оплаты RuStore'),
          const SizedBox(height: 12),
          if (legacy)
            const Text(
              'Сервер пока не разделяет платежи и выдачу Premium. '
              'Подтверждённые оплаты недоступны.',
            )
          else if (stats['available'] != true || stats['total'] == null)
            const Text(
              'Не удалось получить данные об оплатах. Обновите статистику.',
            )
          else ...[
            Row(
              children: [
                metric('total', 'подтверждено'),
                const SizedBox(width: 8),
                metric('last30', 'за 30 дней'),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'По данным Firebase, включая продления. Без возвратов, тестов и покупок владельца.',
              style: caption,
            ),
            if (products is Map && products.isNotEmpty) ...[
              const Divider(height: 24),
              const EvaOverline('Тарифы за 30 дней'),
              for (final entry in products.entries)
                line(_plans[entry.key] ?? 'Другой тариф', entry.value),
            ],
            const Divider(height: 24),
            const EvaOverline('Счета за всё время'),
            line('Возвращены', stats['refunded']),
            line('Возврат в процессе', stats['refunding']),
            if (stats['zero'] is num && (stats['zero'] as num) > 0)
              line('На сумму 0 ₽', stats['zero']),
            const Divider(height: 24),
            const EvaOverline('Записи о подписках'),
            line('Действующий пробный период', stats['trials']),
            line('Без проверки RuStore', stats['unverified']),
            line('Тесты и покупки владельца', stats['tests']),
            line('Недостаточно данных о платеже', stats['other']),
            const SizedBox(height: 8),
            Text(
              'Период считается с даты первой записи счёта в Firebase. Возвраты видны после обновления статуса. История старых и нулевых операций неполная.',
              style: caption,
            ),
          ],
        ],
      ),
    );
  }
}
