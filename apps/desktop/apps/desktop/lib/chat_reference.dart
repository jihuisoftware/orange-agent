/// Bound to a source the user opened explicitly. Never part of a remote request.
class ChatReference {
  const ChatReference(this.title, this.text, this.revalidate);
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
