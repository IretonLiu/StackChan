import 'dart:io';

import 'package:kiwi_companion/pet_backend/openrouter.dart';

/// Optional operator-initiated synthetic request. Credentials are read only
/// from the environment, never printed. This sends no personal conversation.
Future<void> main() async {
  final key = Platform.environment['KIWI_OPENROUTER_KEY'];
  final preset = Platform.environment['KIWI_OPENROUTER_PRESET'];
  if (key == null || key.isEmpty || preset == null || preset.isEmpty) {
    stderr.writeln('Set KIWI_OPENROUTER_KEY and KIWI_OPENROUTER_PRESET privately.');
    exitCode = 2;
    return;
  }
  final client = OpenRouterDecisionClient(preset: preset);
  try {
    final watch = Stopwatch()..start();
    final decision = await client.decide(apiKey: key, finalTranscript: 'Hello Kiwi.',
      allowRest: true, allowSpeech: true, inConversation: false);
    stdout.writeln('Validated decision: ${decision.name}; elapsed_ms=${watch.elapsedMilliseconds}');
  } on Object catch (error) {
    stderr.writeln('Synthetic provider request failed (${error.runtimeType}).');
    exitCode = 1;
  } finally { client.close(); }
}
