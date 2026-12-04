import 'package:flutter/material.dart';

import 'src/rust/api/host.dart' as api;
import 'thread_commands.dart';

class ThreadChoice extends StatefulWidget {
  const ThreadChoice({
    super.key,
    required this.commands,
    required this.scope,
    required this.run,
    required this.selected,
    required this.onChange,
  });
  final ThreadCommands commands;
  final api.HostWorkspaceRef scope;
  final String run;
  final String? selected;
  final ValueChanged<String?> onChange;

  @override
  State<ThreadChoice> createState() => _ThreadChoiceState();
}

class _ThreadChoiceState extends State<ThreadChoice> {
  late final lookup = widget.commands.locateThread(widget.scope, widget.run);
  @override
  Widget build(BuildContext context) => FutureBuilder<String>(
    future: lookup,
    builder: (context, snapshot) {
      final thread = snapshot.data;
      if (thread == null || !thread.startsWith('thread:')) {
        return const SizedBox.shrink();
      }
      return CheckboxListTile(
        title: const Text('在同一线程中开始下一次运行'),
        value: widget.selected == thread,
        onChanged: (value) => widget.onChange(value == true ? thread : null),
      );
    },
  );
}
