
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:orion_assistant/orion_assistant.dart';
import 'package:orion_vision/app/assistant_adapter.dart';
import 'package:orion_vision/app/scripted_assistant.dart';
import 'package:orion_vision/core/input.dart';
import 'package:orion_vision/windows/window_manager_impl.dart';
import 'package:orion_vision/shell/presentation.dart';

/// The assistant loop over the real window manager and the shell's port,
/// with the web channel mocked: a scripted model opens Instagram, scrolls,
/// taps, types and moves it. The window must exist, the page must get the
/// swipe and the tap, and the next request must carry a screenshot image.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final webCalls = <MethodCall>[];
  final jpeg = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 0x4A, 0x46, 0x49, 0x46, 0, 0xFF, 0xD9]);

  setUp(() {
    webCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('orion/web'),
      (call) async {
        webCalls.add(call);
        if (call.method == 'create') return {'textureId': 3};
        if (call.method == 'screenshot') return jpeg;
        if (call.method == 'type') return 'ok';
        return null;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      const EventChannel('orion/web/events'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  });

  test('a scripted command opens a web window, acts on it and sends screenshots back', () async {
    final hub = InputHub();
    final wm = WindowManagerImpl(input: hub, currentGaze: () => (0, 0))..start();
    final scripted = ScriptedClient(http.Client());
    scripted.load([
      [
        {'tool': 'open_app', 'input': {'name': 'instagram', 'layout': 'standard', 'query': ''}},
      ],
      [
        {'tool': 'scroll', 'input': {'id': 'instagram', 'direction': 'down', 'amount': 1}},
        {'tool': 'tap', 'input': {'id': 'instagram', 'x': 0.5, 'y': 0.4}},
      ],
      [
        {'tool': 'type_text', 'input': {'id': 'instagram', 'text': 'hello'}},
        {'tool': 'move_window', 'input': {'id': 'instagram', 'to': 'left', 'amount': 1}},
        {'tool': 'resize_window', 'input': {'id': 'instagram', 'scale': 1.5}},
      ],
      [
        {'text': 'Done.'},
      ],
    ]);
    final assistant = OrionAssistant(
      windows: ShellWindowPort(wm, hub),
      keyProvider: () async => 'scripted',
      httpClient: scripted,
      config: const AssistantConfig(speakReplies: false),
    );
    final rec = await assistant.handleCommand('open instagram and scroll');

    expect(rec.error, isNull);
    final w = wm.byId('instagram');
    expect(w, isNotNull, reason: 'the port opened the window through the window manager');
    expect(w!.textureId, 3);
    expect(w.anchor.yaw, lessThan(0), reason: 'moved left');
    expect(w.widthM, closeTo(ShellScale.windowM(0.5) * 1.5, 0.001), reason: 'resized by 1.5');

    final methods = webCalls.map((c) => c.method).toList();
    expect(methods, contains('create'));
    expect(methods, contains('swipe'), reason: 'scroll became a swipe on the page');
    expect(methods, contains('tap'));
    expect(methods, contains('type'));
    expect(methods.where((m) => m == 'screenshot').length, greaterThanOrEqualTo(2), reason: 'a look after each round');

    // The second request carries the first round's tool results with a fresh screenshot.
    expect(scripted.requests.length, 4);
    final second = scripted.requests[1];
    final messages = second['messages'] as List;
    final results = (messages.last as Map)['content'] as List;
    final hasImage = results.any((r) {
      final content = (r as Map)['content'];
      return content is List && content.any((c) => (c as Map)['type'] == 'image');
    });
    expect(hasImage, isTrue, reason: 'the screenshot rides on the tool result');
    final rounds = rec.rounds;
    expect(rounds, 4);
    assistant.dispose();
  });
}
