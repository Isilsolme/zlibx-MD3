/// Turn an arbitrary exception into one readable line for the UI.
///
/// A few error states still display `error.toString()` directly, which
/// carries internal prefixes ("DioException [bad response]: ...") and
/// transport jargon. Map the failures the app actually produces to short
/// sentences; anything else keeps its text with the exception prefix
/// stripped and a sane length cap.
String friendlyErrorText(Object? error) {
  if (error == null) return '';
  final raw = error is StateError ? error.message.toString() : error.toString();
  final lower = raw.toLowerCase();
  if (lower.contains('cf_blocked') || lower.contains('browser check')) {
    return 'The line is blocking this request. Switch lines and try again.';
  }
  if (lower.contains('no data received for')) {
    return 'The download stopped receiving data. Retry to resume it.';
  }
  if (lower.contains('download truncated')) {
    return 'The transfer stopped early. Retry to resume it.';
  }
  if (lower.contains('timeout') || lower.contains('timed out')) {
    return 'The server took too long to answer. Check the connection and retry.';
  }
  if (lower.contains('socketexception') ||
      lower.contains('failed host lookup')) {
    return 'Cannot reach the server. Check the network and retry.';
  }
  if (lower.contains('invalid hash') || lower.contains('无效哈希')) {
    return 'This book link is out of date. Reopen the book and try again.';
  }
  final cleaned = raw
      .replaceFirst(RegExp(r'^[A-Za-z_]+Exception:?\s*'), '')
      .replaceFirst(RegExp(r'^DioException\s*\[[^\]]*\]:?\s*'), '')
      .trim();
  final text = cleaned.isEmpty ? raw : cleaned;
  return text.length > 200 ? '${text.substring(0, 200)}…' : text;
}
