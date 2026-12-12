import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_application_1/services/eva_call_context.dart';
import 'package:flutter_application_1/services/eva_call_data.dart';
import 'package:flutter_application_1/services/eva_live_voice_service.dart';

void main() {
  test('Контекст ограничен темой, размером и разрешёнными полями', () {
    final sources = <String, List<EvaContextRow>?>{
      'Профиль': [
        {'age': 28, 'email': 'secret@example.com', 'cycleLength': 29},
      ],
      'Полка': [
        {'productName': 'Бальзам', 'photo': 'secret'},
      ],
      'Чат': [
        {
          'role': 'ai',
          'text':
              'Лёгкий крем https://example.com/secret secret@example.com ${'🪷' * 6000}',
        },
      ],
      'Сканы': [
        {'kind': 'food', 'productName': 'Томаты'},
      ],
      'Кожа': null,
    };
    final care = formatEvaCallContext('care', sources, '2026-12-12')!;
    expect(care.runes.length, lessThanOrEqualTo(4500));
    expect(care, contains('Бальзам'));
    expect(care, contains('Лёгкий крем'));
    expect(care, contains('Кожа — источник недоступен'));
    expect(care, isNot(matches(RegExp('secret|cycleLength|Томаты'))));
    expect(formatEvaCallContext('other', sources, 'today'), isNull);
    final food = formatEvaCallContext('food', sources, 'today')!;
    expect(food, contains('Томаты'));
    expect(food, isNot(contains('Бальзам')));
    final health = formatEvaCallContext('health', sources, 'today')!;
    expect(health, contains('cycleLength=29'));
    expect(health, isNot(contains('secret')));
  });

  test(
    'Названия доступны при сбое резюме и не обрезаются при переполнении',
    () {
      final names = ['Марка А — бальзам', 'Марка А — крем'];
      expect(mergeEvaLiveVoiceNote(null, names), contains('Что купить'));
      final draft = mergeEvaLiveVoiceNote('я' * 800, names)!;
      expect(draft, contains(names.last));
      expect(normalizeEvaLiveVoiceNote(draft), isNull);
    },
  );

  const salt = {'name': 'Соль', 'category': 'Специи', 'amount': '1 г'};
  const tomato = {'name': 'Томат', 'category': 'Овощи', 'amount': '2 шт.'};
  test('Карточка отбрасывает неверный формат и повторные позиции', () {
    final event = {
      'title': 'Салат',
      'servings': 2,
      'items': [
        salt,
        {...salt, 'name': ' соль '},
        tomato,
      ],
    };
    expect(EvaCallRecipe.fromEvent(event)!.ingredients.length, 2);
    expect(EvaCallRecipe.fromEvent({...event, 'servings': 0}), isNull);
    expect(
      EvaCallRecipe.fromEvent({
        ...event,
        'items': [
          {'name': 'Томат'},
        ],
      }),
      isNull,
    );
  });

  test(
    'Повтор после конфликта сохраняет стороннюю правку, количество и отметку',
    () async {
      var writes = 0;
      Map<String, dynamic>? document;
      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return document == null
              ? http.Response('{}', 404)
              : http.Response.bytes(utf8.encode(jsonEncode(document)), 200);
        }
        final write = jsonDecode(
          utf8.decode(request.bodyBytes),
        )['writes'].single;
        writes++;
        if (writes == 1) {
          expect(write['currentDocument'], {'exists': false});
          document = {
            'updateTime': '2026-12-12T10:00:00Z',
            'fields': {
              'categories': {
                'arrayValue': {
                  'values': [
                    {
                      'mapValue': {
                        'fields': {
                          'name': {'stringValue': 'Прочее'},
                          'items': {
                            'arrayValue': {
                              'values': [
                                {
                                  'mapValue': {
                                    'fields': {
                                      'name': {'stringValue': ' СОЛЬ  '},
                                      'amount': {'stringValue': '1 кг'},
                                      'isChecked': {'booleanValue': true},
                                    },
                                  },
                                },
                              ],
                            },
                          },
                        },
                      },
                    },
                  ],
                },
              },
            },
          };
          return http.Response(
            '{"error":{"status":"FAILED_PRECONDITION"}}',
            400,
          );
        }
        expect(write['currentDocument'], {
          'updateTime': document!['updateTime'],
        });
        document!['fields'] = write['update']['fields'];
        return http.Response('{}', 200);
      });
      Future<int> add() => commitEvaIngredients(
        client: client,
        project: 'demo',
        uid: 'tester',
        headers: {},
        items: [salt, tomato],
        checkOwner: () async {},
      );
      expect(await add(), 1);
      expect(await add(), 0);
      expect(writes, 2);
      final data = jsonEncode(document);
      expect(data, contains('1 кг'));
      expect(data, contains('"booleanValue":true'));
      expect(data, isNot(contains('1 г')));
      expect(data, contains('Томат'));
    },
  );

  test(
    'При смене аккаунта между чтением и записью запись блокируется',
    () async {
      var checks = 0;
      final methods = <String>[];
      final client = MockClient((request) async {
        methods.add(request.method);
        return http.Response('{}', 404);
      });
      await expectLater(
        commitEvaIngredients(
          client: client,
          project: 'demo',
          uid: 'tester',
          headers: {},
          items: [salt],
          checkOwner: () async {
            if (++checks > 1) throw StateError('account changed');
          },
        ),
        throwsStateError,
      );
      expect(methods, ['GET']);
    },
  );
}
