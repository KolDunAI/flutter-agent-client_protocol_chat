import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

const _mono = ['JetBrains Mono', 'Roboto Mono', 'Consolas', 'Courier New'];

/// Небольшой показ Markdown: заголовки, списки, код, таблицы, жирный, ссылки.
/// Картинки из сети не загружаются.
class ChatMarkdown extends StatefulWidget {
  const ChatMarkdown(this.text, {super.key, this.muted = false, this.onLink});
  final String text;
  final bool muted;

  /// Нажата ссылка http(s); null — ссылки показаны, но не нажимаются.
  final void Function(String url)? onLink;

  @override
  State<ChatMarkdown> createState() => _ChatMarkdownState();
}

class _ChatMarkdownState extends State<ChatMarkdown> {
  final _taps = <TapGestureRecognizer>[];

  void _drop() {
    for (final t in _taps) {
      t.dispose();
    }
    _taps.clear();
  }

  @override
  void dispose() {
    _drop();
    super.dispose();
  }

  static final _inline = RegExp(
    r'`([^`\n]+)`|\*\*(.+?)\*\*|__(.+?)__|(?<![\w*])\*([^*\n]+)\*(?!\w)|\[([^\]\n]+)\]\((\S+?)\)|(https?://[^\s<>)\]]+)',
  );
  static final _heading = RegExp(r'^(#{1,6})\s+(.*)');
  static final _item = RegExp(r'^([-*+]|\d+[.)])\s+(.*)');

  List<InlineSpan> _spans(String s, ColorScheme cs) {
    final out = <InlineSpan>[];
    var at = 0;
    for (final m in _inline.allMatches(s)) {
      if (m.start > at) out.add(TextSpan(text: s.substring(at, m.start)));
      at = m.end;
      if (m[1] != null) {
        out.add(
          TextSpan(
            text: m[1],
            style: TextStyle(
              fontFamily: 'monospace',
              fontFamilyFallback: _mono,
              backgroundColor: cs.onSurface.withValues(alpha: 0.07),
            ),
          ),
        );
      } else if (m[2] != null || m[3] != null) {
        out.add(TextSpan(children: _spans(m[2] ?? m[3]!, cs), style: const TextStyle(fontWeight: FontWeight.w700)));
      } else if (m[4] != null) {
        out.add(TextSpan(text: m[4], style: const TextStyle(fontStyle: FontStyle.italic)));
      } else {
        final url = m[6] ?? m[7]!;
        final web = url.startsWith('http://') || url.startsWith('https://');
        TapGestureRecognizer? tap;
        if (web && widget.onLink != null) {
          _taps.add(tap = TapGestureRecognizer()..onTap = () => widget.onLink!(url));
        }
        out.add(
          TextSpan(
            text: m[5] ?? url,
            recognizer: tap,
            style: web ? TextStyle(color: cs.primary, decoration: TextDecoration.underline) : null,
          ),
        );
      }
    }
    if (at < s.length) out.add(TextSpan(text: s.substring(at)));
    return out;
  }

  @override
  Widget build(BuildContext context) {
    _drop();
    final cs = Theme.of(context).colorScheme;
    final st = TextStyle(fontSize: 14, height: 1.4, color: widget.muted ? cs.onSurfaceVariant : cs.onSurface);
    final out = <Widget>[];
    final para = <String>[];
    void add(Widget w, double top, [double left = 0]) =>
        out.add(Padding(padding: EdgeInsets.only(left: left, top: out.isEmpty ? 0 : top), child: w));
    Widget rich(String s, [TextStyle? style]) => Text.rich(TextSpan(children: _spans(s, cs)), style: style ?? st);
    void flush() {
      if (para.isEmpty) return;
      add(rich(para.join('\n')), 8);
      para.clear();
    }

    final lines = widget.text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final l = lines[i], t = l.trimLeft();
      if (t.startsWith('```')) {
        flush();
        final body = <String>[];
        for (i++; i < lines.length && !lines[i].trimLeft().startsWith('```'); i++) {
          body.add(lines[i]);
        }
        add(ChatCode(body.join('\n')), 8);
        continue;
      }
      if (t.startsWith('|') && t.trimRight().endsWith('|')) {
        flush();
        final rows = <String>[];
        for (; i < lines.length && lines[i].trimLeft().startsWith('|'); i++) {
          rows.add(lines[i].trim());
        }
        i--;
        add(ChatCode(rows.join('\n')), 8);
        continue;
      }
      final h = _heading.firstMatch(t), li = _item.firstMatch(t);
      if (t.isEmpty) {
        flush();
      } else if (h != null) {
        flush();
        add(rich(h[2]!, st.copyWith(fontSize: h[1]!.length <= 2 ? 16 : 14.5, fontWeight: FontWeight.w800)), 10);
      } else if (li != null) {
        flush();
        add(
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${li[1]!.length > 1 ? li[1] : '•'} ', style: st),
              Expanded(child: rich(li[2]!)),
            ],
          ),
          4,
          (l.length - t.length).clamp(0, 12) * 4.0,
        );
      } else {
        para.add(l);
      }
    }
    flush();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: out);
  }
}

/// Моноширинный блок с прокруткой.
class ChatCode extends StatelessWidget {
  const ChatCode(this.text, {super.key, this.maxHeight = 240});
  final String text;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.onSurface.withValues(alpha: 0.12)),
      ),
      child: SingleChildScrollView(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Text(
            text,
            style: TextStyle(
              fontFamily: 'monospace',
              fontFamilyFallback: _mono,
              fontSize: 12,
              height: 1.35,
              color: cs.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}
