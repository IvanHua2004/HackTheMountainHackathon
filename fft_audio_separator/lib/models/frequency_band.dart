import 'package:flutter/material.dart';

class FrequencyBand {
  final String id;
  final String name;
  final String range;
  final double loHz;
  final double hiHz;
  final Color color;
  final String description;
  final String emoji;

  const FrequencyBand({
    required this.id,
    required this.name,
    required this.range,
    required this.loHz,
    required this.hiHz,
    required this.color,
    required this.description,
    required this.emoji,
  });
}

const List<FrequencyBand> kBands = [
  FrequencyBand(
    id: 'sub',
    name: 'Sub-bass',
    range: '0–300 Hz',
    loHz: 0,
    hiHz: 300,
    color: Color(0xFF3CF4B0),
    description: 'Floor, rumble, deep synth',
    emoji: '🟢',
  ),
  FrequencyBand(
    id: 'bass',
    name: 'Bass',
    range: '300–400 Hz',
    loHz: 300,
    hiHz: 400,
    color: Color(0xFF7C6CFC),
    description: 'Kick drum, bass guitar',
    emoji: '🟣',
  ),
  FrequencyBand(
    id: 'mids',
    name: 'Mids',
    range: '400–500 Hz',
    loHz: 400,
    hiHz: 500,
    color: Color(0xFFFC9C4C),
    description: 'Vocals, snare, chords',
    emoji: '🟠',
  ),
  FrequencyBand(
    id: 'highs',
    name: 'Highs',
    range: '500–600 Hz',
    loHz: 500,
    hiHz: 600,
    color: Color(0xFFFC6C8F),
    description: 'Cymbals, presence',
    emoji: '🔴',
  ),
  FrequencyBand(
    id: 'air',
    name: 'Air',
    range: '600–10000 Hz',
    loHz: 600,
    hiHz: 10000,
    color: Color(0xFF6CB4FC),
    description: 'Shimmer, room air',
    emoji: '🔵',
  ),
];
