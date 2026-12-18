import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:orion_assistant/orion_assistant.dart';
import 'package:orion_vision/app/assistant_adapter.dart';
import 'package:orion_vision/app/scripted_assistant.dart';
import 'package:orion_vision/core/apps.dart';
import 'package:orion_vision/core/input.dart';
import 'package:orion_vision/core/viewer.dart';
import 'package:orion_vision/shell/app_specs.dart';
import 'package:orion_vision/shell/comfort.dart';
import 'package:orion_vision/shell/render_quality.dart';
import 'package:orion_vision/shell/scene.dart';
import 'package:orion_vision/windows/web_window_options.dart';
import 'package:orion_vision/windows/window_manager_impl.dart';

/// YouTube's two shapes through the shell: the assistant's scripted
/// commands go through the shell's port and the real window manager to the
/// web channel (mocked), which records what the phone would create.
///
/// * "open YouTube" and the Home View tile: the big screen, window id
///   youtube, 1.9 m wide at 2.6 m, 16:9, the desktop site (desktop user
///   agent, 960 x 540 CSS px), the fill script, dark pages;
/// * "open YouTube Shorts": window id shorts, the mobile Shorts feed,
///   portrait, the stock agent;
/// * "play lofi on YouTube": the big screen opened on the results for lofi,
///   then the first video tapped; a second search goes to the same window.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final creates = <Map<Object?, Object?>>[];
  final navigations = <String>[];
  final jpeg = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 0x4A, 0x46, 0x49, 0x46, 0, 0xFF, 0xD9]);
  const s22 = ScreenGeometry(sizeLogical: Size(3088 / 3.5, 1440 / 3.5), pixelRatio: 3.5, xdpi: 500);
  final scene = SceneGeometry(
    eyeSize: Size(s22.sizeLogical.width / 2, s22.sizeLogical.height),
    viewer: ViewerProfile.g05,
    screen: s22,
    stereo: true,
    cameraAspect: 16 / 9,
    cameraHfovDeg: 72.3,
    fillPassthrough: true,
  );

  setUp(() {
    creates.clear();
    navigations.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('orion/web'),
      (call) async {
        if (call.method == 'create') {
          creates.add(call.arguments as Map<Object?, Object?>);
          return {'textureId': creates.length};
        }
        if (call.method == 'navigate') navigations.add((call.arguments as Map)['url'] as String);
        if (call.method == 'screenshot') return jpeg;
        return null;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      const EventChannel('orion/web/events'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  });

  WindowManagerImpl manager() {
    final wm = WindowManagerImpl(input: InputHub(), currentGaze: () => (0, 0))..start();
    installWebQuality(wm, ComfortSettings(null), () => scene, () => 3.5);
    return wm;
  }

  Future<OrionAssistant> assistant(WindowManagerImpl wm, List<List<Map<String, Object?>>> turns) async {
    final scripted = ScriptedClient(http.Client())..load(turns);
    return OrionAssistant(
      windows: ShellWindowPort(wm, wm.input),
      keyProvider: () async => 'scripted',
      httpClient: scripted,
      config: const AssistantConfig(speakReplies: false),
    );
  }

  void expectBigScreen(WindowManagerImpl wm, Map<Object?, Object?> create, {String? query}) {
    final w = wm.byId(kYouTubeWideId)!;
    expect(w.widthM, kWideVideoWidthM);
    expect(w.anchor.distanceM, kWideVideoDistanceM);
    expect(w.spec.aspect, closeTo(9 / 16, 1e-9), reason: '16:9');
    expect(w.spec.nominalSize, const Size(960, 540), reason: 'the desktop page at 960 x 540 CSS px');
    expect(RenderQuality.windowDeg(widthM: w.widthM, distanceM: w.anchor.distanceM), closeTo(40.2, 0.3));
    expect(create['url'], youtubeUrl(query: query));
    expect(create['userAgent'], WebWindowOptions.desktop);
    expect(create['pageScript'], youtubeFillScript);
    expect(create['dark'], isTrue, reason: 'the comfort default');
    final width = (create['width'] as num).toDouble();
    expect(width * 160 / (create['dpi'] as num), closeTo(960, 6), reason: 'the texture keeps the CSS layout');
    expect(width, lessThan(kWideVideoTexture.width), reason: 'rendered at its size on screen, not at 1920');
    // ignore: avoid_print
    print('BIGSCREEN texture ${create['width']} x ${create['height']} at ${create['dpi']} dpi for ${w.widthM} m at ${w.anchor.distanceM} m');
  }

  test('"open YouTube" opens the big screen', () async {
    final wm = manager();
    final a = await assistant(wm, [
      [
        {'tool': 'open_app', 'input': {'name': 'youtube', 'layout': 'wide_video', 'query': ''}},
      ],
      [
        {'text': 'YouTube is up.'},
      ],
    ]);
    final r = await a.handleCommand('open YouTube');
    expect(r.error, isNull);
    expect(wm.windows.map((w) => w.id), [kYouTubeWideId]);
    expectBigScreen(wm, creates.single);
  });

  test('"open YouTube Shorts" opens the vertical feed in its own window', () async {
    final wm = manager();
    final a = await assistant(wm, [
      [
        {'tool': 'open_app', 'input': {'name': 'youtube', 'layout': 'vertical_shorts', 'query': ''}},
      ],
      [
        {'text': 'Here are the shorts.'},
      ],
    ]);
    await a.handleCommand('open YouTube Shorts');
    final w = wm.byId(kYouTubeShortsId)!;
    expect(w.spec.url, 'https://m.youtube.com/shorts');
    expect(w.spec.aspect, greaterThan(1), reason: 'portrait');
    expect(creates.single.containsKey('userAgent'), isFalse, reason: 'the mobile site');
    expect(wm.byId(kYouTubeWideId), isNull);
  });

  test('"play lofi on YouTube" opens the results on the big screen and taps the first video; a second search reuses it', () async {
    final wm = manager();
    final a = await assistant(wm, [
      [
        {'tool': 'open_app', 'input': {'name': 'youtube', 'layout': 'wide_video', 'query': 'lofi'}},
      ],
      [
        {'tool': 'tap', 'input': {'id': 'youtube', 'x': 0.3, 'y': 0.4}},
      ],
      [
        {'text': 'Lofi is playing.'},
      ],
    ]);
    await a.handleCommand('play lofi on YouTube');
    expectBigScreen(wm, creates.single, query: 'lofi');

    final b = await assistant(wm, [
      [
        {'tool': 'open_app', 'input': {'name': 'youtube', 'layout': 'wide_video', 'query': 'jazz for work'}},
      ],
      [
        {'text': 'Jazz results.'},
      ],
    ]);
    await b.handleCommand('play jazz for work');
    expect(creates, hasLength(1), reason: 'the same window');
    expect(navigations, [youtubeUrl(query: 'jazz for work')]);
  });

  test('the Home View tile and a layout-less open are the big screen; Shorts never by default', () {
    expect(specForApp(AppCatalog.youtube).id, kYouTubeWideId);
    expect(WebWindowOptions.of(specForApp(AppCatalog.youtube))!.bigScreen, isTrue);
    expect(specForApp(AppCatalog.youtube, native: true).kind.name, 'web', reason: 'the big screen is the web player');
    expect(specForApp(AppCatalog.youtube, layout: WindowLayout.verticalShorts).id, kYouTubeShortsId);
    expect(specForApp(AppCatalog.instagram).id, 'instagram');
    expect(WebWindowOptions.of(specForApp(AppCatalog.instagram)), isNull);
  });

  test('the assistant hears shorts and youtube as two apps', () {
    final port = ShellWindowPort(manager(), InputHub());
    final ids = port.apps.map((a) => a.id).toList();
    expect(ids.indexOf('shorts'), lessThan(ids.indexOf('youtube')));
    expect(port.apps.firstWhere((a) => a.id == 'youtube').url, 'https://www.youtube.com/');
  });

  test('"center" keeps the big screen at its own distance', () async {
    final wm = manager();
    final port = ShellWindowPort(wm, wm.input);
    await port.open(appId: 'youtube', layout: 'wide_video');
    await port.move(kYouTubeWideId, WindowPlace.center);
    expect(wm.byId(kYouTubeWideId)!.anchor.distanceM, kWideVideoDistanceM);
  });
}
