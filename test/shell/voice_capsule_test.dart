import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orion_assistant/orion_assistant.dart';
import 'package:orion_glass/orion_glass.dart';
import 'package:orion_vision/app/voice_session.dart';
import 'package:orion_vision/shell/voice_capsule.dart';

/// Renders the voice capsule in its states (listening with the mic meter,
/// processing with what was heard, Orion's reply, a problem) into
/// test/shell/goldens/voice_capsule.png, and checks the state machine:
/// the capsule rises on listening, follows the assistant, and goes away.
///
/// `flutter test --update-goldens test/shell/voice_capsule_test.dart`.
Future<void> _loadFonts() async {
  final loader = FontLoader('packages/orion_glass/Inter');
  final bytes = File('packages/orion_glass/fonts/Inter-Variable.ttf').readAsBytesSync();
  loader.addFont(Future<ByteData>.value(ByteData.view(bytes.buffer)));
  await loader.load();
}

OrionAssistant _assistant() => OrionAssistant(windows: FakeWindowManager(), keyProvider: () async => null);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_loadFonts);

  testWidgets('the capsule in its four states', (tester) async {
    tester.view.physicalSize = const Size(1000, 420);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sessions = List<VoiceSession>.generate(4, (_) => VoiceSession(assistant: _assistant(), speech: null));
    sessions[0].listening();
    sessions[0].level.value = 0.8;
    sessions[1].notice('Processing', 'open Instagram and scroll the reels');
    sessions[2].notice('Opening Instagram for you, scrolling the reels now.', '');
    sessions[3].notice("I didn't hear anything", '');
    await tester.pumpWidget(GlassApp(
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(colors: [Color(0xff3b4a55), Color(0xff6d6152), Color(0xff2c3138)], begin: Alignment.topLeft, end: Alignment.bottomRight),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [for (final s in sessions) Center(child: VoiceCapsule(session: s, maxWidth: 520))],
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 600));
    await expectLater(find.byType(GlassApp), matchesGoldenFile('goldens/voice_capsule.png'));
    for (final s in sessions) {
      s.dispose();
    }
  });

  testWidgets('listening, then idle with nothing said, hides the capsule', (tester) async {
    final a = _assistant();
    final s = VoiceSession(assistant: a, speech: null)..start();
    s.listening();
    expect(s.mode, CapsuleMode.listening);
    s.notice('x', 'y', hold: const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 200));
    expect(s.mode, CapsuleMode.hidden);
    s.dispose();
  });
}
