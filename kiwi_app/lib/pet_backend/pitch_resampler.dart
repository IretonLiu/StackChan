import 'dart:math' as math;
import 'dart:typed_data';

/// Bounded, streaming band-limited resampler for a modest upward pitch shift.
/// Playback remains at the original sample rate; stepping through input more
/// quickly raises pitch and shortens duration by [ratio]. State and filter
/// history are preserved across synthesis callbacks.
class PitchResampler {
  PitchResampler(this.ratio) {
    if (!ratio.isFinite || ratio < 1 || ratio > 1.5) {
      throw ArgumentError('Invalid pitch ratio.');
    }
    final cutoff = 1 / ratio;
    _filters = List.generate(_phases, (phase) {
      final fraction = phase / _phases;
      final coefficients = Float64List(_radius * 2);
      var sum = 0.0;
      for (var tap = 0; tap < coefficients.length; tap++) {
        final distance = tap - _radius + 1 - fraction;
        final sinc = distance.abs() < 1e-12
            ? cutoff
            : math.sin(math.pi * cutoff * distance) / (math.pi * distance);
        final window = distance.abs() >= _radius
            ? 0.0
            : 0.5 + 0.5 * math.cos(math.pi * distance / _radius);
        coefficients[tap] = sinc * window;
        sum += coefficients[tap];
      }
      for (var tap = 0; tap < coefficients.length; tap++) {
        coefficients[tap] /= sum;
      }
      return coefficients;
    });
  }

  static const _radius = 12, _phases = 128;
  final double ratio;
  late final List<Float64List> _filters;
  Float32List _buffer = Float32List(0);
  int _base = 0, _total = 0;
  double _position = 0;
  bool _finished = false;

  Float32List add(Float32List samples) {
    if (_finished || samples.isEmpty || samples.any((s) => !s.isFinite)) {
      throw const FormatException('Invalid pitch-resampler input.');
    }
    final merged = Float32List(_buffer.length + samples.length);
    merged.setRange(0, _buffer.length, _buffer);
    merged.setRange(_buffer.length, merged.length, samples);
    _buffer = merged;
    _total += samples.length;
    return _drain(finalChunk: false);
  }

  Float32List finish() {
    if (_finished) throw StateError('Pitch resampler already finished.');
    _finished = true;
    return _drain(finalChunk: true);
  }

  Float32List _drain({required bool finalChunk}) {
    if (_total == 0) return Float32List(0);
    final output = Float32List(
      math.max(0, ((_total - _position) / ratio).ceil()),
    );
    var count = 0;
    while (_position < _total &&
        (finalChunk || _position.floor() + _radius < _total)) {
      final center = _position.floor();
      final fraction = _position - center;
      final phase = (fraction * _phases).floor().clamp(0, _phases - 1);
      final filter = _filters[phase];
      var value = 0.0;
      for (var tap = 0; tap < filter.length; tap++) {
        final index = (center + tap - _radius + 1).clamp(0, _total - 1);
        value += _buffer[index - _base] * filter[tap];
      }
      output[count++] = value;
      _position += ratio;
    }
    if (!finalChunk) {
      final keepFrom = (_position.floor() - _radius + 1).clamp(
        _base,
        _total - 1,
      );
      _buffer = Float32List.fromList(_buffer.sublist(keepFrom - _base));
      _base = keepFrom;
    } else {
      _buffer = Float32List(0);
    }
    return Float32List.sublistView(output, 0, count);
  }
}
