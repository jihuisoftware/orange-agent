import 'dart:async';

import 'package:flutter/material.dart';

/// Own the exact route so invalidation never pops another screen.
class ReviewConfirmation {
  DialogRoute<bool>? _route;

  void dismiss() {
    final old = _route;
    _route = null;
    if (old == null) return;
    scheduleMicrotask(() {
      if (old.isActive) old.navigator?.removeRoute(old);
    });
  }

  Future<bool> ask(
    BuildContext context, {
    required String title,
    required String summary,
    required String action,
    required bool Function() valid,
    required String buttonKey,
  }) async {
    if (_route != null || !valid()) return false;
    final nav = Navigator.of(context, rootNavigator: true);
    late final DialogRoute<bool> route;
    route = DialogRoute<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(summary)),
        actions: [
          TextButton(
            onPressed: () {
              if (route.isCurrent) nav.pop(false);
            },
            child: const Text('返回'),
          ),
          FilledButton(
            key: ValueKey(buttonKey),
            onPressed: () {
              if (route.isCurrent) nav.pop(_route == route && valid());
            },
            child: Text(action),
          ),
        ],
      ),
    );
    _route = route;
    try {
      final ok = await nav.push(route);
      return _route == route && ok == true && valid();
    } finally {
      if (_route == route) _route = null;
    }
  }
}
