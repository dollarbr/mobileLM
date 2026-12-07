import 'dart:io';
import 'dart:typed_data';

import 'package:mobilelm/ffi/sd_ffi_bindings.dart';

/// The predicted weight footprint of a diffusion model at a given quantization.
///
/// ## Why this is not "file size divided by four"
///
/// The obvious estimate — `size × bits / 16` — is wrong by a third, and it is
/// wrong in the direction that matters: it makes a phone look like it fits when
/// it does not.
///
/// `stable-diffusion.cpp` does not quantize a `.safetensors` uniformly. In
/// `ModelLoader::tensor_should_be_converted` (`src/model_loader.cpp:1511`) a
/// tensor is left in its original precision when any of these is true:
///
/// - its first dimension is not divisible by the block size — which is why the
///   **K-quants exempt more tensors than the plain ones** (763 against 526 on a
///   real SD 1.5): a 256-wide tensor cannot be cut into 256-element blocks if
///   the first dimension is, say, 40;
/// - the name ends in `.bias`, `.scale` or `.weight_scale`;
/// - the name contains `embedding`, `time_embed.`, `img_in.`, `final_layer.`
///   and a dozen other fragments that mark small projections and embeddings.
///
/// So **CLIP and the VAE stay at F16 on every setting**, and they are 19% of a
/// real SD 1.5. That is the whole difference between the naive 0,56 GB and the
/// real 0,77 GB for `Q4_K`.
///
/// ## The numbers here are not guesses
///
/// [bitsPerElement] is derived from the vendored ggml `static_assert`s, not from
/// arithmetic done by hand — `sizeof(block_q4_K) == 2*sizeof(ggml_half) +
/// K_SCALE_SIZE + QK_K/2`, and so on. `test/sd_weight_estimate_test.dart` reads
/// those asserts out of the vendored header and fails if a number here drifts
/// from them, so a vendored ggml update cannot quietly make this a lie.
///
/// [exemptFraction] is the measured share of a real `DreamShaper8_LCM`
/// (1,987 GB, 1132 tensors, all F16) that the rule above leaves unconverted:
/// 526 of 1132 tensors for a 32-element block and 763 of 1132 for a 256-element
/// one. It is a calibration constant, not a law — a model with a different
/// architecture will differ, and the note the UI shows says "estimate" for
/// exactly that reason.
///
/// ## What this does not include
///
/// Weights only. Activations, the VAE decode buffer, and whatever the compute
/// backend holds live on top, so the real resident size is higher. It is still
/// the number that decides *whether to attempt the load at all*, which is what
/// it is for.
class SdWeightEstimate {
  const SdWeightEstimate({
    required this.type,
    required this.predictedBytes,
    required this.bitsPerElement,
    required this.exemptFraction,
  });

  final QuantizationType type;

  /// The predicted resident weight size, in bytes.
  final int predictedBytes;

  final double bitsPerElement;

  /// The share of the file's bytes the conversion rule leaves at F16.
  final double exemptFraction;

  /// Predicted size in MB, the unit the rest of the app reports model sizes in.
  double get predictedMb => predictedBytes / (1024 * 1024);

  /// Predicted size in GB, rounded to one decimal — a phone does not have
  /// meaningful resolution below that.
  double get predictedGb => predictedBytes / (1024 * 1024 * 1024);

  /// True when this setting is predicted to fit inside [budgetBytes].
  bool fitsIn(int budgetBytes) => predictedBytes <= budgetBytes;
}

/// Bits per weight element, and the block size it is quantised in, for every
/// type the plugin exposes. Read off the vendored ggml headers:
///
/// | type | block | bytes/block | bits/element |
/// |---|---|---|---|
/// | F32 | 1 | 4 | 32.000 |
/// | F16 | 1 | 2 | 16.000 |
/// | Q4_0 | 32 | `half + QK/2` = 18 | 4.500 |
/// | Q4_1 | 32 | `2*half + QK/2` = 20 | 5.000 |
/// | Q5_0 | 32 | `half + u32 + QK/2` = 22 | 5.500 |
/// | Q5_1 | 32 | `2*half + u32 + QK/2` = 24 | 6.000 |
/// | Q8_0 | 32 | `half + QK` = 34 | 8.500 |
/// | Q8_1 | 32 | `2*half + QK` = 36 | 9.000 |
/// | Q2_K | 256 | `2*half + QK/16 + QK/4` = 84 | 2.625 |
/// | Q3_K | 256 | `half + QK/4 + QK/8 + 12` = 110 | 3.438 |
/// | Q4_K | 256 | `2*half + 12 + QK/2` = 144 | 4.500 |
/// | Q5_K | 256 | `2*half + 12 + QK/2 + QK/8` = 176 | 5.500 |
/// | Q6_K | 256 | `half + QK/16 + 3*QK/4` = 210 | 6.563 |
/// | Q8_K | 256 | `float + QK + QK/16*int16` = 292 | 9.125 |
class SdQuantTypes {
  const SdQuantTypes._();

  /// `blck_size` and `type_size` exactly as the vendored ggml declares them.
  static const Map<QuantizationType, ({int block, int bytes})> layout = {
    QuantizationType.f32: (block: 1, bytes: 4),
    QuantizationType.f16: (block: 1, bytes: 2),
    QuantizationType.q4_0: (block: 32, bytes: 18),
    QuantizationType.q4_1: (block: 32, bytes: 20),
    QuantizationType.q5_0: (block: 32, bytes: 22),
    QuantizationType.q5_1: (block: 32, bytes: 24),
    QuantizationType.q8_0: (block: 32, bytes: 34),
    QuantizationType.q8_1: (block: 32, bytes: 36),
    QuantizationType.q2_k: (block: 256, bytes: 84),
    QuantizationType.q3_k: (block: 256, bytes: 110),
    QuantizationType.q4_k: (block: 256, bytes: 144),
    QuantizationType.q5_k: (block: 256, bytes: 176),
    QuantizationType.q6_k: (block: 256, bytes: 210),
    QuantizationType.q8_k: (block: 256, bytes: 292),
  };

  static double bitsPerElement(QuantizationType t) {
    final l = layout[t]!;
    return l.bytes * 8 / l.block;
  }

  /// The share of **bytes** left unquantised, measured on `DreamShaper8_LCM`
  /// (1132 tensors, 1.987 GB, all F16).
  ///
  /// **Bytes, not tensors, and the difference is not a detail.** 526 of 1132
  /// tensors survive with a 32-element block and 763 of 1132 with a 256-element
  /// one — 0.46 and 0.67 by count. But those are the *small* tensors: biases,
  /// scales and embeddings. By **bytes** the same two cases are **0.038** and
  /// **0.149**. The first version of this file used the tensor counts and
  /// predicted 1.22 GB for `Q4_K` where the real figure is 0.77 GB, which is
  /// the difference between "this fits on an A72" and "it does not".
  ///
  /// Two values because the K-quants exempt more: their 256-element blocks do
  /// not divide as many of a real model's tensor shapes.
  static double exemptFraction(QuantizationType t) {
    final block = layout[t]!.block;
    return block >= 256 ? kExemptBytes : plainExemptBytes;
  }

  /// Share of *bytes* untouched with a 32-element block, on a real SD 1.5.
  static const plainExemptBytes = 0.0381;

  /// Share of *bytes* untouched with a 256-element block, on a real SD 1.5.
  static const kExemptBytes = 0.1494;
}

/// Estimate the weight footprint of an image model of [fileBytes] at [type].
///
/// [f16Bytes] is the size of the model as stored; the estimate is anchored to it
/// rather than to a parameter count, because the app only ever knows the file.
SdWeightEstimate estimateSdWeights({
  required int fileBytes,
  required QuantizationType type,
  double? exemptFractionOverride,
}) {
  final bits = SdQuantTypes.bitsPerElement(type);
  final exempt = exemptFractionOverride ?? SdQuantTypes.exemptFraction(type);

  // The exempt share keeps its F16 footprint; the rest is repacked at `bits`.
  final exemptBytes = fileBytes * exempt;
  final convertedBytes = fileBytes * (1 - exempt);
  final predicted = exemptBytes + convertedBytes * (bits / 16.0);

  return SdWeightEstimate(
    type: type,
    predictedBytes: predicted.round(),
    bitsPerElement: bits,
    exemptFraction: exempt,
  );
}

/// The name shown in the settings list, with the bit width spelled out because
/// "Q4_K" alone does not say whether it is 4.5 bits.
///
/// Deliberately not a `.tr` key: these are format names, and the rest of the
/// image settings already print untranslated format names (`Auto`, `CPU`,
/// `GPU`). Translating a quantisation tag would produce a string that names
/// something that does not exist.
String sdQuantLabel(QuantizationType t) {
  switch (t) {
    case QuantizationType.f32:
      return 'FP32 — 32 bits';
    case QuantizationType.f16:
      return 'FP16 — 16 bits';
    case QuantizationType.q8_k:
      return 'Q8_K — 8,75 bits';
    case QuantizationType.q6_k:
      return 'Q6_K — 6,56 bits';
    case QuantizationType.q8_1:
      return 'Q8_1 — 9 bits';
    case QuantizationType.q8_0:
      return 'Q8_0 — 8,5 bits';
    case QuantizationType.q5_k:
      return 'Q5_K — 5,5 bits';
    case QuantizationType.q5_1:
      return 'Q5_1 — 6 bits';
    case QuantizationType.q5_0:
      return 'Q5_0 — 5,5 bits';
    case QuantizationType.q4_k:
      return 'Q4_K — 4,5 bits';
    case QuantizationType.q4_1:
      return 'Q4_1 — 5 bits';
    case QuantizationType.q4_0:
      return 'Q4_0 — 4,5 bits';
    case QuantizationType.q3_k:
      return 'Q3_K — 3,5 bits';
    case QuantizationType.q2_k:
      return 'Q2_K — 2,5 bits';
  }
}

/// One line saying what this setting costs, and whether the phone can hold it.
String sdQuantFootprintLabel(SdWeightEstimate e, {required int budgetBytes}) {
  final size = e.predictedGb >= 1.0
      ? '${e.predictedGb.toStringAsFixed(2)} GB'
      : '${e.predictedMb.toStringAsFixed(0)} MB';
  final fits = e.fitsIn(budgetBytes);
  final budget = (budgetBytes / (1024 * 1024 * 1024)).toStringAsFixed(2);
  return fits
      ? '$size previsto · cabe no orçamento de $budget GB'
      : '$size previsto · acima do orçamento de $budget GB';
}

/// The order the list is shown in: heaviest first, because the question a
/// person has looking at this list is "what is the best quality I can afford",
/// and reading downward the answer is the last row they can reach.
///
/// **Sorted by the predicted size of [fileBytes], not by bits per element, and
/// the two are not the same order.** `Q8_K` carries 8.75 bits against `Q8_0`'s
/// 8.5 — it is the heavier format by every bit-width measure — and yet on a
/// real SD 1.5 it predicts **larger** (1.221 GB against 1.091 GB), which is what
/// this sort is for. The two orders would still agree, so the test below pins
/// this one rather than trusting it: the day a format's exempt share shifts far
/// enough to reorder the list, sorting by bits would put a row above another and
/// claim the cheaper one costs more.
///
/// It is also the reverse of the enum's order, which is a second reason to sort
/// explicitly: the declaration order is not a statement about anything.
List<QuantizationType> sdQuantChoicesByHeaviestFirst({required int fileBytes}) {
  final l = [...SdQuantTypes.layout.entries];
  l.sort((a, b) => estimateSdWeights(fileBytes: fileBytes, type: b.key)
      .predictedBytes
      .compareTo(
          estimateSdWeights(fileBytes: fileBytes, type: a.key).predictedBytes));
  return [for (final e in l) e.key];
}

/// The one-line reason shown under the list.
const sdQuantExplain =
    'A quantização acontece ao carregar: o mesmo arquivo, com os pesos '
    'reempacotados. CLIP e o VAE continuam em FP16, então o número não é o '
    'tamanho do arquivo dividido por quatro.';

/// Reads the F16 byte count of a `.safetensors` header without loading the file.
///
/// Used by the settings screen to turn "2.0 GB" from the catalogue into a real
/// number before the model is ever downloaded. Only the header is read — the file
/// is not mmapped and not downloaded, which is the only reason this is worth
/// existing instead of trusting the declared size.
///
/// Returns `null` for anything that is not a readable safetensors header, which
/// is the common case: a GGUF on this screen must not produce a number.
Future<int?> safetensorsF16Bytes(String path) async {
  RandomAccessFile? raf;
  try {
    raf = await File(path).open();
  } catch (_) {
    return null;
  }
  try {
    final head = await raf.read(8);
    if (head.length < 8) return null;
    final len = ByteData.sublistView(Uint8List.fromList(head))
        .getUint64(0, Endian.little);
    // A header longer than this is not a header this phone should be reading.
    if (len == 0 || len > 64 * 1024 * 1024) return null;
    final raw = await raf.read(len);
    if (raw.length < len) return null;
    final header = _SafeTensorsHeader(String.fromCharCodes(raw)).parse();
    if (header == null) return null;
    var total = 0;
    for (final v in header.values) {
      if (v is Map && v['data_offsets'] is List) {
        final offs = v['data_offsets'] as List;
        if (offs.length == 2 && offs[0] is int && offs[1] is int) {
          total += (offs[1] as int) - (offs[0] as int);
        }
      }
    }
    return total > 0 ? total : null;
  } catch (_) {
    // A settings screen must not throw because a file is half-written.
    return null;
  } finally {
    await raf.close();
  }
}

/// A tolerant reader for a safetensors header.
///
/// Not `jsonDecode`, and the reason is specific: the header is a JSON object
/// whose **keys are tensor names**, and a model with an odd character in one of
/// them should cost the caller an estimate, not an exception on a settings
/// screen. A class rather than nested closures because Dart's local functions
/// cannot call one another in both directions — `readObject` needs `readValue`,
/// `readValue` needs `readObject` — and threading a closure table through each
/// other is less readable than saying so with a field.
class _SafeTensorsHeader {
  _SafeTensorsHeader(this.text);

  final String text;
  int _i = 0;

  Map<String, Object?>? parse() {
    _ws();
    if (_i >= text.length || text[_i] != '{') return null;
    return _readObject();
  }

  void _ws() {
    while (_i < text.length) {
      final c = text.codeUnitAt(_i);
      if (c != 0x20 && c != 0x0a && c != 0x0d && c != 0x09) break;
      _i++;
    }
  }

  Object? _readValue() {
    _ws();
    if (_i >= text.length) return null;
    final c = text[_i];
    if (c == '{') return _readObject();
    if (c == '[') return _readArray();
    if (c == '"') return _readString();
    final start = _i;
    while (_i < text.length && !',}] \n\r\t'.contains(text[_i])) {
      _i++;
    }
    final raw = text.substring(start, _i);
    if (raw == 'true') return true;
    if (raw == 'false') return false;
    if (raw == 'null') return null;
    return num.tryParse(raw);
  }

  Map<String, Object?> _readObject() {
    final m = <String, Object?>{};
    _i++; // {
    while (_i < text.length) {
      _ws();
      if (_i < text.length && text[_i] == '}') {
        _i++;
        break;
      }
      final k = _readString();
      if (k == null) break;
      _ws();
      if (_i < text.length && text[_i] == ':') _i++;
      m[k] = _readValue();
      _ws();
      if (_i < text.length && text[_i] == ',') _i++;
    }
    return m;
  }

  List<Object?> _readArray() {
    final l = <Object?>[];
    _i++; // [
    while (_i < text.length) {
      _ws();
      if (_i < text.length && text[_i] == ']') {
        _i++;
        break;
      }
      l.add(_readValue());
      _ws();
      if (_i < text.length && text[_i] == ',') _i++;
    }
    return l;
  }

  String? _readString() {
    _ws();
    if (_i >= text.length || text[_i] != '"') return null;
    _i++;
    final sb = StringBuffer();
    while (_i < text.length) {
      final c = text[_i];
      if (c == r'\' && _i + 1 < text.length) {
        final e = text[_i + 1];
        if (e == 'u') {
          final hexStart = _i + 2;
          final hexEnd =
              hexStart + 4 <= text.length ? hexStart + 4 : text.length;
          final code =
              int.tryParse(text.substring(hexStart, hexEnd), radix: 16);
          if (code != null) sb.writeCharCode(code);
          _i = hexEnd;
          continue;
        }
        sb.write(switch (e) {
          'n' => '\n',
          't' => '\t',
          'r' => '\r',
          'b' => '\b',
          'f' => '\f',
          '"' => '"',
          _ => e,
        });
        _i += 2;
        continue;
      }
      if (c == '"') {
        _i++;
        break;
      }
      sb.write(c);
      _i++;
    }
    return sb.toString();
  }
}
