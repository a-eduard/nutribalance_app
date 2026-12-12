typedef ShoppingRow = Map<String, dynamic>;
typedef ShoppingCategories = List<ShoppingRow>;

/// Используем прежнюю структуру Firestore, сохраняя количество и прочие поля.
/// Неизвестный формат не заменяем пустым списком при следующей записи.
ShoppingCategories shoppingCategories(Object? value) {
  if (value == null) return [];
  if (value is! List) throw const FormatException();
  final categories = <ShoppingRow>[];
  for (final category in value) {
    if (category is! Map) throw const FormatException();
    final rows = category['items'] ?? const [];
    if (rows is! List) throw const FormatException();
    final items = <ShoppingRow>[];
    for (final row in rows) {
      if (row is! Map || row['name'] is! String) throw const FormatException();
      final checked = row['isChecked'];
      items.add({
        ...ShoppingRow.from(row),
        'isChecked': checked == true || checked == 1 || checked == 'true',
      });
    }
    if (items.isNotEmpty) {
      categories.add({
        ...ShoppingRow.from(category),
        'name': category['name']?.toString() ?? 'Продукты',
        'items': items,
      });
    }
  }
  return categories;
}

List<ShoppingRow> shoppingItems(ShoppingRow category) =>
    category['items'] as List<ShoppingRow>;

Map<String, String> shoppingProducts(ShoppingCategories categories) => {
  for (final category in categories)
    for (final item in shoppingItems(category))
      item['name'] as String: category['name'] as String,
};

/// Каталог открыт поверх корзины. Изменяем только выбранные в нём позиции,
/// чтобы обновление корзины во время поиска не потерялось.
ShoppingCategories applyCatalogSelection(
  ShoppingCategories current,
  Map<String, String> before,
  Map<String, String> selected,
) {
  final next = shoppingCategories(current);
  for (final category in next) {
    shoppingItems(category).removeWhere(
      (item) =>
          before.containsKey(item['name']) &&
          !selected.containsKey(item['name']),
    );
  }
  final existing = shoppingProducts(next);
  for (final entry in selected.entries) {
    if (before.containsKey(entry.key) || existing.containsKey(entry.key)) {
      continue;
    }
    final category = next.firstWhere(
      (c) => c['name'] == entry.value,
      orElse: () {
        final newCategory = <String, dynamic>{
          'name': entry.value,
          'items': <ShoppingRow>[],
        };
        next.add(newCategory);
        return newCategory;
      },
    );
    shoppingItems(
      category,
    ).add({'name': entry.key, 'amount': '', 'isChecked': false});
  }
  next.removeWhere((c) => shoppingItems(c).isEmpty);
  return next;
}
