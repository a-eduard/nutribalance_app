import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_application_1/widgets/admin_purchase_card.dart';

Future<void> showCard(WidgetTester tester, Map<String, dynamic> data) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
          child: SingleChildScrollView(
            child: SizedBox(width: 290, child: AdminPurchaseCard(stats: data)),
          ),
        ),
      ),
    ),
  );
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('Старые totals не выдаются за проверенные оплаты', (
    tester,
  ) async {
    await showCard(tester, {
      'total': 14,
      'last30': 8,
      'byProduct': {'eva_pro_year': 1},
    });
    expect(find.textContaining('Сервер пока'), findsOneWidget);
    expect(find.text('14'), findsNothing);
    expect(find.text('Год'), findsNothing);
  });
  testWidgets('Ошибка чтения не выглядит как отсутствие продаж', (
    tester,
  ) async {
    for (final data in <Map<String, dynamic>>[
      {},
      {'schemaVersion': 2, 'available': false, 'total': 0},
      {'schemaVersion': 2, 'available': true, 'total': null},
    ]) {
      await showCard(tester, data);
      expect(find.textContaining('Не удалось'), findsOneWidget);
      expect(find.text('0'), findsNothing);
    }
  });
  testWidgets('Не смешиваем счета и доступ на узком экране', (tester) async {
    await showCard(tester, {
      'schemaVersion': 2,
      'available': true,
      'total': 16,
      'last30': 5,
      'byProduct': <Object?, Object?>{
        'eva_pro_year': 3,
        'eva_pro_month_promo': 2,
      },
      'trials': 4,
      'refunded': 1,
      'refunding': 0,
      'unverified': 6,
      'tests': 7,
      'other': 8,
      'zero': 9,
    });
    for (final value in [
      '16',
      '5',
      'Год',
      '3',
      'Месяц · промо',
      '2',
      'Действующий пробный период',
      '4',
      'Возвращены',
      '1',
      'Возврат в процессе',
      '0',
      'Без проверки RuStore',
      '6',
      'Тесты и покупки владельца',
      '7',
      'Недостаточно данных о платеже',
      '8',
      'На сумму 0 ₽',
      '9',
    ]) {
      expect(find.text(value), findsOneWidget);
    }
  });
  testWidgets('Непроверенный старый заказ при нуле продаж', (tester) async {
    await showCard(tester, {
      'schemaVersion': 2,
      'available': true,
      'total': 0,
      'last30': 0,
      'unverified': 1,
      'zero': 0,
    });
    expect(find.text('0'), findsNWidgets(2));
    expect(find.text('1'), findsOneWidget);
    expect(find.text('На сумму 0 ₽'), findsNothing);
    expect(find.textContaining('История старых'), findsOneWidget);
  });
}
