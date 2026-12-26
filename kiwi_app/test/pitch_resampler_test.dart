import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/pitch_resampler.dart';

List<double> render(Float32List input, double ratio, List<int> chunkSizes) {
  final filter = PitchResampler(ratio);
  final output = <double>[];
  var offset = 0, index = 0;
  while (offset < input.length) {
    final end = math.min(
      input.length,
      offset + chunkSizes[index++ % chunkSizes.length],
    );
    output.addAll(filter.add(Float32List.sublistView(input, offset, end)));
    offset = end;
  }
  output.addAll(filter.finish());
  return output;
}

void main() {
  test('arbitrary chunk boundaries match complete waveform', () {
    final input = Float32List.fromList(
      List.generate(4000, (i) => 0.3 * math.sin(2 * math.pi * 440 * i / 24000)),
    );
    final ratio = math.pow(2, 2 / 12).toDouble();
    final whole = render(input, ratio, [input.length]);
    final chunked = render(input, ratio, [1, 3, 12, 97, 480, 37]);
    expect(chunked.length, whole.length);
    expect(whole.length, (input.length / ratio).ceil());
    for (var i = 0; i < whole.length; i++) {
      expect(chunked[i], closeTo(whole[i], 1e-7));
    }
  });

  test('raises pitch and shortens duration by requested ratio', () {
    final input = Float32List.fromList(
      List.generate(
        24000,
        (i) => 0.3 * math.sin(2 * math.pi * 440 * i / 24000),
      ),
    );
    final ratio = math.pow(2, 2 / 12).toDouble();
    final output = render(input, ratio, [1234]);
    var crossings = 0;
    for (var i = 1; i < output.length; i++) {
      if (output[i - 1] <= 0 && output[i] > 0) crossings++;
    }
    final frequency = crossings * 24000 / output.length;
    expect(frequency, closeTo(440 * ratio, 2));
    expect(output.length / input.length, closeTo(1 / ratio, 0.0001));
  });

  test('preserves constant amplitude including chunk edges', () {
    final output = render(Float32List.fromList(List.filled(1000, 0.25)), 1.12, [
      1,
      4,
      9,
    ]);
    expect(output, isNotEmpty);
    for (final value in output) {
      expect(value, closeTo(0.25, 1e-5));
    }
  });

  test('rejects invalid inputs and double finish', () {
    expect(() => PitchResampler(0.9), throwsArgumentError);
    expect(() => PitchResampler(double.nan), throwsArgumentError);
    final filter = PitchResampler(1.1);
    expect(() => filter.add(Float32List(0)), throwsFormatException);
    expect(
      () => filter.add(Float32List.fromList([double.nan])),
      throwsFormatException,
    );
    expect(filter.finish(), isEmpty);
    expect(filter.finish, throwsStateError);
  });
}
