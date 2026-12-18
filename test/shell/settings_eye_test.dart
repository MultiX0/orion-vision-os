import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orion_glass/orion_glass.dart';
import 'package:orion_vision/core/input.dart';
import 'package:orion_vision/app/assistant_access.dart';
import 'package:orion_vision/core/key_vault.dart';
import 'package:orion_vision/core/settings.dart';
import 'package:orion_vision/core/viewer.dart';
import 'package:orion_vision/core/window_manager.dart';
import 'package:orion_vision/shell/eye_view.dart';
import 'package:orion_vision/shell/glass_adapter.dart';
import 'package:orion_vision/shell/interaction.dart';
import 'package:orion_vision/shell/scene.dart';
import 'package:orion_vision/shell/settings_panel.dart';
import 'package:orion_vision/shell/shell_windows.dart';
import 'package:orion_vision/windows/window_manager_impl.dart';

import 'settings_layout_test.dart' show expectTextFits;
import 'package:orion_vision/app/perf_sweep.dart' show PerfOverrides;

/// Every Settings section as one eye of the phone sees it: a 60 mm square
/// of the S22 Ultra's screen (1181 px at 500 dpi, 337.5 logical px at a
/// pixel ratio of 3.5), the Settings window 1.2 m ahead at its real width
/// (0.75 m), projected through the shell's own scene geometry. The render
/// is drawn 3.5x so the PNG has the phone's own pixels:
/// test/shell/goldens/settings_eye_<section>.png.
Future<void> _loadFonts() async {
  final loader = FontLoader('packages/orion_glass/Inter');
  loader.addFont(Future<ByteData>.value(ByteData.view(File('packages/orion_glass/fonts/Inter-Variable.ttf').readAsBytesSync().buffer)));
  await loader.load();
}

void main() {
  // These goldens are the windows drawn as widgets; the snapshot path (on by
  // default) has its own tests (window_snapshot_test, frame_cost_test).
  setUp(() => PerfOverrides.snapshotWindows = false);
  tearDown(PerfOverrides.reset);

  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_loadFonts);

  testWidgets('each Settings section in one phone eye (60 mm)', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      const EventChannel('orion/web/events'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    const ratio = 3.5;
    const eye = Size(1181 / ratio, 1181 / ratio);
    tester.view.physicalSize = eye * ratio;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final tmp = Directory('${Directory.systemTemp.path}/orion_settings_eye');
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    tmp.createSync();
    addTearDown(() => tmp.deleteSync(recursive: true));
    final settings = ShellSettings(tmp);

    final hub = InputHub();
    final registry = RegionRegistry();
    final wm = WindowManagerImpl(input: hub, currentGaze: () => (0, 0))..start();
    final scene = SceneGeometry(
      eyeSize: eye,
      viewer: ViewerProfile.g10,
      screen: const ScreenGeometry(sizeLogical: eye, pixelRatio: ratio, xdpi: 500),
      stereo: false,
      cameraAspect: 16 / 9,
      cameraHfovDeg: 75,
      fillPassthrough: true,
    );
    final interaction = WindowInteraction(windows: wm, hub: hub, scene: () => scene);
    wm.registry = registry;
    wm.chromeBuilder = (context, state, content) => GlassAdapter.chromeFor(wm, context, state, content);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: OrionScope(
          windows: wm,
          input: hub,
          child: GlassApp(
            child: GlassKeyboardScope(
              controller: GlassKeyboardController(),
              child: Material(
                type: MaterialType.transparency,
                child: Stack(
                  children: [
                    const Positioned.fill(child: DemoRoom()),
                    Positioned(
                      left: 0,
                      top: 0,
                      child: Transform.scale(
                        scale: ratio,
                        alignment: Alignment.topLeft,
                        child: SizedBox.fromSize(
                          size: eye,
                          child: AnimatedBuilder(
                            animation: wm,
                            builder: (context, _) => EyeView(
                              isLeft: true,
                              scene: scene,
                              windows: wm,
                              hub: hub,
                              registry: registry,
                              interaction: interaction,
                              pose: HeadPose.zero,
                              cameraTextureId: null,
                              showSkeleton: false,
                              hud: null,
                              keyboard: GlassKeyboardController(),
                              background: const Color(0x00000000),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await wm.open(
      WindowSpec(
        id: 'settings',
        title: 'Settings',
        kind: WindowKind.widget,
        texturePx: ShellWindows.settingsTexture,
        widthM: 0.75,
        anchor: const WindowAnchor(yaw: 0, pitch: 0, distanceM: 1.2),
        content: (_) => SettingsPanel(
          settings: settings,
          display: const {'model': 'SM-S908E', 'sdkInt': 35},
          access: AssistantAccess(vault: MemoryKeyVault({KeyVault.fish: 'fish-test', KeyVault.llm('anthropic'): 'llm-test'}), settings: settings),
          onEditKeys: () {},
        ),
      ),
    );
    for (var i = 0; i < SettingsPanel.sections.length; i++) {
      SettingsPanel.section.value = i;
      for (var f = 0; f < 80; f++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(tester.takeException(), isNull);
      expectTextFits(tester, 'eye, ${SettingsPanel.sections[i].$1}');
      await expectLater(find.byType(Stack).first, matchesGoldenFile('goldens/settings_eye_${SettingsPanel.sections[i].$1.toLowerCase()}.png'));
    }
    SettingsPanel.section.value = 0;
  });
}
