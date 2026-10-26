import 'package:flutter/material.dart';

import '../widgets/bottom_nav_shell.dart';

/// Named routes. The four main screens live inside [BottomNavShell] tabs.
abstract final class AppRoutes {
  static const String home = '/';

  static Map<String, WidgetBuilder> get routes => {
        home: (_) => const BottomNavShell(),
      };
}
