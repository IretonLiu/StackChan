import 'dart:collection';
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

/// Experimental estimate of how long sent audio can cover playback after the
/// receiver's prefill is sent. This is not a device playback acknowledgement.
/// Keep a conservative margin and validate on hardware before enabling.
class SpeechStreamLeadGuard {
  static const safetyMicros = 40000;
  static const maxWaitMicros = 20000;

  int waitMicros({required int samplesSent, required int elapsedMicros}) {
    if (samplesSent < 0 || elapsedMicros < 0) {
      throw ArgumentError('Invalid stream lead estimate.');
    }
    final lead = samplesSent * 1000000 ~/ SpeechDelivery.rate - elapsedMicros;
    final wait = lead - safetyMicros;
    if (wait <= 0) return 0;
    return wait < maxWaitMicros ? wait : maxWaitMicros;
  }
}

/// One complete device frame and the locally inserted silence it contains.
class SpeechStreamFrame {
  const SpeechStreamFrame(this.pcm, this.paddingBytes);
  final Uint8List pcm;
  final int paddingBytes;
}

/// Bounded queue that keeps generation independent of realtime playback.
/// After playback starts, a late producer is padded with silence instead of
/// allowing the device DMA to underrun. Silence counts toward the wire limit.
class SpeechStreamBuffer {
  final Queue<Uint8List> _chunks = Queue();
  int _offset = 0, _queuedBytes = 0, _receivedBytes = 0, _events = 0;
  bool _finished = false;
  bool get hasAudio => _queuedBytes > 0;
  bool get hasFullFrame => _queuedBytes >= SpeechDelivery.chunkBytes;
  bool get finished => _finished;
  bool get empty => _queuedBytes == 0;

  void add(Uint8List chunk) {
    if (_finished ||
        chunk.isEmpty ||
        chunk.length.isOdd ||
        ++_events > SpeechStreamDelivery.maxChunks ||
        _receivedBytes + chunk.length > SpeechDelivery.maxBytes) {
      throw const FormatException('Invalid bounded streamed PCM.');
    }
    _receivedBytes += chunk.length;
    _queuedBytes += chunk.length;
    _chunks.add(Uint8List.fromList(chunk));
  }

  void finish() {
    _finished = true;
  }

  /// Null means the producer is finished and all its audio was consumed.
  /// Call only after the first real sample, or after producer completion.
  SpeechStreamFrame? nextFrame() {
    if (_finished && _queuedBytes == 0) return null;
    final size = _finished && _queuedBytes < SpeechDelivery.chunkBytes
        ? _queuedBytes
        : SpeechDelivery.chunkBytes;
    final pcm = Uint8List(size);
    var filled = 0;
    while (filled < size && _chunks.isNotEmpty) {
      final head = _chunks.first;
      final available = head.length - _offset;
      final count = available < size - filled ? available : size - filled;
      pcm.setRange(filled, filled + count, head, _offset);
      filled += count;
      _offset += count;
      _queuedBytes -= count;
      if (_offset == head.length) {
        _chunks.removeFirst();
        _offset = 0;
      }
    }
    return SpeechStreamFrame(pcm, size - filled);
  }
}

/// Allow silence for short producer gaps without turning a stalled synthesis
/// job into an unbounded silent playback. Real PCM resets the consecutive gap.
class SpeechStreamGapGuard {
  SpeechStreamGapGuard({this.maxSilenceMicros = defaultMaxSilenceMicros}) {
    if (maxSilenceMicros <= 0 || maxSilenceMicros > defaultMaxSilenceMicros) {
      throw ArgumentError('Invalid bounded streaming gap limit.');
    }
  }
  static const defaultMaxSilenceMicros = 1500000;
  final int maxSilenceMicros;
  int _silenceMicros = 0;
  int get silenceMicros => _silenceMicros;

  bool addSilence(int micros) {
    if (micros <= 0 || _silenceMicros + micros > maxSilenceMicros) {
      return false;
    }
    _silenceMicros += micros;
    return true;
  }

  void addAudio() {
    _silenceMicros = 0;
  }
}

/// Capability-gated state machine for `speech_stream_v1`. A validated
/// decision, negotiation, microphone handoff and device readiness must occur
/// before any frame is recorded. Padding counts toward the wire sample total.
class SpeechStreamDelivery {
  SpeechStreamDelivery({required this.id, this.maxSamples = 24000 * 60}) {
    if (!RegExp(r'^[0-9a-f]{1,32}$').hasMatch(id) ||
        maxSamples < 1 ||
        maxSamples > 24000 * 60) {
      throw ArgumentError('Invalid bounded streamed speech delivery.');
    }
  }
  static const maxChunks = 128;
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
  static const rate = 24000, chunkBytes = 960, maxBytes = rate * 60 * 2;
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
