# FFT Audio Separator — Flutter App

Décompose n'importe quel fichier audio en bandes de fréquences distinctes grâce à la transformée de Fourier rapide (FFT), entièrement sur l'appareil.

## Fonctionnement

1. **Sélectionne un fichier WAV** (voir note sur les MP3 ci-dessous)
2. **Choisis les bandes à extraire** (Sub-bass, Bass, Mids, Highs, Air)
3. **Lance la séparation** — l'algorithme applique un filtre passe-bande FFT sur chaque bande
4. **Écoute et télécharge** chaque bande séparée en WAV

### Bandes disponibles

| Bande     | Fréquences  | Contenu typique             |
|-----------|-------------|-----------------------------|
| Sub-bass  | 20–80 Hz    | Rumble, basse profonde, LFO |
| Bass      | 80–300 Hz   | Grosse caisse, basse guitare |
| Mids      | 300–4k Hz   | Voix, snare, accords        |
| Highs     | 4k–12k Hz   | Cymbales, présence          |
| Air       | 12k–20k Hz  | Shimmer, réverb              |

## Algorithme

- **Méthode** : Overlap-Add (OLA) avec fenêtre de Hann
- **Taille FFT** : 4096 points
- **Pas** : 1024 échantillons
- **Filtre** : Passage en domaine fréquentiel, mise à zéro des bins hors bande, IFFT inverse
- **Sortie** : WAV 16-bit PCM

## Installation

```bash
# Cloner et installer les dépendances
cd fft_audio_separator
flutter pub get

# Lancer sur appareil connecté
flutter run

# Build release Android
flutter build apk --release

# Build release iOS
flutter build ipa --release
```

## Dépendances principales

- `file_picker` — sélection de fichier audio
- `just_audio` — lecture des WAV générés
- `path_provider` — stockage temporaire
- `share_plus` — partage/export des fichiers WAV

## Note sur les MP3

Flutter ne décode pas les MP3 nativement sans ffmpeg (licence). Pour utiliser un MP3 :

**Option A — Ajouter ffmpeg_kit** (dans pubspec.yaml, déjà présent en commentaire) :
```yaml
ffmpeg_kit_flutter_audio: ^6.0.3
```
Puis convertir avant traitement :
```dart
await FFmpegKit.execute('-i input.mp3 -ar 44100 output.wav');
```

**Option B — Convertir à l'avance** avec Audacity, VLC ou tout autre outil.

## Structure du projet

```
lib/
  main.dart                    # Point d'entrée
  models/
    frequency_band.dart        # Définition des 5 bandes
  services/
    fft_processor.dart         # FFT, IFFT, filtrage, encodage WAV
  widgets/
    band_card.dart             # Carte sélectionnable par bande
    result_tile.dart           # Ligne de résultat avec lecture/export
    spectrum_painter.dart      # Visualiseur de spectre (CustomPainter)
  screens/
    home_screen.dart           # Écran principal
```
