import 'dart:async';

import 'package:flutter/material.dart';

import '../app/assistant_access.dart';
import '../shell/brand.dart';
import 'key_setup_screen.dart';

/// The app's first screen: the key setup on the phone's flat screen until
/// it is finished or skipped, then the headset view ([shell]). Later the setup
/// opens again over the headset view whenever [editing] turns true
/// (Settings > Assistant > Change, or the assistant panel's "Add keys"),
/// and closes back to it; the headset view keeps running underneath.
class SetupGate extends StatefulWidget {
  const SetupGate({super.key, required this.access, required this.editing, required this.shell, this.openUrl});

  final AssistantAccess access;
  final ValueNotifier<bool> editing;
  final WidgetBuilder shell;
  final Future<bool> Function(String url)? openUrl;

  @override
  State<SetupGate> createState() => _SetupGateState();
}

class _SetupGateState extends State<SetupGate> {
  bool? _ready;
  final GlobalKey _shellKey = GlobalKey(debugLabel: 'shell');

  @override
  void initState() {
    super.initState();
    unawaited(_check());
  }

  Future<void> _check() async {
    final ready = await widget.access.ready();
    if (mounted) setState(() => _ready = ready);
  }

  @override
  Widget build(BuildContext context) {
    final ready = _ready;
    if (ready == null) return const ColoredBox(color: Orion.bg, child: Center(child: OrionStar(size: 72)));
    if (!ready) {
      return KeySetupScreen(
        access: widget.access,
        mode: SetupMode.first,
        openUrl: widget.openUrl,
        onDone: () => setState(() => _ready = true),
      );
    }
    return ListenableBuilder(
      listenable: widget.editing,
      builder: (context, _) => Stack(
        children: <Widget>[
          Positioned.fill(child: KeyedSubtree(key: _shellKey, child: widget.shell(context))),
          if (widget.editing.value)
            Positioned.fill(
              child: KeySetupScreen(
                access: widget.access,
                mode: SetupMode.edit,
                openUrl: widget.openUrl,
                onDone: () => widget.editing.value = false,
              ),
            ),
        ],
      ),
    );
  }
}
