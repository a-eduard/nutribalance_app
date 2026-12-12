import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:http/http.dart' as http;

export 'eva_call_context.dart' show loadEvaCallContext;

String _key(String name) =>
    name.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

DocumentReference<Map<String, dynamic>> _list(String uid) {
  if (uid.isEmpty || FirebaseAuth.instance.currentUser?.uid != uid) {
    throw StateError('Account changed');
  }
  return FirebaseFirestore.instance
      .collection('users')
      .doc(uid)
      .collection('shopping_list')
      .doc('current');
}

Future<Map<String, String>> loadEvaCallShoppingAmounts(String uid) async {
  final snapshot = await _list(uid).get().timeout(const Duration(seconds: 6));
  _list(uid);
  final categories = snapshot.data()?['categories'] as List? ?? const [];
  final amounts = <String, String>{};
  for (final category in categories) {
    for (final item in category['items'] as List? ?? const []) {
      final name = _key(item['name'] as String);
      amounts[name] = item['amount']?.toString() ?? '';
    }
  }
  return amounts;
}

Future<int> addEvaCallIngredients(
  String uid,
  List<Map<String, String>> items,
) async {
  final reference = _list(uid);
  final snapshot = await reference
      .get(const GetOptions(source: Source.server))
      .timeout(const Duration(seconds: 6));
  if (snapshot.metadata.hasPendingWrites) {
    throw StateError('Shopping list is syncing');
  }
  _list(uid);
  final auth = FirebaseAuth.instance;
  final token = await auth.currentUser!.getIdToken().timeout(
    const Duration(seconds: 7),
  );
  if (token == null) throw StateError('Missing token');
  const appCheckRequired = bool.fromEnvironment('EVA_LIVE_VOICE_APP_CHECK');
  final check = appCheckRequired
      ? await FirebaseAppCheck.instance.getToken().timeout(
          const Duration(seconds: 6),
        )
      : null;
  if (appCheckRequired && check == null) {
    throw StateError('Missing App Check token');
  }
  final headers = {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
    if (check != null) 'X-Firebase-AppCheck': check,
  };
  final client = http.Client();
  try {
    final added = await commitEvaIngredients(
      client: client,
      project: Firebase.app().options.projectId,
      uid: uid,
      headers: headers,
      items: items,
      checkOwner: () async {
        _list(uid);
      },
    );
    // The existing shopping screen and chat also read the SDK's local cache.
    try {
      await _list(uid)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // The write was already acknowledged. The next snapshot refreshes the cache.
    }
    return added;
  } finally {
    client.close();
  }
}

typedef _Json = Map<String, dynamic>;

// Use the document version for a single conditional write. A concurrent edit
// forces a new merge. Keep existing Firestore values and unknown fields intact.
Future<int> commitEvaIngredients({
  required http.Client client,
  required String project,
  required String uid,
  required Map<String, String> headers,
  required List<Map<String, String>> items,
  required Future<void> Function() checkOwner,
}) async {
  if (items.isEmpty || items.length > 20 || uid.contains('/')) {
    throw ArgumentError('Invalid ingredient list');
  }
  final root = 'projects/$project/databases/(default)/documents';
  final name = '$root/users/$uid/shopping_list/current';
  final document = Uri.https('firestore.googleapis.com', '/v1/$name');
  final commit = Uri.https('firestore.googleapis.com', '/v1/$root:commit');
  const timeout = Duration(seconds: 8);
  for (var attempt = 0; attempt < 3; attempt++) {
    await checkOwner();
    final response = await client
        .get(document, headers: headers)
        .timeout(timeout);
    if (response.statusCode != 200 && response.statusCode != 404) {
      throw StateError('Shopping list unavailable');
    }
    final exists = response.statusCode == 200;
    final data = exists
        ? jsonDecode(utf8.decode(response.bodyBytes)) as _Json
        : <String, dynamic>{};
    final version = data['updateTime'];
    if (exists && (version is! String || version.isEmpty)) {
      throw StateError('Missing shopping list version');
    }
    final categories = _array(data['fields']?['categories']);
    final added = _merge(categories, items);
    if (added == 0) return 0;
    final write = {
      'update': {
        'name': name,
        'fields': {
          'categories': {
            'arrayValue': {'values': categories},
          },
        },
      },
      'updateMask': {
        'fieldPaths': ['categories'],
      },
      'updateTransforms': [
        {'fieldPath': 'updatedAt', 'setToServerValue': 'REQUEST_TIME'},
      ],
      'currentDocument': exists ? {'updateTime': version} : {'exists': false},
    };
    await checkOwner();
    final result = await client
        .post(
          commit,
          headers: headers,
          body: utf8.encode(
            jsonEncode({
              'writes': [write],
            }),
          ),
        )
        .timeout(timeout);
    if (result.statusCode == 200) return added;
    final code =
        (jsonDecode(utf8.decode(result.bodyBytes))
            as _Json)['error']?['status'];
    if (!const {
      'FAILED_PRECONDITION',
      'ALREADY_EXISTS',
      'ABORTED',
      'NOT_FOUND',
    }.contains(code)) {
      throw StateError('Shopping list write failed');
    }
  }
  throw StateError('Shopping list changed repeatedly');
}

List<dynamic> _array(dynamic value) {
  if (value == null) return [];
  final array = value['arrayValue'] as _Json;
  return array['values'] as List? ?? [];
}

int _merge(List<dynamic> categories, List<Map<String, String>> items) {
  final groups = <String, List<dynamic>>{};
  final existing = <String>{};
  for (final category in categories) {
    final fields = category['mapValue']['fields'] as _Json;
    final group = fields['name']['stringValue'] as String;
    final contents = _array(fields['items']);
    fields['items'] = {
      'arrayValue': {'values': contents},
    };
    groups[_key(group)] = contents;
    for (final entry in contents) {
      existing.add(
        _key(entry['mapValue']['fields']['name']['stringValue'] as String),
      );
    }
  }
  var added = 0;
  for (final item in items) {
    final name = item['name']?.trim() ?? '';
    if (name.isEmpty || !existing.add(_key(name))) continue;
    final category = item['category']?.trim() ?? '';
    final group = category.isEmpty ? 'Из рецептов' : category;
    final contents = groups.putIfAbsent(_key(group), () {
      final members = <dynamic>[];
      categories.add({
        'mapValue': {
          'fields': {
            'name': {'stringValue': group},
            'items': {
              'arrayValue': {'values': members},
            },
          },
        },
      });
      return members;
    });
    contents.add({
      'mapValue': {
        'fields': {
          'name': {'stringValue': name},
          'amount': {'stringValue': item['amount']?.trim() ?? ''},
          'isChecked': {'booleanValue': false},
        },
      },
    });
    added++;
  }
  return added;
}
