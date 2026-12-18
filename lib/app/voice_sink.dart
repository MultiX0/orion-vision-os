import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:orion_assistant/orion_assistant.dart';

/// The assistant's PCM sink over the Kotlin AudioModule (channel orion/audio):
/// a streaming AudioTrack per utterance behind a native jitter buffer.
///
/// Writes never wait for the track: each one is queued natively and returns
/// at once. While one write is on its way over the channel, later chunks are
/// gathered here and go in the next message, so a busy platform thread costs
/// a larger message, not a gap (before 2026-11-18 every chunk waited for a
/// round trip and for room in the track, and late chunks were cuts).
class AndroidPcmSink implements PcmSinkPort {
  static const MethodChannel _m = MethodChannel('orion/audio');

  /// What the module reported at the last open: buffer sizes, session id,
  /// or an error. For the HUD and the device log.
  Map<String, Object?> lastOpen = <String, Object?>{};

  /// The level of what is playing, for the voice capsule's meter.
  final PlaybackMeter meter = PlaybackMeter();

  final BytesBuilder _pending = BytesBuilder(copy: false);
  Future<void>? _inFlight;
  Object? _writeError;
  int _generation = 0;

  @override
  Future<void> open({required int sampleRate, required int channels, int expectedMs = 0}) async {
    _generation++;
    _pending.clear();
    _inFlight = null;
    _writeError = null;
    final r = await _m.invokeMethod<Map<Object?, Object?>>(
        'open', <String, Object?>{'sampleRate': sampleRate, 'channels': channels, 'expectedMs': expectedMs});
    lastOpen = r?.map((k, v) => MapEntry(k.toString(), v)) ?? <String, Object?>{};
    final err = lastOpen['error'];
    if (err != null) throw StateError('audio track: $err');
    meter.open(sampleRate, channels);
  }

  @override
  Future<void> write(Uint8List pcm) async {
    final e = _writeError;
    if (e != null) throw e;
    meter.add(pcm);
    _pending.add(pcm);
    _inFlight ??= _pump(_generation);
  }

  /// Sends what is pending, one message at a time, until nothing is left.
  Future<void> _pump(int gen) async {
    try {
      while (_pending.isNotEmpty && gen == _generation) {
        final bytes = _pending.takeBytes();
        final r = await _m.invokeMethod<List<Object?>>('write', <String, Object?>{'pcm': bytes});
        if (gen != _generation) return;
        final queued = r != null && r.isNotEmpty ? (r[0] as num).toInt() : 0;
        if (queued < 0) {
          _writeError = StateError('audio track closed');
          return;
        }
        final played = r != null && r.length > 1 ? (r[1] as num).toInt() : -1;
        if (played >= 0) meter.playedMs(played);
      }
    } catch (e) {
      if (gen == _generation) _writeError = e;
    } finally {
      if (gen == _generation) _inFlight = null;
    }
  }

  @override
  Future<Map<String, Object?>?> finish() async {
    final gen = _generation;
    while (_inFlight != null && gen == _generation) {
      await _inFlight;
      if (_pending.isNotEmpty && _inFlight == null && gen == _generation) _inFlight = _pump(gen);
    }
    final e = _writeError;
    if (e != null) throw e;
    final r = await _m.invokeMethod<Map<Object?, Object?>>('finish');
    meter.close();
    return r?.map((k, v) => MapEntry(k.toString(), v));
  }

  @override
  Future<void> stop() async {
    _generation++;
    _pending.clear();
    _inFlight = null;
    meter.close();
    await _m.invokeMethod<void>('stop');
  }
}

/// The loudness of Orion's voice as it is heard: the RMS of every 40 ms of
/// the PCM handed to the track, played back against the clock from when the
/// track started (the native side reports the ms played with every write;
/// the jitter buffer holds the first audio for its pre-roll), so the
/// capsule's bars move with the speech rather than with the network.
class PlaybackMeter {
  static const int _blockMs = 40;
  static const int _startLatencyMs = 90;

  /// 0..1, updated every 40 ms while a line plays.
  final ValueNotifier<double> level = ValueNotifier<double>(0);

  int _rate = 24000;
  int _channels = 1;
  final List<double> _blocks = <double>[];
  Uint8List _carry = Uint8List(0);
  DateTime? _firstWrite;
  Timer? _timer;

  void open(int sampleRate, int channels) {
    _rate = sampleRate;
    _channels = channels;
    _blocks.clear();
    _carry = Uint8List(0);
    _firstWrite = null;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(milliseconds: _blockMs), (_) => _tick());
  }

  /// The native track had played [ms] of the line just now: the clock is
  /// re-anchored, so the meter follows the pre-roll and any stall.
  void playedMs(int ms) {
    _firstWrite = DateTime.now().subtract(Duration(milliseconds: ms + _startLatencyMs));
  }

  void add(Uint8List pcm) {
    // Until the track reports, assume it starts after the usual pre-roll.
    _firstWrite ??= DateTime.now().add(const Duration(milliseconds: 300));
    final all = Uint8List(_carry.length + pcm.length)
      ..setRange(0, _carry.length, _carry)
      ..setRange(_carry.length, _carry.length + pcm.length, pcm);
    final blockBytes = _rate * _channels * 2 * _blockMs ~/ 1000;
    final bd = ByteData.sublistView(all);
    var o = 0;
    while (o + blockBytes <= all.length) {
      var e = 0.0;
      for (var i = o; i < o + blockBytes; i += 2) {
        final v = bd.getInt16(i, Endian.little).toDouble();
        e += v * v;
      }
      final rms = math.sqrt(e / (blockBytes / 2));
      final db = 20 * math.log(math.max(rms, 1) / 32768) / math.ln10;
      _blocks.add(((db + 50) / 38).clamp(0.0, 1.0));
      o += blockBytes;
    }
    _carry = Uint8List.fromList(Uint8List.sublistView(all, o));
  }

  void _tick() {
    final t0 = _firstWrite;
    if (t0 == null) {
      if (level.value != 0) level.value = 0;
      return;
    }
    final i = (DateTime.now().difference(t0).inMilliseconds - _startLatencyMs) ~/ _blockMs;
    final v = i >= 0 && i < _blocks.length ? _blocks[i] : 0.0;
    if (level.value != v) level.value = v;
  }

  /// The line finished or was stopped: the level falls to zero.
  void close() {
    _timer?.cancel();
    _timer = null;
    _firstWrite = null;
    level.value = 0;
  }
}
