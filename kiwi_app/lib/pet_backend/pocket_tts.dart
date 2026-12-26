import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

/// Platform-independent Pocket TTS boundary. Implementations stream raw
/// 24 kHz mono float samples generated entirely on the phone.
abstract interface class PocketTtsClient {
  /// Verify/load the graphs from [directory] and return the placement string.
  Future<String> load(String directory);

  /// Start one bounded synthesis request. Chunks are delivered as raw samples.
  Stream<Float32List> synthesizeStream({
    required int requestId,
    required String text,
    required String voice,
  });

  /// Ask the native worker to stop [requestId] at its next safe frame boundary.
  void cancel(int requestId);

  void close();
}

/// Method-channel bridge to KiwiPocketTtsBridge.kt (LiteRT CompiledModel).
///
/// The native side performs no audio playback and logs no speech text. Each
/// request has a monotonically increasing id so late/cancelled events are
/// ignored by the caller.
class PlatformPocketTts implements PocketTtsClient {
  PlatformPocketTts({MethodChannel? channel})
    : _methods = channel ?? const MethodChannel('kiwi/pocket_tts') {
    _methods.setMethodCallHandler(_handleNativeCall);
  }

  final MethodChannel _methods;
  final Map<int, StreamController<Float32List>> _active = {};
  bool _closed = false;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method != 'event') return null;
    final raw = call.arguments;
    if (raw is! Map) return null;
    final event = Map<String, Object?>.from(raw);
    final id = event['id'];
    if (id is! int) return null;
    final controller = _active[id];
    if (controller == null || controller.isClosed) return null;
    switch (event['type']) {
      case 'chunk':
        final bytes = event['samples'];
        if (bytes is! Uint8List ||
            bytes.length.isOdd ||
            bytes.length % 4 != 0) {
          _fail(id, const FormatException('Invalid Pocket TTS sample chunk.'));
          return null;
        }
        controller.add(_decodeFloat32(bytes));
      case 'done':
        _active.remove(id);
        debugPrint(
          'KIWI_TIMING: pocket_stream_done first_audio_ms=${event['first_audio_ms']} '
          'ms=${event['ms']} chunks=${event['chunks']} frames=${event['frames']}',
        );
        unawaited(controller.close());
      case 'cancelled':
        _active.remove(id);
        unawaited(controller.close());
      case 'error':
        final message = event['message'];
        _fail(
          id,
          FormatException(
            message is String && message.isNotEmpty
                ? message
                : 'Pocket TTS failed.',
          ),
        );
    }
    return null;
  }

  void _fail(int id, Object error, [StackTrace? stack]) {
    final controller = _active.remove(id);
    if (controller == null) return;
    if (!controller.isClosed) {
      controller.addError(error, stack);
      unawaited(controller.close());
    }
  }

  static Float32List _decodeFloat32(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    final samples = Float32List(bytes.length ~/ 4);
    for (var i = 0; i < samples.length; i++) {
      samples[i] = data.getFloat32(i * 4, Endian.little);
    }
    return samples;
  }

  @override
  Future<String> load(String directory) async {
    if (_closed) throw StateError('Pocket TTS bridge is closed.');
    try {
      final result = await _methods.invokeMethod<dynamic>('load', {
        'directory': directory,
      });
      if (result is! Map || result['placements'] is! String) {
        throw const FormatException('Pocket TTS load failed.');
      }
      debugPrint('KIWI_TTS: pocket_loaded ${result['placements']}');
      return result['placements'] as String;
    } on PlatformException catch (error) {
      throw FormatException(
        'Pocket TTS load failed (${error.code}): ${error.message ?? 'native error'}',
      );
    }
  }

  @override
  Stream<Float32List> synthesizeStream({
    required int requestId,
    required String text,
    required String voice,
  }) {
    if (_closed) {
      return Stream.error(StateError('Pocket TTS bridge is closed.'));
    }
    final controller = StreamController<Float32List>();
    _active[requestId] = controller;
    controller.onCancel = () {
      if (_active.remove(requestId) != null && !_closed) {
        unawaited(
          _methods
              .invokeMethod<void>('cancel', {'id': requestId})
              .catchError((Object _) {}),
        );
      }
    };
    unawaited(
      _methods
          .invokeMethod<void>('synthesize', {
            'id': requestId,
            'text': text,
            'voice': voice,
          })
          .catchError((Object error) {
            _fail(
              requestId,
              FormatException('Pocket TTS could not start: $error'),
            );
          }),
    );
    return controller.stream;
  }

  @override
  void cancel(int requestId) {
    if (_closed) return;
    // Keep the request active and the consumer busy until the native worker
    // acknowledges cancellation at a frame boundary and emits its terminal
    // event. Closing the Dart stream early could let another request race the
    // still-running native job (BUSY).
    unawaited(
      _methods
          .invokeMethod<void>('cancel', {'id': requestId})
          .catchError((Object _) {}),
    );
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final entry in _active.entries) {
      if (!entry.value.isClosed) unawaited(entry.value.close());
      unawaited(
        _methods
            .invokeMethod<void>('cancel', {'id': entry.key})
            .catchError((Object _) {}),
      );
    }
    _active.clear();
    _methods.setMethodCallHandler(null);
    unawaited(_methods.invokeMethod<void>('close').catchError((Object _) {}));
  }
}
