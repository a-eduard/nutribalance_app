import 'dart:async';

import 'package:flutter/foundation.dart';

import 'shopping_categories.dart';

/// Живая корзина одного аккаунта. Переживает закрытие экрана, поэтому не
/// ждёт повторного чтения Firestore и не теряет результат незавершённых записей.
class ShoppingListSession extends ChangeNotifier {
  ShoppingListSession({
    required Stream<Object?> Function() watch,
    required Future<void> Function(ShoppingCategories categories) save,
  }) : _watch = watch,
       _write = save {
    reload();
  }

  final Stream<Object?> Function() _watch;
  final Future<void> Function(ShoppingCategories) _write;
  StreamSubscription<Object?>? _subscription;
  Timer? _timer;
  ShoppingCategories? _categories;
  ShoppingCategories _confirmed = [];
  bool _loadFailed = false;
  bool _saveFailed = false;
  int _revision = 0;
  int _savedRevision = 0;
  bool _writing = false;
  bool _disposed = false;

  ShoppingCategories? get categories => _categories;
  bool get loadFailed => _loadFailed;
  bool get saveFailed => _saveFailed;

  void reload() {
    if (_disposed) return;
    _subscription?.cancel();
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 8), _readFailed);
    _subscription = _watch().listen((raw) {
      _timer?.cancel();
      if (_disposed || _writing) return;
      try {
        final next = shoppingCategories(raw);
        _loadFailed = false;
        _categories = _confirmed = next;
        notifyListeners();
      } on FormatException {
        _readFailed();
      }
    }, onError: (Object _) => _readFailed());
  }

  void _readFailed() {
    _timer?.cancel();
    if (_disposed || _loadFailed) return;
    _loadFailed = true;
    notifyListeners();
  }

  // Все действия берут последнюю видимую версию. Firestore ставит записи в
  // локальную очередь сразу. Промежуточные снимки не отменяют быстрые нажатия.
  Future<void> save(ShoppingCategories next) async {
    if (_disposed || _loadFailed || _categories == null) return;
    final revision = ++_revision;
    _categories = next;
    _writing = true;
    _saveFailed = false;
    notifyListeners();
    try {
      await _write(next);
      if (_disposed) return;
      if (revision > _savedRevision) {
        _confirmed = next;
        _savedRevision = revision;
      }
      if (revision == _revision) _writing = false;
    } catch (_) {
      if (_disposed || revision != _revision) return;
      _writing = false;
      _categories = _confirmed;
      _saveFailed = true;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _subscription?.cancel();
    _categories = null;
    _confirmed = [];
    super.dispose();
  }
}
