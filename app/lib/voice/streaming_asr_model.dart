class StreamingAsrModel {
  const StreamingAsrModel({
    required this.encoder,
    required this.decoder,
    required this.joiner,
    required this.tokens,
    this.hotwordsFile = '',
    this.hotwordsScore = 2.0,
  }) : isSystem = false;

  /// Explicit system backend selection, never an assertion that model files exist.
  const StreamingAsrModel.system()
      : encoder = '',
        decoder = '',
        joiner = '',
        tokens = '',
        hotwordsFile = '',
        hotwordsScore = 2.0,
        isSystem = true;

  final bool isSystem;

  final String encoder;
  final String decoder;
  final String joiner;
  final String tokens;
  final String hotwordsFile;
  final double hotwordsScore;

  StreamingAsrModel copyWith({String? hotwordsFile, double? hotwordsScore}) {
    if (isSystem) return this;
    return StreamingAsrModel(
      encoder: encoder,
      decoder: decoder,
      joiner: joiner,
      tokens: tokens,
      hotwordsFile: hotwordsFile ?? this.hotwordsFile,
      hotwordsScore: hotwordsScore ?? this.hotwordsScore,
    );
  }
}
