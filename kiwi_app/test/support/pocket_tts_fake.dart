import 'dart:async';
import 'dart:typed_data';

import 'package:kiwi_companion/pet_backend/pocket_tts.dart';

typedef PocketSynthHandler = Stream<Float32List> Function(
  int requestId,
  String text,
  String voice,
);

class FakePocketTts implements PocketTtsClient {
  FakePocketTts({this.onSynthesize});

  PocketSynthHandler? onSynthesize;
  String? loadedDirectory;
  int loadCalls = 0;
  bool closed = false;
  final requests = <({int id, String text, String voice})>[];
  final cancelled = <int>[];
  final Map<int, StreamController<Float32List>> _controllers = {};

  @override
  Future<String> load(String directory) async {
    loadCalls++;
    loadedDirectory = directory;
    return 'lm:GPU dectx:GPU dec:GPU';
  }

  @override
  Stream<Float32List> synthesizeStream({
    required int requestId,
    required String text,
    required String voice,
  }) {
    requests.add((id: requestId, text: text, voice: voice));
    final handler = onSynthesize;
    if (handler != null) {
      final stream = handler(requestId, text, voice);
      return stream;
    }
    return Stream.value(Float32List.fromList([0.1, -0.1, 0.2, -0.2]));
  }

  StreamController<Float32List> controlled(int requestId) {
    final controller = StreamController<Float32List>();
    _controllers[requestId] = controller;
    onSynthesize = (_, _, _) => controller.stream;
    return controller;
  }

  @override
  void cancel(int requestId) {
    cancelled.add(requestId);
    final controller = _controllers.remove(requestId);
    if (controller != null && !controller.isClosed) {
      unawaited(controller.close());
    }
  }

  @override
  void close() {
    closed = true;
    for (final controller in _controllers.values) {
      if (!controller.isClosed) unawaited(controller.close());
    }
    _controllers.clear();
  }
}
