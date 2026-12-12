import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'database_service.dart';

typedef EvaContextRow = Map<String, dynamic>;
const _bots = {
  'food': 'dietitian',
  'care': 'cosmetologist',
  'health': 'analyses',
};

Future<String?> loadEvaCallContext(String uid, String topic) async {
  final bot = _bots[topic];
  bool ownsAccount() =>
      uid.isNotEmpty && FirebaseAuth.instance.currentUser?.uid == uid;
  if (bot == null || !ownsAccount()) return null;
  final user = FirebaseFirestore.instance.collection('users').doc(uid);
  const timeout = Duration(milliseconds: 3200);
  Future<List<EvaContextRow>?> one(DocumentReference<EvaContextRow> ref) async {
    try {
      final result = await ref.get().timeout(timeout);
      return [if (result.data() case final row?) row];
    } catch (_) {
      return null;
    }
  }

  Future<List<EvaContextRow>?> recent(Query<EvaContextRow> query) async {
    try {
      final result = await query.get().timeout(timeout);
      return result.docs.map((doc) => doc.data()).toList();
    } catch (_) {
      return null;
    }
  }

  final today = DatabaseService().getTodayDocId();
  final queries = {
    'Чат': recent(
      user
          .collection('ai_chats_$bot')
          .orderBy('timestamp', descending: true)
          .limit(10),
    ),
    if (topic == 'care') ...{
      'Полка': recent(user.collection('cosmetics_shelf').limit(40)),
      'Кожа': recent(
        user.collection('skin_checks').orderBy('at', descending: true).limit(1),
      ),
      'Уход': one(user.collection('care').doc('routine')),
    },
    if (topic != 'health')
      'Сканы': recent(
        user.collection('label_scans').orderBy('at', descending: true).limit(8),
      ),
    if (topic == 'food') ...{
      'Анкета': one(user),
      'Цель': one(user.collection('nutrition_goal').doc('current')),
      'Дневник': recent(
        user
            .collection('meals')
            .orderBy(FieldPath.documentId, descending: true)
            .limit(3),
      ),
    },
    if (topic == 'health') ...{
      'Профиль': one(user),
      'Календарь': one(user.collection('cycle_logs').doc(today)),
      'Активность': one(user.collection('health_daily').doc(today)),
    },
  };
  final values = await Future.wait(queries.values);
  if (!ownsAccount() || values.every((value) => value == null)) return null;
  return formatEvaCallContext(
    topic,
    Map.fromIterables(queries.keys, values),
    today,
  );
}

String _clean(Object? value) {
  if (value is Timestamp) {
    return value.toDate().toLocal().toIso8601String().split('T').first;
  }
  if (value is List) {
    return value.take(10).map(_clean).where((s) => s.isNotEmpty).join(', ');
  }
  if (value is! String && value is! num && value is! bool) return '';
  return value
      .toString()
      .replaceAll(RegExp(r'\x60{3}[\s\S]*?(?:\x60{3}|$)'), '')
      .replaceAll(
        RegExp(
          r'https?://\S+|\S+@\S+|\+?\d[\d ()-]{8,}\d|[A-Za-z0-9_-]{26,}',
          caseSensitive: false,
        ),
        '…',
      )
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

String _clip(String text, int limit) {
  if (text.runes.length <= limit) return text;
  return '${String.fromCharCodes(text.runes.take(limit - 1))}…';
}

String _fields(Map row, List<String> keys) {
  final pieces = <String>[];
  for (final key in keys) {
    final value = _clean(row[key]);
    if (value.isNotEmpty) pieces.add('$key=${_clip(value, 150)}');
  }
  return pieces.join(', ');
}

Iterable<String> _rows(String topic, String source, EvaContextRow row) sync* {
  switch (source) {
    case 'Чат':
      final text = _clean(row['text']);
      if (text.isNotEmpty) {
        final author = ['ai', 'assistant', 'model'].contains(row['role'])
            ? 'Ева'
            : 'Пользователь';
        final date = _clean(row['timestamp']);
        yield '$author ($date) ${_clip(text, 420)}';
      }
    case 'Анкета':
      if (row['questionnaire'] case final Map answers) {
        yield _fields(answers, [
          'Тип питания',
          'Режим питания',
          'Отношение к готовке',
        ]);
      }
    case 'Цель':
      yield _fields(row, ['calories', 'protein', 'fat', 'carbs', 'fiber']);
    case 'Дневник':
      yield _fields(row, ['date', 'calories', 'protein', 'fat', 'carbs']);
      for (final item in (row['items'] as List? ?? []).whereType<Map>().take(
        6,
      )) {
        yield _fields(item, ['name', 'calories']);
      }
    case 'Профиль':
      yield _fields(row, [
        'age',
        'height',
        'weight',
        'cycleLength',
        'lastPeriodStartDate',
        'isPregnant',
        'pregnancyStartDate',
      ]);
      if (row['questionnaire'] case final Map answers) {
        yield _fields(answers, ['Аллергии']);
      }
    case 'Календарь':
      yield _fields(row, ['mood', 'sleep']);
      if (row['symptoms'] case final Map symptoms) {
        for (final entry in symptoms.entries.take(10)) {
          if (entry.value is num) {
            yield 'Симптом ${_clean(entry.key)} ${entry.value}';
          }
        }
      }
    case 'Активность':
      yield _fields(row, ['steps', 'sleepMin', 'activeKcal']);
    case 'Полка':
      yield _fields(row, ['productName', 'productType']);
    case 'Кожа':
      yield _fields(row, ['at', 'skinType', 'sensitivity']);
      for (final item in (row['concerns'] as List? ?? []).whereType<Map>().take(
        5,
      )) {
        yield _fields(item, ['name', 'zone', 'level']);
      }
    case 'Уход':
      yield _fields(row, ['at']);
      for (final item in (row['assessments'] as List? ?? []).whereType<Map>()) {
        yield _fields(item, ['product', 'status', 'reason']);
      }
    case 'Сканы':
      if (row['kind'] == (topic == 'food' ? 'food' : 'cosmetic')) {
        yield _fields(row, ['at', 'productName', 'productType', 'score']);
      }
  }
}

String? formatEvaCallContext(
  String topic,
  Map<String, List<EvaContextRow>?> sources,
  String today,
) {
  final allowed = switch (topic) {
    'food' => ['Анкета', 'Цель', 'Дневник', 'Сканы', 'Чат'],
    'care' => ['Полка', 'Кожа', 'Уход', 'Сканы', 'Чат'],
    'health' => ['Профиль', 'Календарь', 'Активность', 'Чат'],
    _ => null,
  };
  if (allowed == null) return null;
  final sections = [
    'Дата дневника $today. Выборка последних записей. Новые записи идут первыми.',
  ];
  for (final name in allowed) {
    final rows = sources[name];
    if (rows == null) {
      sections.add('$name — источник недоступен');
      continue;
    }
    final lines = rows
        .expand((row) => _rows(topic, name, row))
        .where((s) => s.isNotEmpty);
    final limit = switch (name) {
      'Полка' => 1050,
      'Уход' => 840,
      'Кожа' => 400,
      'Сканы' => 280,
      'Дневник' => 1200,
      'Чат' => 1900,
      _ => 600,
    };
    final content = lines.join('\n');
    sections.add(
      '[$name]\n${content.isEmpty ? "нет записей" : _clip(content, limit)}',
    );
  }
  return _clip(sections.join('\n'), 4500);
}
