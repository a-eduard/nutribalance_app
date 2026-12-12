import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../models/shopping_categories.dart';
import '../services/database_service.dart';
import '../theme/eva_colors.dart';
import 'product_catalog_screen.dart';

class ShoppingListScreen extends StatelessWidget {
  const ShoppingListScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Мои покупки')),
        body: const Center(
          child: Text('Войдите в аккаунт, чтобы открыть покупки'),
        ),
      );
    }
    final db = DatabaseService();
    return ShoppingListView(
      key: ValueKey(uid),
      watch: () => db.watchShoppingCategories(uid),
      save: (categories) => db.writeShoppingCategories(uid, categories),
    );
  }
}

class ShoppingListView extends StatefulWidget {
  const ShoppingListView({super.key, required this.watch, required this.save});

  final Stream<Object?> Function() watch;
  final Future<void> Function(ShoppingCategories categories) save;

  @override
  State<ShoppingListView> createState() => _ShoppingListViewState();
}

class _ShoppingListViewState extends State<ShoppingListView> {
  StreamSubscription<Object?>? _subscription;
  Timer? _timer;
  ShoppingCategories? _categories;
  ShoppingCategories _confirmed = [];
  bool _failed = false;
  int _revision = 0;
  int _savedRevision = 0;
  bool _writing = false;

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  void _subscribe() {
    _subscription?.cancel();
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 8), _readFailed);
    _subscription = widget.watch().listen((raw) {
      _timer?.cancel();
      if (!mounted || _writing) return;
      try {
        final next = shoppingCategories(raw);
        setState(() {
          _failed = false;
          _categories = _confirmed = next;
        });
      } on FormatException {
        _readFailed();
      }
    }, onError: (Object _) => _readFailed());
  }

  void _readFailed() {
    _timer?.cancel();
    if (mounted) setState(() => _failed = true);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _subscription?.cancel();
    super.dispose();
  }

  // Все действия берут последнюю видимую версию. Firestore ставит записи в
  // локальную очередь сразу. Промежуточные снимки не отменяют быстрые нажатия.
  Future<void> _save(ShoppingCategories next) async {
    final revision = ++_revision;
    setState(() {
      _categories = next;
      _writing = true;
    });
    try {
      await widget.save(next);
      if (!mounted) return;
      if (revision > _savedRevision) {
        _confirmed = next;
        _savedRevision = revision;
      }
      if (revision == _revision) _writing = false;
    } catch (_) {
      if (!mounted || revision != _revision) return;
      setState(() {
        _writing = false;
        _categories = _confirmed;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Не удалось сохранить изменения в корзине'),
        ),
      );
    }
  }

  void _toggle(int category, int index) {
    final current = _categories!;
    if (category >= current.length ||
        index >= shoppingItems(current[category]).length) {
      return;
    }
    final next = shoppingCategories(current);
    final item = shoppingItems(next[category])[index];
    item['isChecked'] = item['isChecked'] != true;
    _save(next);
  }

  void _clear() {
    final next = shoppingCategories(_categories);
    for (final category in next) {
      shoppingItems(category).removeWhere((item) => item['isChecked'] == true);
    }
    next.removeWhere((category) => shoppingItems(category).isEmpty);
    _save(next);
  }

  Future<void> _openCatalog() async {
    final before = shoppingProducts(_categories!);
    final selected = await Navigator.push<Map<String, String>>(
      context,
      MaterialPageRoute(builder: (_) => ProductCatalogScreen(existing: before)),
    );
    if (!mounted ||
        _failed ||
        selected == null ||
        setEquals(selected.keys.toSet(), before.keys.toSet())) {
      return;
    }
    _save(applyCatalogSelection(_categories!, before, selected));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ready = !_failed && _categories != null;
    final checked =
        ready &&
        _categories!.any(
          (category) =>
              shoppingItems(category).any((item) => item['isChecked'] == true),
        );

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        title: Text(
          'Мои покупки',
          style: TextStyle(
            color: theme.colorScheme.onSurface,
            fontFamily: EvaFonts.serif,
            fontWeight: FontWeight.w500,
            fontSize: 24,
            letterSpacing: -0.5,
          ),
        ),
        backgroundColor: Colors.transparent,
        elevation: 0,
        iconTheme: IconThemeData(color: theme.colorScheme.onSurface),
        actions: [
          TextButton(
            onPressed: checked ? _clear : null,
            child: const Text(
              'Очистить',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Column(
        children: [
          Expanded(child: _list(theme)),
          Container(
            padding: const EdgeInsets.fromLTRB(28, 20, 28, 40),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(32),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 32,
                  offset: const Offset(0, -8),
                ),
              ],
            ),
            child: SizedBox(
              width: double.infinity,
              height: 56,
              child: ElevatedButton.icon(
                onPressed: ready ? _openCatalog : null,
                style: ElevatedButton.styleFrom(
                  backgroundColor: theme.colorScheme.primary,
                  shadowColor: theme.colorScheme.primary.withValues(alpha: 0.3),
                  elevation: 8,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                ),
                icon: Icon(Icons.add, color: theme.colorScheme.onPrimary),
                label: Text(
                  "ДОБАВИТЬ ПРОДУКТЫ",
                  style: TextStyle(
                    color: theme.colorScheme.onPrimary,
                    fontWeight: FontWeight.w800,
                    fontSize: 14,
                    letterSpacing: 1.0,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _list(ThemeData theme) {
    if (_failed) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Не удалось загрузить список покупок'),
            TextButton(
              onPressed: () {
                setState(() => _failed = false);
                _subscribe();
              },
              child: const Text('Повторить'),
            ),
          ],
        ),
      );
    }
    final activeCategories = _categories;
    if (activeCategories == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (activeCategories.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.shopping_basket_outlined,
              size: 80,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.3),
            ),
            const SizedBox(height: 16),
            Text(
              'Твой список пуст',
              style: TextStyle(
                color: theme.colorScheme.onSurface,
                fontSize: 20,
                fontFamily: EvaFonts.serif,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Ева с радостью поможет\nсоставить меню на неделю',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: theme.colorScheme.onSurfaceVariant,
                fontSize: 15,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.only(left: 24, right: 24, top: 16, bottom: 40),
      itemCount: activeCategories.length,
      itemBuilder: (context, index) {
        final category = activeCategories[index];

        final catName = category['name'] as String;
        final items = shoppingItems(category);

        return Padding(
          padding: const EdgeInsets.only(bottom: 24.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                catName.toUpperCase(),
                style: TextStyle(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.w800,
                  fontSize: 12,
                  letterSpacing: 1.2,
                ),
              ),
              const SizedBox(height: 12),
              for (final (itemIndex, item) in items.indexed)
                _ShoppingItem(
                  itemName: item['name'] as String,
                  amount: item['amount']?.toString() ?? '',
                  checked: item['isChecked'] == true,
                  onTap: () => _toggle(index, itemIndex),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _ShoppingItem extends StatelessWidget {
  const _ShoppingItem({
    required this.itemName,
    required this.amount,
    required this.checked,
    required this.onTap,
  });

  final String itemName;
  final String amount;
  final bool checked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.03),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                color: checked ? theme.colorScheme.primary : Colors.transparent,
                shape: BoxShape.circle,
                border: Border.all(
                  color: checked
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurfaceVariant.withValues(
                          alpha: 0.2,
                        ),
                  width: 2,
                ),
              ),
              child: checked
                  ? Icon(
                      Icons.check,
                      size: 16,
                      color: theme.colorScheme.onPrimary,
                    )
                  : null,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    itemName,
                    style: TextStyle(
                      color: checked
                          ? theme.colorScheme.onSurfaceVariant
                          : theme.colorScheme.onSurface,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      decoration: checked ? TextDecoration.lineThrough : null,
                      decorationColor: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (amount.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4.0),
                      child: Text(
                        amount,
                        style: TextStyle(
                          color: theme.colorScheme.onSurfaceVariant,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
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
