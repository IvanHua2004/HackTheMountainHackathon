import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../models/frequency_band.dart';
import '../services/fft_processor.dart';
import '../widgets/band_card.dart';
import '../widgets/spectrum_painter.dart';

// Web only: dart:html for browser download
import 'dart:html' as html;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String? _filePath;
  Uint8List? _fileBytes;
  String? _fileName;
  int? _fileSize;

  bool _processing = false;
  double _progress = 0.0;
  String _progressLabel = '';

  Float64List? _spectrumMags;

  final Set<String> _selectedBands = {'sub', 'bass', 'mids', 'highs', 'air'};

  List<MapEntry<FrequencyBand, String>> _results = [];
  List<MapEntry<FrequencyBand, Uint8List>>? _resultsWeb;
  
  // For merging selected bands
  final Set<String> _selectedBandsToMerge = {};
  String? _mergedFilePath;
  Uint8List? _mergedFileBytes;
  bool _merging = false;

  String? _error;

  String _formatSize(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.audio,
      allowMultiple: false,
      withData: true,
    );
    if (result == null || result.files.isEmpty) return;

    final file = result.files.first;
    final fileName = file.name;
    final fileSize = file.size;
    final bytes = file.bytes;
    String? filePath;

    if (!kIsWeb) {
      filePath = file.path;
    }

    if (kIsWeb && bytes == null) {
      setState(() {
        _error =
            'Unable to read audio data in web mode. Please use a supported platform.';
      });
      return;
    }

    setState(() {
      _filePath = filePath;
      _fileBytes = bytes;
      _fileName = fileName;
      _fileSize = fileSize;
      _results = [];
      _error = null;
      _spectrumMags = null;
    });

    if (filePath != null) {
      await _computeSpectrum(filePath);
    } else if (bytes != null) {
      await _computeSpectrumFromBytes(bytes);
    }
  }

  Future<void> _computeSpectrum(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      await _computeSpectrumFromBytes(bytes);
    } catch (e) {
      // Spectrum is optional — just skip on error
    }
  }

  Future<void> _computeSpectrumFromBytes(Uint8List bytes) async {
    try {
      final data = ByteData.sublistView(bytes);

      // Parse WAV
      if (bytes.length < 44) return;
      final tag = String.fromCharCodes(bytes.sublist(0, 4));
      if (tag != 'RIFF') {
        setState(() => _error =
            'Please use a WAV file (or convert your MP3 to WAV first — see instructions below).');
        return;
      }

      final sampleRate = data.getUint32(24, Endian.little);
      final numChannels = data.getUint16(22, Endian.little);
      final bitsPerSample = data.getUint16(34, Endian.little);

      int dataOffset = 12;
      while (dataOffset + 8 < bytes.length) {
        final chunkTag =
            String.fromCharCodes(bytes.sublist(dataOffset, dataOffset + 4));
        final chunkSize = data.getUint32(dataOffset + 4, Endian.little);
        if (chunkTag == 'data') {
          dataOffset += 8;
          break;
        }
        dataOffset += 8 + chunkSize;
      }

      final numSamples =
          (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));
      final sampleCount = min(4096, numSamples);
      final startSample = (numSamples - sampleCount) ~/ 2;

      final samples = Float64List(sampleCount);
      for (int i = 0; i < sampleCount; i++) {
        final idx = startSample + i;
        final bytePos = dataOffset + idx * numChannels * (bitsPerSample ~/ 8);
        double s;
        if (bitsPerSample == 16) {
          s = data.getInt16(bytePos, Endian.little) / 32768.0;
        } else {
          s = (data.getUint8(bytePos) - 128) / 128.0;
        }
        samples[i] = s;
      }

      // FFT for spectrum display
      final n = 4096;
      final re = Float64List(n);
      for (int i = 0; i < n; i++) {
        final window = 0.5 * (1 - cos(2 * pi * i / (n - 1)));
        re[i] = (i < samples.length ? samples[i] : 0.0) * window;
      }
      FftProcessor.filterBand(samples, sampleRate, 20, 20000);

      // Compute magnitudes directly (simple DFT for spectrum display)
      final mags = Float64List(n ~/ 2);
      for (int k = 0; k < n ~/ 2; k++) {
        double r = 0, imag = 0;
        for (int i = 0; i < min(512, n); i++) {
          final angle = 2 * pi * k * i / n;
          r += re[i] * cos(angle);
          imag -= re[i] * sin(angle);
        }
        mags[k] = sqrt(r * r + imag * imag) / n;
      }

      setState(() {
        _spectrumMags = mags;
        // Store sampleRate for painter — we use a workaround via a field
        _sampleRate = sampleRate;
      });
    } catch (e) {
      // Spectrum is optional — just skip on error
    }
  }

  int _sampleRate = 44100;

  Future<void> _process() async {
    if (_filePath == null && _fileBytes == null) {
      setState(() {
        _processing = false;
        _error = 'No valid audio file selected.';
      });
      return;
    }
    final selected =
        kBands.where((b) => _selectedBands.contains(b.id)).toList();
    if (selected.isEmpty) {
      setState(() => _error = 'Select at least one frequency band.');
      return;
    }

    setState(() {
      _processing = true;
      _progress = 0;
      _progressLabel = 'Starting…';
      _results = [];
      _resultsWeb = null;
      _error = null;
    });

    try {
      if (kIsWeb && _fileBytes != null) {
        // Web path: use bytes
        final outputBytes = await FftProcessor.separateBandsFromBytes(
          audioBytes: _fileBytes!,
          bands: selected,
          onProgress: (label, progress) {
            setState(() {
              _progressLabel = label;
              _progress = progress;
            });
          },
        );

        final results = <MapEntry<FrequencyBand, Uint8List>>[];
        for (int i = 0; i < selected.length; i++) {
          results.add(MapEntry(selected[i], outputBytes[i]));
        }

        setState(() {
          _resultsWeb = results;
          _processing = false;
          _progress = 1.0;
        });
      } else if (_filePath != null) {
        // Native path: use file
        final outputPaths = await FftProcessor.separateBands(
          inputPath: _filePath!,
          bands: selected,
          onProgress: (label, progress) {
            setState(() {
              _progressLabel = label;
              _progress = progress;
            });
          },
        );

        final results = <MapEntry<FrequencyBand, String>>[];
        for (int i = 0; i < selected.length; i++) {
          results.add(MapEntry(selected[i], outputPaths[i]));
        }

        setState(() {
          _results = results;
          _processing = false;
          _progress = 1.0;
        });
      }
    } catch (e) {
      setState(() {
        _processing = false;
        _error = 'Processing failed: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0A0A0F),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildHeader(),
              const SizedBox(height: 28),
              _buildDropZone(),
              if (_error != null) ...[
                const SizedBox(height: 12),
                _buildError(),
              ],
              if (_filePath != null) ...[
                const SizedBox(height: 16),
                _buildFileInfo(),
              ],
              if (_spectrumMags != null) ...[
                const SizedBox(height: 16),
                _buildSpectrum(),
              ],
              const SizedBox(height: 24),
              _buildBandSection(),
              const SizedBox(height: 20),
              _buildActions(),
              if (_processing) ...[
                const SizedBox(height: 16),
                _buildProgress(),
              ],
              if (_results.isNotEmpty || _resultsWeb != null) ...[
                const SizedBox(height: 24),
                _buildResults(),
              ],
              if (_selectedBandsToMerge.isNotEmpty && (_results.isNotEmpty || _resultsWeb != null)) ...[
                const SizedBox(height: 24),
                _buildMergeSection(),
              ],
              const SizedBox(height: 32),
              _buildFooter(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return Row(
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            border: Border.all(color: const Color(0xFF7C6CFC), width: 1.5),
            borderRadius: BorderRadius.circular(8),
          ),
          child: const Center(
            child: Text(
              'FFT',
              style: TextStyle(
                color: Color(0xFF7C6CFC),
                fontSize: 11,
                fontFamily: 'monospace',
                fontWeight: FontWeight.bold,
                letterSpacing: -0.5,
              ),
            ),
          ),
        ),
        const SizedBox(width: 14),
        const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Audio Separator',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.bold,
                fontFamily: 'monospace',
                color: Colors.white,
                letterSpacing: -0.5,
              ),
            ),
            Text(
              'Decompose audio into frequency bands',
              style: TextStyle(fontSize: 12, color: Color(0xFF6A6A8A)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildDropZone() {
    return GestureDetector(
      onTap: _pickFile,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 44, horizontal: 20),
        decoration: BoxDecoration(
          color: const Color(0xFF12121A),
          border: Border.all(
            color: const Color(0xFF2A2A3A),
            width: 1.5,
            // dashed not supported natively — using solid
          ),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          children: [
            Container(
              width: 54,
              height: 54,
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A26),
                border: Border.all(color: const Color(0xFF2A2A3A)),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.music_note,
                  size: 26, color: Color(0xFF6A6A8A)),
            ),
            const SizedBox(height: 16),
            const Text(
              'Tap to select audio file',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w500,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              'WAV supported · MP3/OGG after conversion',
              style: TextStyle(fontSize: 12, color: Color(0xFF6A6A8A)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildError() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFC6C8F).withAlpha(20),
        border: Border.all(color: const Color(0xFFFC6C8F).withAlpha(76)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        _error!,
        style: const TextStyle(color: Color(0xFFFC6C8F), fontSize: 13),
      ),
    );
  }

  Widget _buildFileInfo() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF12121A),
        border: Border.all(color: const Color(0xFF2A2A3A)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          const Icon(Icons.headphones, size: 24, color: Color(0xFF7C6CFC)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _fileName ?? '',
                  style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: Colors.white),
                  overflow: TextOverflow.ellipsis,
                ),
                if (_fileSize != null)
                  Text(
                    _formatSize(_fileSize!),
                    style:
                        const TextStyle(fontSize: 12, color: Color(0xFF6A6A8A)),
                  ),
              ],
            ),
          ),
          TextButton(
            onPressed: () => setState(() {
              _filePath = null;
              _fileName = null;
              _fileSize = null;
              _spectrumMags = null;
              _results = [];
            }),
            style: TextButton.styleFrom(
              foregroundColor: const Color(0xFF6A6A8A),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              side: const BorderSide(color: Color(0xFF2A2A3A)),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
            ),
            child: const Text('Remove', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _buildSpectrum() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Container(
            height: 90,
            color: const Color(0xFF12121A),
            child: CustomPaint(
              size: const Size(double.infinity, 90),
              painter: SpectrumPainter(
                magnitudes: _spectrumMags,
                sampleRate: _sampleRate,
              ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        const Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('20 Hz',
                style: TextStyle(
                    fontSize: 10,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace')),
            Text('100 Hz',
                style: TextStyle(
                    fontSize: 10,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace')),
            Text('1 kHz',
                style: TextStyle(
                    fontSize: 10,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace')),
            Text('4 kHz',
                style: TextStyle(
                    fontSize: 10,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace')),
            Text('20 kHz',
                style: TextStyle(
                    fontSize: 10,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace')),
          ],
        ),
      ],
    );
  }

  Widget _buildBandSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'SELECT BANDS TO EXTRACT',
          style: TextStyle(
            fontSize: 11,
            letterSpacing: 1.0,
            color: Color(0xFF6A6A8A),
            fontFamily: 'monospace',
          ),
        ),
        const SizedBox(height: 12),
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          crossAxisSpacing: 10,
          mainAxisSpacing: 10,
          childAspectRatio: 1.45,
          children: kBands
              .map((band) => BandCard(
                    band: band,
                    selected: _selectedBands.contains(band.id),
                    onTap: () => setState(() {
                      if (_selectedBands.contains(band.id)) {
                        _selectedBands.remove(band.id);
                      } else {
                        _selectedBands.add(band.id);
                      }
                    }),
                  ))
              .toList(),
        ),
      ],
    );
  }

  Widget _buildActions() {
    final canProcess =
        (_filePath != null || _fileBytes != null) && !_processing;
    return Row(
      children: [
        Expanded(
          child: ElevatedButton.icon(
            onPressed: canProcess ? _process : null,
            icon: const Icon(Icons.bolt, size: 18),
            label: const Text(
              'Separate Frequencies',
              style: TextStyle(
                  fontFamily: 'monospace', fontWeight: FontWeight.bold),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF7C6CFC),
              foregroundColor: Colors.white,
              disabledBackgroundColor: const Color(0xFF7C6CFC).withAlpha(76),
              padding: const EdgeInsets.symmetric(vertical: 14),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildProgress() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              _progressLabel,
              style: const TextStyle(
                fontSize: 12,
                color: Color(0xFF6A6A8A),
                fontFamily: 'monospace',
              ),
            ),
            Text(
              '${(_progress * 100).round()}%',
              style: const TextStyle(
                fontSize: 12,
                color: Color(0xFF6A6A8A),
                fontFamily: 'monospace',
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(99),
          child: LinearProgressIndicator(
            value: _progress,
            backgroundColor: const Color(0xFF1A1A26),
            valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF7C6CFC)),
            minHeight: 6,
          ),
        ),
      ],
    );
  }

  Widget _buildResults() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'SELECT & DOWNLOAD BANDS',
          style: TextStyle(
            fontSize: 11,
            letterSpacing: 1.0,
            color: Color(0xFF6A6A8A),
            fontFamily: 'monospace',
          ),
        ),
        const SizedBox(height: 12),
        if (_resultsWeb != null)
          ..._resultsWeb!
              .map((entry) => _buildWebResultTile(entry.key, entry.value))
        else
          ..._results.map((entry) => _buildNativeResultTile(entry.key, entry.value)),
      ],
    );
  }

  Widget _buildNativeResultTile(FrequencyBand band, String filePath) {
    final isSelected = _selectedBandsToMerge.contains(band.id);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: isSelected ? const Color(0xFF1A1A26) : const Color(0xFF12121A),
        border: Border.all(
          color: isSelected ? const Color(0xFF7C6CFC) : const Color(0xFF2A2A3A),
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          // Checkbox
          GestureDetector(
            onTap: () => setState(() {
              if (isSelected) {
                _selectedBandsToMerge.remove(band.id);
              } else {
                _selectedBandsToMerge.add(band.id);
              }
            }),
            child: Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: isSelected ? const Color(0xFF7C6CFC) : Colors.transparent,
                border: Border.all(
                  color: isSelected
                      ? const Color(0xFF7C6CFC)
                      : const Color(0xFF2A2A3A),
                ),
                borderRadius: BorderRadius.circular(4),
              ),
              child: isSelected
                  ? const Icon(Icons.check, size: 14, color: Colors.black87)
                  : null,
            ),
          ),
          const SizedBox(width: 12),
          // Color dot
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: band.color,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 12),
          // Info
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  band.name,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: Colors.white,
                  ),
                ),
                Text(
                  band.range,
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
          // Download button
          GestureDetector(
            onTap: () => _downloadNativeAudio(filePath, band),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF2A2A3A)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: const [
                  Icon(Icons.download, size: 14, color: Color(0xFFE8E8F0)),
                  SizedBox(width: 5),
                  Text(
                    'Download',
                    style: TextStyle(
                      fontSize: 12,
                      color: Color(0xFFE8E8F0),
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWebResultTile(FrequencyBand band, Uint8List wavBytes) {
    final isSelected = _selectedBandsToMerge.contains(band.id);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: isSelected ? const Color(0xFF1A1A26) : const Color(0xFF12121A),
        border: Border.all(
          color: isSelected ? const Color(0xFF7C6CFC) : const Color(0xFF2A2A3A),
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          // Checkbox
          GestureDetector(
            onTap: () => setState(() {
              if (isSelected) {
                _selectedBandsToMerge.remove(band.id);
              } else {
                _selectedBandsToMerge.add(band.id);
              }
            }),
            child: Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: isSelected ? const Color(0xFF7C6CFC) : Colors.transparent,
                border: Border.all(
                  color: isSelected
                      ? const Color(0xFF7C6CFC)
                      : const Color(0xFF2A2A3A),
                ),
                borderRadius: BorderRadius.circular(4),
              ),
              child: isSelected
                  ? const Icon(Icons.check, size: 14, color: Colors.black87)
                  : null,
            ),
          ),
          const SizedBox(width: 12),
          // Color dot
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: band.color,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 12),
          // Info
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  band.name,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: Colors.white,
                  ),
                ),
                Text(
                  band.range,
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
          // Download button
          GestureDetector(
            onTap: () => _downloadWebAudio(band, wavBytes),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF2A2A3A)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: const [
                  Icon(Icons.download, size: 14, color: Color(0xFFE8E8F0)),
                  SizedBox(width: 5),
                  Text(
                    'Download',
                    style: TextStyle(
                      fontSize: 12,
                      color: Color(0xFFE8E8F0),
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _downloadWebAudio(FrequencyBand band, Uint8List wavBytes) {
    if (!kIsWeb) return;

    try {
      // Create Blob from bytes
      final blob = html.Blob([wavBytes], 'audio/wav');
      // Create download URL
      final url = html.Url.createObjectUrlFromBlob(blob);
      // Create anchor element and trigger download
      html.AnchorElement(href: url)
        ..setAttribute('download', 'band_${band.id}.wav')
        ..click();
      // Clean up
      html.Url.revokeObjectUrl(url);

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Downloaded: band_${band.id}.wav'),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Download error: $e'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  void _downloadNativeAudio(String filePath, FrequencyBand band) {
    if (kIsWeb) return;
    try {
      if (Platform.isWindows || Platform.isMacOS) {
        // On desktop, just show file path in snackbar
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Audio saved at: $filePath'),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error: $e'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _mergeBands() async {
    if (_selectedBandsToMerge.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Select at least one band to merge'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }

    setState(() {
      _merging = true;
      _mergedFilePath = null;
      _mergedFileBytes = null;
    });

    try {
      if (kIsWeb && _resultsWeb != null) {
        // Web path: merge bytes
        final selectedResults = _resultsWeb!
            .where((entry) => _selectedBandsToMerge.contains(entry.key.id))
            .toList();

        final mergedBytes = await FftProcessor.mergeBandsFromBytes(
          bandAudioBytes: selectedResults.map((e) => e.value).toList(),
          onProgress: (progress) {
            setState(() {
              _progress = progress;
              _progressLabel = 'Merging bands…';
            });
          },
        );

        setState(() {
          _mergedFileBytes = mergedBytes;
          _merging = false;
        });
      } else if (_results.isNotEmpty) {
        // Native path: merge files
        final selectedResults = _results
            .where((entry) => _selectedBandsToMerge.contains(entry.key.id))
            .toList();

        final mergedPath = await FftProcessor.mergeBands(
          bandFilePaths: selectedResults.map((e) => e.value).toList(),
          onProgress: (progress) {
            setState(() {
              _progress = progress;
              _progressLabel = 'Merging bands…';
            });
          },
        );

        setState(() {
          _mergedFilePath = mergedPath;
          _merging = false;
        });
      }
    } catch (e) {
      setState(() {
        _merging = false;
        _error = 'Merge failed: $e';
      });
    }
  }

  Widget _buildMergeSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'MERGE SELECTED BANDS',
          style: TextStyle(
            fontSize: 11,
            letterSpacing: 1.0,
            color: Color(0xFF6A6A8A),
            fontFamily: 'monospace',
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '${_selectedBandsToMerge.length} band${_selectedBandsToMerge.length == 1 ? '' : 's'} selected',
          style: const TextStyle(
            fontSize: 12,
            color: Color(0xFF7C6CFC),
            fontFamily: 'monospace',
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                onPressed: _merging ? null : _mergeBands,
                icon: const Icon(Icons.merge, size: 18),
                label: const Text(
                  'Merge & Create Audio',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.bold,
                  ),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF3CF4B0),
                  foregroundColor: Colors.black87,
                  disabledBackgroundColor: const Color(0xFF3CF4B0).withAlpha(76),
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (_merging) ...[
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              value: _progress,
              backgroundColor: const Color(0xFF1A1A26),
              valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF3CF4B0)),
              minHeight: 6,
            ),
          ),
        ],
        if (_mergedFilePath != null || _mergedFileBytes != null) ...[
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF12121A),
              border: Border.all(color: const Color(0xFF3CF4B0)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                const Icon(Icons.check_circle, size: 24, color: Color(0xFF3CF4B0)),
                const SizedBox(width: 12),
                Expanded(
                  child: const Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Merged Audio',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: Colors.white,
                        ),
                      ),
                      Text(
                        'Your merged audio is ready',
                        style: TextStyle(
                          fontSize: 11,
                          color: Color(0xFF6A6A8A),
                          fontFamily: 'monospace',
                        ),
                      ),
                    ],
                  ),
                ),
                GestureDetector(
                  onTap: () {
                    if (_mergedFileBytes != null) {
                      _downloadMergedWeb();
                    } else if (_mergedFilePath != null) {
                      _downloadMergedNative();
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF3CF4B0),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: const [
                        Icon(Icons.download, size: 14, color: Colors.black87),
                        SizedBox(width: 5),
                        Text(
                          'Download',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.black87,
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  void _downloadMergedWeb() {
    if (_mergedFileBytes == null || !kIsWeb) return;

    try {
      final blob = html.Blob([_mergedFileBytes!], 'audio/wav');
      final url = html.Url.createObjectUrlFromBlob(blob);
      html.AnchorElement(href: url)
        ..setAttribute('download', 'merged_audio.wav')
        ..click();
      html.Url.revokeObjectUrl(url);

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Downloaded: merged_audio.wav'),
          duration: Duration(seconds: 2),
        ),
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Download error: $e'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  void _downloadMergedNative() {
    if (_mergedFilePath == null || kIsWeb) return;

    try {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Merged audio saved at: $_mergedFilePath'),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error: $e'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Widget _buildFooter() {
    return Container(
      padding: const EdgeInsets.only(top: 16),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xFF2A2A3A))),
      ),
      child: const Text(
        'All processing happens on-device. No audio is sent anywhere.\n'
        'FFT algorithm: overlap-add with Hann window (4096-point, 1024-hop).\n\n'
        'ℹ️  To use MP3 files: convert to WAV first using any audio app or audacity.com',
        style: TextStyle(
          fontSize: 11,
          color: Color(0xFF6A6A8A),
          height: 1.6,
        ),
      ),
    );
  }
}
