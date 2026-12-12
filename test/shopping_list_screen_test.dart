import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_application_1/models/shopping_categories.dart';
import 'package:flutter_application_1/models/shopping_list_session.dart';
import 'package:flutter_application_1/screens/shopping_list_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const initial = [
    {
      'name': 'Пробный набор',
      'items': [
        {'name': 'Лунная фасоль'},
        {'name': 'Ледяная слива'},
        {'name': 'Звёздный рис', 'amount': 42, 'extra': true},
      ],
    },
  ];

  late StreamController<Object?> source;
  late List<List<Map<String, dynamic>>> writes;
  late List<Completer<void>> pending;
  ShoppingListSession? session;

  ShoppingListSession cart() => session ??= ShoppingListSession(
    watch: () => source.stream,
    save: (categories) {
      writes.add(categories);
      pending.add(Completer<void>());
      return pending.last.future;
    },
  );

  setUp(() {
    source = StreamController.broadcast(sync: true);
    writes = [];
    pending = [];
    session = null;
  });
  tearDown(() {
    session?.dispose();
    return source.close();
  });

  Future<void> open(WidgetTester tester, Object? data) async {
    await tester.pumpWidget(
      MaterialApp(home: ShoppingListView(session: cart())),
    );
    source.add(data);
    await tester.pumpAndSettle();
  }

  testWidgets('rapid selection, stale echo, clear, reopen before server ack', (
    tester,
  ) async {
    await open(tester, initial);
    final row = tester.getCenter(find.text('Ледяная слива'));
    await tester.tap(find.text('Лунная фасоль'));
    await tester.pump();
    expect(tester.getCenter(find.text('Ледяная слива')), row);
    await tester.tap(find.text('Ледяная слива'));
    source.add(writes.first);
    await tester.pump();
    expect(find.byIcon(Icons.check), findsNWidgets(2));
    await tester.tap(find.text('Очистить'));
    source.add(writes[1]);
    await tester.pumpAndSettle();
    expect(find.text('Лунная фасоль'), findsNothing);
    expect(find.text('Ледяная слива'), findsNothing);
    expect(find.text('Звёздный рис'), findsOneWidget);
    expect(find.byIcon(Icons.check), findsNothing);
    final items = writes.last.single['items'] as List;
    expect(items.single['extra'], true);
    await tester.pumpWidget(const SizedBox());
    await open(tester, writes.last);
    expect(find.text('42'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'write rejection restores the last good list without a success message',
    (tester) async {
      const checked = [
        {
          'items': [
            {'name': 'Лунная фасоль', 'isChecked': 'true'},
          ],
        },
      ];
      await open(tester, checked);
      await tester.tap(find.text('Очистить'));
      source.add(writes.last);
      await tester.pump();
      expect(find.text('Твой список пуст'), findsOneWidget);
      pending.single.completeError(StateError('rejected'));
      await tester.pumpAndSettle();
      expect(find.text('Лунная фасоль'), findsOneWidget);
      expect(find.textContaining('Не удалось сохранить'), findsOneWidget);
      expect(find.textContaining('удалены'), findsNothing);
    },
  );

  testWidgets('catalog preserves latest list while adding a product', (
    tester,
  ) async {
    await open(tester, initial);
    await tester.tap(find.text('ДОБАВИТЬ ПРОДУКТЫ'));
    await tester.pumpAndSettle();
    expect(find.text('Добавить в список (3)'), findsOneWidget);
    await tester.tap(find.text('Огурцы'));
    await tester.pump();
    source.add([
      ...initial,
      {
        'name': 'Новое',
        'items': [
          {'name': 'Сахарная луна'},
        ],
      },
    ]);
    await tester.tap(find.text('Добавить в список (4)'));
    await tester.pumpAndSettle();
    expect(writes.single, hasLength(3));
    expect(writes.single[1]['items'].single['name'], 'Сахарная луна');
    expect(writes.single.first['items'].last['amount'], 42);
    expect(writes.single.last['items'].single['name'], 'Огурцы');
  });

  testWidgets(
    'invalid or unavailable data does not leave a spinner or allow overwrite',
    (tester) async {
      await open(tester, [
        {'items': 'unexpected'},
      ]);
      expect(find.text('Повторить'), findsOneWidget);
      await tester.tap(find.text('Повторить'));
      source.addError(StateError('denied'));
      await tester.pumpAndSettle();
      expect(find.text('Повторить'), findsOneWidget);
      expect(writes, isEmpty);
    },
  );

  testWidgets('empty stream times out and can recover after retry', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: ShoppingListView(session: cart())),
    );
    await tester.pump(const Duration(seconds: 9));
    expect(find.text('Повторить'), findsOneWidget);
    await tester.tap(find.text('Повторить'));
    source.add(initial);
    await tester.pumpAndSettle();
    expect(find.text('Лунная фасоль'), findsOneWidget);
    expect(writes, isEmpty);
  });

  testWidgets('clear only the checked duplicate after old write failure', (
    tester,
  ) async {
    await open(tester, [
      {
        'items': [
          {'name': 'Метеорный мёд', 'amount': '1'},
          {'name': 'Метеорный мёд', 'amount': '2'},
        ],
      },
    ]);
    await tester.tap(find.text('Метеорный мёд').first);
    await tester.pump();
    await tester.tap(find.text('Очистить'));
    pending.first.completeError(StateError('superseded'));
    await tester.pumpAndSettle();
    pending.last.complete();
    await tester.pumpAndSettle();
    expect(find.text('Метеорный мёд'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.textContaining('Не удалось сохранить'), findsNothing);
    source.add(initial);
    await tester.pumpAndSettle();
    expect(find.text('Звёздный рис'), findsOneWidget);
  });
  testWidgets('reopening shows the partial clear before another snapshot', (
    tester,
  ) async {
    Widget openCart() => MaterialApp(home: ShoppingListView(session: cart()));
    await tester.pumpWidget(openCart());
    source.add(initial);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Лунная фасоль'));
    await tester.pump();
    await tester.tap(find.text('Очистить'));
    await tester.pumpWidget(const SizedBox());
    // SDK and server have not responded since the user tapped "Clear".
    await tester.pumpWidget(openCart());
    expect(find.text('Лунная фасоль'), findsNothing);
    expect(find.text('Ледяная слива'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('write failure rolls back while the list is closed', (
    tester,
  ) async {
    await open(tester, initial);
    await tester.tap(find.text('Лунная фасоль'));
    await tester.pump();
    await tester.tap(find.text('Очистить'));
    await tester.pumpWidget(const SizedBox());
    pending.first.complete();
    pending.last.completeError(
      StateError('rejected while the list was closed'),
    );
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(home: ShoppingListView(session: cart())),
    );
    expect(find.text('Лунная фасоль'), findsOneWidget);
    expect(find.textContaining('Не удалось сохранить'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('updates received while closed are visible on the first frame', (
    tester,
  ) async {
    await open(tester, initial);
    await tester.pumpWidget(const SizedBox());
    source.add(const [
      {
        'items': [
          {'name': 'Свежие огурцы'},
        ],
      },
    ]);
    await tester.pumpWidget(
      MaterialApp(home: ShoppingListView(session: cart())),
    );
    expect(find.text('Свежие огурцы'), findsOneWidget);
    expect(find.text('Лунная фасоль'), findsNothing);
  });

  testWidgets(
    'clear all is last in Firestore even with delayed acknowledgements and a cold restart',
    (tester) async {
      final queue = ShoppingWriteQueue((next) {
        writes.add(next);
        pending.add(Completer<void>());
        return pending.last.future;
      });
      session = ShoppingListSession(
        watch: () => source.stream,
        save: queue.save,
      );
      await open(tester, initial);
      expect(cart().itemCount, 3);
      for (final name in ['Лунная фасоль', 'Ледяная слива', 'Звёздный рис']) {
        await tester.tap(find.text(name));
      }
      await tester.pump();
      await tester.tap(find.text('Очистить'));
      await tester.pump();
      expect(cart().itemCount, 0);
      expect(writes, hasLength(1));
      expect(find.text('Твой список пуст'), findsOneWidget);
      expect(cart().saving, isTrue);

      // Доступен только локальный кэш. Старые галочки не возвращают товары.
      queue.onPendingSnapshot(initial);
      await tester.pump();
      expect(writes, hasLength(1));
      for (var i = 0; i < 3; i++) {
        final event = shoppingCategories(writes[i]);
        queue.onPendingSnapshot(event);
        source.add(event);
        await tester.pump();
        expect(cart().itemCount, 0);
        expect(writes, hasLength(i + 2));
      }
      expect(writes.last, isEmpty);
      for (final ack in pending.reversed) {
        ack.complete();
      }
      await tester.pumpAndSettle();
      expect(cart().saving, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      session!.dispose();
      session = null;
      await open(tester, writes.last);
      expect(cart().itemCount, 0);
      expect(find.text('Твой список пуст'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    },
  );

  test('a rejected write cannot block a subsequent clear', () async {
    final queue = ShoppingWriteQueue((next) {
      writes.add(next);
      if (next.isNotEmpty) throw StateError('rejected');
      return Future.value();
    });
    final first = queue.save(shoppingCategories(initial));
    final last = queue.save([]);
    await expectLater(first, throwsStateError);
    await last;
    expect(writes.last, isEmpty);
  });
}
