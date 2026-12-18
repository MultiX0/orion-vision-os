import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/input.dart';
import '../core/platform/channels.dart';

/// One recorded command from the native audio loop (16 kHz int16 mono).
class CapturedSpeech {
  CapturedSpeech({
    required this.pcm,
    required this.sampleRate,
    required this.reason,
    required this.ms,
    required this.speechMs,
    required this.trigger,
  });

  final Uint8List pcm;
  final int sampleRate;

  /// endpoint, nothing_heard, max_length, cancel, stop, stopped.
  final String reason;
  final int ms;
  final int speechMs;

  /// wake or ptt.
  final String trigger;
}

/// The Orion wake word ("Orion", "Hey Orion"). The micro frontend, the ring
/// of frames, the model and the command recording run in Kotlin
/// (WakeModule, MicroFrontend); this starts them, reports their state and
/// forwards a wake to the input hub. The model slot is
/// assets/wake/orion_wake_mo.onnx with orion_wake_mo.codec.json; without
/// it the detector stays unavailable and push to talk remains the way in.
class WakeDetector extends ChangeNotifier {
  WakeDetector(this.hub);

  final InputHub hub;
  StreamSubscription<Map<String, dynamic>>? _sub;
  bool available = false;
  bool running = false;
  String? error;
  double lastScore = 0;
  double threshold = 0;
  double scoreMs = 0;
  String model = '';
  bool frontend = false;
  bool? micGranted;
  int fires = 0;

  /// The last second: the highest smoothed logit, the microphone's mean and
  /// peak level in dBFS, clipped samples, the room's noise floor.
  double? maxSmoothed;
  double? micDb;
  double? micPeakDb;
  int clipped = 0;
  double? noiseDb;

  /// Microphone level in dBFS every 40 ms while a command is recorded.
  final StreamController<(double, bool)> _levels = StreamController.broadcast();
  Stream<(double, bool)> get levels => _levels.stream;

  /// A command recording started (trigger wake or ptt).
  final StreamController<String> _captureStarts = StreamController.broadcast();
  Stream<String> get captureStarts => _captureStarts.stream;

  /// A command recording ended.
  final StreamController<CapturedSpeech> _captures = StreamController.broadcast();
  Stream<CapturedSpeech> get captures => _captures.stream;

  /// A dump is recording: a wake only chimes and logs, so the measurement
  /// keeps the microphone (the recogniser would take it over).
  bool dumping = false;

  /// start() was asked for; a model that loads later starts then.
  bool wanted = false;
  DateTime? lastFire;

  void _listen() {
    _sub ??= WakeChannel.events().listen(_onEvent, onError: (Object _) {});
  }

  Future<void> start() async {
    wanted = true;
    _listen();
    await refresh();
    if (!running) _apply(await WakeChannel.start());
  }

  Future<void> refresh() async => _apply(await WakeChannel.status());

  void _apply(Map<String, dynamic> s) {
    available = s['available'] == true;
    running = s['running'] == true;
    error = s['error'] as String?;
    threshold = (s['threshold'] as num?)?.toDouble() ?? threshold;
    model = s['model'] as String? ?? model;
    frontend = s['frontend'] == true;
    micGranted = s['mic'] as bool? ?? micGranted;
    notifyListeners();
  }

  Future<void> stop() async {
    wanted = false;
    await WakeChannel.stop();
    running = false;
    notifyListeners();
  }

  /// Pause while Orion speaks, so its own voice never wakes it.
  Future<void> pause(bool on) => WakeChannel.pause(on);

  Future<void> setThreshold(double v) async => _apply(await WakeChannel.setThreshold(v));

  /// Lets the native loop record the command after a wake (with the chime).
  Future<void> configureCapture({required bool on}) async {
    _listen();
    _apply(await WakeChannel.configure(autoCaptureOnWake: on, chimeOnWake: on));
  }

  /// Push to talk: records a command through the same microphone.
  Future<bool> capture({bool chime = true}) async {
    _listen();
    final r = await WakeChannel.capture(chime: chime);
    if (r['ok'] != true) {
      error = r['error'] as String? ?? error;
      notifyListeners();
      return false;
    }
    return true;
  }

  Future<void> captureStop([String reason = 'stop']) => WakeChannel.captureStop(reason);

  void _onEvent(Map<String, dynamic> e) {
    switch (e['event']) {
      case 'ready':
        available = true;
        threshold = (e['threshold'] as num?)?.toDouble() ?? threshold;
        if (wanted && !running) unawaited(WakeChannel.start().then(_apply));
      case 'listening':
        running = true;
      case 'error':
        error = e['error'] as String?;
      case 'score':
        lastScore = (e['score'] as num?)?.toDouble() ?? lastScore;
        scoreMs = (e['scoreMs'] as num?)?.toDouble() ?? scoreMs;
        maxSmoothed = (e['maxSmoothed'] as num?)?.toDouble();
        micDb = (e['micDb'] as num?)?.toDouble();
        micPeakDb = (e['micPeakDb'] as num?)?.toDouble();
        clipped = (e['clipped'] as num?)?.toInt() ?? 0;
        noiseDb = (e['noiseDb'] as num?)?.toDouble();
      case 'level':
        _levels.add(((e['db'] as num).toDouble(), e['speech'] == true));
        return; // 25 a second: no rebuild of the listeners
      case 'wake':
        fires++;
        lastFire = DateTime.now();
        lastScore = (e['score'] as num?)?.toDouble() ?? lastScore;
        if (!dumping) hub.emitWake();
      case 'captureStart':
        _captureStarts.add(e['reason'] as String? ?? 'ptt');
      case 'captured':
        _captures.add(CapturedSpeech(
          pcm: e['pcm'] as Uint8List? ?? Uint8List(0),
          sampleRate: (e['sampleRate'] as num?)?.toInt() ?? 16000,
          reason: e['reason'] as String? ?? 'endpoint',
          ms: (e['ms'] as num?)?.toInt() ?? 0,
          speechMs: (e['speechMs'] as num?)?.toInt() ?? 0,
          trigger: e['trigger'] as String? ?? 'ptt',
        ));
      case 'dumpStart':
        dumping = true;
      case 'dumpDone':
        dumping = false;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _levels.close();
    _captures.close();
    _captureStarts.close();
    super.dispose();
  }
}
