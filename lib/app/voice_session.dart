import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:orion_assistant/orion_assistant.dart';

import 'capture_speech.dart';
import 'voice_sink.dart';

/// What the voice capsule shows.
enum CapsuleMode { hidden, listening, processing, speaking, done, error }

/// The state of one voice exchange, for the capsule: listening (the mic
/// meter), processing (speech to text and the model), speaking (Orion's
/// reply and its playback level), then out; a problem shows briefly.
class VoiceSession extends ChangeNotifier {
  VoiceSession({required this.assistant, required this.speech, this.meter});

  final OrionAssistant assistant;
  final CaptureSpeechToText? speech;
  final PlaybackMeter? meter;

  CapsuleMode mode = CapsuleMode.hidden;

  /// The main line: Listening, Processing, Orion's reply or the problem.
  String title = '';

  /// The small line under it: what the wearer said, or the action taken.
  String subtitle = '';

  /// 0..1 for the bars: the microphone while listening, Orion's voice while speaking.
  final ValueNotifier<double> level = ValueNotifier<double>(0);

  StreamSubscription<double>? _micSub;
  Timer? _out;
  int _seen = 0;
  AssistantPhase _lastPhase = AssistantPhase.idle;

  void start() {
    _seen = assistant.transcript.length;
    assistant.addListener(_onAssistant);
    speech?.stage.addListener(_onStage);
    speech?.problem.addListener(_onProblem);
    _micSub = assistant.stt?.level.listen((v) {
      if (mode == CapsuleMode.listening) level.value = v;
    });
    meter?.level.addListener(_onPlayback);
  }

  void _set(CapsuleMode m, {String? title, String? subtitle}) {
    _out?.cancel();
    final changed = m != mode || (title != null && title != this.title) || (subtitle != null && subtitle != this.subtitle);
    mode = m;
    if (title != null) this.title = title;
    if (subtitle != null) this.subtitle = subtitle;
    if (m != CapsuleMode.listening && m != CapsuleMode.speaking) level.value = 0;
    if (changed) notifyListeners();
  }

  void _hideAfter(Duration d) {
    _out?.cancel();
    _out = Timer(d, () {
      mode = CapsuleMode.hidden;
      level.value = 0;
      notifyListeners();
    });
  }

  /// The wake word or push to talk: the capsule rises at once.
  void listening() {
    if (mode == CapsuleMode.listening) return;
    _set(CapsuleMode.listening, title: 'Listening', subtitle: '');
  }

  void _onStage() {
    switch (speech!.stage.value) {
      case SpeechStage.listening:
        listening();
      case SpeechStage.transcribing:
        _set(CapsuleMode.processing, title: 'Processing');
      case SpeechStage.idle:
        break;
    }
  }

  void _onProblem() {
    final p = speech?.problem.value;
    if (p == null) return;
    _set(CapsuleMode.error, title: p, subtitle: '');
    _hideAfter(const Duration(milliseconds: 2400));
  }

  void _onPlayback() {
    if (mode == CapsuleMode.speaking) level.value = meter!.level.value;
  }

  void _onAssistant() {
    final t = assistant.transcript;
    if (_seen > t.length) _seen = 0;
    for (; _seen < t.length; _seen++) {
      final e = t[_seen];
      switch (e.kind) {
        case TranscriptKind.user:
          if (mode != CapsuleMode.hidden) _set(CapsuleMode.processing, title: 'Processing', subtitle: e.text);
        case TranscriptKind.action:
          if (mode == CapsuleMode.processing) _set(CapsuleMode.processing, subtitle: e.text);
        case TranscriptKind.orion:
          if (mode != CapsuleMode.hidden && mode != CapsuleMode.error) _set(CapsuleMode.speaking, title: e.text, subtitle: '');
        case TranscriptKind.error:
          _set(CapsuleMode.error, title: _short(e.text), subtitle: '');
          _hideAfter(const Duration(milliseconds: 2800));
      }
    }
    final p = assistant.phase;
    if (p != _lastPhase) {
      final was = _lastPhase;
      _lastPhase = p;
      switch (p) {
        case AssistantPhase.listening:
          if (speech == null || speech!.usingFallback) listening();
        case AssistantPhase.thinking:
        case AssistantPhase.acting:
          if (mode == CapsuleMode.listening || mode == CapsuleMode.hidden && was == AssistantPhase.listening) {
            _set(CapsuleMode.processing, title: 'Processing');
          }
        case AssistantPhase.speaking:
          if (mode != CapsuleMode.hidden && mode != CapsuleMode.error && mode != CapsuleMode.speaking) {
            _set(CapsuleMode.speaking, title: title.isEmpty || mode == CapsuleMode.processing ? 'Orion' : title);
          }
        case AssistantPhase.idle:
        case AssistantPhase.noKey:
          if (mode == CapsuleMode.error) break;
          if (mode == CapsuleMode.listening && speech?.stage.value != SpeechStage.idle) break;
          if (mode != CapsuleMode.hidden) {
            // The answer was spoken or the window opened: hold a beat, then out.
            final spoke = mode == CapsuleMode.speaking;
            _set(CapsuleMode.done);
            _hideAfter(Duration(milliseconds: spoke ? 900 : 600));
          }
      }
    }
  }

  /// A message in the capsule that is not part of an exchange (the armed
  /// wake test's instructions); stays until replaced, or for [hold].
  void notice(String title, String subtitle, {Duration? hold}) {
    _set(CapsuleMode.done, title: title, subtitle: subtitle);
    if (hold != null) _hideAfter(hold);
  }

  static String _short(String s) => s.length > 60 ? '${s.substring(0, 57)}...' : s;

  @override
  void dispose() {
    _out?.cancel();
    _micSub?.cancel();
    assistant.removeListener(_onAssistant);
    speech?.stage.removeListener(_onStage);
    speech?.problem.removeListener(_onProblem);
    meter?.level.removeListener(_onPlayback);
    level.dispose();
    super.dispose();
  }
}
