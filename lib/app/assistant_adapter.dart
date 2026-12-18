import 'dart:io';

import 'package:http/http.dart' as http;
import 'dart:typed_data';

import 'package:orion_assistant/orion_assistant.dart';

import '../core/apps.dart';
import '../core/input.dart';
import '../core/key_vault.dart';
import '../core/settings.dart';
import '../core/window_manager.dart';
import 'assistant_access.dart';
import 'scripted_assistant.dart';
import 'voice_sink.dart';
import '../shell/app_specs.dart';
import '../windows/window_manager_impl.dart';

/// The assistant's view of the shell: the contract's WindowManager and
/// AppCatalog behind the assistant package's AssistantWindowPort.
class ShellWindowPort implements AssistantWindowPort {
  ShellWindowPort(this.wm, this.input);
  final WindowManager wm;
  final InputHub input;

  static const _shellWindows = {'orion'};

  @override
  List<AssistantWindow> get windows => wm.windows.where((w) => !_shellWindows.contains(w.id)).map(_map).toList();

  /// The focused window when it is one the assistant can act on, else the
  /// web window the wearer last focused.
  @override
  AssistantWindow? get focused {
    final f = wm.focusedWindow;
    if (f != null && !_shellWindows.contains(f.id)) return _map(f);
    final lastId = wm is WindowManagerImpl ? (wm as WindowManagerImpl).lastFocusedWebId : null;
    final last = lastId == null ? null : wm.byId(lastId);
    if (last != null) return _map(last);
    final web = wm.windows.where((w) => w.spec.kind == WindowKind.web).toList();
    return web.isEmpty ? null : _map(web.last);
  }

  /// The catalogue as the assistant hears it. YouTube is two apps here:
  /// shorts (the vertical feed, listed first so "youtube shorts" finds it)
  /// and youtube (the big screen).
  @override
  List<AssistantApp> get apps => [
        AssistantApp(id: kYouTubeShortsId, title: 'YouTube Shorts', url: youtubeShortsSpec().url, aliases: const ['shorts', 'youtube shorts', 'you tube shorts']),
        for (final a in [...AppCatalog.all, ...AppCatalog.voiceOnly])
          if (a.id == AppCatalog.youtube.id)
            AssistantApp(id: a.id, title: a.title, url: youtubeUrl(), aliases: const ['you tube', 'yt'])
          else
            AssistantApp(id: a.id, title: a.title, url: a.url, aliases: a.aliases),
      ];

  AssistantWindow _map(WindowState s) => AssistantWindow(
        id: s.spec.id,
        title: s.spec.title,
        kind: s.spec.kind.name,
        url: s.pageUrl ?? s.spec.url,
        pageTitle: s.pageTitle,
        focused: s.focused,
        ready: s.ready,
        secureField: s.secureFieldFocused ||
            (input.focusedText.value?.windowId == s.spec.id && (input.focusedText.value?.secure ?? false)),
      );

  @override
  Future<Uint8List?> screenshot(String id, {int maxSide = 768}) => wm.screenshot(id, maxSide: maxSide);

  @override
  Future<Uint8List?> cameraFrame({int maxSide = 768}) => wm.cameraFrame(maxSide: maxSide);

  @override
  Future<AssistantWindow> open({String? appId, String? url, String? title, String? layout, String? query}) async {
    var shape = WindowLayout.parse(layout);
    if (appId == kYouTubeShortsId) shape = WindowLayout.verticalShorts;
    final app = appId == null ? AppCatalog.find(url ?? '') : (AppCatalog.byId(appId) ?? AppCatalog.find(appId));
    final spec = app != null
        ? specForApp(app, native: input.nativeApps, layout: shape, query: query)
        : specForUrl(url ?? 'https://www.google.com/', title: title, layout: shape);
    final open = wm.byId(spec.id);
    final s = await wm.open(spec);
    // Already open: a new search goes to the same big screen.
    if (open != null && query != null && spec.url != null && spec.url != open.pageUrl) await wm.navigate(spec.id, spec.url!);
    return _map(s);
  }

  @override
  Future<void> close(String id) => wm.close(id);

  @override
  Future<void> focus(String id) async => wm.focus(id);

  @override
  Future<void> move(String id, WindowPlace place, {double amount = 1}) async {
    const step = 0.35; // radians, about 20 degrees
    switch (place) {
      case WindowPlace.left:
        wm.nudge(id, yaw: -step * amount);
      case WindowPlace.right:
        wm.nudge(id, yaw: step * amount);
      case WindowPlace.up:
        wm.nudge(id, pitch: step * amount);
      case WindowPlace.down:
        wm.nudge(id, pitch: -step * amount);
      case WindowPlace.closer:
        wm.nudge(id, distanceM: -0.3 * amount);
      case WindowPlace.farther:
        wm.nudge(id, distanceM: 0.3 * amount);
      case WindowPlace.center:
        // In front of the wearer at the window's own distance (the big screen
        // stays 2.6 m away; other windows keep theirs).
        wm.move(id, WindowAnchor(yaw: 0, pitch: 0, distanceM: wm.byId(id)?.anchor.distanceM ?? 1.2));
      case WindowPlace.front:
        wm.bringInFront(id);
      case WindowPlace.pin:
        wm.setAnchorMode(id, AnchorMode.screen);
      case WindowPlace.leave:
        wm.setAnchorMode(id, AnchorMode.world);
      case WindowPlace.follow:
        wm.setAnchorMode(id, AnchorMode.follow);
    }
  }

  @override
  Future<void> resize(String id, double scale) async {
    final w = wm.byId(id);
    if (w != null) wm.resize(id, widthM: w.widthM * scale);
  }

  @override
  Future<AssistantInputResult> inject(String id, AssistantInput a) async {
    final InputAction action;
    switch (a) {
      case TapInput(:final x, :final y, :final longPress):
        action = longPress ? InputAction.longPress(x, y) : InputAction.tap(x, y);
      case DragInput(:final x1, :final y1, :final x2, :final y2, :final ms):
        action = InputAction.swipe(x1, y1, x2, y2, ms: ms);
      case ScrollInput(:final x, :final y, :final dx, :final dy):
        action = InputAction.scroll(x, y, dx, dy);
      case TypeInput(:final text):
        action = InputAction.type(text);
      case KeyInput(:final key):
        final k = InputKey.values.where((v) => v.name == key).firstOrNull;
        if (k == null) return AssistantInputResult(ok: false, error: 'unknown key $key');
        action = InputAction.key(k);
      case NavigateInput(:final url):
        action = InputAction.navigate(url);
    }
    final r = await wm.inject(id, action);
    return AssistantInputResult(ok: r.ok, error: r.error, latencyMs: r.latencyMs);
  }
}

/// The scripted stand-in for smoke tests (lib/app/scripted_assistant.dart).
ScriptedClient buildAssistantClient() => ScriptedClient(http.Client());

/// Builds the assistant on the shell's objects and the wearer's own keys
/// ([AssistantAccess]): the language model is the provider they chose, and
/// Orion's voice is Fish Audio Drama 3 with the Orion voice on their Fish
/// Audio key, or the phone's own voice without one. When a Fish request fails the phone's own voice speaks and
/// the HUD says so. Only the fast path's fixed lines are kept under
/// `voice_cache/`; a reply made for the wearer is never stored.
OrionAssistant buildAssistant({
  required WindowManager wm,
  required InputHub input,
  required ShellSettings settings,
  required ScriptedClient scripted,
  AssistantAccess? access,
  SpeechToTextPort? stt,
  PcmSinkPort? sink,
  List<AssistantExtraTool> extraTools = const <AssistantExtraTool>[],
  Map<String, Future<String> Function(Map<String, String>)> localActions = const {},
}) {
  final keys = access ?? AssistantAccess(vault: AndroidKeyVault(), settings: settings);
  final timings = TurnTimings();
  return OrionAssistant(
    windows: ShellWindowPort(wm, input),
    // A scripted run needs no key; the real key is read from the vault otherwise.
    keyProvider: () async => scripted.active ? 'scripted' : await keys.llmKey(),
    client: ScriptedOrLive(scripted: scripted, live: keys.llm),
    model: () => scripted.active ? 'scripted' : keys.model,
    memory: SqliteMemoryStore(),
    stt: stt ?? const NoSpeechToText(),
    tts: FishVoice(
      keyProvider: keys.fishKey,
      sink: sink ?? AndroidPcmSink(),
      fallback: AndroidTextToSpeech(),
      cacheDir: Directory('${settings.dir.path}/voice_cache'),
      log: timings,
    ),
    // The native recording ends itself on silence (10 s at most) and speech
    // to text answers within 10 s, so the loop's own guard waits longer.
    config: const AssistantConfig(listenTimeout: Duration(seconds: 25)),
    log: timings,
    extraTools: extraTools,
    // Settings > Developer.
    fastCommands: () => settings.fastCommands,
    skipSimpleFollowUp: () => settings.oneRoundReplies,
    localActions: localActions,
  );
}
