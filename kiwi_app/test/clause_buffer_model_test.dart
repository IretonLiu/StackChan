import 'package:flutter_test/flutter_test.dart';

import 'support/clause_buffer_model.dart';

void main() {
  test('one callback can start on arrival', () {
    final plan = ClauseBufferModel(24000);
    plan.add(arrivalMicros: 1000000, chunkSamples: 24000);
    expect(plan.firstArrivalMicros, 1000000);
    expect(plan.extraStartupMicros, 0);
  });

  test('computes the maximum cumulative deficit, not the latest gap', () {
    final plan = ClauseBufferModel(24000);
    plan.add(arrivalMicros: 1000000, chunkSamples: 24000);
    plan.add(arrivalMicros: 3000000, chunkSamples: 12000);
    plan.add(arrivalMicros: 3400000, chunkSamples: 24000);
    expect(plan.extraStartupMicros, 1000000);
    expect(plan.samples, 60000);
  });

  test('callbacks arriving during buffered audio need no extra startup', () {
    final plan = ClauseBufferModel(24000);
    plan.add(arrivalMicros: 1000000, chunkSamples: 24000);
    plan.add(arrivalMicros: 1900000, chunkSamples: 24000);
    expect(plan.extraStartupMicros, 0);
  });

  test('rejects invalid rates and callback traces', () {
    expect(() => ClauseBufferModel(0), throwsArgumentError);
    final plan = ClauseBufferModel(24000);
    expect(
      () => plan.add(arrivalMicros: -1, chunkSamples: 1),
      throwsArgumentError,
    );
    expect(
      () => plan.add(arrivalMicros: 1, chunkSamples: 0),
      throwsArgumentError,
    );
    plan.add(arrivalMicros: 2, chunkSamples: 1);
    expect(
      () => plan.add(arrivalMicros: 1, chunkSamples: 1),
      throwsArgumentError,
    );
  });
}
