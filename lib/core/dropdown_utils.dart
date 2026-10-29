// Helpers that keep a Flutter dropdown's selected value inside its items.
//
// A dropdown asserts that its value appears exactly once among its items. Lists that are reloaded from
// the server can drop the selected entry, rename it or list it twice, so a form must never hand the
// dropdown a value it did not just check against the current items.

/// The first item of each key, in order. Dropdown items need unique values.
List<T> uniqueBy<T, K>(Iterable<T> items, K Function(T item) key) {
  final seen = <K>{};
  return [
    for (final item in items)
      if (seen.add(key(item))) item,
  ];
}

/// [value] when it is one of [options], otherwise null (nothing selected).
V? validDropdownValue<V>(V? value, Iterable<V> options) => value != null && options.contains(value) ? value : null;
