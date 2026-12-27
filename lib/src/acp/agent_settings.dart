/// Окна агента: настройки, прошлые разговоры, доступ с планшета.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../connection_form.dart';
import '../markdown.dart';
import '../window_shot.dart';
import 'agent_bridge.dart';
import 'agent_config.dart';
import 'agent_system.dart';
import 'app_control.dart';
import 'ui_kit.dart';

/// Настройки агентов. [bridge] и [control] добавляют свои разделы.
Future<void> showAgentSettings(
  BuildContext context,
  AgentSystem a, {
  AgentUi ui = const AgentUi(),
  AcpBridge? bridge,
  AppControl? control,
}) => ui.show<void>(context, 'Агент', _SettingsDialog(a: a, ui: ui, bridge: bridge, control: control));

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.a, required this.ui, this.bridge, this.control});
  final AgentSystem a;
  final AgentUi ui;
  final AcpBridge? bridge;
  final AppControl? control;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  AgentSystem get a => widget.a;
  AgentUi get ui => widget.ui;
  String? _msg;
  bool _loading = false;

  Future<void> _registry() async {
    setState(() => _loading = true);
    try {
      final all = await fetchAgentRegistry();
      if (!mounted) return;
      final known = {for (final x in a.agents) x.id};
      final pick = await ui.show<AgentConfig>(
        context,
        'Реестр агентов ACP',
        Builder(
          builder: (ctx) => DialogBody(
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Закрыть'))],
            content: [
              for (final x in all)
                if (!known.contains(x.id))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(x.name),
                    subtitle: Text('${x.description}\n${x.subtitle}'),
                    onTap: () => Navigator.pop(ctx, x),
                  ),
            ],
          ),
        ),
      );
      if (pick != null) a.saveAgent(pick);
    } on Object catch (e) {
      _msg = 'Реестр не загрузился: $e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([a, ?widget.bridge, ?widget.control]),
    builder: (context, _) {
      final p = Theme.of(context).colorScheme;
      final muted = TextStyle(fontSize: 13, color: p.onSurfaceVariant);
      final own = {for (final x in a.custom) x.id};
      final b = widget.bridge;
      return DialogBody(
        content: [
          Text('Подходит любой агент с поддержкой Agent Client Protocol или любая модель по ключу API.', style: muted),
          const SectionLabel('Кто работает'),
          for (final x in a.agents)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(a.selected?.id == x.id ? Icons.radio_button_checked : Icons.radio_button_unchecked),
              title: Text(x.name),
              subtitle: Text(x.subtitle, maxLines: 2, overflow: TextOverflow.ellipsis),
              onTap: () => a.select(x),
              trailing: !own.contains(x.id)
                  ? null
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AgentButton(
                          icon: Icons.edit_outlined,
                          tooltip: 'Изменить ${x.name}',
                          onPressed: () => switch (x.kind) {
                            AgentKind.api => editApiAgent(context, a, old: x, ui: ui),
                            AgentKind.remote => editRemoteAgent(context, a, old: x, ui: ui),
                            AgentKind.local => _editLocal(context, a, ui, x),
                          },
                        ),
                        AgentButton(
                          icon: Icons.delete_outline,
                          tooltip: 'Убрать ${x.name}',
                          onPressed: () => a.removeAgent(x.id),
                        ),
                      ],
                    ),
            ),
          Wrap(
            spacing: 8,
            children: [
              TextButton.icon(
                onPressed: () => editApiAgent(context, a, ui: ui),
                icon: const Icon(Icons.key, size: 18),
                label: const Text('По ключу API'),
              ),
              if (canRunLocalAgents) ...[
                TextButton.icon(
                  onPressed: _loading ? null : _registry,
                  icon: const Icon(Icons.travel_explore, size: 18),
                  label: Text(_loading ? 'Загружаю…' : 'Из реестра'),
                ),
                TextButton.icon(
                  onPressed: () => _editLocal(context, a, ui),
                  icon: const Icon(Icons.terminal, size: 18),
                  label: const Text('Своя команда'),
                ),
              ],
              TextButton.icon(
                onPressed: () => editRemoteAgent(context, a, ui: ui),
                icon: const Icon(Icons.add_link, size: 18),
                label: const Text('По ссылке'),
              ),
            ],
          ),
          if (_msg != null) Text(_msg!, style: muted),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(ui.autoApproveTitle),
            subtitle: Text(ui.autoApproveNote),
            value: a.autoApproveTools,
            onChanged: (v) => a.autoApproveTools = v,
          ),
          if (a.client?.canLogout ?? false)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () async {
                  final e = await a.signOut();
                  if (mounted) setState(() => _msg = e);
                },
                icon: const Icon(Icons.logout, size: 18),
                label: const Text('Выйти из аккаунта агента'),
              ),
            ),
          if (widget.control case final ctl?)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Управление из Claude Code на этом ПК'),
              subtitle: Text(ctl.error ?? 'Claude Code сможет вызывать инструменты этого окна'),
              value: ctl.enabled,
              onChanged: (v) => ctl.enabled = v,
            ),
          if (b != null && canRunLocalAgents) ...[
            const SectionLabel('Доступ с планшета'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Пускать планшет к агенту на этом ПК'),
              subtitle: Text(
                b.error ??
                    (b.running
                        ? 'Включено${b.clients > 0 ? ', подключено: ${b.clients}' : ''}'
                        : 'Планшет и ПК должны быть в одной домашней сети'),
              ),
              value: b.enabled,
              onChanged: b.setEnabled,
            ),
            if (b.running) ...[
              for (final l in b.links.take(3))
                Row(
                  children: [
                    Expanded(child: HiddenOnShot(child: ChatCode(l, maxHeight: 60))),
                    AgentButton(
                      icon: Icons.copy,
                      tooltip: 'Скопировать ссылку',
                      onPressed: () => Clipboard.setData(ClipboardData(text: l)),
                    ),
                  ],
                ),
              Text(
                'Введите ссылку на планшете: Агент → «Ввести ссылку с ПК». Кто знает ссылку, может запускать агента на этом '
                'компьютере, поэтому не пересылайте её. Связь не шифруется: включайте только в своей сети.',
                style: muted,
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(onPressed: b.renewToken, child: const Text('Сменить ключ')),
              ),
            ],
          ],
        ],
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Готово'))],
      );
    },
  );
}

Future<void> _editLocal(BuildContext context, AgentSystem a, AgentUi ui, [AgentConfig? old]) => _form(
  context,
  ui,
  title: old == null ? 'Своя команда' : old.name,
  hint: 'Программа, которая говорит по ACP через stdin и stdout.',
  fields: [
    ('Название', old?.name ?? ''),
    ('Команда', old == null ? '' : joinArgs([old.command, ...old.args])),
    (
      'Переменные (ИМЯ=значение, по одной в строке)',
      old?.env.entries.map((e) => '${e.key}=${e.value}').join('\n') ?? '',
    ),
  ],
  onSave: (v) {
    final cmd = splitArgs(v[1]);
    if (cmd.isEmpty) return 'Введите команду';
    final env = <String, String>{};
    for (final l in v[2].split('\n')) {
      if (l.trim().isEmpty) continue;
      final i = l.indexOf('=');
      if (i <= 0) return 'Переменная без знака «=»: $l';
      env[l.substring(0, i).trim()] = l.substring(i + 1).trim();
    }
    a.saveAgent(
      AgentConfig(
        id: old?.id ?? 'own-${DateTime.now().millisecondsSinceEpoch}',
        name: v[0].trim().isEmpty ? cmd.first : v[0].trim(),
        command: cmd.first,
        args: cmd.sublist(1),
        env: env,
      ),
    );
    return null;
  },
);

/// Подключить агента на другом компьютере по ссылке `ws://`.
Future<void> editRemoteAgent(
  BuildContext context,
  AgentSystem a, {
  AgentConfig? old,
  AgentUi ui = const AgentUi(),
}) => _form(
  context,
  ui,
  title: 'Подключение по ссылке',
  hint:
      'Ссылка из ${a.app.title} на ПК: настройки агента → «Доступ с планшета». Подойдёт и другой сервер ACP по WebSocket, '
      'но без инструментов приложения.',
  fields: [
    ('Ссылка ws://…', old == null ? '' : '${old.url}${old.token.isEmpty ? '' : '#${Uri.encodeComponent(old.token)}'}'),
    ('Название', old?.name ?? 'Мой ПК'),
  ],
  onSave: (v) {
    final l = AgentConfig.parseLink(v[0]);
    if (l == null) return 'Ссылка должна начинаться с ws:// или wss://';
    final c = AgentConfig(
      id: old?.id ?? 'link-${DateTime.now().millisecondsSinceEpoch}',
      name: v[1].trim().isEmpty ? 'Мой ПК' : v[1].trim(),
      kind: AgentKind.remote,
      url: l.$1,
      token: l.$2,
      cwd: old?.cwd ?? '',
    );
    a.saveAgent(c);
    if (old == null) {
      unawaited(a.select(c).then((_) => a.connect()));
    }
    return null;
  },
);

/// Подключить модель по ключу API; новая сразу становится выбранной.
Future<void> editApiAgent(BuildContext context, AgentSystem a, {AgentConfig? old, AgentUi ui = const AgentUi()}) =>
    ui.show<void>(
      context,
      'Агент по ключу API',
      Builder(
        builder: (ctx) => ConnectionForm(
          initial: old?.api,
          http: a.chatHttp,
          submitLabel: old == null ? 'Подключить' : 'Сохранить',
          keyNote:
              'Ключ хранится в настройках приложения на этом устройстве и отправляется только выбранному сервису. '
              'Туда же уходят ваши сообщения и данные, которые агент получает от приложения.',
          dialogBuilder: ui.dialogBuilder,
          onLink: ui.openUrl == null ? null : (u) => unawaited(ui.openUrl!(Uri.parse(u))),
          onCancel: () => Navigator.pop(ctx),
          onSubmit: (c) {
            Navigator.pop(ctx);
            final x = AgentConfig.byKey(old?.id ?? 'api-${DateTime.now().millisecondsSinceEpoch}', c);
            a.saveAgent(x);
            if (old == null) unawaited(a.select(x));
          },
        ),
      ),
    );

Future<void> _form(
  BuildContext context,
  AgentUi ui, {
  required String title,
  required String hint,
  required List<(String, String)> fields,
  required String? Function(List<String>) onSave,
}) => ui.show<void>(context, title, _FormDialog(hint: hint, fields: fields, onSave: onSave));

class _FormDialog extends StatefulWidget {
  const _FormDialog({required this.hint, required this.fields, required this.onSave});
  final String hint;
  final List<(String, String)> fields;
  final String? Function(List<String>) onSave;

  @override
  State<_FormDialog> createState() => _FormDialogState();
}

class _FormDialogState extends State<_FormDialog> {
  late final _c = [for (final f in widget.fields) TextEditingController(text: f.$2)];
  String? _error;

  @override
  void dispose() {
    for (final c in _c) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DialogBody(
    content: [
      if (widget.hint.isNotEmpty)
        Text(widget.hint, style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onSurfaceVariant)),
      for (final (i, f) in widget.fields.indexed)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: HiddenOnShot(
            child: TextField(
              controller: _c[i],
              autofocus: i == 0,
              minLines: 1,
              maxLines: f.$1.contains('строке') ? 4 : 1,
              decoration: InputDecoration(labelText: f.$1),
            ),
          ),
        ),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          // в тексте может быть строка с ключом
          child: HiddenOnShot(
            child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
        ),
    ],
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
      FilledButton(
        onPressed: () {
          final e = widget.onSave([for (final c in _c) c.text]);
          e == null ? Navigator.pop(context) : setState(() => _error = e);
        },
        child: const Text('Сохранить'),
      ),
    ],
  );
}

/// Прошлые разговоры текущего проекта.
Future<void> showAgentHistory(BuildContext context, AgentSystem a, {AgentUi ui = const AgentUi()}) =>
    ui.show<void>(context, 'Прошлые разговоры', _HistoryDialog(a: a, ui: ui));

class _HistoryDialog extends StatefulWidget {
  const _HistoryDialog({required this.a, required this.ui});
  final AgentSystem a;
  final AgentUi ui;

  @override
  State<_HistoryDialog> createState() => _HistoryDialogState();
}

class _HistoryDialogState extends State<_HistoryDialog> {
  AgentSystem get a => widget.a;
  List<AgentSessionInfo>? _list;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final l = await a.sessions();
      if (mounted) setState(() => _list = l);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  static String _when(DateTime? t) {
    if (t == null) return '';
    String two(int v) => '$v'.padLeft(2, '0');
    return '${two(t.day)}.${two(t.month)}.${t.year} ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) => DialogBody(
    content: [
      if (_error != null) Text(_error!),
      if (_list == null && _error == null) const Center(child: CircularProgressIndicator()),
      if (_list?.isEmpty ?? false) const Text('Пока пусто'),
      for (final s in _list ?? const <AgentSessionInfo>[])
        ListTile(
          contentPadding: EdgeInsets.zero,
          selected: s.id == a.sessionId,
          title: Text(s.title, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text(_when(s.updated)),
          onTap: () {
            Navigator.pop(context);
            if (s.id != a.sessionId) unawaited(a.openSession(s.id));
          },
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (a.client?.canSetTitle ?? false)
                AgentButton(
                  icon: Icons.edit_outlined,
                  tooltip: 'Переименовать',
                  onPressed: () => _form(
                    context,
                    widget.ui,
                    title: 'Название разговора',
                    hint: '',
                    fields: [('Название', s.title)],
                    onSave: (v) {
                      if (v[0].trim().isEmpty) return 'Введите название';
                      unawaited(
                        a.renameSession(s.id, v[0].trim()).then((e) {
                          if (mounted) setState(() => _error = e);
                          return _load();
                        }),
                      );
                      return null;
                    },
                  ),
                ),
              if (a.client?.canDelete ?? false)
                AgentButton(
                  icon: Icons.delete_outline,
                  tooltip: 'Удалить разговор',
                  onPressed: () async {
                    final ok = await widget.ui.confirm(
                      context,
                      'Удалить разговор?',
                      Text('«${s.title}» удалится насовсем.'),
                      'Удалить',
                    );
                    if (!ok) return;
                    final e = await a.deleteSession(s.id);
                    if (mounted) setState(() => _error = e);
                    await _load();
                  },
                ),
            ],
          ),
        ),
    ],
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Закрыть'))],
  );
}
