import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:share_plus/share_plus.dart';
import '../models/frequency_band.dart';

class ResultTile extends StatefulWidget {
  final FrequencyBand band;
  final String filePath;

  const ResultTile({
    super.key,
    required this.band,
    required this.filePath,
  });

  @override
  State<ResultTile> createState() => _ResultTileState();
}

class _ResultTileState extends State<ResultTile> {
  late final AudioPlayer _player;
  bool _playing = false;

  @override
  void initState() {
    super.initState();
    _player = AudioPlayer();
    _player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        setState(() => _playing = false);
      }
    });
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  Future<void> _togglePlay() async {
    if (_playing) {
      await _player.stop();
      setState(() => _playing = false);
    } else {
      await _player.setFilePath(widget.filePath);
      await _player.play();
      setState(() => _playing = true);
    }
  }

  Future<void> _share() async {
    await Share.shareXFiles(
      [XFile(widget.filePath)],
      subject: 'band_${widget.band.id}.wav',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF12121A),
        border: Border.all(color: const Color(0xFF2A2A3A)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          // Color dot
          Container(
            width: 10, height: 10,
            decoration: BoxDecoration(
              color: widget.band.color,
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
                  widget.band.name,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: Colors.white,
                  ),
                ),
                Text(
                  widget.band.range,
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFF6A6A8A),
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
          // Play button
          GestureDetector(
            onTap: _togglePlay,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              width: 36, height: 36,
              decoration: BoxDecoration(
                color: _playing ? widget.band.color : Colors.transparent,
                border: Border.all(
                  color: _playing ? widget.band.color : const Color(0xFF2A2A3A),
                  width: 1.5,
                ),
                shape: BoxShape.circle,
              ),
              child: Icon(
                _playing ? Icons.stop : Icons.play_arrow,
                size: 18,
                color: _playing ? Colors.black : const Color(0xFF6A6A8A),
              ),
            ),
          ),
          const SizedBox(width: 10),
          // Share / save button
          GestureDetector(
            onTap: _share,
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
                    'Save',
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
}
