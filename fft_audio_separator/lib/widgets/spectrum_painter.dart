import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../models/frequency_band.dart';

class SpectrumPainter extends CustomPainter {
  final Float64List? magnitudes;
  final int sampleRate;
  final List<FrequencyBand> bands;

  const SpectrumPainter(
      {this.magnitudes, required this.sampleRate, this.bands = kBands});

  @override
  void paint(Canvas canvas, Size size) {
    if (magnitudes == null || magnitudes!.isEmpty) {
      _drawEmpty(canvas, size);
      return;
    }
    _drawSpectrum(canvas, size, magnitudes!);
  }

  void _drawEmpty(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFF2A2A3A)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final path = Path();
    path.moveTo(0, size.height);
    for (int i = 0; i < 100; i++) {
      final x = size.width * i / 100;
      final y = size.height - 4.0;
      if (i == 0)
        path.moveTo(x, y);
      else
        path.lineTo(x, y);
    }
    canvas.drawPath(path, paint);
  }

  void _drawSpectrum(Canvas canvas, Size size, Float64List mags) {
    const logMin = 1.30103; // log10(20)
    const logMax = 4.30103; // log10(20000)
    const logRange = logMax - logMin;
    final freqPerBin = sampleRate / (mags.length * 2.0);
    const numBars = 220;

    final maxMag = mags
        .fold<double>(0.0, (prev, m) => max(prev, m))
        .clamp(1e-9, double.infinity);

    for (final band in bands) {
      final x0 = ((log(band.loHz) / ln10 - logMin) / logRange * size.width)
          .clamp(0.0, size.width);
      final x1 = ((log(band.hiHz) / ln10 - logMin) / logRange * size.width)
          .clamp(0.0, size.width);
      canvas.drawRect(
        Rect.fromLTWH(x0, 0, x1 - x0, size.height),
        Paint()..color = band.color.withValues(alpha: 0.08),
      );
    }

    // Draw frequency bars with normalized peak scaling
    for (int i = 0; i < numBars; i++) {
      final logF = logMin + (i / numBars) * logRange;
      final freq = pow(10.0, logF).toDouble();
      final bin = (freq / freqPerBin).round().clamp(0, mags.length - 1);
      final normalized = (mags[bin] / maxMag).clamp(0.0, 1.0);
      final scaled = pow(normalized, 0.55).toDouble();
      final barH = scaled * size.height * 0.95;
      final x = size.width * i / numBars;
      final barW = (size.width / numBars) + 0.5;

      Color color;
      if (freq < 80)
        color = const Color(0xFF3CF4B0);
      else if (freq < 300)
        color = const Color(0xFF7C6CFC);
      else if (freq < 4000)
        color = const Color(0xFFFC9C4C);
      else if (freq < 12000)
        color = const Color(0xFFFC6C8F);
      else
        color = const Color(0xFF6CB4FC);

      canvas.drawRect(
        Rect.fromLTWH(x, size.height - barH, barW, barH),
        Paint()..color = color.withValues(alpha: 0.9),
      );
    }
  }

  @override
  bool shouldRepaint(SpectrumPainter oldDelegate) =>
      oldDelegate.magnitudes != magnitudes;
}
