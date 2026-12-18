import 'package:flutter/material.dart';

import '../core/platform/channels.dart';
import '../setup/setup_gate.dart';
import '../shell/brand.dart';
import '../shell/shell_screen.dart';
import 'di.dart';

class OrionVisionApp extends StatelessWidget {
  const OrionVisionApp({super.key, required this.runtime});
  final OrionRuntime runtime;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Orion Vision',
      debugShowCheckedModeBanner: false,
      theme: Orion.theme(),
      // The key setup on the flat screen first; the headset view after.
      home: SetupGate(
        access: runtime.access,
        editing: runtime.setupOpen,
        openUrl: ShellChannel.openUrl,
        shell: (_) => ShellScreen(runtime: runtime),
      ),
    );
  }
}
