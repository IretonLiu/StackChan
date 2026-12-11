import 'dart:io';

import 'package:crypto/crypto.dart';

/// Candidate model builds verified against pinned local digests. Hashes are an
/// integrity check, not proof of upstream authenticity; distribution, updates
/// and an independently verified manifest still need a production design.
const zipformerModelHashes = <String, String>{
  'encoder-epoch-99-avg-1.int8.onnx':
      '3810755ce7c3ab26b42a8bcf39d191308fa27fb0f53358823ba46141d03b7eb3',
  'decoder-epoch-99-avg-1.int8.onnx':
      '21e2a2acd961b3ac72f55be2f10f1a285e1b0b0ba010d7c0b6eab141411b163c',
  'joiner-epoch-99-avg-1.int8.onnx':
      'e085d73b593cf9b0707f370dbd656d58327d3fe36d80d849202ef81df02cb01e',
  'tokens.txt':
      '49e3c2646595fd907228b3c6787069658f67b17377c60aeb8619c4551b2316fb',
};
const kokoroInt8ModelHashes = <String, String>{
  'model.int8.onnx':
      '75635ea3b85a32d00094dcdd61a258aba87c160f7c264c304a7b3ae9d734195e',
  'voices.bin':
      '1c5a5b983d3d50d8586d437a51f3faa2da7919ce76a013c081e65671a3447c29',
  'tokens.txt':
      '6ebb6bb288f20f3ae8d004d3c2ca27697da27c037d75e81a60e2a6a663f95425',
  'lexicon-gb-en.txt':
      'c4cbb37316f62210dff52718a7afcaae24f50c032cc75ab47ae67b831d1049e7',
};
const kokoroModelHashes = <String, String>{
  'model.onnx':
      'b40f62b166ac8164b0627ef48a0b358eda0985e272fb03ef5252e7206305da11',
  'voices.bin':
      '1c5a5b983d3d50d8586d437a51f3faa2da7919ce76a013c081e65671a3447c29',
  'tokens.txt':
      '6ebb6bb288f20f3ae8d004d3c2ca27697da27c037d75e81a60e2a6a663f95425',
  'lexicon-gb-en.txt':
      'c4cbb37316f62210dff52718a7afcaae24f50c032cc75ab47ae67b831d1049e7',
};

Future<void> verifyModelFiles(
  String directory,
  Map<String, String> hashes,
) async {
  final root = Directory(directory).absolute.path;
  for (final entry in hashes.entries) {
    if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(entry.key) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(entry.value)) {
      throw const FormatException('Invalid model manifest.');
    }
    final path = '$root/${entry.key}';
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FormatException('Model file missing: ${entry.key}');
    }
    final file = File(path);
    final length = await file.length();
    if (length <= 0 || length > 512 * 1024 * 1024) {
      throw const FormatException('Invalid model file.');
    }
    final digest = (await sha256.bind(file.openRead()).first).toString();
    if (digest != entry.value) {
      throw const FormatException('Model integrity check failed.');
    }
  }
}
