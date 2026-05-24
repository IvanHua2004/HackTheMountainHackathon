import 'dart:ui';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/material.dart';

class SpectrogramPainter extends CustomPainter {
  final List<Float64List>? frames; // frames x bins
  SpectrogramPainter({required this.frames});

  @override
  void paint(Canvas canvas, Size size) {
    final frames = this.frames;
    if (frames == null || frames.isEmpty) return;

    final paint = Paint()..style = PaintingStyle.fill;
    final nFrames = frames.length;
    final nBins = frames[0].length;

    final cellW = size.width / nFrames;
    final cellH = size.height / nBins;

    // find global max for scaling
    double maxVal = 1e-9;
    for (final f in frames) {
      for (int i = 0; i < f.length; i++) {
        if (f[i] > maxVal) maxVal = f[i];
      }
    }

    // Draw as time x frequency (time horizontal, freq vertical)
    for (int t = 0; t < nFrames; t++) {
      final f = frames[t];
      for (int b = 0; b < nBins; b++) {
        // map magnitude to color (log scale)
        final mag = f[b];
        final v = (mag <= 0) ? 0.0 : (20 * (math.log(mag) / math.ln10));
        // normalize using maxVal in linear domain
        final norm = mag / maxVal;
        // color mapping: low=transparent dark, high=accent
        final color = Color.lerp(const Color(0xFF0B1226),
            const Color(0xFF7C6CFC), norm.clamp(0.0, 1.0))!;
        paint.color = color;
        final rect = Rect.fromLTWH(
            t * cellW, size.height - (b + 1) * cellH, cellW + 0.5, cellH + 0.5);
        canvas.drawRect(rect, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant SpectrogramPainter oldDelegate) =>
      oldDelegate.frames != frames;
}
