import 'dart:typed_data';

/// Preserve microphone frames in chronological order, including bounded
/// pre-onset audio. The detector's completion signal closes the current turn.
class VadPcmBuffer {
  static const frameBytes = 1920, prerollFrames = 16, maxBytes = 480000;
  final List<Uint8List> _preroll = [];
  List<Uint8List>? _turn;
  int _turnBytes = 0;

  Uint8List? add(
    Uint8List frame, {
    required bool detected,
    required bool completed,
  }) {
    if (frame.length != frameBytes) {
      throw const FormatException('Invalid VAD frame.');
    }
    if (_turn == null && detected) {
      _turn = List.of(_preroll);
      _turnBytes = _preroll.length * frameBytes;
    }
    final copy = Uint8List.fromList(frame);
    final turn = _turn;
    if (turn != null) {
      _turnBytes += copy.length;
      if (_turnBytes > maxBytes) {
        throw const FormatException('VAD turn too long.');
      }
      turn.add(copy);
    }
    _preroll.add(copy);
    if (_preroll.length > prerollFrames) _preroll.removeAt(0);
    if (!completed) return null;
    if (turn == null) {
      throw const FormatException('VAD completion without onset.');
    }
    final builder = BytesBuilder(copy: false);
    for (final item in turn) {
      builder.add(item);
    }
    _turn = null;
    _turnBytes = 0;
    _preroll.clear();
    return builder.takeBytes();
  }
}
