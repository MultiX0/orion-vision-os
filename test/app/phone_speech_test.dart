import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:orion_assistant/orion_assistant.dart';
import 'package:orion_vision/app/phone_speech.dart';

void main() {
  late StreamController<Map<String, dynamic>> events;
  late List<int> starts;
  late int cancels;

  PhoneSpeechToText make({bool available = true, bool startOk = true}) {
    events = StreamController<Map<String, dynamic>>.broadcast();
    starts = <int>[];
    cancels = 0;
    return PhoneSpeechToText(
      available: () async => available,
      start: (ms) async {
        starts.add(ms);
        return startOk;
      },
      stopNow: () async {},
      cancelNow: () async => cancels++,
      events: () => events.stream,
    );
  }

  test('partial words, then one final result', () async {
    final s = make();
    expect(await s.initialize(), isTrue);
    final got = <SpeechResult>[];
    s.results.listen(got.add);

    await s.listen(pauseFor: const Duration(milliseconds: 1500));
    expect(starts, <int>[1500]);
    expect(s.isListening, isTrue);

    events.add(<String, dynamic>{'event': 'partial', 'text': 'open'});
    events.add(<String, dynamic>{'event': 'final', 'text': 'open youtube'});
    events.add(<String, dynamic>{'event': 'final', 'text': 'ignored'});
    await Future<void>.delayed(Duration.zero);

    expect(got.map((r) => (r.text, r.isFinal)), <(String, bool)>[('open', false), ('open youtube', true)]);
    expect(s.isListening, isFalse);
    expect(s.lastProblem, isNull);
  });

  test('nothing understood ends with an empty result and a reason', () async {
    final s = make();
    await s.initialize();
    final got = <SpeechResult>[];
    s.results.listen(got.add);

    await s.listen();
    events.add(<String, dynamic>{'event': 'error', 'code': 2, 'error': 'network'});
    await Future<void>.delayed(Duration.zero);

    expect(got.single.isFinal, isTrue);
    expect(got.single.text, isEmpty);
    expect(s.lastProblem, 'No network for speech recognition');
  });

  test('a phone without a recognizer answers at once instead of hanging', () async {
    final s = make(available: false);
    expect(await s.initialize(), isFalse);
    final got = <SpeechResult>[];
    s.results.listen(got.add);

    await s.listen();
    await Future<void>.delayed(Duration.zero);

    expect(starts, isEmpty);
    expect(got.single.text, isEmpty);
    expect(s.isListening, isFalse);
  });

  test('a session that cannot start still ends', () async {
    final s = make(startOk: false);
    await s.initialize();
    final got = <SpeechResult>[];
    s.results.listen(got.add);

    await s.listen();
    await Future<void>.delayed(Duration.zero);

    expect(got.single.isFinal, isTrue);
    expect(s.lastProblem, 'Speech recognition could not start');
  });

  test('cancel ends the session with no result', () async {
    final s = make();
    await s.initialize();
    final got = <SpeechResult>[];
    s.results.listen(got.add);

    await s.listen();
    await s.cancel();
    events.add(<String, dynamic>{'event': 'final', 'text': 'too late'});
    await Future<void>.delayed(Duration.zero);

    expect(cancels, 1);
    expect(got, isEmpty);
    expect(s.isListening, isFalse);
  });
}
