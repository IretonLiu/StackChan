/// Idealized lower bound for uninterrupted playback of callback chunks.
///
/// Assumes each full chunk is instantly playable on arrival, with no transport,
/// device prefill, codec or scheduling overhead. A playback start no earlier
/// than [firstArrivalMicros] + [extraStartupMicros] avoids callback underruns
/// in the observed trace; it does not predict future generation performance.
class ClauseBufferModel {
  ClauseBufferModel(this.sampleRate) {
    if (sampleRate <= 0) throw ArgumentError('Invalid sample rate.');
  }

  final int sampleRate;
  int? firstArrivalMicros;
  int extraStartupMicros = 0;
  int samples = 0;
  int _lastArrivalMicros = 0;

  void add({required int arrivalMicros, required int chunkSamples}) {
    if (arrivalMicros < _lastArrivalMicros ||
        arrivalMicros < 0 ||
        chunkSamples <= 0) {
      throw ArgumentError('Invalid callback trace.');
    }
    firstArrivalMicros ??= arrivalMicros;
    final priorAudioMicros = samples * 1000000 ~/ sampleRate;
    final needed = arrivalMicros - firstArrivalMicros! - priorAudioMicros;
    if (needed > extraStartupMicros) extraStartupMicros = needed;
    samples += chunkSamples;
    _lastArrivalMicros = arrivalMicros;
  }
}
