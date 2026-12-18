import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../core/input.dart';
import '../core/hand_geometry.dart' show anglesOf, directionOfAngles;
import '../core/platform/channels.dart';
import '../core/spatial.dart';
import '../core/window_manager.dart';
import 'web_window_options.dart';

/// The window manager. Web windows live on the Kotlin side as a WebView on
/// a private virtual display; widget windows are plain widgets. Both are
/// placed in the room by yaw, pitch and distance.
class WindowManagerImpl extends WindowManager {
  WindowManagerImpl({required this.input, required this.currentGaze, this._currentPose});

  final InputHub input;

  final HeadPose Function()? _currentPose;

  /// The head pose placements are made against: the pose the last frame was
  /// drawn with (what the wearer saw when they placed or switched), else the
  /// newest one.
  HeadPose get currentPose => _currentPose?.call() ?? registry?.drawnPose ?? input.head.value;

  /// Where the head looks now: yaw and pitch.
  final (double, double) Function() currentGaze;

  final List<WindowState> _windows = [];
  final StreamController<WindowEvent> _events = StreamController.broadcast();
  StreamSubscription<Map<String, dynamic>>? _webEvents;
  int _nextZ = 1;

  /// The web window a text field was last focused in.
  String? _focusedTextWindow;

  /// Shell fields register here to receive keyboard text (windowId 'shell').
  Future<void> Function(String text)? shellTypeHandler;
  Future<void> Function(InputKey key)? shellKeyHandler;

  /// Set by the shell: widget windows get taps and drags as synthesised
  /// pointer events in the left eye, and screenshots from their
  /// RepaintBoundary. Positions are left eye px.
  void Function(Offset at)? widgetTap;
  Future<void> Function(Offset from, Offset to, int ms)? widgetDrag;
  Future<Uint8List?> Function(String id, int maxSide)? widgetScreenshot;

  /// The frames the shell laid out this frame, for widget window input.
  RegionRegistry? registry;

  /// The left eye's size, so a tap that would land off screen is refused.
  Size eyeSize = Size.zero;

  /// Set by the shell: a web window's texture and density at creation,
  /// matched to its size on screen (lib/shell/render_quality.dart). Null
  /// keeps the spec's.
  WebResolution Function(WindowSpec spec, WindowAnchor anchor)? webResolution;

  /// Set by the shell: the options a web window is created with (its own,
  /// [WebWindowOptions.of], merged with the comfort settings).
  WebWindowOptions? Function(WindowSpec spec)? webOptions;

  @override
  List<WindowState> get windows => List.unmodifiable(_windows..sort((a, b) => a.zOrder.compareTo(b.zOrder)));

  @override
  WindowState? get focusedWindow {
    for (final w in _windows) {
      if (w.focused) return w;
    }
    return null;
  }

  @override
  WindowState? byId(String id) {
    for (final w in _windows) {
      if (w.id == id) return w;
    }
    return null;
  }

  @override
  Stream<WindowEvent> get events => _events.stream;

  void start() {
    _webEvents ??= WebChannel.events().listen(_onWebEvent, onError: (Object _) {});
    input.keyboard = _KeyboardRouter(this);
  }

  int _index(String id) => _windows.indexWhere((w) => w.id == id);

  void _replace(WindowState s) {
    final i = _index(s.id);
    if (i < 0) return;
    _windows[i] = s;
  }

  @override
  Future<WindowState> open(WindowSpec spec) async {
    final existing = byId(spec.id);
    if (existing != null) {
      if (spec.id == 'home') {
        // The Home View comes to the wearer: opened again (the toolbar, the
        // control bar, the voice), it re-centres in front of where the wearer looks,
        // at its own distance, facing them, and stays in the room there.
        final (gy, gp) = currentGaze();
        final to = WindowAnchor(yaw: gy, pitch: gp, distanceM: spec.anchor?.distanceM ?? 1.2);
        move(spec.id, to);
      }
      focus(spec.id);
      return byId(spec.id)!;
    }
    final (gy, gp) = currentGaze();
    final opts = WebWindowOptions.of(spec);
    final anchor = spec.anchor ?? WindowAnchor(yaw: gy, pitch: gp + (opts?.raiseRad ?? 0), distanceM: opts?.distanceM ?? 1.2);
    final mode = rememberedModes[spec.id] ?? AnchorMode.world;
    var state = WindowState(spec: spec, anchor: _resolve(anchor, mode), widthM: spec.widthM, focused: false, zOrder: _nextZ++, anchorMode: mode);
    if (spec.takesFocus) {
      for (var i = 0; i < _windows.length; i++) {
        _windows[i] = _windows[i].copyWith(focused: false);
      }
    }
    _windows.add(state.copyWith(focused: spec.takesFocus, loading: spec.kind == WindowKind.web));
    _publishModes();
    _events.add(WindowOpened(spec.id));
    if (spec.takesFocus) {
      _events.add(WindowFocused(spec.id));
      if (spec.kind == WindowKind.web) lastFocusedWebId = spec.id;
    }
    notifyListeners();
    if (spec.kind == WindowKind.native) {
      try {
        final r = await ShizukuChannel.createWindow(
          spec.id,
          package: spec.packageName ?? spec.id,
          width: spec.texturePx.width.round(),
          height: spec.texturePx.height.round(),
          dpi: spec.dpi,
        );
        final cur = byId(spec.id);
        if (cur != null) {
          _replace(cur.copyWith(textureId: (r['textureId'] as num).toInt(), ready: true, loading: false, pageTitle: spec.title));
          _events.add(WindowReady(spec.id));
          notifyListeners();
        }
      } catch (e) {
        _events.add(WindowError(spec.id, 'native window failed: $e'));
        final cur = byId(spec.id);
        if (cur != null) _replace(cur.copyWith(loading: false));
        notifyListeners();
      }
    } else if (spec.kind == WindowKind.web) {
      try {
        // The texture matched to the window's size on screen (the shell's
        // [webResolution]), the page laid out at the spec's CSS px.
        final res = webResolution?.call(spec, byId(spec.id)?.anchor ?? anchor) ?? (texture: spec.texturePx, dpi: spec.dpi);
        final options = webOptions?.call(spec) ?? WebWindowOptions.of(spec);
        final tid = await WebWindowChannel.create(
          spec.id,
          width: res.texture.width.round(),
          height: res.texture.height.round(),
          dpi: res.dpi,
          url: spec.url,
          options: options,
        );
        final cur = byId(spec.id);
        if (cur != null) {
          _replace(cur.copyWith(textureId: tid, ready: true));
          _events.add(WindowReady(spec.id));
          notifyListeners();
        }
      } catch (e) {
        _events.add(WindowError(spec.id, 'web window failed: $e'));
        final cur = byId(spec.id);
        if (cur != null) _replace(cur.copyWith(loading: false));
        notifyListeners();
      }
    } else {
      state = byId(spec.id)!;
      _replace(state.copyWith(ready: true));
      _events.add(WindowReady(spec.id));
      notifyListeners();
    }
    return byId(spec.id)!;
  }

  @override
  Future<void> close(String id) async {
    final w = byId(id);
    if (w == null) return;
    _windows.removeWhere((x) => x.id == id);
    _publishModes();
    if (lastFocusedWebId == id) lastFocusedWebId = null;
    // A shell field (windowId 'shell') belongs to the focused window: the
    // keyboard drawn under it must not stay behind when it closes (seen on
    // the emulator: Notes closed, its keyboard left floating).
    final shellField = input.focusedText.value?.windowId == 'shell' && w.focused;
    if (_focusedTextWindow == id || shellField) {
      _focusedTextWindow = null;
      input.focusedText.value = null;
      input.keyboardHost?.hideKeyboard();
    }
    if (w.spec.kind == WindowKind.web) {
      try {
        await WebChannel.destroy(id);
      } catch (_) {}
    } else if (w.spec.kind == WindowKind.native) {
      try {
        await ShizukuChannel.destroyWindow(id);
      } catch (_) {}
    }
    if (w.focused && _windows.isNotEmpty) {
      final top = windows.last;
      _replace(top.copyWith(focused: true));
      _events.add(WindowFocused(top.id));
    }
    _events.add(WindowClosed(id));
    notifyListeners();
  }

  /// The web window the wearer last focused: what the assistant acts on
  /// while its own panel or the home view is in front.
  String? lastFocusedWebId;

  @override
  void focus(String id) {
    final w = byId(id);
    if (w == null) return;
    if (w.spec.kind == WindowKind.web) lastFocusedWebId = id;
    for (var i = 0; i < _windows.length; i++) {
      final x = _windows[i];
      _windows[i] = x.copyWith(focused: x.id == id, zOrder: x.id == id ? _nextZ++ : x.zOrder);
    }
    _events.add(WindowFocused(id));
    notifyListeners();
  }

  /// An anchor without a frame is around the wearer now (yaw and pitch in
  /// the world's directions, from the head's position): give it the frame
  /// that keeps it there in [mode].
  WindowAnchor _resolve(WindowAnchor a, AnchorMode mode) {
    if (a.frame != null) return a;
    final pose = currentPose;
    final around = RigidFrame.translation(pose.x, pose.y, pose.z);
    return a.copyWith(frame: storedFrameFor(mode, around, pose));
  }

  /// The window's anchor seen from the head now (world directions, from the
  /// head's position, no frame): where a grab starts from after walking.
  WindowAnchor? anchorFromHead(String id) {
    final w = byId(id);
    if (w == null) return null;
    final pose = currentPose;
    final f = worldFrameOf(w.anchorMode, w.anchor.frame, pose);
    final centre = f.apply(directionOfAngles(w.anchor.yaw, w.anchor.pitch)..scale(w.anchor.distanceM));
    final rel = centre - headPositionOf(pose);
    final (yaw, pitch) = anglesOf(rel);
    return WindowAnchor(yaw: yaw, pitch: pitch, distanceM: rel.length);
  }

  @override
  void move(String id, WindowAnchor anchor) {
    final w = byId(id);
    if (w == null) return;
    _replace(w.copyWith(anchor: _resolve(anchor, w.anchorMode)));
    _events.add(WindowMoved(id));
    notifyListeners();
  }

  /// Each window's last anchor mode by id, kept after the window closes so
  /// it opens again the same way. The app loads and saves it
  /// ([onModesChanged]).
  final Map<String, AnchorMode> rememberedModes = {};

  /// Called after a mode change with [rememberedModes], to persist them.
  void Function(Map<String, AnchorMode> modes)? onModesChanged;

  @override
  void setAnchorMode(String id, AnchorMode mode) {
    final w = byId(id);
    if (w == null) return;
    rememberedModes[id] = mode;
    if (w.anchorMode == mode) return;
    // The same place in the world now, in the new mode's frame.
    final pose = currentPose;
    final world = worldFrameOf(w.anchorMode, w.anchor.frame, pose);
    final anchor = w.anchor.copyWith(frame: storedFrameFor(mode, world, pose));
    _replace(w.copyWith(anchorMode: mode, anchor: anchor));
    _publishModes();
    _events.add(WindowAnchorModeChanged(id, mode, from: w.anchorMode));
    onModesChanged?.call(Map.unmodifiable(rememberedModes));
    notifyListeners();
  }

  void _publishModes() {
    anchorModes.value = {for (final w in _windows) w.id: w.anchorMode};
  }

  @override
  void nudge(String id, {double yaw = 0, double pitch = 0, double distanceM = 0}) {
    final w = byId(id);
    if (w == null) return;
    final a = w.anchor;
    // In the window's own frame (it stays where it was placed).
    move(
      id,
      WindowAnchor(
        yaw: a.yaw + yaw,
        pitch: (a.pitch + pitch).clamp(-1.2, 1.2),
        distanceM: (a.distanceM + distanceM).clamp(0.5, 4.0),
        frame: a.frame,
      ),
    );
  }

  @override
  void resize(String id, {required double widthM}) {
    final w = byId(id);
    if (w == null) return;
    _replace(w.copyWith(widthM: widthM.clamp(0.2, 2.5)));
    _events.add(WindowResized(id));
    notifyListeners();
  }

  @override
  void bringInFront(String id) {
    final (gy, gp) = currentGaze();
    final w = byId(id);
    if (w == null) return;
    move(id, WindowAnchor(yaw: gy, pitch: gp, distanceM: w.anchor.distanceM));
    focus(id);
  }

  @override
  Future<Uint8List?> screenshot(String id, {int maxSide = 1024, bool png = false}) async {
    final w = byId(id);
    if (w == null || !w.ready) return null;
    if (w.spec.kind == WindowKind.widget) {
      final sw = Stopwatch()..start();
      final bytes = await widgetScreenshot?.call(id, maxSide);
      lastScreenshotMs = sw.elapsedMilliseconds;
      return bytes;
    }
    if (w.spec.kind != WindowKind.web) return null;
    if (w.secureFieldFocused) return null;
    final sw = Stopwatch()..start();
    final bytes = await WebChannel.screenshot(id, maxSide: maxSide, png: png);
    lastScreenshotMs = sw.elapsedMilliseconds;
    return bytes;
  }

  int lastScreenshotMs = 0;
  int lastActionMs = 0;

  @override
  Future<Uint8List?> cameraFrame({int maxSide = 1024}) => CameraChannel.frame(maxSide: maxSide);

  @override
  Future<InputResult> inject(String id, InputAction action) async {
    final w = byId(id);
    if (w == null) return const InputResult(ok: false, error: 'unknown window');
    if (!w.ready) return InputResult.notReady;
    if (w.spec.kind == WindowKind.widget) return _injectWidget(w, action);
    if (w.spec.kind == WindowKind.native) return _injectNative(w, action);
    if (w.spec.kind != WindowKind.web) return const InputResult(ok: false, error: 'unknown window kind');
    final sw = Stopwatch()..start();
    try {
      switch (action) {
        case TapAction(:final x, :final y):
          await WebChannel.tap(id, x.clamp(0, 1), y.clamp(0, 1));
        case LongPressAction(:final x, :final y, :final ms):
          await WebChannel.tap(id, x.clamp(0, 1), y.clamp(0, 1), holdMs: ms);
        case SwipeAction(:final x1, :final y1, :final x2, :final y2, :final ms):
          await WebChannel.swipe(id, x1, y1, x2, y2, ms: ms);
        case ScrollAction(:final x, :final y, :final dx, :final dy):
          // The finger moves against the content direction.
          await WebChannel.swipe(id, x, y, (x - dx).clamp(0.02, 0.98), (y - dy).clamp(0.02, 0.98), ms: 350);
        case TypeAction(:final text):
          if (w.secureFieldFocused) {
            // Typing into a password field is allowed; it is never read back.
          }
          final r = await WebChannel.type(id, text);
          if (r == 'none') return InputResult(ok: false, error: 'no field is focused', latencyMs: sw.elapsedMilliseconds);
        case KeyAction(:final key):
          if (key == InputKey.home) return const InputResult(ok: false, error: 'home is a shell action');
          final r = await WebChannel.key(id, key.name);
          if (r == 'none') return InputResult(ok: false, error: 'nothing focused', latencyMs: sw.elapsedMilliseconds);
        case NavigateAction(:final url):
          await WebChannel.navigate(id, url);
      }
      lastActionMs = sw.elapsedMilliseconds;
      return InputResult(ok: true, latencyMs: sw.elapsedMilliseconds);
    } catch (e) {
      return InputResult(ok: false, error: '$e', latencyMs: sw.elapsedMilliseconds);
    }
  }

  /// Native windows (Shizuku): the action becomes an `input -d` command run
  /// by the shell user on the window's virtual display.
  Future<InputResult> _injectNative(WindowState w, InputAction action) async {
    final sw = Stopwatch()..start();
    try {
      String? out;
      switch (action) {
        case TapAction(:final x, :final y):
          out = await ShizukuChannel.input(w.id, {'kind': 'tap', 'x': x, 'y': y});
        case LongPressAction(:final x, :final y, :final ms):
          out = await ShizukuChannel.input(w.id, {'kind': 'swipe', 'x1': x, 'y1': y, 'x2': x, 'y2': y, 'ms': ms});
        case SwipeAction(:final x1, :final y1, :final x2, :final y2, :final ms):
          out = await ShizukuChannel.input(w.id, {'kind': 'swipe', 'x1': x1, 'y1': y1, 'x2': x2, 'y2': y2, 'ms': ms});
        case ScrollAction(:final x, :final y, :final dx, :final dy):
          out = await ShizukuChannel.input(w.id, {'kind': 'swipe', 'x1': x, 'y1': y, 'x2': (x - dx).clamp(0.02, 0.98), 'y2': (y - dy).clamp(0.02, 0.98), 'ms': 350});
        case TypeAction(:final text):
          out = await ShizukuChannel.input(w.id, {'kind': 'text', 'text': text});
        case KeyAction(:final key):
          const codes = {
            InputKey.back: 4, InputKey.home: 3, InputKey.enter: 66, InputKey.tab: 61, InputKey.escape: 111,
            InputKey.up: 19, InputKey.down: 20, InputKey.left: 21, InputKey.right: 22, InputKey.playPause: 85,
            InputKey.backspace: 67, InputKey.space: 62,
          };
          out = await ShizukuChannel.input(w.id, {'kind': 'key', 'keycode': codes[key] ?? 0});
        case NavigateAction():
          return const InputResult(ok: false, error: 'not a web window');
      }
      lastActionMs = sw.elapsedMilliseconds;
      final failed = out != null && out.startsWith('error');
      return InputResult(ok: !failed, error: failed ? out : null, latencyMs: sw.elapsedMilliseconds);
    } catch (e) {
      return InputResult(ok: false, error: '$e', latencyMs: sw.elapsedMilliseconds);
    }
  }

  /// Widget windows: the action becomes pointer events on the window's
  /// place in the left eye, or keyboard text for the shell field.
  Future<InputResult> _injectWidget(WindowState w, InputAction action) async {
    final frame = contentRectOf(w.id);
    final sw = Stopwatch()..start();
    Offset at(double x, double y) => Offset(frame!.left + x.clamp(0, 1) * frame.width, frame.top + y.clamp(0, 1) * frame.height);
    bool onScreen(Offset p) => eyeSize == Size.zero || (p.dx >= 0 && p.dy >= 0 && p.dx < eyeSize.width && p.dy < eyeSize.height);
    try {
      switch (action) {
        case TapAction(:final x, :final y):
          if (frame == null || widgetTap == null) return const InputResult(ok: false, error: 'window not on screen');
          if (!onScreen(at(x, y))) return const InputResult(ok: false, error: 'the point is outside the view; move the window in front first');
          widgetTap!(at(x, y));
        case LongPressAction(:final x, :final y, :final ms):
          if (frame == null || widgetDrag == null) return const InputResult(ok: false, error: 'window not on screen');
          await widgetDrag!(at(x, y), at(x, y), ms);
        case SwipeAction(:final x1, :final y1, :final x2, :final y2, :final ms):
          if (frame == null || widgetDrag == null) return const InputResult(ok: false, error: 'window not on screen');
          if (!onScreen(at(x1, y1))) return const InputResult(ok: false, error: 'the point is outside the view; move the window in front first');
          await widgetDrag!(at(x1, y1), at(x2, y2), ms);
        case ScrollAction(:final x, :final y, :final dx, :final dy):
          if (frame == null || widgetDrag == null) return const InputResult(ok: false, error: 'window not on screen');
          if (!onScreen(at(x, y))) return const InputResult(ok: false, error: 'the point is outside the view; move the window in front first');
          await widgetDrag!(at(x, y), at((x - dx).clamp(0.02, 0.98), (y - dy).clamp(0.02, 0.98)), 350);
        case TypeAction(:final text):
          if (shellTypeHandler == null) return const InputResult(ok: false, error: 'no field');
          await shellTypeHandler!(text);
        case KeyAction(:final key):
          if (shellKeyHandler == null) return const InputResult(ok: false, error: 'no field');
          await shellKeyHandler!(key);
        case NavigateAction():
          return const InputResult(ok: false, error: 'not a web window');
      }
      lastActionMs = sw.elapsedMilliseconds;
      return InputResult(ok: true, latencyMs: sw.elapsedMilliseconds);
    } catch (e) {
      return InputResult(ok: false, error: '$e', latencyMs: sw.elapsedMilliseconds);
    }
  }

  @override
  Future<void> navigate(String id, String url) async {
    final w = byId(id);
    if (w == null || w.spec.kind != WindowKind.web) return;
    await WebChannel.navigate(id, url);
  }

  /// Raw touch from the hand on the window content: down, move, up, cancel.
  Future<void> contentTouch(String id, String action, Offset normalised) async {
    final w = byId(id);
    if (w == null || w.spec.kind != WindowKind.web || !w.ready) return;
    await WebChannel.touch(id, action, normalised.dx.clamp(0, 1), normalised.dy.clamp(0, 1));
  }

  void _onWebEvent(Map<String, dynamic> e) {
    final id = e['id'] as String?;
    if (id == null) return;
    final w = byId(id);
    if (w == null) return;
    switch (e['event']) {
      case 'started':
        _replace(w.copyWith(loading: true, pageUrl: e['url'] as String?, secureFieldFocused: false));
        if (_focusedTextWindow == id) _blur(id);
        _events.add(WindowNavigated(id, url: e['url'] as String?));
      case 'finished':
        _replace(w.copyWith(loading: false, pageUrl: e['url'] as String?, pageTitle: e['title'] as String?));
        _events.add(WindowNavigated(id, url: e['url'] as String?, title: e['title'] as String?));
      case 'visible':
        // The page's first pixels (onPageCommitVisible): the window shows it.
        if (!w.pageVisible) {
          _replace(w.copyWith(pageVisible: true));
          notifyListeners();
        }
      case 'title':
        _replace(w.copyWith(pageTitle: e['title'] as String?, pageUrl: e['url'] as String?));
        _events.add(WindowNavigated(id, url: e['url'] as String?, title: e['title'] as String?));
      case 'progress':
        final p = (e['progress'] as num?)?.toInt() ?? 100;
        _replace(w.copyWith(loading: p < 100));
      case 'error':
        _events.add(WindowError(id, e['message'] as String? ?? 'page error'));
      case 'focus':
        final secure = e['secure'] == true;
        _replace(w.copyWith(secureFieldFocused: secure));
        final b = e['bounds'];
        final target = TextTarget(
          windowId: id,
          kind: _kind(e['kind'] as String?),
          secure: secure,
          placeholder: e['placeholder'] as String?,
          value: secure ? null : e['value'] as String?,
          bounds: b is List && b.length == 4
              ? Rect.fromLTRB(
                  (b[0] as num).toDouble(), (b[1] as num).toDouble(), (b[2] as num).toDouble(), (b[3] as num).toDouble())
              : null,
          language: (e['language'] as String?)?.isNotEmpty == true ? e['language'] as String : 'en',
        );
        _focusedTextWindow = id;
        input.focusedText.value = target;
        input.keyboardHost?.showKeyboard(target);
      case 'blur':
        _replace(w.copyWith(secureFieldFocused: false));
        if (_focusedTextWindow == id) _blur(id);
    }
    notifyListeners();
  }

  void _blur(String id) {
    _focusedTextWindow = null;
    input.focusedText.value = null;
    input.keyboardHost?.hideKeyboard();
  }

  TextTargetKind _kind(String? k) => switch (k) {
        'email' => TextTargetKind.email,
        'password' => TextTargetKind.password,
        'number' => TextTargetKind.number,
        'search' => TextTargetKind.search,
        'url' => TextTargetKind.url,
        'textarea' => TextTargetKind.textarea,
        'contentEditable' => TextTargetKind.contentEditable,
        _ => TextTargetKind.text,
      };

  /// The rectangle the window's content (the texture or the widget) paints
  /// in, in left eye px: the smallest content region the chrome recorded,
  /// which sits below the chrome's title row; the whole frame when none was
  /// recorded. Screenshots are taken of this box, so actions and hits map
  /// over it.
  Rect? contentRectOf(String id) {
    final frame = registry?.frames[id];
    if (frame == null || registry == null) return frame;
    Rect? best;
    for (final r in registry!.of(id)) {
      if (r.kind != WindowRegionKind.content) continue;
      if (best == null || r.rect.width * r.rect.height < best.width * best.height) best = r.rect;
    }
    return best ?? frame;
  }

  /// The window whose frame holds [eyePoint] (left eye px), front first.
  WindowHit? hitTest(Offset eyePoint, RegionRegistry registry) {
    final ordered = windows.reversed;
    for (final w in ordered) {
      final frame = registry.frames[w.id];
      if (frame == null) continue;
      // The chrome's bar and handles sit outside the content frame.
      if (!frame.contains(eyePoint) && !registry.of(w.id).any((r) => r.rect.contains(eyePoint))) continue;
      WindowRegionKind kind = WindowRegionKind.content;
      String? tag;
      Rect? regionRect;
      for (final r in registry.of(w.id)) {
        if (r.rect.contains(eyePoint)) {
          // The smallest region wins: a button inside the bar over the bar.
          if (regionRect == null || r.rect.width * r.rect.height < regionRect.width * regionRect.height) {
            regionRect = r.rect;
            kind = r.kind;
            tag = r.tag;
          }
        }
      }
      final content = contentRectOf(w.id) ?? frame;
      final within = Offset(
        ((eyePoint.dx - content.left) / math.max(1, content.width)).clamp(0, 1),
        ((eyePoint.dy - content.top) / math.max(1, content.height)).clamp(0, 1),
      );
      return WindowHit(windowId: w.id, region: kind, contentPoint: within, regionTag: tag);
    }
    return null;
  }

  @override
  void dispose() {
    _webEvents?.cancel();
    _events.close();
    super.dispose();
  }
}

class _KeyboardRouter implements KeyboardInput {
  _KeyboardRouter(this.wm);
  final WindowManagerImpl wm;

  @override
  Future<void> typeText(String text) async {
    final t = wm.input.focusedText.value;
    if (t == null) return;
    if (t.windowId == 'shell') {
      await wm.shellTypeHandler?.call(text);
    } else {
      await wm.inject(t.windowId, InputAction.type(text));
    }
  }

  @override
  Future<void> key(InputKey key) async {
    final t = wm.input.focusedText.value;
    if (t == null) return;
    if (key == InputKey.escape) {
      await dismiss();
      return;
    }
    if (t.windowId == 'shell') {
      await wm.shellKeyHandler?.call(key);
    } else {
      await wm.inject(t.windowId, InputAction.key(key));
    }
  }

  @override
  Future<void> dismiss() async {
    final t = wm.input.focusedText.value;
    if (t != null && t.windowId != 'shell') {
      await wm.inject(t.windowId, const InputAction.key(InputKey.escape));
    }
    wm._blur(t?.windowId ?? '');
  }
}
