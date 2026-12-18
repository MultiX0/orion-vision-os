import 'dart:ui' show FrameTiming;

import 'package:flutter_test/flutter_test.dart';
import 'package:orion_vision/app/perf_governor.dart';
import 'package:orion_vision/core/hand_tunables.dart';

/// The quality ladder: quality goes
/// before frame rate, steps follow the measured frame times with hysteresis,
/// and the thermal headroom sets a floor before throttling arrives.
class _Hints extends PerfHintsPort {
  int ui = 0, raster = 0;
  @override
  Future<void> report({required List<int> ui, required List<int> raster}) async {
    this.ui += ui.length;
    this.raster += raster.length;
  }

  @override
  Future<Map<String, dynamic>> configure({required bool adpf, required bool sustained}) async => {'sessions': adpf ? ['raster', 'ui'] : []};
}

int _t = 0;

/// [n] frames with [buildMs] and [rasterMs], one every 16.7 ms.
List<FrameTiming> frames(int n, double buildMs, double rasterMs) => [
      for (var i = 0; i < n; i++)
        () {
          final v = _t += 16667;
          final b0 = v + 500;
          final b1 = b0 + (buildMs * 1000).round();
          final r0 = b1 + 200;
          final r1 = r0 + (rasterMs * 1000).round();
          return FrameTiming(vsyncStart: v, buildStart: b0, buildFinish: b1, rasterStart: r0, rasterFinish: r1, rasterFinishWallTime: r1);
        }(),
    ];

void main() {
  test('over budget steps quality down after 4 s, one step at a time; the display keeps its rate', () async {
    final t = HandTunables()..refreshHz = 60;
    final hints = _Hints();
    final g = PerfGovernor(t, statsSource: () async => {'thermal': 'none', 'thermal_headroom': 0.5}, handsSource: () async => {}, hints: hints);
    var now = 0;
    Future<void> second(double build, double raster) async {
      g.onTimings(frames(60, build, raster));
      await g.tick(nowMs: now += 2000);
    }

    await second(6, 24); // raster 24 ms against 16.7
    expect(g.step, 0, reason: 'one window over is not enough');
    await second(6, 24);
    expect(g.step, 1);
    expect(g.blur, isFalse);
    expect(g.shadows, isTrue);
    await second(6, 24);
    await second(6, 24);
    expect(g.step, 2);
    expect(g.shadows, isFalse);
    expect(g.webMipmaps, isFalse);
    await second(6, 24);
    await second(6, 24);
    expect(g.step, 3);
    expect(g.occlusion, isFalse);
    await second(6, 24);
    await second(6, 24);
    expect(g.step, 3, reason: 'no 30 Hz step: the frame rate is never lowered (2026-11-17)');
    expect(hints.ui, greaterThan(0), reason: 'the frame times reach the hint sessions');
    expect(hints.raster, hints.ui);
    // Well under budget for 10 s: one step back up.
    for (var i = 0; i < 4; i++) {
      await second(3, 6);
    }
    expect(g.step, 3);
    await second(3, 6);
    expect(g.step, 2);
  });

  test('the thermal headroom sets a floor before the throttling (0.9: step 1, 1.0: step 2)', () async {
    final t = HandTunables();
    var headroom = 0.5;
    final g = PerfGovernor(t, statsSource: () async => {'thermal': 'none', 'thermal_headroom': headroom}, handsSource: () async => {}, hints: _Hints());
    g.onTimings(frames(60, 3, 6));
    await g.tick(nowMs: 0);
    expect(g.step, 0);
    headroom = 0.92;
    g.onTimings(frames(60, 3, 6));
    await g.tick(nowMs: 2000);
    expect(g.step, 1);
    expect(g.stepWhy, contains('headroom'));
    headroom = 1.05;
    g.onTimings(frames(60, 3, 6));
    await g.tick(nowMs: 4000);
    expect(g.step, 2);
  });

  test('hot all session (headroom 1.1): the ladder still climbs back, down to the heat floor', () async {
    final t = HandTunables();
    final g = PerfGovernor(t, statsSource: () async => {'thermal': 'none', 'thermal_headroom': 1.1}, handsSource: () async => {}, hints: _Hints());
    var now = 0;
    for (var i = 0; i < 2; i++) {
      g.onTimings(frames(60, 6, 30));
      await g.tick(nowMs: now += 2000);
    }
    expect(g.step, 3, reason: 'floor 2 from the headroom, then one more from the frame times');
    for (var i = 0; i < 20; i++) {
      g.onTimings(frames(60, 3, 6));
      await g.tick(nowMs: now += 2000);
    }
    expect(g.step, 2, reason: 'back to the heat floor, not stuck at 3');
    expect(g.occlusion, isTrue);
  });

  test('qualityLadder off holds everything; forceStep pins a step', () async {
    final t = HandTunables()..qualityLadder = false;
    final g = PerfGovernor(t, statsSource: () async => {'thermal': 'none'}, handsSource: () async => {}, hints: _Hints());
    for (var i = 0; i < 6; i++) {
      g.onTimings(frames(60, 6, 30));
      await g.tick(nowMs: i * 2000);
    }
    expect(g.step, 0);
    t.forceStep = 3;
    g.onTimings(frames(60, 3, 6));
    await g.tick(nowMs: 20000);
    expect(g.step, 3);
    expect(g.occlusion, isFalse);
  });

  test('probe measures each step', () async {
    final t = HandTunables();
    final g = PerfGovernor(t, statsSource: () async => {'thermal': 'none'}, handsSource: () async => {}, hints: _Hints());
    var step = 0;
    final rows = await g.probe(
      holdMs: 3000,
      wait: (d) async {
        if (d.inMilliseconds > 1500) {
          // Each step's frames get cheaper (what the phone should show).
          g.onTimings(frames(60, 5, 20.0 - 3 * step));
          step++;
        }
      },
    );
    expect(rows, hasLength(4));
    expect(rows.first['r50'], 20.0);
    expect(rows.last['r50'], 11.0);
    expect(t.forceStep, -1, reason: 'the ladder resumes');
  });
}
