import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../models/shopping_categories.dart';
import '../models/shopping_list_session.dart';
import '../services/database_service.dart';
import '../theme/eva_colors.dart';
import 'product_catalog_screen.dart';

class ShoppingListScreen extends StatefulWidget {
  const ShoppingListScreen({super.key});

  @override
  State<ShoppingListScreen> createState() => _ShoppingListScreenState();
}

class _ShoppingListScreenState extends State<ShoppingListScreen> {
  late final _authChanges = FirebaseAuth.instance.authStateChanges();
  late final _db = DatabaseService();

  @override
  Widget build(BuildContext context) => StreamBuilder<User?>(
    stream: _authChanges,
    builder: (context, _) {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null) {
        return Scaffold(
          appBar: AppBar(title: const Text('Мои покупки')),
          body: const Center(
            child: Text('Войдите в аккаунт, чтобы открыть покупки'),
          ),
        );
      }
      return ShoppingListView(
        key: ValueKey(uid),
        session: _db.shoppingListSession(uid),
      );
    },
  );
}

class ShoppingListView extends StatelessWidget {
  const ShoppingListView({super.key, required this.session});

  final ShoppingListSession session;

  void _toggle(int category, int index) {
    final current = session.categories;
    if (current == null || session.loadFailed) return;
    if (category >= current.length ||
        index >= shoppingItems(current[category]).length) {
      return;
    }
    final next = shoppingCategories(current);
    final item = shoppingItems(next[category])[index];
    item['isChecked'] = item['isChecked'] != true;
    session.save(next);
  }

  void _clear() {
    final current = session.categories;
    if (current == null || session.loadFailed) return;
    final next = shoppingCategories(current);
    for (final category in next) {
      shoppingItems(category).removeWhere((item) => item['isChecked'] == true);
    }
    next.removeWhere((category) => shoppingItems(category).isEmpty);
    session.save(next);
  }

  Future<void> _openCatalog(BuildContext context) async {
    final current = session.categories;
    if (current == null || session.loadFailed) return;
    final before = shoppingProducts(current);
    final selected = await Navigator.push<Map<String, String>>(
      context,
      MaterialPageRoute(builder: (_) => ProductCatalogScreen(existing: before)),
    );
    final latest = session.categories;
    if (!context.mounted ||
        latest == null ||
        session.loadFailed ||
        selected == null ||
        setEquals(selected.keys.toSet(), before.keys.toSet())) {
      return;
    }
    await session.save(applyCatalogSelection(latest, before, selected));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) => _buildListScreen(context),
  );

  Widget _buildListScreen(BuildContext context) {
    final theme = Theme.of(context);
    final categories = session.categories;
    final ready = !session.loadFailed && categories != null;
    final checked =
        ready &&
        categories.any(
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
          if (session.saveFailed)
            Semantics(
              liveRegion: true,
              child: const Padding(
                padding: EdgeInsets.fromLTRB(24, 8, 24, 8),
                child: Text('Не удалось сохранить изменения в корзине'),
              ),
            ),
          if (session.loadFailed)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                children: [
                  const Text('Не удалось загрузить список покупок'),
                  TextButton(
                    onPressed: session.reload,
                    child: const Text('Повторить'),
                  ),
                ],
              ),
            ),
          Expanded(child: _list(theme, categories)),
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
                onPressed: ready ? () => _openCatalog(context) : null,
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

  Widget _list(ThemeData theme, ShoppingCategories? activeCategories) {
    if (activeCategories == null) {
      return session.loadFailed
          ? const SizedBox.shrink()
          : const Center(child: CircularProgressIndicator());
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
              session.saving
                  ? 'Синхронизация покупок…'
                  : 'Ева с радостью поможет\nсоставить меню на неделю',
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
                  onTap: session.loadFailed
                      ? null
                      : () => _toggle(index, itemIndex),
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
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Semantics(
      checked: checked,
      child: GestureDetector(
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
                  color: checked
                      ? theme.colorScheme.primary
                      : Colors.transparent,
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
      ),
    );
  }
}
