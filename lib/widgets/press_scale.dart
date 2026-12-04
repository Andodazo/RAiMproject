// lib/widgets/press_scale.dart
//
// 押している間だけ少し縮むボタンの包み（2026-12-04）。
//
// 以前は押しても色が変わるだけで、手応えが薄かった。
// 押した手応えを足して、安っぽく見えないようにする。
import 'package:flutter/material.dart';

class PressScale extends StatefulWidget {
  const PressScale({super.key, required this.child, this.scale = 0.94});

  final Widget child;

  /// 押している間の大きさ（1.0 が元の大きさ）
  final double scale;

  static const Duration duration = Duration(milliseconds: 90);

  @override
  State<PressScale> createState() => _PressScaleState();
}

class _PressScaleState extends State<PressScale> {
  bool _pressed = false;

  void _set(bool pressed) {
    if (_pressed == pressed || !mounted) return;
    setState(() => _pressed = pressed);
  }

  @override
  Widget build(BuildContext context) {
    // Listener は押した事実だけを見て、タップの判定は中のボタンに任せる
    return Listener(
      onPointerDown: (_) => _set(true),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: _pressed ? widget.scale : 1.0,
        duration: PressScale.duration,
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}
