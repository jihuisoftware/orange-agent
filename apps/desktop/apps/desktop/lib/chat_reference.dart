import 'src/rust/api/memory.dart' show MemoryExcerpt;

/// Bound to a source the user opened explicitly. Never part of a remote request.
class ChatReference {
  const ChatReference(
    this.title,
    this.text,
    this.revalidate, {
    this.excerpt,
    this.binding,
  });
  final MemoryExcerpt? excerpt;
  final String? binding;
  final String title, text;
  final Future<bool> Function() revalidate;

  Future<bool> valid() async {
    try {
      return await revalidate();
    } catch (_) {
      // A missing grant or unreachable store invalidates all derived text.
      return false;
    }
  }
}
