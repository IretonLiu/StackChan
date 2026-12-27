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

/// Locally converted from the pinned FP32 model: FP16 storage, FP32 compute.
const kokoroFp16ModelHashes = <String, String>{
  'model.fp16.onnx':
      'd7fb45f9d011d03c626486529c9aacb0c7f138c1810a660c4885c45434ab2084',
  'voices.bin':
      '1c5a5b983d3d50d8586d437a51f3faa2da7919ce76a013c081e65671a3447c29',
  'tokens.txt':
      '6ebb6bb288f20f3ae8d004d3c2ca27697da27c037d75e81a60e2a6a663f95425',
  'lexicon-gb-en.txt':
      'c4cbb37316f62210dff52718a7afcaae24f50c032cc75ab47ae67b831d1049e7',
};

/// Pocket TTS LiteRT graphs and host assets (Kyutai, CC-BY-4.0/CC0).
/// These files live under the app's Pocket directory, normally the sibling
/// `pocket-tts` folder next to the saved TTS model directory. The SEANet graph
/// is the verified 16-frame streaming export with 8 frames of left context.
const pocketTtsModelHashes = <String, String>{
  'pt_flowlm_fused_fp16.tflite':
      '3e9297e8c997226941b6d21149e7dec96168e08207a07e5a5d972da7d85574a7',
  'pt_flowlm_prefill_fp16.tflite':
      'a88a0464d72fc91dfb8f2f10cf9403ab79109ce40710b9788e8179f85a68176e',
  'pt_mimi_dec_tx_fp16.tflite':
      'ec2ecedb480119f4bbfa1a75c7c7d18cc19e76bf4470ada77d20b40f917ea9ed',
  'pt_mimi_deconly_fp16.tflite':
      '75944c2c3b779bbff18cf8e46fa580eef900b5ff8136c95fca5dbbe2ce92409e',
  'pt_embed_f16.bin':
      '82c06e512863fc5b45b14e55e55a911fa2bede6df50e2a7472206af74fc0ac78',
  'pt_input_linear_f32.bin':
      '5f4738bbdba5b4c75ab64c5dfae1e37b884b5e1c7f93c0a1d487dcd5250f17fb',
  'pt_bos_input_f32.bin':
      '184ae4fee2f3c629cc9908a351c8152204c5c076ea1ceae36c23badf8e7cacc8',
  'pt_neutral_latent_f32.bin':
      'd5f0df1e55dcfcc01ab1f9e7ec41e799bad751911e3adda7f3833cfb7d0aa596',
  'pt_tokenizer.tsv':
      '459022ec19619b30fa5cc807c2c756bf19cbfc14571e64f9fe51e20807a33092',
  'pt_voice_alba.bin':
      'f0f15ebfae5aa690ed3a3f25b478198d1892bd3022f39ca738ced07fcaec8e7b',
};

Map<String, String> kokoroHashesForModel(String modelFile) =>
    switch (modelFile) {
      'model.onnx' => kokoroModelHashes,
      'model.int8.onnx' => kokoroInt8ModelHashes,
      'model.fp16.onnx' => kokoroFp16ModelHashes,
      _ => throw const FormatException('Unsupported Kokoro model.'),
    };

typedef ModelFileHasher = Future<Map<String, String>> Function(
  String directory,
  List<String> names,
);

Future<void> verifyModelFiles(
  String directory,
  Map<String, String> hashes, {
  ModelFileHasher? hashesOfFiles,
}) async {
  final root = Directory(directory).absolute.path;
  for (final entry in hashes.entries) {
    if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(entry.key) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(entry.value)) {
      throw const FormatException('Invalid model manifest.');
    }
  }
  for (final entry in hashes.entries) {
    final path = '$root/${entry.key}';
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FormatException('Model file missing: ${entry.key}');
    }
    final length = await File(path).length();
    if (length <= 0 || length > 512 * 1024 * 1024) {
      throw const FormatException('Invalid model file.');
    }
  }
  if (hashesOfFiles != null) {
    final digests = await hashesOfFiles(root, hashes.keys.toList());
    if (digests.length != hashes.length) {
      throw const FormatException('Incomplete model verification.');
    }
    for (final entry in hashes.entries) {
      if (digests[entry.key] != entry.value) {
        throw const FormatException('Model integrity check failed.');
      }
    }
    return;
  }
  for (final entry in hashes.entries) {
    final file = File('$root/${entry.key}');
    final digest = (await sha256.bind(file.openRead()).first).toString();
    if (digest != entry.value) {
      throw const FormatException('Model integrity check failed.');
    }
  }
}
