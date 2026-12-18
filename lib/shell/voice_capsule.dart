import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:orion_glass/orion_glass.dart';

import '../app/voice_session.dart';

/// Orion's listening capsule, the visionOS Siri way: a horizontal glass
/// capsule that rises near the bottom of the view with the Orion mark at
/// its left, the state (Listening, Processing, the reply) in the middle and
/// a live bar meter at its right, driven by the real microphone while the
/// wearer speaks and by Orion's voice while Orion answers. It sinks and
/// fades out when the exchange ends. Drawn with the glass kit (the capsule
/// shape, the regular material, the kit's type and springs).
class VoiceCapsule extends StatefulWidget {
  const VoiceCapsule({super.key, required this.session, this.maxWidth = 380});

  final VoiceSession session;
  final double maxWidth;

  @override
  State<VoiceCapsule> createState() => _VoiceCapsuleState();
}

class _VoiceCapsuleState extends State<VoiceCapsule> with TickerProviderStateMixin {
  // Unbounded, driven by the kit's springs: 0 hidden, 1 shown.
  late final AnimationController _show = AnimationController.unbounded(vsync: this);
  late final Ticker _ticker;
  double _t = 0; // seconds, for the bars' motion
  double _smoothed = 0;
  final List<double> _bars = List<double>.filled(_kBars, 0);
  CapsuleMode _mode = CapsuleMode.hidden;

  static const int _kBars = 7;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_onSession);
    _ticker = createTicker(_tick);
    _onSession();
  }

  void _onSession() {
    final m = widget.session.mode;
    if (m == _mode && mounted) {
      setState(() {});
      return;
    }
    final wasHidden = _mode == CapsuleMode.hidden;
    _mode = m;
    if (!mounted) return;
    // The kit's motion tokens (not GlassTheme.of: this also runs from initState).
    const motion = GlassMotion();
    if (m == CapsuleMode.hidden) {
      GlassSpring.animateTo(_show, 0, motion.spring).whenComplete(() {
        if (_mode == CapsuleMode.hidden && _ticker.isActive) _ticker.stop();
      });
    } else {
      if (!_ticker.isActive) _ticker.start();
      if (wasHidden) GlassSpring.animateTo(_show, 1, motion.gentleSpring);
    }
    setState(() {});
  }

  void _tick(Duration elapsed) {
    _t = elapsed.inMicroseconds / 1e6;
    final target = widget.session.level.value;
    // Fast attack, slower release, like a VU meter.
    _smoothed += (target - _smoothed) * (target > _smoothed ? 0.55 : 0.18);
    for (var i = 0; i < _kBars; i++) {
      final centre = 1 - ((i - (_kBars - 1) / 2).abs() / ((_kBars + 1) / 2));
      double h;
      switch (_mode) {
        case CapsuleMode.listening:
        case CapsuleMode.speaking:
          final wobble = 0.55 + 0.45 * math.sin(_t * (7.0 + i * 1.3) + i * 1.7);
          h = 0.12 + _smoothed * (0.35 + 0.65 * centre) * wobble;
        case CapsuleMode.processing:
          // A soft wave travelling across low bars while Orion works.
          h = 0.14 + 0.16 * (0.5 + 0.5 * math.sin(_t * 5.0 - i * 0.9));
        case CapsuleMode.error:
        case CapsuleMode.done:
        case CapsuleMode.hidden:
          h = 0.1;
      }
      _bars[i] += (h - _bars[i]) * 0.35;
    }
    setState(() {});
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSession);
    _ticker.dispose();
    _show.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = GlassTheme.of(context);
    final p = theme.palette;
    final s = widget.session;
    return AnimatedBuilder(
      animation: _show,
      builder: (context, _) {
        final v = _show.value;
        if (v <= 0.002 && _mode == CapsuleMode.hidden) return const SizedBox.shrink();
        final o = v.clamp(0.0, 1.0);
        final error = _mode == CapsuleMode.error;
        final speaking = _mode == CapsuleMode.speaking || (_mode == CapsuleMode.done && s.title.length > 12);
        final titleStyle = (speaking ? theme.typography.callout : theme.typography.headline).copyWith(
          color: error ? const Color(0xFFFFB4A8) : p.text,
        );
        return Opacity(
          opacity: o,
          child: Transform.translate(
            offset: Offset(0, (1 - v) * 26),
            child: Transform.scale(
              scale: 0.94 + 0.06 * v,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: widget.maxWidth, minWidth: 200),
                child: GlassSurface(
                  shape: const GlassShape.capsule(),
                  elevation: 0.45,
                  repaintBoundary: false,
                  padding: const EdgeInsets.fromLTRB(12, 9, 16, 9),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      SizedBox(
                        width: 30,
                        height: 30,
                        child: CustomPaint(
                          painter: OrionMarkPainter(
                            glow: !error,
                            color: error ? p.textSecondary : p.text,
                            pulse: _mode == CapsuleMode.processing ? 0.5 + 0.5 * math.sin(_t * 4) : _smoothed,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              s.title,
                              maxLines: speaking ? 2 : 1,
                              overflow: TextOverflow.ellipsis,
                              style: titleStyle,
                            ),
                            if (s.subtitle.isNotEmpty)
                              Text(
                                s.subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.typography.footnote.copyWith(color: p.textSecondary),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 14),
                      SizedBox(
                        width: _kBars * 6.0 - 2,
                        height: 26,
                        child: CustomPaint(painter: _BarsPainter(_bars, error ? p.textTertiary : p.text)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _BarsPainter extends CustomPainter {
  _BarsPainter(this.bars, this.color);
  final List<double> bars;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = 4.0;
    final gap = (size.width - bars.length * w) / (bars.length - 1);
    final paint = Paint()..color = color;
    for (var i = 0; i < bars.length; i++) {
      final h = math.max(w, bars[i].clamp(0.0, 1.0) * size.height);
      final x = i * (w + gap);
      final r = RRect.fromRectAndRadius(Rect.fromLTWH(x, (size.height - h) / 2, w, h), const Radius.circular(2));
      canvas.drawRRect(r, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _BarsPainter old) => true;
}
