import 'dart:typed_data';

/// Pace against a monotonic audio timeline, not a fresh 20 ms delay after
/// every send. Event-loop overhead must not accumulate across an utterance.
/// Bound catch-up after a stall to avoid an unbounded burst into the socket.
class SpeechPacer {
  static const maxCatchUpMicros = 60000;
  int _deadlineMicros = 0;

  int delayAfterFrameMicros(int bytes, int elapsedMicros) {
    if (bytes <= 0 ||
        bytes > SpeechDelivery.chunkBytes ||
        bytes.isOdd ||
        elapsedMicros < 0) {
      throw ArgumentError('Invalid PCM pacing input.');
    }
    _deadlineMicros += bytes * 1000000 ~/ (SpeechDelivery.rate * 2);
    final earliest = elapsedMicros - maxCatchUpMicros;
    if (_deadlineMicros < earliest) _deadlineMicros = earliest;
    final delay = _deadlineMicros - elapsedMicros;
    return delay > 0 ? delay : 0;
  }
}

/// Experimental state machine for `speech_stream_v1`. A validated decision,
/// capability negotiation, microphone handoff and device readiness must occur
/// before any frame is recorded. This is not yet wired into the live session.
class SpeechStreamDelivery {
  SpeechStreamDelivery({required this.id, this.maxSamples = 24000 * 12}) {
    if (!RegExp(r'^[0-9a-f]{1,32}$').hasMatch(id) ||
        maxSamples < 1 ||
        maxSamples > 24000 * 12) {
      throw ArgumentError('Invalid bounded streamed speech delivery.');
    }
  }
  final String id;
  final int maxSamples;
  int _samples = 0;
  bool _shortFrame = false;
  SpeechPhase _phase = SpeechPhase.idle;
  SpeechPhase get phase => _phase;
  int get samples => _samples;

  Map<String, Object> endCapture() {
    if (_phase != SpeechPhase.idle) throw StateError('Invalid speech handoff.');
    _phase = SpeechPhase.waitingForCaptureStop;
    return {'type': 'session.end', 'reason': 'speech'};
  }

  Map<String, Object> captureStopped() {
    if (_phase != SpeechPhase.waitingForCaptureStop) {
      throw StateError('Capture has not stopped.');
    }
    _phase = SpeechPhase.waitingForReady;
    return {
      'type': 'speech.stream.prepare',
      'id': id,
      'max_samples': maxSamples,
      'sample_rate': SpeechDelivery.rate,
    };
  }

  void ready(String receivedId) {
    if (_phase != SpeechPhase.waitingForReady || receivedId != id) {
      throw StateError('Invalid speech readiness.');
    }
    _phase = SpeechPhase.sending;
  }

  void recordFrame(Uint8List pcm) {
    if (_phase != SpeechPhase.sending) throw StateError('Device is not ready.');
    if (_shortFrame ||
        pcm.isEmpty ||
        pcm.length.isOdd ||
        pcm.length > SpeechDelivery.chunkBytes ||
        _samples + pcm.length ~/ 2 > maxSamples) {
      throw ArgumentError('Invalid or excessive streamed PCM frame.');
    }
    _samples += pcm.length ~/ 2;
    _shortFrame = pcm.length < SpeechDelivery.chunkBytes;
  }

  Map<String, Object> end() {
    if (_phase != SpeechPhase.sending || _samples == 0) {
      throw StateError('Cannot finish an empty or unavailable stream.');
    }
    _phase = SpeechPhase.waitingForDone;
    return {'type': 'speech.stream.end', 'id': id, 'samples': _samples};
  }

  void done(String receivedId, String status) {
    if (receivedId != id ||
        !{'busy', 'completed'}.contains(status) ||
        (status == 'busy' &&
            !{
              SpeechPhase.waitingForReady,
              SpeechPhase.sending,
              SpeechPhase.waitingForDone,
            }.contains(_phase)) ||
        (status == 'completed' && _phase != SpeechPhase.waitingForDone)) {
      throw StateError('Invalid speech completion.');
    }
    _phase = SpeechPhase.finished;
  }

  Map<String, Object>? cancel() {
    if ({SpeechPhase.cancelled, SpeechPhase.finished}.contains(_phase)) {
      return null;
    }
    final send = {
      SpeechPhase.waitingForReady,
      SpeechPhase.sending,
      SpeechPhase.waitingForDone,
    }.contains(_phase);
    _phase = SpeechPhase.cancelled;
    return send ? {'type': 'speech.cancel', 'id': id} : null;
  }
}

/// The v1 device-authoritative handoff: this is a protocol state machine, not
/// a speaker driver. The caller sends each returned message over an already
/// authenticated connection, paces PCM at 20 ms per 960-byte frame and handles
/// socket failure. No audio may be sent before capture stops and device ready.
enum SpeechPhase {
  idle,
  waitingForCaptureStop,
  waitingForReady,
  sending,
  waitingForDone,
  finished,
  cancelled,
}

class SpeechDelivery {
  SpeechDelivery({required this.id, required Uint8List pcm})
    : _pcm = Uint8List.fromList(pcm) {
    if (!RegExp(r'^[0-9a-f]{1,32}$').hasMatch(id) ||
        pcm.isEmpty ||
        pcm.length.isOdd ||
        pcm.length > maxBytes) {
      throw ArgumentError('Invalid bounded speech delivery.');
    }
  }
  static const rate = 24000, chunkBytes = 960, maxBytes = rate * 12 * 2;
  final String id;
  Uint8List _pcm;
  int _offset = 0;
  SpeechPhase _phase = SpeechPhase.idle;
  SpeechPhase get phase => _phase;

  Map<String, Object> endCapture() {
    if (_phase != SpeechPhase.idle) throw StateError('Invalid speech handoff.');
    _phase = SpeechPhase.waitingForCaptureStop;
    return {'type': 'session.end', 'reason': 'speech'};
  }

  Map<String, Object> captureStopped() {
    if (_phase != SpeechPhase.waitingForCaptureStop) {
      throw StateError('Capture has not stopped.');
    }
    _phase = SpeechPhase.waitingForReady;
    return {
      'type': 'speech.prepare',
      'id': id,
      'samples': _pcm.length ~/ 2,
      'sample_rate': rate,
    };
  }

  void ready(String receivedId) {
    if (_phase != SpeechPhase.waitingForReady || receivedId != id) {
      throw StateError('Invalid speech readiness.');
    }
    _phase = SpeechPhase.sending;
  }

  /// Returns null after the final frame. The caller must pace transmission;
  /// reaching null is not acknowledgement of playback.
  Uint8List? nextFrame() {
    if (_phase != SpeechPhase.sending) {
      throw StateError('Device speaker is not ready.');
    }
    if (_offset == _pcm.length) return null;
    final end = _offset + chunkBytes < _pcm.length
        ? _offset + chunkBytes
        : _pcm.length;
    final chunk = Uint8List.sublistView(_pcm, _offset, end);
    _offset = end;
    return chunk;
  }

  Map<String, Object> end() {
    if (_phase != SpeechPhase.sending || _offset != _pcm.length) {
      throw StateError('Speech has not been sent completely.');
    }
    _phase = SpeechPhase.waitingForDone;
    _pcm = Uint8List(0);
    return {'type': 'speech.end', 'id': id};
  }

  /// Busy is valid before or after ready; completed is valid only after end.
  void done(String receivedId, String status) {
    if (receivedId != id ||
        !{'busy', 'completed'}.contains(status) ||
        (status == 'busy' &&
            !{
              SpeechPhase.waitingForReady,
              SpeechPhase.sending,
              SpeechPhase.waitingForDone,
            }.contains(_phase)) ||
        (status == 'completed' && _phase != SpeechPhase.waitingForDone)) {
      throw StateError('Invalid speech completion.');
    }
    _phase = SpeechPhase.finished;
    _pcm = Uint8List(0);
  }

  /// A cancellation message is needed only after a prepare was sent and before
  /// completion. Cancelling before capture stop cannot initiate output.
  Map<String, Object>? cancel() {
    if ({SpeechPhase.cancelled, SpeechPhase.finished}.contains(_phase)) {
      return null;
    }
    final sendCancel = {
      SpeechPhase.waitingForReady,
      SpeechPhase.sending,
      SpeechPhase.waitingForDone,
    }.contains(_phase);
    _phase = SpeechPhase.cancelled;
    _pcm = Uint8List(0);
    return sendCancel ? {'type': 'speech.cancel', 'id': id} : null;
  }
}
