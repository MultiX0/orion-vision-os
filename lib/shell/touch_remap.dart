import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// The phone-touch fallback. A touch on the right half of the screen is
/// replayed on the left eye at the same place, so the wearer can operate the
/// app with the phone out of the headset with either half. Touches on the
/// left half reach the left eye directly. Synthesised events (device ids
/// from 9000) pass through untouched.
class TouchRemap extends StatefulWidget {
  const TouchRemap({super.key, required this.eyeWidth, required this.child});
  final double eyeWidth;
  final Widget child;

  @override
  State<TouchRemap> createState() => _TouchRemapState();
}

class _TouchRemapState extends State<TouchRemap> {
  final Map<int, int> _pointerMap = {};
  int _next = 500000;

  bool _ours(PointerEvent e) => e.device >= 9000;

  void _replay(PointerEvent e) {
    if (_ours(e) || e.kind != PointerDeviceKind.touch) return;
    if (e.position.dx < widget.eyeWidth) return;
    final pos = Offset(e.position.dx - widget.eyeWidth, e.position.dy);
    final device = 9100 + e.device;
    PointerEvent out;
    switch (e) {
      case PointerDownEvent():
        _pointerMap[e.pointer] = _next++;
        out = PointerDownEvent(timeStamp: e.timeStamp, pointer: _pointerMap[e.pointer]!, kind: e.kind, device: device, position: pos);
      case PointerMoveEvent():
        final id = _pointerMap[e.pointer];
        if (id == null) return;
        out = PointerMoveEvent(timeStamp: e.timeStamp, pointer: id, kind: e.kind, device: device, position: pos, delta: e.delta);
      case PointerUpEvent():
        final id = _pointerMap.remove(e.pointer);
        if (id == null) return;
        out = PointerUpEvent(timeStamp: e.timeStamp, pointer: id, kind: e.kind, device: device, position: pos);
      case PointerCancelEvent():
        final id = _pointerMap.remove(e.pointer);
        if (id == null) return;
        out = PointerCancelEvent(timeStamp: e.timeStamp, pointer: id, kind: e.kind, device: device, position: pos);
      default:
        return;
    }
    GestureBinding.instance.handlePointerEvent(out);
  }

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _replay,
        onPointerMove: _replay,
        onPointerUp: _replay,
        onPointerCancel: _replay,
        child: widget.child,
      );
}
