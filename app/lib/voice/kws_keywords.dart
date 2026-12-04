// \u5185\u7f6e\u6025\u505c\u8bcd\u7684\u97f3\u7d20\u4e0e\u5b57\u4e0e\u62fc\u97f3\u7684\u5bf9\u7167\uff08Batch 4 \u00a78.2\uff09\u3002
//
// \u8fd9\u91cc\u53ea\u6709\u6570\u636e\u4e0e\u7eaf\u51fd\u6570\uff1a\u628a\u4e00\u4e2a\u4e2d\u6587\u8bcd\u7ffb\u6210 keywords.txt \u91cc\u7684\u4e00\u884c\u3001
// \u628a\u4e00\u7ec4\u8bcd\u7f16\u8bd1\u6210\u4e00\u4efd\u6587\u4ef6\u5185\u5bb9\u3002\u4e0d\u78b0\u6587\u4ef6\u7cfb\u7edf\u3001\u4e0d\u78b0 sherpa\u3002
//
// \u4e3a\u4ec0\u4e48\u8981\u4e00\u5f20\u5b57\u8868\uff1akeywords.txt \u53ea\u8ba4\u5e26\u58f0\u8c03\u7684\u58f0\u97f5\u6bcd\uff08`t \u00edng t \u00edng`\uff09\uff0c
// \u800c\u4eba\u8bf4\u7684\u662f\u6c49\u5b57\uff08\u300c\u505c\u505c\u300d\uff09\u3002\u6ca1\u6709\u5b57\u8868\u5c31\u53ea\u80fd\u628a\u8bcd\u5199\u6b7b\u3001\u81ea\u5b9a\u4e49\u7684\u8bf4\u8bdd\u65e0\u6cd5\u751f\u6548\u3002

import 'dart:convert';

/// \u4e00\u4e2a\u6025\u505c\u8bcd\uff1a\u4eba\u8bf4\u7684\u90a3\u53e5\u8bdd\uff0c\u4e0e\u5b83\u5728 keywords.txt \u91cc\u7684\u97f3\u7d20\u3002
class StopKeyword {
  const StopKeyword(this.text, this.phonemes);

  /// \u4eba\u8bf4\u7684\u90a3\u53e5\uff08\u5c4f\u5e55\u4e0e\u65e5\u5fd7\u7528\u8fd9\u4e2a\uff09\u3002
  final String text;

  /// keywords.txt \u91cc\u7684\u97f3\u7d20\uff0c\u4ee5\u7a7a\u683c\u5206\u5f00\u3002
  final String phonemes;

  /// \u4e00\u884c keywords.txt\u3002[sensitivity] \u8d8a\u9ad8\u8d8a\u96be\u89e6\u53d1\u3002
  String line({double score = 2.0, double threshold = 0.25}) =>
      '$phonemes :$score #$threshold @$text';
}

/// 8 \u4e2a\u5185\u7f6e\u6025\u505c\u8bcd\uff08Batch 4 \u00a78.2.1\uff09\u3002
///
/// \u4e25\u683c\u6392\u9664\u5355\u5b57\u300c\u505c\u300d\uff1a\u5b83\u592a\u77ed\uff0c\u5e73\u65f6\u8bf4\u8bdd\u91cc\u968f\u4fbf\u4e00\u4e2a\u5b57\u5c31\u80fd\u649e\u4e0a\uff0c
/// \u5b81\u53ef\u5c11\u4e00\u4e2a\u6025\u505c\u8bcd\uff0c\u4e5f\u4e0d\u80fd\u8ba9 AI \u81ea\u5df1\u628a\u81ea\u5df1\u53eb\u505c\u3002
const stopKeywords = <StopKeyword>[
  StopKeyword('\u505c\u505c', 't \u00edng t \u00edng'),
  StopKeyword('\u505c\u4e00\u4e0b', 't \u00edng y \u012b x i\u00e0'),
  StopKeyword('\u7b49\u4e0b', 'd \u011bng x i\u00e0'),
  StopKeyword('\u7b49\u4e00\u4e0b', 'd \u011bng y \u012b x i\u00e0'),
  StopKeyword('\u6682\u505c', 'z \u00e0n t \u00edng'),
  StopKeyword('\u6253\u4f4f', 'd \u01ce zh \u00f9'),
  StopKeyword('\u522b\u5ff5\u4e86', 'b i\u00e9 n i\u00e0n l e'),
  StopKeyword('\u505c\u6b62\u64ad\u62a5', 't \u00edng zh \u01d0 b \u014d b \u00e0o'),
];

/// \u5e38\u7528\u6c49\u5b57 \u2192 \u5e26\u58f0\u8c03\u62fc\u97f3\uff08\u58f0\u6bcd/\u97f5\u6bcd\u5206\u5199\uff0c\u4e0e tokens.txt \u7684\u7a7a\u683c\u5206\u9694\u4e00\u81f4\uff09\u3002
///
/// \u8fd9\u5f20\u8868\u53ea\u6536\u5f85\u673a\u4e0e\u6025\u505c\u573a\u666f\u771f\u7528\u5f97\u5230\u7684\u5b57\uff1a\u4e0d\u6c42\u5168\uff0c\u53ea\u6c42\u6bcf\u4e2a\u6536\u5f55\u7684\u5b57\u90fd\u5bf9\u3002
/// \u8868\u91cc\u6ca1\u6709\u7684\u5b57\u7ffb\u4e0d\u51fa\u6765\u2014\u2014\u90a3\u5c31\u4e0d\u5199\u8fdb keywords.txt\uff0c
/// \u6539\u8d70\u300c\u58f0\u7eb9 + \u5927\u8033\u6735\u590d\u6838\u300d\u90a3\u6761\u8def\uff0c\u800c\u4e0d\u662f\u62a5\u9519\u3002
const _pinyin = <String, String>{
  // \u6025\u505c\u8bf7\u6c42\u91cc\u7684\u5b57
  '\u505c': 't \u00edng',
  '\u4e00': 'y \u012b',
  '\u4e0b': 'x i\u00e0',
  '\u7b49': 'd \u011bng',
  '\u6682': 'z \u00e0n',
  '\u6253': 'd \u01ce',
  '\u4f4f': 'zh \u00f9',
  '\u522b': 'b i\u00e9',
  '\u5ff5': 'n i\u00e0n',
  '\u4e86': 'l e',
  '\u6b62': 'zh \u01d0',
  '\u64ad': 'b \u014d',
  '\u62a5': 'b \u00e0o',
  // \u5524\u9192\u8bcd\u91cc\u7684\u5b57
  '\u642d': 'd \u0101',
  '\u6863': 'd \u00e0ng',
  '\u597d': 'h \u01ceo',
  '\u5728': 'z \u00e0i',
  '\u5462': 'n e',
  '\u6765': 'l \u00e1i',
  '\u5c0f': 'x i\u01ceo',
  '\u52a9': 'zh \u00f9',
  '\u624b': 'sh \u01d2u',
  '\u4f60': 'n \u01d0',
  '\u6211': 'w \u01d2',
};

/// \u82f1\u6587\u5b57\u6bcd\u4e32\u2192 ARPAbet\uff08\u5e38\u7528\u5524\u9192\u8bcd\u624d\u6709\u5fc5\u8981\uff09\u3002
const _english = <String, String>{
  'rival': 'R AY1 V AH0 L',
  'ライバル': 'R AY1 V AH0 L',
  'hello': 'HH AH0 L OW1',
  'hey': 'HH EY1',
};

/// \u4e00\u4e2a\u8bcd\u80fd\u4e0d\u80fd\u7f16\u8bd1\u6210 KWS \u97f3\u7d20\uff1b\u4e0d\u80fd\u5c31\u662f null\u3002
///
/// \u8fd9\u91cc\u4e0d\u629b\u5f02\u5e38\uff1a\u8c03\u7528\u65b9\u8981\u80fd\u628a\u300c\u7f16\u4e0d\u4e86\u300d\u5f53\u6210\u4e00\u4e2a\u6b63\u5e38\u7ed3\u679c\u3002
String? compileWord(String word) {
  final trimmed = word.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  final preset = _english[lower];
  if (preset != null) return preset;
  // \u82f1\u6587\uff1a\u6574\u4e2a\u8bcd\u5728\u8868\u91cc\u5c31\u7528 ARPAbet\u3002
  if (RegExp(r'^[a-z]+$').hasMatch(lower)) return _english[lower];
  // \u4e2d\u6587\uff1a\u9010\u5b57\u62fc\u51fa\u6765\uff1b\u4e00\u4e2a\u5b57\u7f16\u4e0d\u51fa\u5c31\u6574\u4e2a\u8bf4\u4e0d\u4e86\u3002
  final parts = <String>[];
  for (final rune in trimmed.runes) {
    final char = String.fromCharCode(rune);
    // \u65e5\u6587\u5047\u540d\u3001\u5e73\u4eee\u540d\u3001\u97e9\u6587\u3001\u6807\u70b9\u7b49\uff1a\u7ffb\u4e0d\u51fa\u6765\uff0c\u5b89\u9759\u8df3\u8fc7\u3002
    final pinyin = _pinyin[char];
    if (pinyin == null) return null;
    parts.add(pinyin);
  }
  return parts.isEmpty ? null : parts.join(' ');
}

/// \u628a\u4e00\u7ec4\u8bcd\u7f16\u8bd1\u6210 keywords.txt \u7684\u5185\u5bb9\u3002
///
/// \u7ffb\u4e0d\u51fa\u6765\u7684\u8bcd\uff08\u65e5\u6587\u5047\u540d\u3001\u8868\u5916\u5b57\uff09**\u9759\u9ed8\u8df3\u8fc7**\uff0c\u4e0d\u62a5\u9519\u4e5f\u4e0d\u5199\u4e00\u884c\u5e9f\u8bdd\uff1a
/// \u5b83\u4eec\u4ecd\u7136\u80fd\u7528\uff0c\u53ea\u662f\u8d70\u53e6\u4e00\u6761\u8def\uff08\u58f0\u7eb9 + \u5927\u8033\u6735\u590d\u6838\uff09\u3002
String compileKeywords(
  Iterable<String> words, {
  double score = 2.0,
  double threshold = 0.25,
}) {
  final lines = <String>[];
  final seen = <String>{};
  for (final word in words) {
    final phonemes = compileWord(word);
    if (phonemes == null) continue;
    if (!seen.add(phonemes)) continue;
    lines.add('$phonemes :$score #$threshold @${word.trim()}');
  }
  return lines.isEmpty ? '' : '${lines.join('\n')}\n';
}

/// \u4e00\u7ec4\u8bcd\u91cc\u54ea\u4e9b\u80fd\u7f16\u8bd1\u3001\u54ea\u4e9b\u4e0d\u80fd\u3002\u754c\u9762\u4e0e\u65e5\u5fd7\u7528\u5b83\u8bf4\u660e\u300c\u8fd9\u4e2a\u8bcd\u53ea\u80fd\u9760\u58f0\u7eb9\u300d\u3002
({List<String> compiled, List<String> skipped}) splitCompilable(Iterable<String> words) {
  final compiled = <String>[];
  final skipped = <String>[];
  for (final word in words) {
    (compileWord(word) == null ? skipped : compiled).add(word);
  }
  return (compiled: compiled, skipped: skipped);
}

/// \u7f16\u8bd1\u7ed3\u679c\u7684 UTF-8 \u5b57\u8282\uff1a\u5199\u6587\u4ef6\u4e0e\u6821\u9a8c\u90fd\u7528\u5b83\u3002
List<int> keywordsBytes(String keywords) => utf8.encode(keywords);
