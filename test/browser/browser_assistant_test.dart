import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:orion_assistant/orion_assistant.dart';
import 'package:orion_vision/app/assistant_adapter.dart';
import 'package:orion_vision/app/scripted_assistant.dart';
import 'package:orion_vision/browser/browser_page.dart';
import 'package:orion_vision/browser/browser_tools.dart';
import 'package:orion_vision/core/apps.dart';
import 'package:orion_vision/core/input.dart';
import 'package:orion_vision/shell/app_specs.dart';
import 'package:orion_vision/windows/window_manager_impl.dart';

/// The Browser driven by the assistant (scripted model turns, the real
/// window manager and port, the web channel mocked as a page): search types
/// the words a character at a time, click by number and by text taps the
/// element's centre after outlining it, scroll, back and read do what they
/// say, a password field is refused.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  final jpeg = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 0x4A, 0x46, 0x49, 0x46, 0, 0xFF, 0xD9]);
  var secureField = false;

  // evaluateJavascript answers a string result as a JSON string.
  String js(Object? v) => jsonEncode(jsonEncode(v));

  final page = {
    'title': 'lofi beats - Google Search',
    'url': 'https://www.google.com/search?q=lofi+beats',
    'text': 'lofi hip hop radio - beats to relax/study to\nLofi Girl\nWikipedia: Lo-fi music is a music or production quality...',
    'truncated': false,
    'secureFocused': false,
    'elements': [
      {'n': 1, 'kind': 'field', 'label': 'Search'},
      {'n': 2, 'kind': 'link', 'label': 'lofi hip hop radio - beats to relax/study to', 'href': 'https://www.youtube.com/watch?v=jfKfPfyJRdk'},
      {'n': 3, 'kind': 'link', 'label': 'Lo-fi music - Wikipedia', 'href': 'https://en.wikipedia.org/wiki/Lo-fi_music'},
      {'n': 4, 'kind': 'field', 'label': 'password field', 'secure': true},
    ],
  };

  setUp(() {
    calls.clear();
    secureField = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('orion/web'),
      (call) async {
        calls.add(call);
        final a = (call.arguments as Map?) ?? const {};
        switch (call.method) {
          case 'create':
            return {'textureId': 7};
          case 'screenshot':
            return jpeg;
          case 'type':
            return 'ok';
          case 'eval':
            final full = a['js'] as String;
            // The expression after the agent's own text.
            final at = full.lastIndexOf('JSON.stringify(');
            final s = at < 0 ? full : full.substring(at);
            if (s == 'document.readyState') return '"complete"';
            if (s.contains('O.read(')) return js(page);
            if (s.contains('O.show(')) {
              final secure = secureField || s.contains('"4"');
              final wiki = s.contains('Wikipedia');
              return js({'x': wiki ? 0.42 : 0.31, 'y': wiki ? 0.66 : 0.4, 'kind': secure ? 'field' : 'link', 'label': wiki ? 'Lo-fi music - Wikipedia' : 'lofi hip hop radio', 'secure': secure, 'focus': secure ? 'secure' : 'ok'});
            }
            return 'null';
        }
        return null;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      const EventChannel('orion/web/events'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  });

  ({OrionAssistant assistant, WindowManagerImpl wm, ScriptedClient scripted}) build(List<List<Map<String, Object?>>> turns) {
    final hub = InputHub();
    final wm = WindowManagerImpl(input: hub, currentGaze: () => (0, 0))..start();
    final port = ShellWindowPort(wm, hub);
    final driver = BrowserDriver(wm: wm, port: port, typeIntervalMs: 1, highlightMs: 1);
    final scripted = ScriptedClient(http.Client())..load(turns);
    final assistant = OrionAssistant(
      windows: port,
      keyProvider: () async => 'scripted',
      httpClient: scripted,
      config: const AssistantConfig(speakReplies: false),
      extraTools: browserTools(driver),
    );
    return (assistant: assistant, wm: wm, scripted: scripted);
  }

  List<MethodCall> of(String m) => calls.where((c) => c.method == m).toList();

  test('the Browser opens on the big screen with the mobile layout at 640 CSS px', () {
    final s = specForApp(AppCatalog.browser);
    expect(s.id, kBrowserId);
    expect(s.widthM, kWideVideoWidthM);
    expect(s.texturePx, kWideVideoTexture);
    expect(s.texturePx.width / (s.dpi / 160), 640);
    expect(browserTarget('wikipedia.org'), 'https://wikipedia.org');
    expect(browserTarget('https://example.com/a'), 'https://example.com/a');
    expect(browserTarget('lofi beats'), 'https://www.google.com/search?q=lofi+beats');
    expect(browserTarget('lofi beats', duck: true), 'https://duckduckgo.com/?q=lofi+beats');
    expect(isConsentWall('https://consent.google.com/ml?continue=x', ''), isTrue);
  });

  test('search for X: the words typed a character at a time into the search field, then Enter', () async {
    final (:assistant, :wm, :scripted) = build([
      [
        {'tool': 'browser_search', 'input': {'query': 'lofi beats'}},
      ],
      [
        {'tool': 'browser_read', 'input': <String, Object?>{}},
      ],
      [
        {'text': 'Done.'},
      ],
    ]);
    final rec = await assistant.handleCommand('search for lofi beats');
    expect(rec.error, isNull);
    expect(wm.byId(kBrowserId), isNotNull);
    final typed = of('type').map((c) => (c.arguments as Map)['text']).join();
    expect(typed, 'lofi beats');
    expect(of('type').length, 'lofi beats'.length, reason: 'one character per call');
    expect(of('key').map((c) => (c.arguments as Map)['key']), contains('enter'));
    final find = of('eval').map((c) => (c.arguments as Map)['js'] as String).firstWhere((s) => s.contains('O.show('));
    expect(find, contains('"search"'));
    // The read's result reached the model with the numbered elements.
    final last = jsonEncode(scripted.requests.last['messages']);
    expect(last, contains('[3] link: Lo-fi music - Wikipedia'));
    expect(last, contains('[4] field: password field'));
    assistant.dispose();
  });

  test('click by number and by text: outlined, then a real tap at the centre; scroll and back', () async {
    final (:assistant, wm: _, scripted: _) = build([
      [
        {'tool': 'browser_open', 'input': {'target': 'lofi beats'}},
      ],
      [
        {'tool': 'browser_click', 'input': {'target': '2'}},
      ],
      [
        {'tool': 'browser_click', 'input': {'target': 'Wikipedia'}},
      ],
      [
        {'tool': 'browser_scroll', 'input': {'direction': 'down', 'amount': 0.5}},
        {'tool': 'browser_back', 'input': <String, Object?>{}},
      ],
      [
        {'text': 'Done.'},
      ],
    ]);
    final rec = await assistant.handleCommand('open the second result, then the wikipedia one, scroll down and go back');
    expect(rec.error, isNull);
    final taps = of('tap').map((c) => c.arguments as Map).toList();
    expect(taps, hasLength(2));
    expect(taps[0]['x'], closeTo(0.31, 1e-9));
    expect(taps[0]['y'], closeTo(0.4, 1e-9));
    expect(taps[1]['x'], closeTo(0.42, 1e-9));
    expect(of('swipe'), isNotEmpty, reason: 'the scroll is a swipe on the page');
    expect(of('key').map((c) => (c.arguments as Map)['key']), contains('back'));
    final shows = of('eval').map((c) => (c.arguments as Map)['js'] as String).where((s) => s.contains('O.show(')).toList();
    expect(shows[0], contains('O.find("2")'));
    expect(shows[1], contains('O.find("Wikipedia")'));
    assistant.dispose();
  });

  test('a password field is never typed into', () async {
    final (:assistant, wm: _, :scripted) = build([
      [
        {'tool': 'browser_open', 'input': {'target': 'example.com'}},
      ],
      [
        {'tool': 'browser_type', 'input': {'text': 'hunter2', 'target': '4', 'submit': false}},
      ],
      [
        {'text': 'Please type it yourself.'},
      ],
    ]);
    final rec = await assistant.handleCommand('type my password');
    expect(rec.error, isNull);
    expect(of('type'), isEmpty);
    expect(jsonEncode(scripted.requests.last['messages']), contains('the wearer types it themselves'));
    assistant.dispose();
  });
}
