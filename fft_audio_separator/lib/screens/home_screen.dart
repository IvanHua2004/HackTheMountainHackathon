import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
// Use local stubs for FFmpeg during development/build so Android can compile
import 'package:fft_audio_separator/src/ffmpeg_stub.dart';
import 'package:fft_audio_separator/src/return_code_stub.dart';
import 'package:path_provider/path_provider.dart';
import '../models/frequency_band.dart';
import '../services/fft_processor.dart';
import '../widgets/band_card.dart';
import '../widgets/spectrum_painter.dart';
import '../widgets/processing_overlay.dart';
import 'package:just_audio/just_audio.dart';

// Web-only html API (conditional): real `dart:html` on web, stubs elsewhere
import 'package:fft_audio_separator/src/html_stub.dart' as html;

// Metadata holder for a saved song in the session
class SavedSong {
  final String id;
  final String name;
  final String? filePath;
  final Uint8List? bytes;
  final int sampleRate;
  final int numSamples;
  final int numChannels;
  final int bitsPerSample;
  double offsetSeconds;

  SavedSong({
    required this.id,
    required this.name,
    this.filePath,
    this.bytes,
    required this.sampleRate,
    required this.numSamples,
    required this.numChannels,
    required this.bitsPerSample,
    this.offsetSeconds = 0.0,
  });

  double get durationSeconds => numSamples / sampleRate;
}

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
  bool _loadingFile = false;
  double _progress = 0.0;
  String _progressLabel = '';

  Float64List? _spectrumMags;
  List<Float64List>? _spectrogramFrames;
  // Revert to using static kBands for selection/processing

  final Set<String> _selectedBands = {'sub', 'bass', 'mids', 'highs', 'air'};

  List<MapEntry<FrequencyBand, String>> _results = [];
  List<MapEntry<FrequencyBand, Uint8List>>? _resultsWeb;

  // For merging selected bands
  final Set<String> _selectedBandsToMerge = {};
  String? _mergedFilePath;
  Uint8List? _mergedFileBytes;
  bool _merging = false;

  // Session storage (in-memory for this session)
  final List<SavedSong> _savedSongs = [];
  final Map<String, bool> _songSelected = {};
  // Preview player for playing original / extracted tracks
  late final AudioPlayer _previewPlayer;
  bool _previewPlaying = false;
  String? _previewId;
  // Web audio element when playing bytes on web
  html.AudioElement? _webAudioElement;

  String? _error;

  // Format bytes into human-readable string
  String _formatSize(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  // Pick an audio file (web or native) and prepare bytes/path
  Future<void> _pickFile() async {
    final result = await FilePicker.pickFiles(
      type: kIsWeb ? FileType.custom : FileType.audio,
      allowedExtensions: kIsWeb ? ['wav'] : null,
      allowMultiple: false,
      withData: true,
    );
    if (result == null || result.files.isEmpty) return;

    final file = result.files.first;
    String fileName = file.name ?? 'unnamed.wav';
    final fileSize = file.size;
    Uint8List? bytes = file.bytes;
    String? filePath;

    if (!kIsWeb) {
      filePath = file.path;
    }

    setState(() {
      _loadingFile = true;
      _error = null;
    });

    final nameLower = fileName.toLowerCase();
    final ext = nameLower.contains('.') ? nameLower.split('.').last : '';
    if (ext != 'wav') {
      if (kIsWeb) {
        setState(() {
          _error =
              'Web cannot convert ${ext.toUpperCase()} automatically; please upload a WAV on web.';
        });
        return;
      } else {
        try {
          final tmp = await getTemporaryDirectory();
          final inPath = filePath ??
              '${tmp.path}/input_${DateTime.now().microsecondsSinceEpoch}.$ext';
          if (filePath == null && bytes != null) {
            await File(inPath).writeAsBytes(bytes);
          }

          final outPath =
              '${tmp.path}/converted_${DateTime.now().microsecondsSinceEpoch}.wav';
          // convert audio to 16-bit PCM WAV, 44.1kHz, stereo
          final cmd =
              '-y -i "$inPath" -vn -acodec pcm_s16le -ar 44100 -ac 2 "$outPath"';
          final session = await FFmpegKit.execute(cmd);
          final rc = await session.getReturnCode();
          if (ReturnCode.isSuccess(rc)) {
            filePath = outPath;
            // read bytes for web-like handling
            bytes = await File(outPath).readAsBytes();
            fileName = '${fileName.split('.').first}.wav';
          } else {
            setState(() {
              _error = 'Conversion failed for $fileName (ffmpeg)';
              _loadingFile = false;
            });
            return;
          }
        } catch (e) {
          setState(() {
            _error = 'Conversion error: $e';
            _loadingFile = false;
          });
          return;
        }
      }
    }
    if (kIsWeb && bytes == null) {
      setState(() {
        _error =
            'Unable to read audio data in web mode. Please use a supported platform.';
        _loadingFile = false;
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
    setState(() {
      _loadingFile = false;
    });
  }

  // Save current selected audio into the in-memory session list
  Future<void> _saveCurrentToSession() async {
    if (_filePath == null && _fileBytes == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No file selected to save')),
      );
      return;
    }

    try {
      Uint8List bytes;
      String name = _fileName ?? 'unnamed.wav';
      if (_fileBytes != null) {
        bytes = _fileBytes!;
      } else if (_filePath != null) {
        bytes = await File(_filePath!).readAsBytes();
      } else {
        throw Exception('No data');
      }

      final meta = _parseWavMetadata(bytes);

      final song = SavedSong(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        name: name,
        filePath: _filePath,
        bytes: bytes,
        sampleRate: meta['sampleRate'] as int,
        numSamples: meta['numSamples'] as int,
        numChannels: meta['numChannels'] as int,
        bitsPerSample: meta['bitsPerSample'] as int,
      );

      setState(() {
        _savedSongs.add(song);
        _songSelected[song.id] = false;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Saved to session: ${song.name}')),
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Save error: $e')),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _previewPlayer = AudioPlayer();
  }

  @override
  void dispose() {
    _previewPlayer.dispose();
    try {
      _webAudioElement?.pause();
      if (_webAudioElement?.src != null)
        html.Url.revokeObjectUrl(_webAudioElement!.src);
    } catch (_) {}
    super.dispose();
  }

  // Parse WAV metadata (channels, sampleRate, bitsPerSample, numSamples)
  Map<String, int> _parseWavMetadata(Uint8List bytes) {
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
    final numChannels = data.getUint16(22, Endian.little);
    final sampleRate = data.getUint32(24, Endian.little);
    final bitsPerSample = data.getUint16(34, Endian.little);
    final numSamples =
        (bytes.length - dataOffset) ~/ (numChannels * (bitsPerSample ~/ 8));
    return {
      'numChannels': numChannels,
      'sampleRate': sampleRate,
      'bitsPerSample': bitsPerSample,
      'numSamples': numSamples,
    };
  }

  // Compute a small spectrum from a WAV file path
  Future<void> _computeSpectrum(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      await _computeSpectrumFromBytes(bytes);
    } catch (e) {
      // ignore errors for optional spectrum
    }
  }

  // Compute spectrum and short spectrogram from WAV bytes
  Future<void> _computeSpectrumFromBytes(Uint8List bytes) async {
    try {
      final data = ByteData.sublistView(bytes);
      if (bytes.length < 44) return;
      final tag = String.fromCharCodes(bytes.sublist(0, 4));
      if (tag != 'RIFF') {
        setState(() => _error =
            'Please use a WAV file (or convert your MP3 to WAV first).');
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

      List<Float64List>? spectrogramFrames;
      try {
        final maxSeconds = 5;
        final limitSamples = min(numSamples, sampleRate * maxSeconds);
        if (limitSamples > 1024) {
          final fullSamples = Float64List(limitSamples);
          for (int i = 0; i < limitSamples; i++) {
            final idx = i;
            final bytePos =
                dataOffset + idx * numChannels * (bitsPerSample ~/ 8);
            double s;
            if (bitsPerSample == 16) {
              s = data.getInt16(bytePos, Endian.little) / 32768.0;
            } else {
              s = (data.getUint8(bytePos) - 128) / 128.0;
            }
            fullSamples[i] = s;
          }

          final frameSize = 1024;
          final hop = 512;
          final bins = 128;
          final nFrames = ((limitSamples - frameSize) / hop).floor();
          if (nFrames > 0) {
            spectrogramFrames = [];
            for (int t = 0; t < nFrames; t++) {
              final start = t * hop;
              final frame = Float64List(bins);
              for (int k = 0; k < bins; k++) {
                double r = 0.0, imag = 0.0;
                for (int n = 0; n < frameSize; n++) {
                  final sample = fullSamples[start + n];
                  final angle = 2 * pi * k * n / frameSize;
                  r += sample * cos(angle);
                  imag -= sample * sin(angle);
                }
                frame[k] = sqrt(r * r + imag * imag) / frameSize;
              }
              spectrogramFrames.add(frame);
            }
          }
        }
      } catch (e) {
        spectrogramFrames = null;
      }

      final n = 4096;
      final re = Float64List(n);
      for (int i = 0; i < n; i++) {
        final window = 0.5 * (1 - cos(2 * pi * i / (n - 1)));
        re[i] = (i < samples.length ? samples[i] : 0.0) * window;
      }
      FftProcessor.filterBand(samples, sampleRate, 20, 20000);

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
        _sampleRate = sampleRate;
        _spectrogramFrames = spectrogramFrames;
      });
    } catch (e) {
      // ignore
    }
  }

  int _sampleRate = 44100;

  // Run band separation using FftProcessor for selected bands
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
        child: DefaultTabController(
          length: 2,
          child: Stack(
            children: [
              Column(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 12),
                    child: _buildHeader(),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: TabBar(
                      labelColor: Colors.white,
                      unselectedLabelColor: const Color(0xFF6A6A8A),
                      indicatorColor: const Color(0xFF7C6CFC),
                      tabs: const [
                        Tab(text: 'Separator'),
                        Tab(text: 'Session')
                      ],
                    ),
                  ),
                  Expanded(
                    child: TabBarView(
                      children: [
                        SingleChildScrollView(
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SizedBox(height: 8),
                              _buildDropZone(),
                              if (_error != null) ...[
                                const SizedBox(height: 12),
                                _buildError(),
                              ],
                              if (_filePath != null || _fileBytes != null) ...[
                                const SizedBox(height: 16),
                                _buildFileInfo(),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    ElevatedButton(
                                      onPressed: _saveCurrentToSession,
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor:
                                            const Color(0xFF7C6CFC),
                                      ),
                                      child: const Text('Save to Session'),
                                    ),
                                    const SizedBox(width: 12),
                                    TextButton(
                                      onPressed: () => setState(() {
                                        _filePath = null;
                                        _fileName = null;
                                        _fileSize = null;
                                        _spectrumMags = null;
                                        _results = [];
                                      }),
                                      child: const Text('Clear Selection'),
                                    ),
                                  ],
                                ),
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
                              if (_results.isNotEmpty ||
                                  _resultsWeb != null) ...[
                                const SizedBox(height: 24),
                                _buildResults(),
                              ],
                              if (_selectedBandsToMerge.isNotEmpty &&
                                  (_results.isNotEmpty ||
                                      _resultsWeb != null)) ...[
                                const SizedBox(height: 24),
                                _buildMergeSection(),
                              ],
                              const SizedBox(height: 32),
                              _buildFooter(),
                            ],
                          ),
                        ),
                        _buildSessionTab(),
                      ],
                    ),
                  ),
                ],
              ),
              if (_loadingFile || _processing)
                Positioned.fill(
                  child: ProcessingOverlay(
                    label: _processing ? 'Processing...' : 'Loading file...',
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSessionTab() {
    final maxDuration = _savedSongs.isEmpty
        ? 0.0
        : _savedSongs
            .map((s) => s.durationSeconds + s.offsetSeconds)
            .reduce((a, b) => a > b ? a : b);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('SAVED SONGS',
              style: TextStyle(fontSize: 12, color: Color(0xFF6A6A8A))),
          const SizedBox(height: 12),
          if (_savedSongs.isEmpty) ...[
            const Text('No songs saved in this session.'),
          ] else ...[
            ..._savedSongs.map((s) => Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF12121A),
                    border: Border.all(color: const Color(0xFF2A2A3A)),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Checkbox(
                            value: _songSelected[s.id] ?? false,
                            onChanged: (v) => setState(
                                () => _songSelected[s.id] = v ?? false),
                          ),
                          GestureDetector(
                            onTap: () => _togglePreviewForSaved(s),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 6),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(6),
                                border:
                                    Border.all(color: const Color(0xFF2A2A3A)),
                              ),
                              child: Icon(
                                  _previewId == s.id && _previewPlaying
                                      ? Icons.stop
                                      : Icons.play_arrow,
                                  size: 16,
                                  color: Colors.white),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                              child: Text(s.name,
                                  style: const TextStyle(color: Colors.white))),
                          Text('${s.durationSeconds.toStringAsFixed(2)}s',
                              style: const TextStyle(color: Color(0xFF6A6A8A))),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          const Text('Offset',
                              style: TextStyle(color: Color(0xFF6A6A8A))),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Slider(
                              value: s.offsetSeconds.clamp(0.0, maxDuration),
                              min: 0.0,
                              max: max(0.0, maxDuration),
                              onChanged: (v) =>
                                  setState(() => s.offsetSeconds = v),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text('${s.offsetSeconds.toStringAsFixed(2)}s',
                              style: const TextStyle(color: Color(0xFF6A6A8A))),
                        ],
                      ),
                    ],
                  ),
                )),
            const SizedBox(height: 12),
            Row(
              children: [
                ElevatedButton(
                  onPressed:
                      _savedSongs.any((s) => _songSelected[s.id] == true) &&
                              !_merging
                          ? _mergeSavedSongs
                          : null,
                  child: const Text('Merge Selected'),
                ),
                const SizedBox(width: 12),
                TextButton(
                  onPressed: () => setState(() {
                    _savedSongs.clear();
                    _songSelected.clear();
                  }),
                  child: const Text('Clear Session'),
                ),
              ],
            ),
            if (_merging) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: _progress),
            ],
            if (_mergedFileBytes != null || _mergedFilePath != null) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  ElevatedButton(
                    onPressed: () {
                      if (_mergedFileBytes != null)
                        _downloadMergedWeb();
                      else
                        _downloadMergedNative();
                    },
                    child: const Text('Download Merged'),
                  ),
                ],
              ),
            ],
          ],
        ],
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
            Text(
              kIsWeb
                  ? 'Web: upload WAV only (conversion unavailable in browser)'
                  : 'WAV supported · MP3/OGG will be auto-converted',
              style: const TextStyle(fontSize: 12, color: Color(0xFF6A6A8A)),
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
          const SizedBox(width: 8),
          // Play original
          GestureDetector(
            onTap: () {
              final id = 'orig';
              if (_filePath != null) {
                _togglePreviewForNative(id, _filePath!);
              } else if (_fileBytes != null) {
                _togglePreviewForBytes(id, _fileBytes!);
              }
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF2A2A3A)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                      _previewId == 'orig' && _previewPlaying
                          ? Icons.stop
                          : Icons.play_arrow,
                      size: 14,
                      color: const Color(0xFFE8E8F0)),
                  const SizedBox(width: 5),
                  const Text('Preview',
                      style: TextStyle(
                          fontSize: 12,
                          color: Color(0xFFE8E8F0),
                          fontFamily: 'monospace')),
                ],
              ),
            ),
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
                bands: kBands,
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
        // Spectrogram-only UI: no sinusoidal visualization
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
          ..._results
              .map((entry) => _buildNativeResultTile(entry.key, entry.value)),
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
                color:
                    isSelected ? const Color(0xFF7C6CFC) : Colors.transparent,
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
          const SizedBox(width: 8),
          GestureDetector(
            onTap: () => _togglePreviewForNative(band.id, filePath),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF2A2A3A)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                      _previewId == band.id && _previewPlaying
                          ? Icons.stop
                          : Icons.play_arrow,
                      size: 14,
                      color: const Color(0xFFE8E8F0)),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            onTap: () => _saveBandToSession(band: band, filePath: filePath),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF2A2A3A)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: const [
                  Icon(Icons.save, size: 14, color: Color(0xFFE8E8F0)),
                  SizedBox(width: 5),
                  Text('Save',
                      style: TextStyle(
                          fontSize: 12,
                          color: Color(0xFFE8E8F0),
                          fontFamily: 'monospace')),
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
                color:
                    isSelected ? const Color(0xFF7C6CFC) : Colors.transparent,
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
          const SizedBox(width: 8),
          GestureDetector(
            onTap: () => _togglePreviewForBytes(band.id, wavBytes),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF2A2A3A)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                      _previewId == band.id && _previewPlaying
                          ? Icons.stop
                          : Icons.play_arrow,
                      size: 14,
                      color: const Color(0xFFE8E8F0)),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            onTap: () => _saveBandToSession(band: band, bytes: wavBytes),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF2A2A3A)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: const [
                  Icon(Icons.save, size: 14, color: Color(0xFFE8E8F0)),
                  SizedBox(width: 5),
                  Text('Save',
                      style: TextStyle(
                          fontSize: 12,
                          color: Color(0xFFE8E8F0),
                          fontFamily: 'monospace')),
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

  Future<void> _saveBandToSession({
    required FrequencyBand band,
    String? filePath,
    Uint8List? bytes,
  }) async {
    try {
      Uint8List data;
      if (bytes != null) {
        data = bytes;
      } else if (filePath != null) {
        data = await File(filePath).readAsBytes();
      } else {
        throw Exception('No audio data');
      }

      final meta = _parseWavMetadata(data);

      final song = SavedSong(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        name: '${band.name}.wav',
        filePath: null,
        bytes: data,
        sampleRate: meta['sampleRate'] as int,
        numSamples: meta['numSamples'] as int,
        numChannels: meta['numChannels'] as int,
        bitsPerSample: meta['bitsPerSample'] as int,
      );

      setState(() {
        _savedSongs.add(song);
        _songSelected[song.id] = false;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Saved band to session: ${band.name}')),
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Save error: $e')),
      );
    }
  }

  Future<void> _togglePreviewForNative(String id, String filePath) async {
    try {
      if (_previewId == id && _previewPlaying) {
        await _previewPlayer.stop();
        setState(() {
          _previewPlaying = false;
          _previewId = null;
        });
        return;
      }

      await _previewPlayer.setFilePath(filePath);
      await _previewPlayer.play();
      setState(() {
        _previewPlaying = true;
        _previewId = id;
      });
      _previewPlayer.playerStateStream.listen((state) {
        if (state.processingState == ProcessingState.completed) {
          setState(() {
            _previewPlaying = false;
            _previewId = null;
          });
        }
      });
    } catch (e) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Play error: $e')));
    }
  }

  Future<void> _togglePreviewForBytes(String id, Uint8List bytes) async {
    try {
      if (_previewId == id && _previewPlaying) {
        if (kIsWeb) {
          _webAudioElement?.pause();
          try {
            html.Url.revokeObjectUrl(_webAudioElement!.src);
          } catch (_) {}
          _webAudioElement = null;
        } else {
          await _previewPlayer.stop();
        }
        setState(() {
          _previewPlaying = false;
          _previewId = null;
        });
        return;
      }

      if (kIsWeb) {
        final blob = html.Blob([bytes], 'audio/wav');
        final url = html.Url.createObjectUrlFromBlob(blob);
        _webAudioElement?.pause();
        _webAudioElement = html.AudioElement()
          ..src = url
          ..play();
        setState(() {
          _previewPlaying = true;
          _previewId = id;
        });
        _webAudioElement?.onEnded.listen((_) {
          try {
            html.Url.revokeObjectUrl(url);
          } catch (_) {}
          setState(() {
            _previewPlaying = false;
            _previewId = null;
          });
        });
      } else {
        // Write bytes to temp file and play via just_audio
        final tmp = await getTemporaryDirectory();
        final path =
            '${tmp.path}/preview_${DateTime.now().microsecondsSinceEpoch}.wav';
        await File(path).writeAsBytes(bytes);
        await _previewPlayer.setFilePath(path);
        await _previewPlayer.play();
        setState(() {
          _previewPlaying = true;
          _previewId = id;
        });
        _previewPlayer.playerStateStream.listen((state) {
          if (state.processingState == ProcessingState.completed) {
            setState(() {
              _previewPlaying = false;
              _previewId = null;
            });
          }
        });
      }
    } catch (e) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Play error: $e')));
    }
  }

  Future<void> _togglePreviewForSaved(SavedSong s) async {
    if (s.bytes != null) {
      await _togglePreviewForBytes(s.id, s.bytes!);
    } else if (s.filePath != null) {
      await _togglePreviewForNative(s.id, s.filePath!);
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
                  disabledBackgroundColor:
                      const Color(0xFF3CF4B0).withAlpha(76),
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
              valueColor:
                  const AlwaysStoppedAnimation<Color>(Color(0xFF3CF4B0)),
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
                const Icon(Icons.check_circle,
                    size: 24, color: Color(0xFF3CF4B0)),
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
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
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

  Future<void> _mergeSavedSongs() async {
    final selected =
        _savedSongs.where((s) => _songSelected[s.id] == true).toList();
    if (selected.isEmpty) return;

    // Ensure all sampleRates match
    final sr = selected.first.sampleRate;
    if (selected.any((s) => s.sampleRate != sr)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('All songs must have the same sample rate to merge')),
      );
      return;
    }

    setState(() {
      _merging = true;
      _mergedFileBytes = null;
      _mergedFilePath = null;
      _progress = 0.0;
    });

    try {
      final offsetsInSamples = selected
          .map((s) => (s.offsetSeconds * s.sampleRate).round())
          .toList();

      if (kIsWeb || selected.any((s) => s.bytes != null)) {
        final audioBytes = selected.map((s) => s.bytes!).toList();
        final merged = await FftProcessor.mergeBytesWithOffsets(
          audioBytes: audioBytes,
          offsetsInSamples: offsetsInSamples,
          onProgress: (p) {
            setState(() {
              _progress = p;
              _progressLabel = 'Merging…';
            });
          },
        );
        setState(() {
          _mergedFileBytes = merged;
          _merging = false;
        });
      } else {
        final paths = selected.map((s) => s.filePath!).toList();
        final mergedPath = await FftProcessor.mergeFilesWithOffsets(
          filePaths: paths,
          offsetsInSamples: offsetsInSamples,
          onProgress: (p) {
            setState(() {
              _progress = p;
              _progressLabel = 'Merging…';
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
