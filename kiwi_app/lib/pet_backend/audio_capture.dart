import 'dart:typed_data';

/// Bounded PCM capture for one device-authorized turn. No partial audio is
/// delivered for decisions; callers must first complete ASR and validate the
/// final model decision. This class does not open a network or microphone.
class PetAudioCapture {
  static const frameBytes = 1920; // 60 ms, 16 kHz, mono, signed PCM16LE.
  static const maxFrames = 250; // 15 seconds of capture per bounded turn.
  BytesBuilder? _audio;
  int _generation = 0;
  int _frames = 0;

  bool get active => _audio != null;
  int get generation => _generation;
  int get frameCount => _frames;

  int start() {
    if (active) throw StateError('A capture is already active.');
    _generation++;
    _frames = 0;
    _audio = BytesBuilder(copy: true);
    return _generation;
  }

  /// Invalid or excessive input fails closed and invalidates this generation.
  void add(int generation, Uint8List frame) {
    if (generation != _generation || _audio == null) {
      throw StateError('Capture is no longer active.');
    }
    if (frame.length != frameBytes || _frames >= maxFrames) {
      cancel();
      throw const FormatException('Invalid or excessive PCM frame.');
    }
    _audio!.add(frame);
    _frames++;
  }

  /// Returns the completed, bounded audio only for the current generation.
  Uint8List finish(int generation) {
    if (generation != _generation || _audio == null) {
      throw StateError('Capture is no longer active.');
    }
    if (_frames == 0) {
      cancel();
      throw const FormatException('Empty PCM turn.');
    }
    final complete = _audio!.takeBytes();
    _audio = null;
    _frames = 0;
    _generation++;
    return complete;
  }

  void cancel() {
    _audio = null;
    _frames = 0;
    _generation++;
  }
}
