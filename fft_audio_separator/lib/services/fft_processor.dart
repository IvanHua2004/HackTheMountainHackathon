import 'dart:math';
import 'dart:typed_data';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../models/frequency_band.dart';

class FftProcessor {
  // In-place Cooley-Tukey FFT (radix-2, DIT)
  static void _fft(Float64List re, Float64List im) {
    final n = re.length;
    // Bit-reversal permutation
    int j = 0;
    for (int i = 1; i < n; i++) {
      int bit = n >> 1;
      for (; j & bit != 0; bit >>= 1) {
        j ^= bit;
      }
      j ^= bit;
      if (i < j) {
        double tmp = re[i];
        re[i] = re[j];
        re[j] = tmp;
        tmp = im[i];
        im[i] = im[j];
        im[j] = tmp;
      }
    }
    // Butterfly stages
    for (int len = 2; len <= n; len <<= 1) {
      final half = len >> 1;
      final angle = -2.0 * pi / len;
      final wRe = cos(angle), wIm = sin(angle);
      for (int i = 0; i < n; i += len) {
        double curRe = 1.0, curIm = 0.0;
        for (int k = 0; k < half; k++) {
          final uRe = re[i + k], uIm = im[i + k];
          final tRe = curRe * re[i + k + half] - curIm * im[i + k + half];
          final tIm = curRe * im[i + k + half] + curIm * re[i + k + half];
          re[i + k] = uRe + tRe;
          im[i + k] = uIm + tIm;
          re[i + k + half] = uRe - tRe;
          im[i + k + half] = uIm - tIm;
          final newRe = curRe * wRe - curIm * wIm;
          curIm = curRe * wIm + curIm * wRe;
          curRe = newRe;
        }
      }
    }
  }

  static void _ifft(Float64List re, Float64List im) {
    final n = re.length;
    for (int i = 0; i < n; i++) im[i] = -im[i];
    _fft(re, im);
    for (int i = 0; i < n; i++) {
      re[i] /= n;
      im[i] = -im[i] / n;
    }
  }

  // Hann window
  static Float64List _hannWindow(int size) {
    final w = Float64List(size);
    for (int i = 0; i < size; i++) {
      w[i] = 0.5 * (1.0 - cos(2.0 * pi * i / (size - 1)));
    }
    return w;
  }

  /// Overlap-add band-pass filter
  /// Returns filtered samples (same length as input)
  static Float64List filterBand(
    Float64List samples,
    int sampleRate,
    double loHz,
    double hiHz, {
    void Function(double)? onProgress,
  }) {
    const fftSize = 4096;
    const hopSize = 1024;

    final window = _hannWindow(fftSize);
    final out = Float64List(samples.length + fftSize);

    final binLo = (loHz * fftSize / sampleRate).floor().clamp(0, fftSize ~/ 2);
    final binHi = (hiHz * fftSize / sampleRate).ceil().clamp(0, fftSize ~/ 2);

    int frameCount = 0;
    final totalFrames = ((samples.length + fftSize) / hopSize).ceil();

    for (int offset = 0; offset < samples.length; offset += hopSize) {
      final re = Float64List(fftSize);
      final im = Float64List(fftSize);

      for (int i = 0; i < fftSize; i++) {
        final idx = offset + i;
        re[i] = (idx < samples.length ? samples[idx] : 0.0) * window[i];
      }

      _fft(re, im);

      // Band-pass: zero bins outside [binLo, binHi] and its mirror
      for (int k = 0; k < fftSize; k++) {
        final mirror = (fftSize - k) % fftSize;
        final inBand =
            (k >= binLo && k <= binHi) || (mirror >= binLo && mirror <= binHi);
        if (!inBand) {
          re[k] = 0;
          im[k] = 0;
        }
      }

      _ifft(re, im);

      for (int i = 0; i < fftSize; i++) {
        final idx = offset + i;
        if (idx < out.length) {
          out[idx] += re[i] * window[i];
        }
      }

      frameCount++;
      onProgress?.call(frameCount / totalFrames);
    }

    return Float64List.sublistView(out, 0, samples.length);
  }

  /// Encode interleaved PCM samples to WAV bytes
  static Uint8List encodeWav(
    List<Float64List> channels,
    int sampleRate,
  ) {
    final numChannels = channels.length;
    final numSamples = channels[0].length;
    const bitsPerSample = 16;
    final blockAlign = numChannels * (bitsPerSample ~/ 8);
    final byteRate = sampleRate * blockAlign;
    final dataSize = numSamples * blockAlign;
    final totalSize = 44 + dataSize;

    final bytes = ByteData(totalSize);
    int off = 0;

    void writeStr(String s) {
      for (final c in s.codeUnits) bytes.setUint8(off++, c);
    }

    void writeU32(int v) {
      bytes.setUint32(off, v, Endian.little);
      off += 4;
    }

    void writeU16(int v) {
      bytes.setUint16(off, v, Endian.little);
      off += 2;
    }

    void writeI16(int v) {
      bytes.setInt16(off, v, Endian.little);
      off += 2;
    }

    writeStr('RIFF');
    writeU32(36 + dataSize);
    writeStr('WAVE');
    writeStr('fmt ');
    writeU32(16); // chunk size
    writeU16(1); // PCM
    writeU16(numChannels);
    writeU32(sampleRate);
    writeU32(byteRate);
    writeU16(blockAlign);
    writeU16(bitsPerSample);
    writeStr('data');
    writeU32(dataSize);

    for (int i = 0; i < numSamples; i++) {
      for (int ch = 0; ch < numChannels; ch++) {
        final s = channels[ch][i].clamp(-1.0, 1.0);
        writeI16((s < 0 ? s * 0x8000 : s * 0x7FFF).round());
      }
    }

    return bytes.buffer.asUint8List();
  }

  /// Full pipeline: read WAV/PCM from file, filter each band, write output WAVs
  /// Returns list of output file paths
  static Future<List<String>> separateBands({
    required String inputPath,
    required List<FrequencyBand> bands,
    required void Function(String label, double progress) onProgress,
  }) async {
    onProgress('Reading audio…', 0.0);

    // Read raw WAV bytes and parse header
    final inputFile = File(inputPath);
    final bytes = await inputFile.readAsBytes();
    final data = ByteData.sublistView(bytes);

    // Parse WAV header
    // Offset 22: numChannels, 24: sampleRate, 34: bitsPerSample, 44+: data
    final numChannels = data.getUint16(22, Endian.little);
    final sampleRate = data.getUint32(24, Endian.little);
    final bitsPerSample = data.getUint16(34, Endian.little);

    // Find data chunk (skip non-standard headers)
    int dataOffset = 12;
    while (dataOffset + 8 < bytes.length) {
      final tag =
          String.fromCharCodes(bytes.sublist(dataOffset, dataOffset + 4));
      final chunkSize = data.getUint32(dataOffset + 4, Endian.little);
      if (tag == 'data') {
        dataOffset += 8;
        break;
      }
      dataOffset += 8 + chunkSize;
    }

    final numSamples =
        (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));

    // De-interleave samples into channels
    final channels = List.generate(numChannels, (_) => Float64List(numSamples));
    for (int i = 0; i < numSamples; i++) {
      for (int ch = 0; ch < numChannels; ch++) {
        final bytePos =
            dataOffset + (i * numChannels + ch) * (bitsPerSample ~/ 8);
        double sample;
        if (bitsPerSample == 16) {
          sample = data.getInt16(bytePos, Endian.little) / 32768.0;
        } else if (bitsPerSample == 24) {
          int raw = data.getUint8(bytePos) |
              (data.getUint8(bytePos + 1) << 8) |
              (data.getUint8(bytePos + 2) << 16);
          if (raw >= 0x800000) raw -= 0x1000000;
          sample = raw / 8388608.0;
        } else {
          sample = (data.getUint8(bytePos) - 128) / 128.0;
        }
        channels[ch][i] = sample;
      }
    }

    final tempDir = await getTemporaryDirectory();
    final outputPaths = <String>[];

    for (int bi = 0; bi < bands.length; bi++) {
      final band = bands[bi];
      onProgress('Processing ${band.name}…', bi / bands.length);

      final filteredChannels = <Float64List>[];
      for (int ch = 0; ch < numChannels; ch++) {
        final filtered = filterBand(
          channels[ch],
          sampleRate,
          band.loHz,
          band.hiHz,
          onProgress: (p) {
            final overall =
                (bi + p / numChannels + ch / numChannels) / bands.length;
            onProgress('Processing ${band.name} (ch ${ch + 1})…', overall);
          },
        );
        filteredChannels.add(filtered);
      }

      final wavBytes = encodeWav(filteredChannels, sampleRate);
      final outPath = '${tempDir.path}/band_${band.id}.wav';
      await File(outPath).writeAsBytes(wavBytes);
      outputPaths.add(outPath);
    }

    onProgress('Done!', 1.0);
    return outputPaths;
  }

  /// Full pipeline: read WAV/PCM from bytes, filter each band, return output WAV bytes
  /// Returns list of WAV bytes for each band
  static Future<List<Uint8List>> separateBandsFromBytes({
    required Uint8List audioBytes,
    required List<FrequencyBand> bands,
    required void Function(String label, double progress) onProgress,
  }) async {
    onProgress('Reading audio…', 0.0);

    final bytes = audioBytes;
    final data = ByteData.sublistView(bytes);

    // Parse WAV header
    final numChannels = data.getUint16(22, Endian.little);
    final sampleRate = data.getUint32(24, Endian.little);
    final bitsPerSample = data.getUint16(34, Endian.little);

    // Find data chunk (skip non-standard headers)
    int dataOffset = 12;
    while (dataOffset + 8 < bytes.length) {
      final tag =
          String.fromCharCodes(bytes.sublist(dataOffset, dataOffset + 4));
      final chunkSize = data.getUint32(dataOffset + 4, Endian.little);
      if (tag == 'data') {
        dataOffset += 8;
        break;
      }
      dataOffset += 8 + chunkSize;
    }

    final numSamples =
        (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));

    // De-interleave samples into channels
    final channels = List.generate(numChannels, (_) => Float64List(numSamples));
    for (int i = 0; i < numSamples; i++) {
      for (int ch = 0; ch < numChannels; ch++) {
        final bytePos =
            dataOffset + (i * numChannels + ch) * (bitsPerSample ~/ 8);
        double sample;
        if (bitsPerSample == 16) {
          sample = data.getInt16(bytePos, Endian.little) / 32768.0;
        } else if (bitsPerSample == 24) {
          int raw = data.getUint8(bytePos) |
              (data.getUint8(bytePos + 1) << 8) |
              (data.getUint8(bytePos + 2) << 16);
          if (raw >= 0x800000) raw -= 0x1000000;
          sample = raw / 8388608.0;
        } else {
          sample = (data.getUint8(bytePos) - 128) / 128.0;
        }
        channels[ch][i] = sample;
      }
    }

    final outputBytes = <Uint8List>[];

    for (int bi = 0; bi < bands.length; bi++) {
      final band = bands[bi];
      onProgress('Processing ${band.name}…', bi / bands.length);

      final filteredChannels = <Float64List>[];
      for (int ch = 0; ch < numChannels; ch++) {
        final filtered = filterBand(
          channels[ch],
          sampleRate,
          band.loHz,
          band.hiHz,
          onProgress: (p) {
            final overall =
                (bi + p / numChannels + ch / numChannels) / bands.length;
            onProgress('Processing ${band.name} (ch ${ch + 1})…', overall);
          },
        );
        filteredChannels.add(filtered);
      }

      final wavBytes = encodeWav(filteredChannels, sampleRate);
      outputBytes.add(wavBytes);
    }

    onProgress('Done!', 1.0);
    return outputBytes;
  }

  // Compute N uniform bands from 0..Nyquist (sampleRate/2) using colors/descriptions from kBands
  static List<FrequencyBand> _uniformBands(int sampleRate, int nBands) {
    final nyq = sampleRate / 2.0;
    final step = nyq / nBands;
    final result = <FrequencyBand>[];
    for (int i = 0; i < nBands; i++) {
      final lo = (i * step).clamp(0.0, nyq);
      final hi = ((i + 1) * step).clamp(0.0, nyq);
      final base = kBands[i % kBands.length];
      result.add(FrequencyBand(
        id: 'b$i',
        name: base.name + ' ${i + 1}',
        range: '${lo.round()}–${hi.round()} Hz',
        loHz: lo,
        hiHz: hi,
        color: base.color,
        description: base.description,
        emoji: base.emoji,
      ));
    }
    return result;
  }

  /// Convenience: separate into N uniform bands computed from file bytes
  static Future<List<Uint8List>> separateBandsUniformlyFromBytes({
    required Uint8List audioBytes,
    int nBands = 5,
    required void Function(String label, double progress) onProgress,
  }) async {
    onProgress('Reading audio…', 0.0);
    final bytes = audioBytes;
    final data = ByteData.sublistView(bytes);

    // Parse sampleRate from header (assumes valid WAV)
    final sampleRate = data.getUint32(24, Endian.little);

    final bands = _uniformBands(sampleRate, nBands);
    return await separateBandsFromBytes(
      audioBytes: audioBytes,
      bands: bands,
      onProgress: onProgress,
    );
  }

  /// Convenience: separate into N uniform bands computed from input file
  static Future<List<String>> separateBandsUniformly({
    required String inputPath,
    int nBands = 5,
    required void Function(String label, double progress) onProgress,
  }) async {
    // Read header to get sampleRate
    final inputFile = File(inputPath);
    final bytes = await inputFile.readAsBytes();
    final data = ByteData.sublistView(bytes);
    final sampleRate = data.getUint32(24, Endian.little);

    final bands = _uniformBands(sampleRate, nBands);
    return await separateBands(
      inputPath: inputPath,
      bands: bands,
      onProgress: onProgress,
    );
  }

  /// Merge multiple band WAV files into a single WAV file
  static Future<String> mergeBands({
    required List<String> bandFilePaths,
    required void Function(double progress) onProgress,
  }) async {
    if (bandFilePaths.isEmpty) {
      throw ArgumentError('At least one band file is required');
    }

    // Read first file to get audio parameters
    final firstFile = File(bandFilePaths[0]);
    final firstBytes = await firstFile.readAsBytes();
    final firstData = ByteData.sublistView(firstBytes);

    final numChannels = firstData.getUint16(22, Endian.little);
    final sampleRate = firstData.getUint32(24, Endian.little);
    final bitsPerSample = firstData.getUint16(34, Endian.little);

    // Parse all files and extract samples
    final channels = List.generate(numChannels, (_) => <Float64List>[]);
    var maxSamples = 0;

    for (int fileIdx = 0; fileIdx < bandFilePaths.length; fileIdx++) {
      onProgress(fileIdx / bandFilePaths.length);

      final file = File(bandFilePaths[fileIdx]);
      final bytes = await file.readAsBytes();
      final data = ByteData.sublistView(bytes);

      // Find data chunk
      int dataOffset = 12;
      while (dataOffset + 8 < bytes.length) {
        final tag =
            String.fromCharCodes(bytes.sublist(dataOffset, dataOffset + 4));
        final chunkSize = data.getUint32(dataOffset + 4, Endian.little);
        if (tag == 'data') {
          dataOffset += 8;
          break;
        }
        dataOffset += 8 + chunkSize;
      }

      final numSamples =
          (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));
      maxSamples = max(maxSamples, numSamples);

      // Extract samples for each channel
      for (int ch = 0; ch < numChannels; ch++) {
        final channelSamples = Float64List(numSamples);
        for (int i = 0; i < numSamples; i++) {
          final bytePos =
              dataOffset + (i * numChannels + ch) * (bitsPerSample ~/ 8);
          double sample;
          if (bitsPerSample == 16) {
            sample = data.getInt16(bytePos, Endian.little) / 32768.0;
          } else if (bitsPerSample == 24) {
            int raw = data.getUint8(bytePos) |
                (data.getUint8(bytePos + 1) << 8) |
                (data.getUint8(bytePos + 2) << 16);
            if (raw >= 0x800000) raw -= 0x1000000;
            sample = raw / 8388608.0;
          } else {
            sample = (data.getUint8(bytePos) - 128) / 128.0;
          }
          channelSamples[i] = sample;
        }
        channels[ch].add(channelSamples);
      }
    }

    // Mix channels by summing samples
    final mergedChannels =
        List.generate(numChannels, (_) => Float64List(maxSamples));
    for (int ch = 0; ch < numChannels; ch++) {
      for (int i = 0; i < maxSamples; i++) {
        double sum = 0.0;
        for (final channelSamples in channels[ch]) {
          if (i < channelSamples.length) {
            sum += channelSamples[i];
          }
        }
        // Normalize by averaging to prevent clipping
        mergedChannels[ch][i] = sum / bandFilePaths.length;
      }
    }

    // Encode back to WAV
    final wavBytes = encodeWav(mergedChannels, sampleRate);

    // Save to temporary file
    final tempDir = await getTemporaryDirectory();
    final outPath = '${tempDir.path}/merged_audio.wav';
    await File(outPath).writeAsBytes(wavBytes);

    onProgress(1.0);
    return outPath;
  }

  /// Merge multiple band WAV bytes into a single WAV bytes
  static Future<Uint8List> mergeBandsFromBytes({
    required List<Uint8List> bandAudioBytes,
    required void Function(double progress) onProgress,
  }) async {
    if (bandAudioBytes.isEmpty) {
      throw ArgumentError('At least one band audio is required');
    }

    // Read first bytes to get audio parameters
    final firstData = ByteData.sublistView(bandAudioBytes[0]);

    final numChannels = firstData.getUint16(22, Endian.little);
    final sampleRate = firstData.getUint32(24, Endian.little);
    final bitsPerSample = firstData.getUint16(34, Endian.little);

    // Parse all bytes and extract samples
    final channels = List.generate(numChannels, (_) => <Float64List>[]);
    var maxSamples = 0;

    for (int fileIdx = 0; fileIdx < bandAudioBytes.length; fileIdx++) {
      onProgress(fileIdx / bandAudioBytes.length);

      final bytes = bandAudioBytes[fileIdx];
      final data = ByteData.sublistView(bytes);

      // Find data chunk
      int dataOffset = 12;
      while (dataOffset + 8 < bytes.length) {
        final tag =
            String.fromCharCodes(bytes.sublist(dataOffset, dataOffset + 4));
        final chunkSize = data.getUint32(dataOffset + 4, Endian.little);
        if (tag == 'data') {
          dataOffset += 8;
          break;
        }
        dataOffset += 8 + chunkSize;
      }

      final numSamples =
          (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));
      maxSamples = max(maxSamples, numSamples);

      // Extract samples for each channel
      for (int ch = 0; ch < numChannels; ch++) {
        final channelSamples = Float64List(numSamples);
        for (int i = 0; i < numSamples; i++) {
          final bytePos =
              dataOffset + (i * numChannels + ch) * (bitsPerSample ~/ 8);
          double sample;
          if (bitsPerSample == 16) {
            sample = data.getInt16(bytePos, Endian.little) / 32768.0;
          } else if (bitsPerSample == 24) {
            int raw = data.getUint8(bytePos) |
                (data.getUint8(bytePos + 1) << 8) |
                (data.getUint8(bytePos + 2) << 16);
            if (raw >= 0x800000) raw -= 0x1000000;
            sample = raw / 8388608.0;
          } else {
            sample = (data.getUint8(bytePos) - 128) / 128.0;
          }
          channelSamples[i] = sample;
        }
        channels[ch].add(channelSamples);
      }
    }

    // Mix channels by summing samples
    final mergedChannels =
        List.generate(numChannels, (_) => Float64List(maxSamples));
    for (int ch = 0; ch < numChannels; ch++) {
      for (int i = 0; i < maxSamples; i++) {
        double sum = 0.0;
        for (final channelSamples in channels[ch]) {
          if (i < channelSamples.length) {
            sum += channelSamples[i];
          }
        }
        // Normalize by averaging to prevent clipping
        mergedChannels[ch][i] = sum / bandAudioBytes.length;
      }
    }

    // Encode back to WAV and return bytes
    final wavBytes = encodeWav(mergedChannels, sampleRate);
    onProgress(1.0);
    return wavBytes;
  }

  /// Merge multiple WAV files (or bytes) with specified start offsets (in samples)
  /// Native path version
  static Future<String> mergeFilesWithOffsets({
    required List<String> filePaths,
    required List<int> offsetsInSamples,
    required void Function(double progress) onProgress,
  }) async {
    if (filePaths.isEmpty || offsetsInSamples.length != filePaths.length) {
      throw ArgumentError(
          'filePaths and offsets must be non-empty and same length');
    }

    // Read first file to get audio params
    final firstBytes = await File(filePaths[0]).readAsBytes();
    final firstData = ByteData.sublistView(firstBytes);
    final numChannels = firstData.getUint16(22, Endian.little);
    final sampleRate = firstData.getUint32(24, Endian.little);
    final bitsPerSample = firstData.getUint16(34, Endian.little);

    // Parse all files and extract samples
    final channels = List.generate(numChannels, (_) => <Float64List>[]);
    var maxSamples = 0;

    for (int fileIdx = 0; fileIdx < filePaths.length; fileIdx++) {
      onProgress(fileIdx / filePaths.length);

      final bytes = await File(filePaths[fileIdx]).readAsBytes();
      final data = ByteData.sublistView(bytes);

      int dataOffset = 12;
      while (dataOffset + 8 < bytes.length) {
        final tag =
            String.fromCharCodes(bytes.sublist(dataOffset, dataOffset + 4));
        final chunkSize = data.getUint32(dataOffset + 4, Endian.little);
        if (tag == 'data') {
          dataOffset += 8;
          break;
        }
        dataOffset += 8 + chunkSize;
      }

      final numSamples =
          (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));
      maxSamples = max(maxSamples, offsetsInSamples[fileIdx] + numSamples);

      for (int ch = 0; ch < numChannels; ch++) {
        final channelSamples = Float64List(numSamples);
        for (int i = 0; i < numSamples; i++) {
          final bytePos =
              dataOffset + (i * numChannels + ch) * (bitsPerSample ~/ 8);
          double sample;
          if (bitsPerSample == 16) {
            sample = data.getInt16(bytePos, Endian.little) / 32768.0;
          } else if (bitsPerSample == 24) {
            int raw = data.getUint8(bytePos) |
                (data.getUint8(bytePos + 1) << 8) |
                (data.getUint8(bytePos + 2) << 16);
            if (raw >= 0x800000) raw -= 0x1000000;
            sample = raw / 8388608.0;
          } else {
            sample = (data.getUint8(bytePos) - 128) / 128.0;
          }
          channelSamples[i] = sample;
        }
        channels[ch].add(channelSamples);
      }
    }

    final mergedChannels =
        List.generate(numChannels, (_) => Float64List(maxSamples));
    final overlapCounts = List.generate(maxSamples, (_) => 0);

    for (int fileIdx = 0; fileIdx < filePaths.length; fileIdx++) {
      final offset = offsetsInSamples[fileIdx];
      for (int ch = 0; ch < numChannels; ch++) {
        final samples = channels[ch][fileIdx];
        for (int i = 0; i < samples.length; i++) {
          final pos = offset + i;
          mergedChannels[ch][pos] += samples[i];
          if (ch == 0) overlapCounts[pos] += 1;
        }
      }
    }

    for (int ch = 0; ch < numChannels; ch++) {
      for (int i = 0; i < maxSamples; i++) {
        final div = overlapCounts[i] > 0 ? overlapCounts[i] : 1;
        mergedChannels[ch][i] = mergedChannels[ch][i] / div;
      }
    }

    final wavBytes = encodeWav(mergedChannels, sampleRate);
    final tempDir = await getTemporaryDirectory();
    final outPath = '${tempDir.path}/merged_with_offsets.wav';
    await File(outPath).writeAsBytes(wavBytes);

    onProgress(1.0);
    return outPath;
  }

  static Future<Uint8List> mergeBytesWithOffsets({
    required List<Uint8List> audioBytes,
    required List<int> offsetsInSamples,
    required void Function(double progress) onProgress,
  }) async {
    if (audioBytes.isEmpty || offsetsInSamples.length != audioBytes.length) {
      throw ArgumentError(
          'audioBytes and offsets must be non-empty and same length');
    }

    final firstData = ByteData.sublistView(audioBytes[0]);
    final numChannels = firstData.getUint16(22, Endian.little);
    final sampleRate = firstData.getUint32(24, Endian.little);
    final bitsPerSample = firstData.getUint16(34, Endian.little);

    final channels = List.generate(numChannels, (_) => <Float64List>[]);
    var maxSamples = 0;

    for (int fileIdx = 0; fileIdx < audioBytes.length; fileIdx++) {
      onProgress(fileIdx / audioBytes.length);

      final bytes = audioBytes[fileIdx];
      final data = ByteData.sublistView(bytes);

      int dataOffset = 12;
      while (dataOffset + 8 < bytes.length) {
        final tag =
            String.fromCharCodes(bytes.sublist(dataOffset, dataOffset + 4));
        final chunkSize = data.getUint32(dataOffset + 4, Endian.little);
        if (tag == 'data') {
          dataOffset += 8;
          break;
        }
        dataOffset += 8 + chunkSize;
      }

      final numSamples =
          (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));
      maxSamples = max(maxSamples, offsetsInSamples[fileIdx] + numSamples);

      for (int ch = 0; ch < numChannels; ch++) {
        final channelSamples = Float64List(numSamples);
        for (int i = 0; i < numSamples; i++) {
          final bytePos =
              dataOffset + (i * numChannels + ch) * (bitsPerSample ~/ 8);
          double sample;
          if (bitsPerSample == 16) {
            sample = data.getInt16(bytePos, Endian.little) / 32768.0;
          } else if (bitsPerSample == 24) {
            int raw = data.getUint8(bytePos) |
                (data.getUint8(bytePos + 1) << 8) |
                (data.getUint8(bytePos + 2) << 16);
            if (raw >= 0x800000) raw -= 0x1000000;
            sample = raw / 8388608.0;
          } else {
            sample = (data.getUint8(bytePos) - 128) / 128.0;
          }
          channelSamples[i] = sample;
        }
        channels[ch].add(channelSamples);
      }
    }

    final mergedChannels =
        List.generate(numChannels, (_) => Float64List(maxSamples));
    final overlapCounts = List.generate(maxSamples, (_) => 0);

    for (int fileIdx = 0; fileIdx < audioBytes.length; fileIdx++) {
      final offset = offsetsInSamples[fileIdx];
      for (int ch = 0; ch < numChannels; ch++) {
        final samples = channels[ch][fileIdx];
        for (int i = 0; i < samples.length; i++) {
          final pos = offset + i;
          mergedChannels[ch][pos] += samples[i];
          if (ch == 0) overlapCounts[pos] += 1;
        }
      }
    }

    for (int ch = 0; ch < numChannels; ch++) {
      for (int i = 0; i < maxSamples; i++) {
        final div = overlapCounts[i] > 0 ? overlapCounts[i] : 1;
        mergedChannels[ch][i] = mergedChannels[ch][i] / div;
      }
    }

    final wavBytes = encodeWav(mergedChannels, sampleRate);
    onProgress(1.0);
    return wavBytes;
  }
}
