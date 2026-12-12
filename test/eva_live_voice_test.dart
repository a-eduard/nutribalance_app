import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_application_1/screens/eva_live_voice_screen.dart';

import 'package:flutter_application_1/services/eva_live_voice_service.dart';

void main() {
  testWidgets('разрешение на расшифровку выключено при открытии звонка', (
    tester,
  ) async {
    const record = MethodChannel('com.llfbandit.record/messages');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(record, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(record, null));
    await tester.pumpWidget(
      MaterialApp(
        home: EvaLiveVoiceScreen(
          endpoint: Uri.parse('wss://pilot.example/voice'),
        ),
      ),
    );
    expect(find.textContaining('сервису ИИ'), findsOneWidget);
    final consent = find.byType(SwitchListTile);
    expect(tester.widget<SwitchListTile>(consent).value, isFalse);
    final guide = find.text('Инструкция');
    await tester.ensureVisible(guide);
    await tester.tap(guide);
    await tester.pumpAndSettle();
    expect(find.text('Как позвонить Еве'), findsOneWidget);
    expect(find.textContaining('30 минут в месяц'), findsOneWidget);
    expect(find.textContaining('до 55 дней'), findsWidgets);
    expect(find.textContaining('Gemini'), findsNothing);
    expect(find.textContaining('Google'), findsNothing);
    await tester.ensureVisible(find.text('Понятно'));
    await tester.tap(find.text('Понятно'));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(consent).value, isFalse);
    final picker = find.text('Что учитывать');
    await tester.ensureVisible(picker);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    expect(find.byType(CheckboxListTile), findsNWidgets(3));
    for (final checkbox in tester.widgetList<CheckboxListTile>(
      find.byType(CheckboxListTile),
    )) {
      expect(checkbox.value, isFalse);
    }
    final care = tester.widget<CheckboxListTile>(
      find.widgetWithText(CheckboxListTile, 'Косметолог'),
    );
    expect(care.onChanged, isNull);
    await tester.ensureVisible(find.text('Подготовить итоги разговора'));
    await tester.tap(find.text('Подготовить итоги разговора'));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(consent).value, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('итог сохраняется только как непустой текст', () {
    expect(normalizeEvaLiveVoiceNote(null), isNull);
    expect(normalizeEvaLiveVoiceNote({'text': 'черновик'}), isNull);
    expect(normalizeEvaLiveVoiceNote('  \n '), isNull);
    expect(normalizeEvaLiveVoiceNote('  короткий итог \n '), 'короткий итог');
  });

  test('ограничение длины совпадает с Unicode code points сервера', () {
    final text = '🙂' * evaLiveVoiceNoteLimit;
    expect(normalizeEvaLiveVoiceNote(' $text '), text);
    expect(normalizeEvaLiveVoiceNote('$text!'), isNull);
  });

  test('отключает запоздалое аудио при перебивании', () {
    final turn = EvaLiveVoiceTurn();
    expect(turn.acceptsAudio, isFalse);
    turn.startResponse();
    expect(turn.acceptsAudio, isTrue);
    turn.interrupt();
    expect(turn.acceptsAudio, isFalse);
    expect(turn.finishResponse(), isNull);
    turn.startResponse();
    expect(turn.acceptsAudio, isTrue);
  });

  test('окончание генерации допускает доигрывание, пока реплика актуальна', () {
    final turn = EvaLiveVoiceTurn()..startResponse();
    final response = turn.finishResponse()!;
    expect(turn.acceptsAudio, isFalse);
    expect(turn.isCurrent(response), isTrue);
    turn.interrupt();
    expect(turn.isCurrent(response), isFalse);
  });
}
