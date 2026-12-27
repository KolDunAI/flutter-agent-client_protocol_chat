import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'connection.dart';
import 'models.dart';

/// Выбор модели: бесплатные и платные отдельно, поиск, своё название.
class ModelPicker extends StatefulWidget {
  const ModelPicker({super.key, required this.connection, required this.onPicked, this.needTools = true, this.http});
  final ChatConnection connection;

  /// Второй аргумент — null, если название введено вручную.
  final void Function(String id, ModelInfo? info) onPicked;

  /// Агенту нужны инструменты: модели без них помечаются и идут последними.
  final bool needTools;
  final HttpFactory? http;

  @override
  State<ModelPicker> createState() => _ModelPickerState();
}

class _ModelPickerState extends State<ModelPicker> {
  final _q = TextEditingController();
  List<ModelInfo>? _all;
  String? _error;
  ModelKind _kind = ModelKind.free;
  bool _vision = false;

  @override
  void initState() {
    super.initState();
    final c = widget.connection;
    if (c.model.isNotEmpty && !c.isFree) _kind = ModelKind.paid;
    _load();
  }

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  Future<void> _load({bool refresh = false}) async {
    setState(() {
      _all = null;
      _error = null;
    });
    try {
      final l = await ModelCatalog.load(widget.connection, refresh: refresh, http: widget.http);
      if (mounted) setState(() => _all = l);
    } on ChatApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _all = widget.connection.providerId == 'openrouter' ? ModelCatalog.fallback : const [];
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    final all = _all ?? const <ModelInfo>[];
    final split = all.any((m) => m.kind == ModelKind.free) && all.any((m) => m.kind == ModelKind.paid);
    final q = _q.text.trim().toLowerCase();
    final words = q.split(RegExp(r'\s+'));
    bool hit(ModelInfo m) => words.every((w) => m.id.toLowerCase().contains(w) || m.name.toLowerCase().contains(w));
    final found = [
      for (final m in all)
        if (hit(m) && (!_vision || m.vision == true)) m,
    ];
    int count(ModelKind k) => found.where((m) => m.kind == k).length;
    final shown = [for (final m in found) if (!split || m.kind == _kind) m];
    if (widget.needTools) {
      final no = shown.where((m) => m.tools == false).toList();
      shown
        ..removeWhere((m) => m.tools == false)
        ..addAll(no);
    }
    final own = _q.text.trim();
    final exact = all.any((m) => m.id == own);

    return SizedBox(
      height: math.min(560, MediaQuery.sizeOf(context).height * 0.66),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _q,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            onSubmitted: (v) {
              if (own.isEmpty) return;
              final m = all.where((m) => m.id == own).firstOrNull;
              widget.onPicked(own, m);
            },
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 20),
              hintText: 'Поиск или точное название',
              suffixIcon: IconButton(
                icon: const Icon(Icons.refresh, size: 20),
                tooltip: 'Обновить список',
                onPressed: _all == null ? null : () => _load(refresh: true),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (split) ...[
                ChoiceChip(
                  label: Text('Бесплатные · ${count(ModelKind.free)}'),
                  selected: _kind == ModelKind.free,
                  onSelected: (_) => setState(() => _kind = ModelKind.free),
                ),
                ChoiceChip(
                  label: Text('Платные · ${count(ModelKind.paid)}'),
                  selected: _kind == ModelKind.paid,
                  onSelected: (_) => setState(() => _kind = ModelKind.paid),
                ),
              ],
              if (all.any((m) => m.vision != null))
                FilterChip(
                  label: const Text('Видят картинки'),
                  selected: _vision,
                  onSelected: (v) => setState(() => _vision = v),
                ),
            ],
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '$_error. ${all.isEmpty ? 'Введите название модели сами.' : 'Показан запасной список, он мог устареть.'}',
                style: muted,
              ),
            ),
          if (split && _kind == ModelKind.free)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('У бесплатных моделей есть дневной лимит запросов, и они бывают перегружены.', style: muted),
            ),
          const SizedBox(height: 4),
          Expanded(
            child: _all == null
                ? const Center(child: CircularProgressIndicator())
                : ListView(
                    children: [
                      if (own.isNotEmpty && !exact)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.keyboard_return),
                          title: Text('Взять «$own»'),
                          subtitle: const Text('Название как введено'),
                          onTap: () => widget.onPicked(own, null),
                        ),
                      for (final m in shown) _row(m, muted),
                      if (shown.isEmpty && own.isEmpty)
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text('Подходящих моделей нет', textAlign: TextAlign.center, style: muted),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _row(ModelInfo m, TextStyle muted) => ListTile(
    contentPadding: EdgeInsets.zero,
    dense: true,
    selected: m.id == widget.connection.model,
    title: Text(m.name.isEmpty ? m.id : m.name, maxLines: 1, overflow: TextOverflow.ellipsis),
    subtitle: Text(
      [
        if (m.name.isNotEmpty) m.id,
        [
          if (m.vision == true) 'видит картинки',
          if (m.context != null) 'контекст ${contextLabel(m.context!)}',
          if (m.kind == ModelKind.paid && m.promptPrice != null)
            '${priceLabel(m.promptPrice!)} / ${priceLabel(m.completionPrice ?? 0)} за 1 млн токенов',
          if (widget.needTools && m.tools == false) 'без инструментов',
        ].join(' · '),
      ].where((s) => s.isNotEmpty).join('\n'),
      style: muted,
    ),
    trailing: m.id == widget.connection.model ? const Icon(Icons.check, size: 18) : null,
    onTap: () => widget.onPicked(m.id, m),
  );
}

String contextLabel(int n) => n >= 1000000
    ? '${(n / 1000000).toStringAsFixed(1).replaceFirst('.0', '').replaceFirst('.', ',')} млн'
    : '${(n / 1000).round()} тыс.';

/// Цена за токен → доллары за миллион.
String priceLabel(double perToken) {
  final v = perToken * 1e6;
  var s = v.toStringAsFixed(v < 1 ? 3 : 2);
  if (s.contains('.')) s = s.replaceFirst(RegExp(r'\.?0+$'), '');
  return '\$${s.replaceFirst('.', ',')}';
}
