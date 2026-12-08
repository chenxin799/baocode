/// What a stream of command output became once it was held to its limits.
class LimitedOutput {
  const LimitedOutput({
    required this.text,
    required this.truncated,
    required this.totalLines,
    required this.omittedLines,
  });

  /// The text to show: whole, or its head and tail with a marker between.
  final String text;

  /// Whether anything was cut (characters, lines, or the length of a line).
  final bool truncated;

  /// Lines the output had.
  final int totalLines;

  /// Whole lines left out from the middle.
  final int omittedLines;
}

/// The limits on what a command may print into the conversation: characters
/// in all, lines in all, and characters in one line. Past them the head and
/// the tail stay (an error at the start matters as much as the last lines),
/// and the middle goes.
class OutputLimit {
  const OutputLimit({
    required this.maxChars,
    this.maxLines = defaultMaxLines,
    this.maxLineLength = defaultMaxLineLength,
  });

  static const defaultMaxLines = 2000;
  static const defaultMaxLineLength = 2000;

  final int maxChars;
  final int maxLines;
  final int maxLineLength;

  LimitedOutput apply(String text) {
    final lines = text.split('\n');
    final total = lines.length;
    var truncated = false;
    var omitted = 0;
    var shown = <String>[];
    for (final line in lines) {
      if (line.length > maxLineLength) {
        truncated = true;
        shown.add(
          '${line.substring(0, maxLineLength)}'
          '… [${line.length - maxLineLength} more characters in this line]',
        );
      } else {
        shown.add(line);
      }
    }
    if (shown.length > maxLines) {
      final head = maxLines ~/ 2;
      final tail = maxLines - head;
      omitted = shown.length - maxLines;
      truncated = true;
      shown = [
        ...shown.take(head),
        '... [$omitted lines truncated] ...',
        ...shown.skip(shown.length - tail),
      ];
    }
    var result = shown.join('\n');
    if (result.length > maxChars) {
      final half = maxChars ~/ 2;
      final dropped = '\n'
          .allMatches(result.substring(half, result.length - half))
          .length;
      omitted += dropped;
      truncated = true;
      result =
          '${result.substring(0, half)}\n\n... [$dropped lines truncated] ...\n\n'
          '${result.substring(result.length - half)}';
    }
    return LimitedOutput(
      text: result,
      truncated: truncated,
      totalLines: total,
      omittedLines: omitted,
    );
  }
}
