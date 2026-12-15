// Hands the stores to the widgets. (Not part of the stores themselves:
// those know nothing of widgets, so any UI can be built on them.)
import 'package:flutter/widgets.dart';

import '../stores/app.dart';

/// Makes the [App] available to the widgets below. It never changes, so
/// depending on it rebuilds nothing: a widget listens to the store it shows.
class AppScope extends InheritedWidget {
  const AppScope({super.key, required this.app, required super.child});

  final App app;

  static App of(BuildContext context) => context.getInheritedWidgetOfExactType<AppScope>()!.app;

  @override
  bool updateShouldNotify(AppScope old) => old.app != app;
}
