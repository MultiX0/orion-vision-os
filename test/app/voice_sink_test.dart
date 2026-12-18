import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orion_vision/app/voice_sink.dart';

/// The Android PCM sink against a fake orion/audio channel whose write
/// answers late (a busy platform thread): writes never wait, chunks that
/// come while one message is on its way are sent together, every byte
/// arrives once and in order, finish hands back the native numbers.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('orion/audio');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<String> calls;
  late List<Uint8List> written;
  late Duration writeDelay;
  late int played;

  setUp(() {
    calls = <String>[];
    written = <Uint8List>[];
    writeDelay = const Duration(milliseconds: 60);
    played = -1;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'open':
          return <String, Object?>{'bufferBytes': 26460};
        case 'write':
          final pcm = (call.arguments as Map)['pcm'] as Uint8List;
          await Future<void>.delayed(writeDelay);
          written.add(pcm);
          return <int>[written.fold<int>(0, (a, b) => a + b.length) ~/ 88, played];
        case 'finish':
          return <String, Object?>{'stalls': 0, 'played_at_ms': 320, 'underruns': 0};
        case 'stop':
          return null;
      }
      return null;
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Uint8List chunk(int n, int seed) => Uint8List.fromList(List<int>.generate(n, (i) => (i + seed) & 0xFF));

  test('writes return at once and coalesce while one is in flight', () async {
    final sink = AndroidPcmSink();
    await sink.open(sampleRate: 44100, channels: 1, expectedMs: 1500);
    final sent = <Uint8List>[for (var i = 0; i < 10; i++) chunk(882, i)];
    final sw = Stopwatch()..start();
    for (final c in sent) {
      await sink.write(c);
    }
    // Ten writes with a 60 ms channel each would take 600 ms if they waited.
    expect(sw.elapsedMilliseconds, lessThan(40));
    final stats = await sink.finish();
    expect(stats?['played_at_ms'], 320);
    // The first chunk went alone, the other nine in one or two messages.
    expect(written.length, lessThanOrEqualTo(3));
    final all = BytesBuilder()..add(<int>[for (final w in written) ...w]);
    final expected = BytesBuilder()..add(<int>[for (final c in sent) ...c]);
    expect(all.takeBytes(), expected.takeBytes());
    expect(calls.first, 'open');
    expect(calls.last, 'finish');
  });

  test('a closed track surfaces at the next write or at finish', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'write') return <int>[-1, -1];
      if (call.method == 'open') return <String, Object?>{};
      return null;
    });
    final sink = AndroidPcmSink();
    await sink.open(sampleRate: 44100, channels: 1);
    await sink.write(chunk(882, 0));
    await expectLater(sink.finish(), throwsStateError);
  });

  test('stop drops what is pending and nothing is sent after it', () async {
    final sink = AndroidPcmSink();
    await sink.open(sampleRate: 44100, channels: 1);
    await sink.write(chunk(882, 0));
    await sink.write(chunk(882, 1));
    await sink.stop();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(written.length, 1);
    expect(calls.where((c) => c == 'write').length, 1);
  });

  test('the meter follows the native clock', () async {
    played = 500;
    final sink = AndroidPcmSink();
    await sink.open(sampleRate: 44100, channels: 1);
    // Loud audio: the meter shows it once the track reports playing.
    final loud = Uint8List(44100 * 2);
    final bd = ByteData.sublistView(loud);
    for (var i = 0; i < 44100; i++) {
      bd.setInt16(i * 2, i.isEven ? 12000 : -12000, Endian.little);
    }
    await sink.write(loud);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(sink.meter.level.value, greaterThan(0.5));
    await sink.stop();
    expect(sink.meter.level.value, 0);
    unawaited(Future<void>.value());
  });
}
