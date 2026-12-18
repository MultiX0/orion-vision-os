import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:orion_assistant/orion_assistant.dart';

import '../core/platform/channels.dart';
import '../wake/wake_detector.dart';
import 'phone_speech.dart';

/// Where a voice command is.
enum SpeechStage { idle, listening, transcribing }

/// Speech to text for the voice command: the native audio loop (WakeModule)
/// records the command on the same microphone the wake word listens with,
/// from just after the wake word, measures the level for the listening
/// capsule and ends on voice activity with a hangover; the recording then
/// goes to Fish Audio speech to text, which detects English and Arabic by
/// itself. Without the Fish key the command goes to [fallback], the phone's
/// own recognizer, and the wake word loop rests while it listens so the two
/// never share the microphone.
class CaptureSpeechToText implements SpeechToTextPort {
  CaptureSpeechToText({required this.wake, required this.asr, required this.fallback});

  final WakeDetector wake;
  final FishAsr asr;
  final SpeechToTextPort fallback;

  final StreamController<SpeechResult> _results = StreamController<SpeechResult>.broadcast();
  final StreamController<double> _level = StreamController<double>.broadcast();

  /// The capsule follows this: listening, then transcribing, then idle.
  final ValueNotifier<SpeechStage> stage = ValueNotifier(SpeechStage.idle);

  /// The last problem, shown briefly in the capsule ("nothing heard", "no network" ...).
  final ValueNotifier<String?> problem = ValueNotifier(null);

  /// The last transcript and its language, for the capsule and the log.
  String lastText = '';
  String? lastLanguage;

  bool _useFallback = false;
  bool _listening = false;
  bool _cancelled = false;
  DateTime? _captureStartedAt;
  StreamSubscription<SpeechResult>? _fbResults;
  StreamSubscription<double>? _fbLevel;
  bool _fallbackReady = false;

  bool get usingFallback => _useFallback;

  @override
  Future<bool> initialize() async {
    wake.levels.listen(_onLevel);
    wake.captureStarts.listen((reason) {
      _captureStartedAt = DateTime.now();
      _setStage(SpeechStage.listening);
    });
    wake.captures.listen((c) => unawaited(_onCaptured(c)));
    await refresh();
    return true;
  }

  /// Picks the path: the native recording with Fish when its key is there.
  Future<void> refresh() async {
    final key = await asr.hasKey();
    _useFallback = !key;
    await wake.configureCapture(on: key);
    if (_useFallback && !_fallbackReady) {
      _fallbackReady = await fallback.initialize();
      _fbResults ??= fallback.results.listen((r) {
        if (r.isFinal) {
          _listening = false;
          _setStage(SpeechStage.idle);
          lastText = r.text;
          final fb = fallback;
          if (r.text.isEmpty && fb is PhoneSpeechToText) problem.value = fb.lastProblem;
          unawaited(wake.pause(false));
        }
        _results.add(r);
      });
      _fbLevel ??= fallback.level.listen(_level.add);
    }
  }

  @override
  bool get available => _useFallback ? fallback.available : true;

  @override
  bool get isListening => _listening;

  @override
  Stream<SpeechResult> get results => _results.stream;

  @override
  Stream<double> get level => _level.stream;

  void _setStage(SpeechStage s) {
    if (stage.value != s) stage.value = s;
  }

  void _onLevel((double, bool) v) {
    // dBFS to 0..1 over the room's floor: the floor reads as a whisper of
    // movement, ordinary speech at arm's length fills most of the meter.
    final floor = wake.noiseDb ?? -60;
    final x = ((v.$1 - floor - 3) / 32).clamp(0.0, 1.0);
    _level.add(math.pow(x, 0.8).toDouble());
  }

  @override
  Future<void> listen({String locale = 'en_US', Duration pauseFor = const Duration(seconds: 2)}) async {
    _cancelled = false;
    _listening = true;
    problem.value = null;
    if (_useFallback) {
      // The recognizer needs the microphone: the wake loop lets it go first
      // (it stops its recording within one audio chunk).
      _setStage(SpeechStage.listening);
      await wake.pause(true);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (_cancelled) {
        _finish('');
        unawaited(wake.pause(false));
        return;
      }
      await fallback.listen(locale: locale, pauseFor: pauseFor);
      return;
    }
    final started = _captureStartedAt;
    if (started != null && DateTime.now().difference(started) < const Duration(milliseconds: 1500) && stage.value == SpeechStage.listening) {
      return; // the wake word already started the recording
    }
    final ok = await wake.capture();
    if (!ok) {
      _fail('microphone unavailable: ${wake.error ?? 'unknown'}', 'Microphone unavailable');
    }
  }

  Future<void> _onCaptured(CapturedSpeech c) async {
    if (_cancelled) {
      _finish('');
      return;
    }
    if (c.reason == 'nothing_heard' || c.speechMs < 120) {
      unawaited(_errorChime());
      _fail('nothing heard (${c.reason}, speech ${c.speechMs} ms)', 'I didn\'t hear anything');
      return;
    }
    _setStage(SpeechStage.transcribing);
    final r = await asr.transcribe(c.pcm, sampleRate: c.sampleRate);
    if (_cancelled) {
      _finish('');
      return;
    }
    if (!r.ok) {
      final shown = switch (r.error) {
        'no_key' => 'No Fish Audio key',
        'timeout' => 'Speech service timed out',
        'http_401' || 'http_403' => 'Fish Audio key rejected',
        'http_402' => 'Fish Audio has no credit',
        final e when e != null && e.startsWith('offline') => 'No network',
        final e => 'Speech service error (${e ?? '?'})',
      };
      unawaited(_errorChime());
      _fail('speech to text failed: ${r.error} after ${r.ms} ms', shown);
      return;
    }
    lastText = r.text;
    lastLanguage = r.languageCode;
    if (r.text.trim().isEmpty) {
      _fail('empty transcript', 'I didn\'t catch that');
      return;
    }
    _finish(r.text);
  }

  void _fail(String log, String shown) {
    problem.value = shown;
    _finish('');
  }

  void _finish(String text) {
    _listening = false;
    _setStage(SpeechStage.idle);
    _results.add(SpeechResult(text, isFinal: true));
  }

  @override
  Future<void> stop() async {
    if (_useFallback) return fallback.stop();
    if (stage.value == SpeechStage.listening) await wake.captureStop('released');
  }

  @override
  Future<void> cancel() async {
    if (_useFallback) {
      _cancelled = true;
      _listening = false;
      _setStage(SpeechStage.idle);
      await fallback.cancel();
      await wake.pause(false);
      return;
    }
    if (stage.value == SpeechStage.idle) return;
    _cancelled = true;
    await wake.captureStop('cancel');
  }

  void dispose() {
    _fbResults?.cancel();
    _fbLevel?.cancel();
    stage.dispose();
    problem.dispose();
  }
}

Future<void> _errorChime() async {
  try {
    await WakeChannel.chime('error');
  } catch (_) {}
}
