import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'connection.dart';
import 'dialogs.dart';
import 'model_picker.dart';
import 'models.dart';
import 'window_shot.dart';

/// Форма подключения: сервис, ключ, название модели.
class ConnectionForm extends StatefulWidget {
  const ConnectionForm({
    super.key,
    this.initial,
    required this.onSubmit,
    this.onCancel,
    this.onLink,
    this.keyNote = 'Ключ хранится на этом устройстве и отправляется только выбранному сервису.',
    this.submitLabel = 'Подключить',
    this.dialogBuilder,
    this.http,
  });

  final ChatConnection? initial;
  final void Function(ChatConnection c) onSubmit;
  final VoidCallback? onCancel;

  /// Открыть страницу, где берут ключ; null — показать адрес текстом.
  final void Function(String url)? onLink;
  final String keyNote;
  final String submitLabel;
  final ChatDialogBuilder? dialogBuilder;
  final HttpFactory? http;

  @override
  State<ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends State<ConnectionForm> {
  late ChatProvider _p = widget.initial?.provider ?? ChatProvider.openRouter;
  late final _key = TextEditingController(text: widget.initial?.apiKey);
  late final _model = TextEditingController(text: widget.initial?.model);
  late final _url = TextEditingController(text: _p == ChatProvider.custom ? widget.initial?.baseUrl : '');
  ModelInfo? _info;
  bool _hide = true, _busy = false;
  late bool _vision = widget.initial?.vision ?? false;
  String? _error, _ok;

  /// Название, про которое уже предупредили.
  String? _warned;

  @override
  void dispose() {
    _key.dispose();
    _model.dispose();
    _url.dispose();
    super.dispose();
  }

  String? get _base => _p == ChatProvider.custom ? ChatConnection.normalizeUrl(_url.text) : _p.baseUrl;

  ChatConnection _draft(String base) {
    final id = _model.text.trim();
    final old = widget.initial;
    final same = old != null && old.model == id && old.baseUrl == base;
    final info = _info?.id == id ? _info : null;
    return ChatConnection(
      providerId: _p.id,
      baseUrl: base,
      apiKey: ChatConnection.cleanKey(_key.text),
      model: id,
      vision: info?.vision ?? (_askVision ? _vision : (same ? old.vision : null)),
      tools: info?.tools ?? (same ? old.tools : null),
      contextLength: info?.context ?? (same ? old.contextLength : null),
    );
  }

  /// OpenRouter сам сообщает, видит ли модель картинки; остальные — нет.
  bool get _askVision => _p != ChatProvider.openRouter;

  /// Вставлен ключ другого сервиса — выбираем этот сервис.
  void _keyChanged() => setState(() {
    _ok = _error = null;
    final own = ChatProvider.byKey(_key.text);
    if (own == null || own == _p || _p == ChatProvider.custom) return;
    _p = own;
    _info = null;
    _ok = 'Это ключ ${own.name}: выбрал этот сервис.';
  });

  void _fail(String s) => setState(() {
    _error = s;
    _ok = null;
  });

  Future<void> _check() async {
    final base = _base;
    if (base == null) return _fail('Введите адрес, например http://localhost:11434/v1');
    if (_draft(base).keyProblem case final bad?) return _fail(bad);
    setState(() => _busy = true);
    try {
      final k = await ChatApi(_draft(base), http: widget.http).checkKey();
      if (!mounted) return;
      setState(() {
        _error = null;
        _ok = [
          'Связь есть${_key.text.trim().isEmpty ? '' : ', ключ принят'}',
          if (k.freeRequestsLeft != null)
            'бесплатных запросов на сегодня: ${k.freeRequestsLeft}${k.freeRequestsLimit == null ? '' : ' из ${k.freeRequestsLimit}'}',
          if (k.dollarsLeft != null) 'предел ключа: ещё \$${k.dollarsLeft!.toStringAsFixed(2)}',
        ].join(' · ');
      });
    } on ChatApiException catch (e) {
      if (mounted) _fail('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pick() async {
    final base = _base;
    if (base == null) return _fail('Сначала введите адрес');
    await showChatDialog<void>(
      context,
      'Модель',
      Builder(
        builder: (ctx) => ModelPicker(
          connection: _draft(base),
          http: widget.http,
          onPicked: (id, info) {
            Navigator.pop(ctx);
            setState(() {
              _model.text = id;
              _info = info;
              _error = null;
              if (info?.vision != null) _vision = info!.vision!;
            });
          },
        ),
      ),
      builder: widget.dialogBuilder,
    );
  }

  Future<void> _submit() async {
    final base = _base;
    if (base == null) return _fail('Введите адрес, например http://localhost:11434/v1');
    if (_p.needsKey && _key.text.trim().isEmpty) return _fail('Введите ключ');
    if (_draft(base).keyProblem case final bad?) return _fail(bad);
    final id = _model.text.trim();
    if (id.isEmpty) return _fail('Введите название модели или выберите её из списка');
    if (_info?.id != id) {
      // название введено руками: узнаём свойства модели, если сервис их сообщает
      setState(() => _busy = true);
      List<ModelInfo>? all;
      try {
        all = await ModelCatalog.load(_draft(base), http: widget.http).timeout(const Duration(seconds: 10));
      } on Object {
        // каталога нет или нет сети — это не мешает подключиться
      }
      if (!mounted) return;
      setState(() => _busy = false);
      _info = all?.where((m) => m.id == id).firstOrNull;
      if (_info == null && (all?.isNotEmpty ?? false) && _warned != id) {
        _warned = id;
        return _fail('Модели «$id» нет в списке сервиса. Проверьте название или нажмите ещё раз, чтобы оставить так.');
      }
    }
    widget.onSubmit(_draft(base));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = TextStyle(fontSize: 12, height: 1.35, color: cs.onSurfaceVariant);
    final base = _base;
    final clear = base != null && _draft(base).sendsKeyInClear;
    const gap = SizedBox(height: 12);
    return AutofillGroup(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final p in ChatProvider.all)
                ChoiceChip(
                  label: Text(p.name),
                  selected: p == _p,
                  onSelected: (_) => setState(() {
                    if (p == _p) return;
                    // ключ одного сервиса другому не отправляем
                    _key.text = p.id == widget.initial?.providerId ? widget.initial!.apiKey : '';
                    _p = p;
                    _info = null;
                    _error = _ok = null;
                  }),
                ),
            ],
          ),
          if (_p == ChatProvider.custom) ...[
            gap,
            TextField(
              key: const ValueKey('chatUrl'),
              controller: _url,
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'Адрес API', hintText: 'http://localhost:11434/v1'),
            ),
          ],
          gap,
          HiddenOnShot(
            child: TextField(
              key: const ValueKey('chatKey'),
              controller: _key,
              obscureText: _hide,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => _keyChanged(),
              decoration: InputDecoration(
                labelText: _p.needsKey ? 'Ключ API' : 'Ключ API (если нужен)',
                suffixIcon: IconButton(
                  icon: Icon(_hide ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 20),
                  tooltip: _hide ? 'Показать ключ' : 'Скрыть ключ',
                  onPressed: () => setState(() => _hide = !_hide),
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(widget.keyNote, style: muted),
          if (clear)
            Text('Адрес без https: ключ уйдёт по сети открытым текстом.', style: muted.copyWith(color: cs.error)),
          if (_p.keyUrl != null)
            Align(
              alignment: Alignment.centerLeft,
              child: widget.onLink == null
                  ? SelectableText('Получить ключ: ${_p.keyUrl}', style: muted)
                  : TextButton(onPressed: () => widget.onLink!(_p.keyUrl!), child: Text('Получить ключ ${_p.name}')),
            ),
          gap,
          TextField(
            key: const ValueKey('chatModel'),
            controller: _model,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => setState(() => _error = null),
            decoration: InputDecoration(
              labelText: 'Название модели',
              hintText: _p.modelHint,
              suffixIcon: Padding(
                padding: const EdgeInsets.only(right: 6),
                child: TextButton(onPressed: _busy ? null : _pick, child: const Text('Выбрать')),
              ),
            ),
          ),
          if (_askVision)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _vision,
              onChanged: (v) => setState(() => _vision = v ?? false),
              title: const Text('Модель видит картинки'),
              subtitle: const Text('Если это не так, сервис вернёт ошибку'),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, style: TextStyle(fontSize: 13, color: cs.error)),
            ),
          if (_ok != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_ok!, style: const TextStyle(fontSize: 13)),
            ),
          gap,
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 6,
            children: [
              TextButton(onPressed: _busy ? null : _check, child: const Text('Проверить')),
              if (widget.onCancel != null) TextButton(onPressed: widget.onCancel, child: const Text('Отмена')),
              FilledButton(onPressed: _busy ? null : _submit, child: Text(_busy ? 'Проверяю…' : widget.submitLabel)),
            ],
          ),
        ],
      ),
    );
  }
}
