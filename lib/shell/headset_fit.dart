import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:orion_glass/orion_glass.dart';

import '../core/viewer.dart';
import '../core/viewer_settings.dart';
import 'presentation.dart';
import 'scene.dart';
import 'settings_panel.dart';

/// Settings > Headset fit: the one-minute calibration in the headset, and
/// every lens number. All of it is live (the eyes redraw as a slider moves),
/// and saved to viewer.json.
///
/// The calibration:
/// 1. Size. Hold a hand out at arm's length; lift the headset's edge and
///    compare the hand in the image with the real one (or a table edge
///    running out of view). Drag Size until they match. It moves the field
///    of view, which scales the passthrough, the windows and the controls
///    together.
/// 2. Lens spacing. Set the headset's own IPD sliders first; then look at a
///    far corner of the room and move Lens spacing until the image is one,
///    sharp and restful (no double edges, no pull on the eyes).
abstract final class HeadsetFit {
  static const String label = 'Headset fit';

  /// Adds the section to Settings (once).
  static void register(ViewerSettings viewer, SceneGeometry? Function() scene) => SettingsPanel.register(
        SettingsSection(
          label: label,
          icon: GlassIcons.resize,
          color: const Color(0xFFFF9F0A),
          build: (context, r) => cards(r, viewer, scene),
        ),
      );

  static Future<void> _commit(ViewerSettings v, String what) async {
    await v.save();
  }

  /// The section's cards on the Settings rows.
  static List<Widget> cards(SettingsRows r, ViewerSettings v, SceneGeometry? Function() scene) {
    final p = v.profile;
    void set(String key, double value) {
      final q = v.profile.withValue(key, value);
      if (q != null) v.update(q);
    }

    Widget slider(String label, double value, double min, double max, double step, void Function(double) apply, String what, {String? detail}) => _FitSlider(
          label: label,
          detail: detail,
          value: value,
          min: min,
          max: max,
          step: step,
          onChanged: apply,
          onCommit: () => _commit(v, what),
        );

    final preset = ViewerProfile.preset(p.name);
    final size = 100 * math.tan(preset.fovHalfDeg * math.pi / 180) / math.tan(p.fovHalfDeg * math.pi / 180);
    final fov = 2 * p.fovHalfDeg;
    final (fr, to) = ViewerProfile.ranges['fovHalfDeg']!;
    return [
      r.card([
        // Size: a smaller field of view draws everything larger, so the
        // slider runs over the negative angle (right is larger).
        slider(
          'Size ${size.toStringAsFixed(0)}% (field of view ${fov.toStringAsFixed(1)}°)',
          -fov,
          -2 * to,
          -2 * fr,
          1,
          (x) => set('fovHalfDeg', -x / 2),
          'size',
          detail: '1. Hold a hand out; match its image to the real hand',
        ),
        slider(
          'Lens spacing ${(p.interLensM * 1000).toStringAsFixed(1)} mm',
          p.interLensM * 1000,
          55,
          65,
          0.5,
          (x) => set('interLensM', x / 1000),
          'lens spacing',
          detail: '2. Look at a far corner; move until the image is one and restful',
        ),
      ]),
      r.card([
        r.button('Viewer', p.name.replaceFirst('VR Shinecon ', ''), () {
          final i = ViewerProfile.presets.indexWhere((e) => e.name == p.name);
          final next = ViewerProfile.presets[(i + 1) % ViewerProfile.presets.length];
          v.update(next.copyWith(visibleWidthM: p.visibleWidthM));
          _commit(v, 'viewer ${next.name}');
        }, detail: 'Retail figures to start from; the measured width is kept'),
        slider('Visible width ${(p.visibleWidthM * 1000).toStringAsFixed(1)} mm', p.visibleWidthM * 1000, 80, 160, 0.5,
            (x) => set('visibleWidthM', x / 1000), 'visible width'),
        slider('Screen to lens ${(p.screenToLensM * 1000).toStringAsFixed(1)} mm', p.screenToLensM * 1000, 25, 60, 0.5,
            (x) => set('screenToLensM', x / 1000), 'screen to lens'),
        slider('Lens curve k1 ${p.k1.toStringAsFixed(3)}', p.k1, 0, 0.6, 0.01, (x) => set('k1', x), 'k1',
            detail: 'Raise if straight lines bow out at the edges'),
        slider('Lens curve k2 ${p.k2.toStringAsFixed(3)}', p.k2, 0, 0.4, 0.01, (x) => set('k2', x), 'k2'),
        r.toggle('Lens correction', v.lensCorrection, (x) {
          v.lensCorrection = x;
          v.changed();
          _commit(v, 'lens correction ${x ? 'on' : 'off'}');
        }, detail: 'The barrel pre-distortion pass', save: false),
        slider('Controls ${(ShellScale.uiOf(v) * 44).toStringAsFixed(2)}° per button', ShellScale.uiOf(v), 0.02, 0.08, 0.002, (x) {
          v.uiDegPerPt = x;
          v.changed();
        }, 'controls size'),
      ]),
      r.card([
        r.info('Now', detail: _numbers(scene())),
        r.button('The viewer\'s own figures', 'Reset', () {
          final visible = v.profile.visibleWidthM;
          v.reset();
          v.update(v.profile.copyWith(visibleWidthM: visible));
          _commit(v, 'reset');
        }),
      ]),
    ];
  }

  static String _numbers(SceneGeometry? s) {
    if (s == null || !s.stereo) return 'Stereo is off: the phone view has no lens';
    final mm = s.screen.logicalPxPerM / 1000;
    final w = s.eyeSize.width;
    final l = s.band(true), r = s.band(false);
    return 'Eyes ${(l.left / mm).toStringAsFixed(1)} to ${(l.right / mm).toStringAsFixed(1)} and '
        '${((r.left + w) / mm).toStringAsFixed(1)} to ${((r.right + w) / mm).toStringAsFixed(1)} mm, lenses at '
        '${(s.left.axis.dx / mm).toStringAsFixed(1)} and ${((s.right.axis.dx + w) / mm).toStringAsFixed(1)} mm; '
        'camera ${s.cameraHfovDeg.toStringAsFixed(1)}° over ${s.cameraHfovDeg.toStringAsFixed(1)}°; lens pass ${s.lensCorrection ? 'on' : 'off'}';
  }
}

/// A Settings slider row with a step button either side, for the last fine
/// touch with a pinch. Live while dragged; saved and logged on release.
class _FitSlider extends StatefulWidget {
  const _FitSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.onChanged,
    required this.onCommit,
    this.detail,
  });

  final String label;
  final String? detail;
  final double value, min, max, step;
  final ValueChanged<double> onChanged;
  final VoidCallback onCommit;

  @override
  State<_FitSlider> createState() => _FitSliderState();
}

class _FitSliderState extends State<_FitSlider> {
  void _to(double x) {
    widget.onChanged(x.clamp(widget.min, widget.max).toDouble());
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final p = theme.palette;
    final w = widget;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(w.label, style: theme.typography.body, maxLines: 2, overflow: TextOverflow.ellipsis),
          ?(w.detail == null
              ? null
              : Text(w.detail!, style: theme.typography.footnote.copyWith(color: p.textSecondary), maxLines: 2, overflow: TextOverflow.ellipsis)),
          Row(
            children: [
              GlassButton(label: '−', onPressed: () {
                _to(w.value - w.step);
                w.onCommit();
              }),
              Expanded(
                child: SliderTheme(
                  data: SliderThemeData(activeTrackColor: p.text, inactiveTrackColor: p.thin, thumbColor: p.text, overlayColor: p.thin, trackHeight: 4),
                  child: Slider(
                    value: w.value.clamp(w.min, w.max).toDouble(),
                    min: w.min,
                    max: w.max,
                    onChanged: _to,
                    onChangeEnd: (_) => w.onCommit(),
                  ),
                ),
              ),
              GlassButton(label: '+', onPressed: () {
                _to(w.value + w.step);
                w.onCommit();
              }),
            ],
          ),
        ],
      ),
    );
  }
}
