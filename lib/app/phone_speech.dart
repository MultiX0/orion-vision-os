import 'dart:async';

import 'package:orion_assistant/orion_assistant.dart';

import '../core/platform/channels.dart';

/// Voice commands through the phone's own speech recognition, for when there
/// is no Fish Audio key. One session per command, in the phone's language;
/// it ends on silence, on [stop] or on an error, always with one final
/// result (empty when nothing was understood).
///
/// The recognizer needs the microphone to itself: [CaptureSpeechToText]
/// pauses the wake word loop around each session.
class PhoneSpeechToText implements SpeechToTextPort {
  PhoneSpeechToText({
    Future<bool> Function()? available,
    Future<bool> Function(int pauseMs)? start,
    Future<void> Function()? stopNow,
    Future<void> Function()? cancelNow,
    Stream<Map<String, dynamic>> Function()? events,
  })  : _availableFn = available ?? SpeechChannel.available,
        _start = start ?? ((ms) => SpeechChannel.listen(pauseMs: ms)),
        _stop = stopNow ?? SpeechChannel.stop,
        _cancel = cancelNow ?? SpeechChannel.cancel,
        _events = events ?? SpeechChannel.events;

  final Future<bool> Function() _availableFn;
  final Future<bool> Function(int pauseMs) _start;
  final Future<void> Function() _stop;
  final Future<void> Function() _cancel;
  final Stream<Map<String, dynamic>> Function() _events;

  final StreamController<SpeechResult> _results = StreamController<SpeechResult>.broadcast();
  final StreamController<double> _level = StreamController<double>.broadcast();
  StreamSubscription<Map<String, dynamic>>? _sub;
  bool _available = false;
  bool _listening = false;

  /// Why the last session ended without words, in a few words for the capsule.
  /// Null after a session that understood something.
  String? lastProblem;

  @override
  Future<bool> initialize() async {
    try {
      _available = await _availableFn();
    } catch (_) {
      _available = false;
    }
    _sub ??= _events().listen(_onEvent, onError: (Object _) {});
    return _available;
  }

  @override
  bool get available => _available;

  @override
  bool get isListening => _listening;

  @override
  Stream<SpeechResult> get results => _results.stream;

  @override
  Stream<double> get level => _level.stream;

  void _onEvent(Map<String, dynamic> e) {
    switch (e['event']) {
      case 'level':
        _level.add((e['value'] as num?)?.toDouble() ?? 0);
      case 'partial':
        if (_listening) _results.add(SpeechResult(e['text'] as String? ?? '', isFinal: false));
      case 'final':
        final text = (e['text'] as String? ?? '').trim();
        _end(text, text.isEmpty ? 'I didn\'t catch that' : null);
      case 'error':
        _end('', switch (e['error']) {
          'network' => 'No network for speech recognition',
          'permission' => 'Microphone not allowed',
          'busy' => 'Speech recognition is busy',
          _ => 'Speech recognition error',
        });
    }
  }

  void _end(String text, String? problem) {
    if (!_listening) return;
    _listening = false;
    lastProblem = problem;
    _level.add(0);
    _results.add(SpeechResult(text, isFinal: true));
  }

  @override
  Future<void> listen({String locale = 'en_US', Duration pauseFor = const Duration(seconds: 2)}) async {
    if (!_available) {
      _listening = true;
      _end('', 'No speech recognition on this phone');
      return;
    }
    _listening = true;
    lastProblem = null;
    var ok = false;
    try {
      ok = await _start(pauseFor.inMilliseconds);
    } catch (_) {
      ok = false;
    }
    if (!ok) _end('', 'Speech recognition could not start');
  }

  @override
  Future<void> stop() async {
    if (_listening) await _stop();
  }

  @override
  Future<void> cancel() async {
    if (!_listening) return;
    _listening = false;
    _level.add(0);
    await _cancel();
  }

  void dispose() {
    _sub?.cancel();
    _results.close();
    _level.close();
  }
}
