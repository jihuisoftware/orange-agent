// Bounded local read/answer loop. The only model-selected tool is a literal
// find in the already approved snapshot. Never treat model text as a URL.
import 'dart:async';
import 'dart:convert';

import '../chat_gateway.dart';
import 'reader.dart';

class ResearchAnswer {
  const ResearchAnswer(this.answer, this.sources, this.search);
  final String answer;
  final List<int> sources;
  final String? search;
}

class ReadingSession {
  ReadingSession({
    required this.api,
    required this.page,
    required this.identity,
    required this.codex,
    required this.current,
    required this.progress,
  });
  final ChatGateway api;
  final ReadingPage page;
  final String identity;
  final bool codex;
  final bool Function() current;
  final void Function(String) progress;
  String? _ticket;
  bool _closed = false, _used = false;

  void cancel() {
    _closed = true;
    final id = _ticket;
    _ticket = null;
    if (id != null) unawaited(api.cancelLocal(id).catchError((Object _) {}));
  }

  void check() {
    if (_closed || !current()) throw StateError('source revoked');
  }

  static String? findRequest(String output, String context) {
    final s = output.trim();
    if (!s.startsWith('FIND ')) return null;
    var term = s.substring(5).trim();
    if (term.endsWith('.') || term.endsWith('。')) {
      term = term.substring(0, term.length - 1).trim();
    }
    if (term.length >= 4 &&
        const ['"', "'", "`"].contains(term[0]) &&
        term.endsWith(term[0])) {
      term = term.substring(1, term.length - 1);
    }
    if (!RegExp(r'^[\p{L}\p{N} _-]{2,48}$', unicode: true).hasMatch(term) ||
        !context.toLowerCase().contains(term.toLowerCase())) {
      throw const FormatException('模型提出的查找词不在当前问题或选段内，已停止。');
    }
    return term;
  }

  Future<String> _turn(String question, String excerpt) async {
    check();
    final input = ChatInput.compose(
      identity,
      const [],
      question,
      remote: false,
      includeHistory: false,
      localReference: excerpt,
    );
    final model = await api.localModel();
    check();
    if (model.modelId != identity) throw StateError('model changed');
    final id = await api.prepareLocal();
    if (_closed || !current()) {
      await api.cancelLocal(id);
      throw StateError('stale request');
    }
    _ticket = id;
    try {
      final response = codex
          ? await api.codexLocal(
              id,
              identity,
              input.wire,
              'chat_completions',
              256,
            )
          : await api.localRouted(id, identity, input, 'chat_completions', 256);
      check();
      if (response.requestId != id ||
          response.route.identity != identity ||
          response.route.location != 'managed' ||
          response.route.model != model.displayName ||
          response.route.protocol != 'chat_completions' ||
          response.outputLimit != 256 ||
          response.text.trim().isEmpty) {
        throw StateError('invalid receipt');
      }
      return response.text;
    } finally {
      _ticket = null;
    }
  }

  Future<ResearchAnswer> run(
    String question,
    Set<int> selected, {
    required bool allowFind,
  }) async {
    if (_used ||
        question.trim().isEmpty ||
        utf8.encode(question).length > 600) {
      throw const FormatException('请输入不超过 600 字节的问题。');
    }
    _used = true;
    final sources = selected.toList()..sort();
    final data = page.extract(sources);
    if (utf8.encode(data).length > 1700) {
      throw const FormatException('请将所选资料缩减到 1700 字节以内。');
    }
    const instructions =
        'Answer from these excerpts in the user’s language. Preserve paragraph numbers and identify any missing evidence.';
    // Offer a concrete word from the request rather than a paragraph number.
    final suggested = RegExp(r'[一-鿿]{2,12}|[a-zA-Z_][a-zA-Z_0-9-]{3,31}')
        .allMatches(question)
        .map((m) => m[0]!)
        .where(
          (w) =>
              data.toLowerCase().contains(w.toLowerCase()) &&
              !const {
                'what',
                'this',
                'from',
                'with',
                'that',
                'please',
                'when',
                'where',
                'which',
                'find',
                'only',
                'reply',
                'then',
              }.contains(w.toLowerCase()),
        )
        .firstOrNull;
    final tool = suggested == null
        ? 'If the answer is absent, reply only FIND and a word from the question. Never use a paragraph number.'
        : 'If the excerpt contains the answer, give it. Otherwise reply with exactly these two words: FIND $suggested';
    progress('正在分析所选段落');
    final answer = await _turn(
      allowFind ? '$question\n$tool' : '$instructions\n$question',
      allowFind ? sources.map((i) => page.blocks[i]).join('\n') : data,
    );
    check();
    // A one-word request selects only the specific keyword offered above.
    if (answer.trim() == 'FIND' && (!allowFind || suggested == null)) {
      throw const FormatException('当前没有已授权的查找词。');
    }
    final term = allowFind
        ? findRequest(
            answer.trim() == 'FIND' ? 'FIND $suggested' : answer,
            '$data\n$question',
          )
        : null;
    if (term == null) return ResearchAnswer(answer, sources, null);
    final extra = page
        .find(term)
        .where((id) => !selected.contains(id))
        .firstOrNull;
    if (extra == null) throw const FormatException('没有找到其他匹配段落。未继续调用。');
    progress('本机页内查找命中第 ${extra + 1} 段，正在核对');
    final ids = [extra];
    for (final id in sources) {
      if (utf8.encode(page.extract([...ids, id])).length <= 1700) ids.add(id);
    }
    final finalText = await _turn(
      '$question\nSearch completed. Answer using only the supplied data. Do not request more searches.',
      page.extract(ids),
    );
    check();
    if (finalText.trim() == 'FIND' || finalText.trim().startsWith('FIND ')) {
      throw const FormatException('已达到页内查找次数上限。');
    }
    return ResearchAnswer(finalText, ids..sort(), term);
  }
}
