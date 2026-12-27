import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'dialogs.dart';
import 'markdown.dart';
import 'message.dart';
import 'model_picker.dart';

/// Способ приложить картинку: пункт меню у поля ввода.
class ChatAttachment {
  const ChatAttachment(this.label, this.icon, this.pick);
  final String label;
  final IconData icon;

  /// PNG, JPEG или WebP; null — человек передумал.
  final Future<Uint8List?> Function() pick;
}

/// Лента разговора и поле ввода. Цвета берутся из темы приложения.
class AgentChatView extends StatefulWidget {
  const AgentChatView({
    super.key,
    required this.controller,
    this.emptyText = 'Напишите, что нужно сделать.',
    this.suggestions = const [],
    this.hint = 'Что сделать?',
    this.attachments = const [],
    this.onLink,
    this.dialogBuilder,
    this.showModelPicker = true,
    this.focusNode,
  });

  final AgentChatController controller;
  final String emptyText;
  final List<String> suggestions;
  final String hint;
  final List<ChatAttachment> attachments;
  final void Function(String url)? onLink;
  final ChatDialogBuilder? dialogBuilder;

  /// Название модели под полем ввода; нажатие меняет модель.
  final bool showModelPicker;
  final FocusNode? focusNode;

  @override
  State<AgentChatView> createState() => _AgentChatViewState();
}

class _AgentChatViewState extends State<AgentChatView> {
  AgentChatController get c => widget.controller;
  final _text = TextEditingController();
  FocusNode? _own;
  FocusNode get _focus => widget.focusNode ?? (_own ??= FocusNode(debugLabel: 'chat'));
  final _images = <Uint8List>[];
  String? _attachError;

  @override
  void dispose() {
    _text.dispose();
    _own?.dispose();
    super.dispose();
  }

  /// Картинка приложена, а модель их точно не видит: молча терять её нельзя.
  bool get _blind => _images.isNotEmpty && c.connection.vision == false;

  void _send() {
    final t = _text.text;
    if (c.busy || !c.connection.isReady || _blind || (t.trim().isEmpty && _images.isEmpty)) return;
    unawaited(c.send(t, images: _images));
    setState(() {
      _text.clear();
      _images.clear();
      _attachError = null;
    });
  }

  Future<void> _attach(ChatAttachment a) async {
    try {
      final b = await a.pick();
      if (b != null && mounted) setState(() => _images.add(b));
    } on Object catch (e) {
      if (mounted) setState(() => _attachError = 'Не получилось приложить: $e');
    }
  }

  Future<void> _pickModel() => showChatDialog<void>(
    context,
    'Модель',
    Builder(
      builder: (ctx) => ModelPicker(
        connection: c.connection,
        needTools: c.tools.isNotEmpty,
        http: c.http,
        onPicked: (id, info) {
          Navigator.pop(ctx);
          // запрос, на который прежняя модель ответила ошибкой, уходит новой
          final again = c.error != null;
          c.connection = c.connection.withModel(id, info);
          if (again) unawaited(c.retry());
        },
      ),
    ),
    builder: widget.dialogBuilder,
  );

  @override
  Widget build(BuildContext context) => Material(
    type: MaterialType.transparency,
    child: ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        return DefaultTextEditingShortcuts(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: c.messages.isEmpty && !c.busy && c.error == null ? _empty(cs) : _list(cs)),
              if (c.pending != null)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: SingleChildScrollView(child: _ask(cs, c.pending!)),
                ),
              _composer(cs),
            ],
          ),
        );
      },
    ),
  );

  Widget _empty(ColorScheme cs) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.emptyText,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, height: 1.4, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          for (final s in widget.suggestions)
            TextButton(
              onPressed: () {
                _text.text = s;
                _focus.requestFocus();
              },
              child: Text(s, textAlign: TextAlign.center),
            ),
        ],
      ),
    ),
  );

  Widget _list(ColorScheme cs) {
    final n = c.messages.length;
    final small = TextStyle(fontSize: 13, color: cs.onSurfaceVariant);
    return SelectionArea(
      child: ListView.builder(
        reverse: true,
        padding: const EdgeInsets.fromLTRB(0, 4, 4, 8),
        itemCount: n + 1,
        itemBuilder: (context, i) {
          if (i > 0) {
            final m = c.messages[n - i];
            return Padding(
              key: ObjectKey(m),
              padding: const EdgeInsets.only(top: 10),
              child: _MessageView(c: c, m: m, last: i == 1, onLink: widget.onLink, dialogBuilder: widget.dialogBuilder),
            );
          }
          if (c.busy) {
            return Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 8),
                  Expanded(child: Text(c.stopping ? 'Останавливаю…' : c.status ?? 'Работает…', style: small)),
                ],
              ),
            );
          }
          final e = c.error;
          if (e == null) {
            if (!c.unanswered || !c.connection.isReady) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('Последний запрос остался без ответа.', style: small),
                  TextButton.icon(
                    onPressed: c.retry,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('Отправить снова'),
                  ),
                ],
              ),
            );
          }
          return Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  e.message,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: cs.error),
                ),
                if (e.detail.isNotEmpty) Text(e.detail, style: small),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton.icon(
                      onPressed: c.canRetry ? c.retry : null,
                      icon: const Icon(Icons.refresh, size: 18),
                      label: const Text('Повторить'),
                    ),
                    if (widget.showModelPicker) TextButton(onPressed: _pickModel, child: const Text('Другая модель')),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _ask(ColorScheme cs, ToolCall call) => Container(
    margin: const EdgeInsets.only(top: 6),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: cs.secondaryContainer,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: cs.onSurface.withValues(alpha: 0.12)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Разрешить: ${c.titleOf(call)}?', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        ChatCode(_pretty(call), maxHeight: 130),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            FilledButton(onPressed: () => c.decide(true), child: const Text('Разрешить')),
            OutlinedButton(onPressed: () => c.decide(true, always: true), child: const Text('Больше не спрашивать')),
            OutlinedButton(onPressed: () => c.decide(false), child: const Text('Нет')),
          ],
        ),
      ],
    ),
  );

  Widget _composer(ColorScheme cs) {
    final conn = c.connection;
    final small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    final blind = _blind;
    final can = !c.busy && conn.isReady && !blind;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_attachError != null) Text(_attachError!, style: small.copyWith(color: cs.error)),
          if (blind) Text('Эта модель не видит картинок. Выберите другую или уберите картинку.', style: small.copyWith(color: cs.error)),
          if (_images.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final i in _images)
                    Tooltip(
                      message: 'Убрать картинку',
                      child: InkWell(
                        onTap: () => setState(() => _images.remove(i)),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Image.memory(i, width: 64, height: 48, fit: BoxFit.cover),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (widget.attachments.isNotEmpty)
                PopupMenuButton<ChatAttachment>(
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  tooltip: 'Приложить картинку',
                  onSelected: _attach,
                  itemBuilder: (_) => [
                    for (final a in widget.attachments)
                      PopupMenuItem(
                        value: a,
                        child: Row(children: [Icon(a.icon, size: 20), const SizedBox(width: 12), Text(a.label)]),
                      ),
                  ],
                ),
              Expanded(
                child: Focus(
                  onKeyEvent: (_, e) {
                    final enter =
                        e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter;
                    final typing = _text.value.composing;
                    if (e is! KeyDownEvent ||
                        !enter ||
                        HardwareKeyboard.instance.isShiftPressed ||
                        (typing.isValid && !typing.isCollapsed)) {
                      return KeyEventResult.ignored;
                    }
                    _send();
                    return KeyEventResult.handled;
                  },
                  child: TextField(
                    key: const ValueKey('chatInput'),
                    controller: _text,
                    focusNode: _focus,
                    minLines: 1,
                    maxLines: 6,
                    style: const TextStyle(fontSize: 14),
                    decoration: InputDecoration(
                      hintText: widget.hint,
                      isDense: true,
                      filled: true,
                      fillColor: cs.onSurface.withValues(alpha: 0.05),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(color: cs.onSurface.withValues(alpha: 0.15)),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              if (c.busy)
                IconButton.filled(
                  onPressed: c.stopping ? null : c.stop,
                  tooltip: 'Остановить',
                  icon: const Icon(Icons.stop),
                )
              else
                ListenableBuilder(
                  listenable: _text,
                  builder: (_, _) => IconButton.filled(
                    onPressed: can && (_text.text.trim().isNotEmpty || _images.isNotEmpty) ? _send : null,
                    tooltip: 'Отправить (Enter)',
                    icon: const Icon(Icons.arrow_upward),
                  ),
                ),
            ],
          ),
          Row(
            children: [
              if (widget.showModelPicker)
                Flexible(
                  child: Tooltip(
                    message: 'Сменить модель',
                    child: InkWell(
                      key: const ValueKey('chatModelButton'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: c.busy ? null : _pickModel,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 40),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  conn.model.isEmpty ? 'Выберите модель' : conn.model,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: small,
                                ),
                              ),
                              Icon(Icons.expand_more, size: 14, color: cs.onSurfaceVariant),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  [
                    if (c.contextTokens > 0 && conn.contextLength != null)
                      'контекст ${(100 * c.contextTokens / conn.contextLength!).round()} %',
                    if (c.cost > 0) '\$${c.cost.toStringAsFixed(c.cost < 0.1 ? 4 : 2)}',
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: small,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

String _cut(String s) => s.length > 6000 ? '${s.substring(0, 6000)}\n…' : s;

String _pretty(ToolCall t) {
  final a = t.safeArgs;
  return _cut(a.isEmpty ? t.arguments : const JsonEncoder.withIndent('  ').convert(a));
}

class _MessageView extends StatelessWidget {
  const _MessageView({required this.c, required this.m, required this.last, this.onLink, this.dialogBuilder});
  final AgentChatController c;
  final ChatMessage m;
  final bool last;
  final void Function(String url)? onLink;
  final ChatDialogBuilder? dialogBuilder;

  Widget _picture(BuildContext context, Uint8List b) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Tooltip(
      message: 'Показать крупно',
      child: InkWell(
        onTap: () => showChatDialog<void>(
          context,
          'Картинка',
          InteractiveViewer(child: Image.memory(b)),
          builder: dialogBuilder,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.memory(
            b,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => const Text('Картинка не читается'),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: 13, color: cs.onSurfaceVariant);
    switch (m.role) {
      case ChatRole.user:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 320),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: cs.secondaryContainer,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: cs.onSurface.withValues(alpha: 0.12)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (m.text.isNotEmpty) Text(m.text, style: TextStyle(fontSize: 14, height: 1.35, color: cs.onSurface)),
                for (final i in m.images) _picture(context, i),
              ],
            ),
          ),
        );
      case ChatRole.notice:
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline, size: 16, color: cs.onSurfaceVariant),
            const SizedBox(width: 6),
            Expanded(child: Text(m.text, style: small)),
          ],
        );
      case ChatRole.assistant:
        final thinking = last && c.busy && m.text.isEmpty && m.calls.isEmpty;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (m.reasoning.trim().isNotEmpty)
              _Fold(
                icon: Icons.psychology_outlined,
                title: thinking ? 'Думает…' : 'Размышления',
                body: (_) => [ChatMarkdown(m.reasoning.trim(), muted: true, onLink: onLink)],
              ),
            if (m.text.trim().isNotEmpty) ChatMarkdown(m.text.trim(), onLink: onLink),
            // пока ответ идёт, вызовы ещё дописываются
            for (final t in m.calls)
              _Fold(
                icon: c.toolOf(t)?.readOnly ?? true ? Icons.visibility_outlined : Icons.handyman_outlined,
                title: c.titleOf(t),
                status: t.output == null && !c.busy ? ToolStatus.failed : t.status,
                always: [for (final i in t.output?.images ?? const <Uint8List>[]) _picture(context, i)],
                body: (_) => [
                  if (t.arguments.trim().isNotEmpty && t.arguments.trim() != '{}') ChatCode(_pretty(t), maxHeight: 160),
                  if (t.output != null) ChatCode(_cut(t.output!.text), maxHeight: 200),
                ],
              ),
          ],
        );
    }
  }
}

class _Fold extends StatefulWidget {
  const _Fold({required this.icon, required this.title, required this.body, this.status, this.always = const []});
  final IconData icon;
  final String title;
  final ToolStatus? status;
  final List<Widget> always;
  final List<Widget> Function(BuildContext) body;

  @override
  State<_Fold> createState() => _FoldState();
}

class _FoldState extends State<_Fold> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: _open,
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _open = !_open),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 36),
              child: Row(
                children: [
                  Icon(widget.icon, size: 16, color: cs.onSurfaceVariant),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.title,
                      maxLines: _open ? 4 : 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                    ),
                  ),
                  switch (widget.status) {
                    ToolStatus.done => Icon(Icons.check, size: 15, color: cs.onSurfaceVariant),
                    ToolStatus.failed => Icon(Icons.close, size: 15, color: cs.error),
                    ToolStatus.waiting => Icon(Icons.help_outline, size: 15, color: cs.onSurfaceVariant),
                    ToolStatus.running => const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.6),
                    ),
                    null => const SizedBox.shrink(),
                  },
                  Icon(_open ? Icons.expand_less : Icons.expand_more, size: 16, color: cs.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
        ...widget.always,
        if (_open)
          Padding(
            padding: const EdgeInsets.only(left: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final w in widget.body(context)) Padding(padding: const EdgeInsets.only(top: 4), child: w),
              ],
            ),
          ),
      ],
    );
  }
}
