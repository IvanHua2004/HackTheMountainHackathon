import 'package:flutter/material.dart';
import 'dart:math' as math;

class ProcessingOverlay extends StatefulWidget {
  final String label;
  const ProcessingOverlay({Key? key, required this.label}) : super(key: key);

  @override
  State<ProcessingOverlay> createState() => _ProcessingOverlayState();
}

class _ProcessingOverlayState extends State<ProcessingOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctl;

  @override
  void initState() {
    super.initState();
    _ctl =
        AnimationController(vsync: this, duration: const Duration(seconds: 2))
          ..repeat();
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.black.withOpacity(0.56),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 92,
              height: 92,
              child: AnimatedBuilder(
                animation: _ctl,
                builder: (context, child) {
                  return CustomPaint(
                    painter: _RingsPainter(rotation: _ctl.value),
                  );
                },
              ),
            ),
            const SizedBox(height: 14),
            Text(widget.label, style: const TextStyle(color: Colors.white)),
          ],
        ),
      ),
    );
  }
}

class _RingsPainter extends CustomPainter {
  final double rotation;
  _RingsPainter({required this.rotation});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final baseRadius = size.width * 0.18;
    final Paint paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;

    final colors = [
      const Color(0xFF7C6CFC),
      const Color(0xFF3CF4B0),
      const Color(0xFF6CD0FF),
    ];

    for (int i = 0; i < 3; i++) {
      final progress = (rotation + i * 0.18) % 1.0;
      final r = baseRadius + i * baseRadius * 1.4 + progress * baseRadius * 0.8;
      paint.color = colors[i].withOpacity(0.6 * (1 - progress));
      paint.strokeWidth = 3.0 + i.toDouble();
      canvas.drawCircle(center, r, paint);
    }

    // center pulse
    final pulse = 1.0 + 0.08 * math.sin(rotation * 2 * math.pi);
    final fill = Paint()..color = Colors.white.withOpacity(0.06);
    canvas.drawCircle(center, baseRadius * 0.9 * pulse, fill);
  }

  @override
  bool shouldRepaint(covariant _RingsPainter oldDelegate) {
    return oldDelegate.rotation != rotation;
  }
}

// math import above
