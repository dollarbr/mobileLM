import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobilelm/ffi/sd_ffi_bindings.dart';
import 'package:mobilelm/services/sd_weight_estimate.dart';

/// The estimate of a quantised weight footprint, checked against the C it claims
/// to describe.
///
/// ## Why this file reads a vendored header
///
/// [SdQuantTypes.layout] is a table of block sizes and type sizes. Written by
/// hand it would be a number in a Dart file that drifts from the ggml it is
/// supposed to describe, and it would drift **quietly**: the estimate would keep
/// producing plausible numbers, just wrong ones, and the only symptom would be a
/// phone that refuses a model it should have loaded.
///
/// So the first test below parses the `static_assert`s out of the vendored
/// `ggml-common.h`, evaluates the same expressions Dart does, and compares. If
/// someone updates the vendored ggml and a block size changes, this fails and
/// says which type moved.
///
/// The expressions are a fixed, known set — `sizeof(block_q4_K) == ...` and
/// nothing else — so this is a lookup with a parser in front of it, not a
/// general-purpose C evaluator.
void main() {
  // ── the table against the vendored ggml ──────────────────────────────────
  test('every block size and byte count matches the vendored ggml asserts', () {
    final header = File(
      'local_plugins/sd_flutter_android/android/src/main/cpp/'
      'stable-diffusion.cpp/ggml/src/ggml-common.h',
    );
    expect(header.existsSync(), isTrue,
        reason: 'the vendored ggml moved, and with it the numbers this table '
            'claims to describe — fix the path and re-read the asserts');

    final src = header.readAsStringSync();

    // Quantities the asserts are written in terms of.
    const half = 2; // sizeof(ggml_half)
    const qkK = 256;
    const qk = 32; // QK4_0 and friends
    const kScaleSize = 12;
    const floatSize = 4;
    const u16 = 2;
    const u32 = 4;

    /// `sizeof(block_X) == <expression>`, evaluated the way C would.
    final asserts = RegExp(
      r'sizeof\(block_(\w+)\)\s*==\s*([^\n]+),',
    ).allMatches(src);

    /// [name] -> bytes per block, straight from the assert.
    final fromC = <String, int>{};
    for (final m in asserts) {
      final name = m.group(1)!;
      var expr = m
          .group(2)!
          .replaceAll('sizeof(ggml_half)', '$half')
          .replaceAll('sizeof(uint16_t)', '$u16')
          .replaceAll('sizeof(int16_t)', '2')
          .replaceAll('sizeof(float)', '$floatSize')
          .replaceAll('sizeof(float2)', '8')
          .replaceAll('sizeof(ggml_fp16_t)', '2')
          .replaceAll('sizeof(ggml_bf16_t)', '2')
          .replaceAll('sizeof(uint8_t)', '1')
          .replaceAll('sizeof(uint32_t)', '$u32')
          .replaceAll('sizeof(int8_t)', '1')
          .replaceAll('K_SCALE_SIZE', '$kScaleSize')
          .replaceAll('QK_K', '$qkK')
          .replaceAllMapped(RegExp(r'QK\w+'), (_) => '$qk')
          .replaceAll('IQ3S_N_SCALE', '2');

      fromC[name] = _evalInts(expr);
    }

    expect(fromC.length, greaterThan(20),
        reason: 'the assert regex stopped matching — this test would then '
            'compare nothing and pass on an empty table');

    // Now compare each entry in the Dart table.
    // F32 and F16 are plain scalars — `sizeof(float)` and `sizeof(ggml_half)` —
    // so the header has no `block_` struct for either and no `static_assert` to
    // read. They are checked from those two sizes instead, just below.
    final expectedBlock = <QuantizationType, String>{
      QuantizationType.q4_0: 'q4_0',
      QuantizationType.q4_1: 'q4_1',
      QuantizationType.q5_0: 'q5_0',
      QuantizationType.q5_1: 'q5_1',
      QuantizationType.q8_0: 'q8_0',
      QuantizationType.q8_1: 'q8_1',
      QuantizationType.q2_k: 'q2_K',
      QuantizationType.q3_k: 'q3_K',
      QuantizationType.q4_k: 'q4_K',
      QuantizationType.q5_k: 'q5_K',
    };

    for (final e in SdQuantTypes.layout.entries) {
      final cName = expectedBlock[e.key];
      if (cName == null) continue;
      final cBytes = fromC['$cName'];
      expect(cBytes, isNotNull,
          reason: 'no static_assert found for block_$cName in the vendored '
              'header — the name changed upstream and this table is now '
              'quoting a block that may not exist');
      expect(e.value.bytes, cBytes,
          reason: 'block_$cName is ${cBytes}B per block in the vendored ggml '
              'and ${e.value.bytes}B here; the predicted footprint is off by '
              'the difference, on every model, silently');
    }

    // The two scalar types, from the sizes the asserts above already define.
    expect(SdQuantTypes.layout[QuantizationType.f16]!.bytes, half);
    expect(SdQuantTypes.layout[QuantizationType.f32]!.bytes, floatSize);
  });

  test('bits per element is what the block size says it is', () {
    // F16 is the anchor: the estimate scales everything against 16 bits.
    expect(SdQuantTypes.bitsPerElement(QuantizationType.f16), 16.0);
    expect(SdQuantTypes.bitsPerElement(QuantizationType.f32), 32.0);
    expect(SdQuantTypes.bitsPerElement(QuantizationType.q4_0), 4.5);
    expect(SdQuantTypes.bitsPerElement(QuantizationType.q8_0), 8.5);
    expect(SdQuantTypes.bitsPerElement(QuantizationType.q2_k), 2.625);
    expect(SdQuantTypes.bitsPerElement(QuantizationType.q8_k), 9.125);

    // The K-quants and the plain ones must not be confusable: Q4_K and Q4_0
    // carry the same 4.5 bits but a different block, and therefore a different
    // number of tensors survive unconverted. That difference is the whole reason
    // this table has two columns.
    expect(SdQuantTypes.layout[QuantizationType.q4_k]!.block,
        isNot(SdQuantTypes.layout[QuantizationType.q4_0]!.block));
  });

  // ── the estimate itself ─────────────────────────────────────────────────
  group('the estimate', () {
    // The real DreamShaper8_LCM: 2,133,804,992 bytes on disk, 1,132 tensors, all
    // F16, and 526 of them survive the conversion rule with a 32-element block.
    const arquivo = 2133804992;

    test('F16 predicts the file itself, because nothing is converted', () {
      final e = estimateSdWeights(
        fileBytes: arquivo,
        type: QuantizationType.f16,
        exemptFractionOverride: 1.0,
      );
      expect(e.predictedBytes, closeTo(arquivo, arquivo * 0.001));
      expect(e.predictedGb, closeTo(1.99, 0.01));
    });

    test('a fully-converted file predicts exactly bits/16', () {
      // No exempt tensors at all: the naive arithmetic, so the exempt fraction
      // is the only thing that can move this number off it.
      for (final t in SdQuantTypes.layout.keys) {
        if (t == QuantizationType.f16 || t == QuantizationType.f32) continue;
        final e = estimateSdWeights(
          fileBytes: 1600,
          type: t,
          exemptFractionOverride: 0.0,
        );
        expect(e.predictedBytes,
            closeTo(1600 * SdQuantTypes.bitsPerElement(t) / 16, 1),
            reason: '${t.name} with nothing exempt should be bits/16 of the '
                'file, and it is not');
      }
    });

    test('the exempt share makes the real prediction larger than the naive one',
        () {
      final k =
          estimateSdWeights(fileBytes: arquivo, type: QuantizationType.q4_k);
      final naive = arquivo * 4.5 / 16;
      expect(k.predictedBytes, greaterThan(naive * 1.2),
          reason: 'CLIP and the VAE stay F16, so the real cost is well above '
              'bits/16 of the file — an estimate that reported ${naive ~/ (1 << 20)} MB '
              'would tell a phone it fits when it does not');
    });

    test('K-quants exempt more than plain ones, on the same file', () {
      final plain =
          estimateSdWeights(fileBytes: arquivo, type: QuantizationType.q8_0);
      final k =
          estimateSdWeights(fileBytes: arquivo, type: QuantizationType.q8_k);
      expect(k.exemptFraction, greaterThan(plain.exemptFraction),
          reason: 'a 256-element block divides fewer of a real model’s tensor '
              'shapes than a 32-element one, so more of them are left alone');
      expect(k.predictedBytes, greaterThan(plain.predictedBytes));
    });

    test('heavier types always cost more, on the same file', () {
      final ordem = sdQuantChoicesByHeaviestFirst(fileBytes: arquivo);
      var anterior = double.infinity;
      for (final t in ordem) {
        final e = estimateSdWeights(fileBytes: arquivo, type: t);
        expect(e.predictedBytes, lessThanOrEqualTo(anterior + 1),
            reason: '${t.name} is out of order in the list, so the screen '
                'claims a cost that goes the wrong way');
        anterior = e.predictedBytes.toDouble();
      }
    });

    test('the A72 budget: F16 does not fit and Q4_K does', () {
      // maxModelBytes is 25% of physical RAM, which is the rule in
      // DeviceInfoService. A72: 4.78 GB.
      final budget = (4.78 * 0.25 * 1024 * 1024 * 1024).round();
      expect(
          estimateSdWeights(fileBytes: arquivo, type: QuantizationType.f16)
              .fitsIn(budget),
          isFalse,
          reason: 'this is the whole reason the option exists — 1.99 GB of '
              'weights against a 1.19 GB budget, and the card is filtered out '
              'of the model list before it can even be tapped');
      expect(
          estimateSdWeights(fileBytes: arquivo, type: QuantizationType.q4_k)
              .fitsIn(budget),
          isTrue);
    });

    test('a zero or absent size predicts zero rather than throwing', () {
      final e = estimateSdWeights(fileBytes: 0, type: QuantizationType.q4_k);
      expect(e.predictedBytes, 0);
      expect(e.fitsIn(1 << 30), isTrue);
    });
  });

  // ── the labels ──────────────────────────────────────────────────────────
  group('what the screen shows', () {
    test('every type has a label, and each one states its bit width', () {
      for (final t in SdQuantTypes.layout.keys) {
        final label = sdQuantLabel(t);
        expect(label, isNotEmpty);
        expect(label, contains('bits'),
            reason: '${t.name} is shown as "$label", which does not say how '
                'many bits it is — and Q4_0 and Q4_K are both 4.5');
      }
    });

    test('the footprint line says GB above a gigabyte and MB below', () {
      const big = 2133804992;
      final g = sdQuantFootprintLabel(
          estimateSdWeights(fileBytes: big, type: QuantizationType.f16),
          budgetBytes: 1 << 20);
      expect(g, contains('GB'));

      final m = sdQuantFootprintLabel(
          estimateSdWeights(fileBytes: big, type: QuantizationType.q2_k),
          budgetBytes: 1 << 40);
      expect(m, contains('MB'));
    });

    test('the footprint line says whether it fits, in both directions', () {
      const big = 2133804992;
      // 1 GB, not 2: F16 predicts 1.99 GB and would *fit* a 2 GB budget, so a
      // 2 GB ceiling made both directions say "cabe" and the test passed for
      // the wrong reason — which is how a check that cannot fail gets written.
      final dentro = sdQuantFootprintLabel(
          estimateSdWeights(fileBytes: big, type: QuantizationType.q4_k),
          budgetBytes: (4.78 * 0.25 * 1024 * 1024 * 1024).round());
      final fora = sdQuantFootprintLabel(
          estimateSdWeights(fileBytes: big, type: QuantizationType.f16),
          budgetBytes: 1 << 30);
      expect(dentro, contains('cabe'));
      expect(fora, contains('acima'));
    });

    test('the list is heaviest first and covers every type exactly once', () {
      final ordem = sdQuantChoicesByHeaviestFirst(fileBytes: 2133804992);
      expect(ordem.length, SdQuantTypes.layout.length);
      expect(ordem.toSet().length, ordem.length,
          reason: 'a duplicate means one type is offered twice and another '
              'never');
      expect(ordem.first, QuantizationType.f32,
          reason:
              'FP32 is the heaviest thing in the list and belongs at the top');
      expect(ordem.last, QuantizationType.q2_k,
          reason: 'Q2_K is the lightest and belongs at the bottom, where the '
              'affordable answer is');
    });
  });

  // ── the header reader ───────────────────────────────────────────────────
  group('reading a safetensors header', () {
    test('a header with no tensors yields null, not a zero', () async {
      final f = File('${Directory.systemTemp.path}/vazio.safetensors');
      await f.writeAsBytes(_safetensors({
        '__metadata__': {'format': 'pt'}
      }));
      expect(await safetensorsF16Bytes(f.path), isNull,
          reason: 'a zero would be read as "this model weighs nothing" and the '
              'screen would offer a 0 MB estimate');
      await f.delete();
    });

    test('a real header sums the data offsets', () async {
      final f = File('${Directory.systemTemp.path}/ok.safetensors');
      await f.writeAsBytes(_safetensors({
        'unet.w': {
          'dtype': 'F16',
          'shape': [4, 4],
          'data_offsets': [0, 128],
        },
        'clip.w': {
          'dtype': 'F16',
          'shape': [2],
          'data_offsets': [128, 132],
        },
      }));
      expect(await safetensorsF16Bytes(f.path), 132);
      await f.delete();
    });

    test('a file that is not safetensors yields null instead of throwing',
        () async {
      final f = File('${Directory.systemTemp.path}/nao.safetensors');
      await f.writeAsBytes(List<int>.filled(64, 0xAB));
      expect(await safetensorsF16Bytes(f.path), isNull);
      await f.delete();
    });

    test('a path that does not exist yields null instead of throwing',
        () async {
      expect(
          await safetensorsF16Bytes('/nao/existe/modelo.safetensors'), isNull);
    });

    test('an absurd header length is refused before the read', () async {
      final f = File('${Directory.systemTemp.path}/gigante.safetensors');
      final bytes = List<int>.filled(8, 0);
      // Little-endian u64 of 2^40 — 1 TB of "header".
      bytes[0] = 0x00;
      bytes[1] = 0x00;
      bytes[2] = 0x00;
      bytes[3] = 0x00;
      bytes[4] = 0x00;
      bytes[5] = 0x10;
      await f.writeAsBytes(bytes);
      expect(await safetensorsF16Bytes(f.path), isNull,
          reason: 'an 8-byte file that claims a terabyte header must not make '
              'this allocate');
      await f.delete();
    });
  });
}

/// Serialises [body] as the JSON part of a safetensors file, with the 8-byte
/// little-endian length prefix the format uses.
List<int> _safetensors(Map<String, Object?> body) {
  final json = _json(body);
  final out = <int>[0, 0, 0, 0, 0, 0, 0, 0];
  for (var i = 0; i < 8; i++) {
    out[i] = (json.length >> (8 * i)) & 0xff;
  }
  out.addAll(json.codeUnits);
  return out;
}

String _json(Object? v) {
  if (v is Map) {
    final inner =
        v.entries.map((e) => '${_json(e.key)}:${_json(e.value)}').join(',');
    return '{$inner}';
  }
  if (v is List) return '[${v.map(_json).join(',')}]';
  if (v is String) {
    final sb = StringBuffer('"');
    for (final c in v.codeUnits) {
      if (c == 0x22) {
        sb.write(r'\"');
      } else if (c == 0x5c) {
        sb.write(r'\\');
      } else {
        sb.writeCharCode(c);
      }
    }
    sb.write('"');
    return sb.toString();
  }
  return '$v';
}

/// Evaluates an integer expression built only from `+`, `-`, `*`, `/`, `(` and
/// `)` — which is all the `static_assert`s in that header contain.
int _evalInts(String expr) {
  var s = expr.trim();
  // Only the whole-expression integer value matters; the asserts never compare
  // two sides, so anything after a relational operator is dropped.
  s = s.replaceAll(RegExp(r'[<>]=?'), '');
  if (!RegExp(r'^[\d\s+\-*/()]+$').hasMatch(s)) {
    throw FormatException('não é uma expressão aritmética: $expr');
  }
  return _Parser(s).run();
}

class _Parser {
  _Parser(this.s);

  final String s;
  int i = 0;

  int run() {
    final v = _expr();
    return v;
  }

  void _ws() {
    while (i < s.length && s[i] == ' ') {
      i++;
    }
  }

  int _expr() {
    var v = _term();
    while (true) {
      _ws();
      if (i < s.length && s[i] == '+') {
        i++;
        v += _term();
      } else if (i < s.length && s[i] == '-') {
        i++;
        v -= _term();
      } else {
        return v;
      }
    }
  }

  int _term() {
    var v = _atom();
    while (true) {
      _ws();
      if (i < s.length && s[i] == '*') {
        i++;
        v *= _atom();
      } else if (i < s.length && s[i] == '/') {
        i++;
        v ~/= _atom();
      } else {
        return v;
      }
    }
  }

  int _atom() {
    _ws();
    if (i < s.length && s[i] == '(') {
      i++;
      final v = _expr();
      _ws();
      if (i < s.length && s[i] == ')') i++;
      return v;
    }
    final start = i;
    while (i < s.length && s[i].contains(RegExp(r'[0-9]'))) {
      i++;
    }
    if (start == i) throw FormatException('esperava um número em: $s');
    return int.parse(s.substring(start, i));
  }
}
