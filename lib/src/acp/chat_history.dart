/// История разговоров: каждый разговор — отдельный файл, список группируется
/// по проектам. Ключей API и картинок в записях нет.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../message.dart';
import 'acp_client.dart' show asJson;
import 'agent_items.dart';

/// Заголовок сохранённого разговора.
class SavedChat {
  SavedChat({
    required this.id,
    required this.project,
    this.projectTitle = '',
    this.agentId = '',
    this.agentName = '',
    this.api = false,
    this.sessionId,
    this.title = '',
    this.named = false,
    this.stored = true,
    DateTime? updated,
  }) : updated = updated ?? DateTime.now();

  /// Имя файла без расширения.
  final String id;

  /// Ключ проекта, в котором шёл разговор, и его название на тот момент.
  final String project;
  String projectTitle;

  String agentId, agentName;

  /// Разговор с моделью по ключу; иначе — с агентом ACP.
  final bool api;

  /// Номер сеанса у агента ACP: по нему он сам вспоминает разговор.
  String? sessionId;
  String title;

  /// Название дал человек: автоматически его не меняем.
  bool named;

  /// false — разговор помнит только агент, записи у приложения ещё нет.
  bool stored;
  DateTime updated;

  static final _random = math.Random();
  static String newId() =>
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-${_random.nextInt(1 << 32).toRadixString(36)}';

  Map<String, Object?> toJson() => {
    'v': 1,
    'project': project,
    'projectTitle': projectTitle,
    'agentId': agentId,
    'agentName': agentName,
    if (api) 'api': true,
    'sessionId': ?sessionId,
    'title': title,
    if (named) 'named': true,
    'updated': updated.toUtc().toIso8601String(),
  };

  static SavedChat? fromJson(String id, Object? j) {
    if (j is! Map || j['project'] is! String) return null;
    return SavedChat(
      id: id,
      project: j['project'] as String,
      projectTitle: cleanLabel(j['projectTitle']),
      agentId: '${j['agentId'] ?? ''}',
      agentName: cleanLabel(j['agentName']),
      api: j['api'] == true,
      sessionId: j['sessionId'] as String?,
      title: cleanLabel(j['title']),
      named: j['named'] == true,
      updated: DateTime.tryParse('${j['updated']}')?.toLocal() ?? DateTime(2000),
    );
  }
}

/// Разговоры одного проекта, свежие первыми.
class ChatGroup {
  ChatGroup(this.project, this.title, this.chats, {this.current = false});
  final String project, title;
  final List<SavedChat> chats;

  /// Это проект, открытый сейчас.
  final bool current;
}

/// Открытый проект первым, остальные — по последнему разговору. [titles] —
/// нынешние названия проектов: они могли измениться после разговора.
List<ChatGroup> groupChats(List<SavedChat> chats, {required String current, Map<String, String> titles = const {}}) {
  final by = <String, List<SavedChat>>{};
  for (final c in [...chats]..sort((a, b) => b.updated.compareTo(a.updated))) {
    (by[c.project] ??= []).add(c);
  }
  ChatGroup group(String key) {
    final list = by[key]!;
    final name = titles[key] ?? list.map((c) => c.projectTitle).where((s) => s.isNotEmpty).firstOrNull ?? '';
    final file = key.split(RegExp(r'[\\/]')).last;
    return ChatGroup(key, name.isNotEmpty ? name : (file.isEmpty ? 'Без проекта' : file), list, current: key == current);
  }

  return [
    if (by.containsKey(current)) group(current),
    for (final k in by.keys)
      if (k != current) group(k),
  ];
}

/// Хранилище разговоров. Без папки держит их до закрытия приложения.
class AgentChatHistory {
  AgentChatHistory(FutureOr<Directory> Function() this._dir);
  AgentChatHistory.memory() : _dir = null;

  final FutureOr<Directory> Function()? _dir;
  final _memory = <String, String>{};
  final _deleted = <String>{};
  Future<void> _tail = Future.value();

  /// Почему не получилась последняя запись; null — всё сохранено.
  String? error;

  Future<File> _file(String id) async {
    if (!RegExp(r'^[\w-]+$').hasMatch(id)) throw ArgumentError('Плохой номер разговора');
    return File('${(await _dir!()).path}${Platform.pathSeparator}$id.json');
  }

  /// Записи идут по очереди: поздняя не обгонит раннюю.
  Future<void> _queue(Future<void> Function() job) => _tail = _tail.then((_) async {
    try {
      await job();
      error = null;
    } on Object catch (e) {
      error = '$e';
    }
  });

  /// Дождаться начатых записей.
  Future<void> flush() => _tail;

  /// Записать разговор целиком. [body] — сообщения в JSON.
  Future<void> save(SavedChat c, List<Object?> body) {
    c.stored = true;
    // первая строка — заголовок: список читает только её
    final text = '${jsonEncode(c.toJson())}\n${jsonEncode(body)}\n';
    return _write(c.id, text);
  }

  Future<void> _write(String id, String text) => _queue(() async {
    if (_deleted.contains(id)) return;
    if (_dir == null) {
      _memory[id] = text;
      return;
    }
    final f = await _file(id);
    await f.parent.create(recursive: true);
    // через временный файл: сбой посреди записи не портит разговор
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(text, flush: true);
    await tmp.rename(f.path);
  });

  Future<void> delete(String id) {
    _deleted.add(id);
    return _queue(() async {
      if (_dir == null) {
        _memory.remove(id);
        return;
      }
      final f = await _file(id);
      if (await f.exists()) await f.delete();
    });
  }

  /// Переименовать, не трогая сообщений.
  Future<void> rename(String id, String title) async {
    final r = await load(id);
    if (r == null) return;
    final (c, body) = r;
    c
      ..title = title
      ..named = true;
    await save(c, body);
  }

  /// Заголовки всех разговоров, свежие первыми. Повреждённые пропускаются.
  Future<List<SavedChat>> list() async {
    await _tail;
    final out = <SavedChat>[];
    void add(String id, String line) {
      try {
        final c = SavedChat.fromJson(id, jsonDecode(line));
        if (c != null) out.add(c);
      } on FormatException {
        // недописанный файл
      }
    }

    if (_dir == null) {
      _memory.forEach((id, s) => add(id, s.split('\n').first));
    } else {
      final d = await _dir();
      if (!await d.exists()) return out;
      await for (final f in d.list()) {
        if (f is! File || !f.path.endsWith('.json')) continue;
        final name = f.uri.pathSegments.last;
        try {
          final line = await f.openRead().transform(utf8.decoder).transform(const LineSplitter()).first;
          add(name.substring(0, name.length - 5), line);
        } on Object {
          // файл удалили или он пуст
        }
      }
    }
    return out..sort((a, b) => b.updated.compareTo(a.updated));
  }

  /// Заголовок и сообщения; null — записи нет или она повреждена.
  Future<(SavedChat, List<Object?>)?> load(String id) async {
    await _tail;
    try {
      final text = _dir == null ? _memory[id] : await (await _file(id)).readAsString();
      if (text == null) return null;
      final cut = text.indexOf('\n');
      final c = SavedChat.fromJson(id, jsonDecode(text.substring(0, cut)));
      final body = jsonDecode(text.substring(cut + 1));
      return c == null || body is! List ? null : (c, body.cast<Object?>());
    } on Object {
      return null;
    }
  }
}

// ---- перевод между видами записи ------------------------------------------

/// Название по первому сообщению человека.
String chatTitle(String first) {
  final s = cleanLabel(first).trim().split('\n').first.trim();
  return s.isEmpty ? 'Картинка' : (s.length > 80 ? '${s.substring(0, 80).trimRight()}…' : s);
}

/// Элементы для показа из записи любого вида. [appId] — имя приложения:
/// по нему инструменты получают понятные названия.
List<AgentItem> itemsOfSaved(SavedChat c, List<Object?> body, String appId) =>
    c.api ? _itemsOfMessages(body, appId) : [for (final j in body) ?agentItemFromJson(j)];

List<AgentItem> _itemsOfMessages(List<Object?> body, String appId) {
  final out = <AgentItem>[];
  void text(AgentRole r, String s) {
    if (s.trim().isNotEmpty) out.add(MessageItem(r)..parts.add(TextContent(s)));
  }

  for (final j in body) {
    final m = ChatMessage.fromJson(j);
    if (m == null) continue;
    switch (m.role) {
      case ChatRole.notice:
        out.add(NoticeItem(m.text));
      case ChatRole.user:
        text(AgentRole.user, m.text);
      case ChatRole.assistant:
        text(AgentRole.thought, m.reasoning);
        text(AgentRole.agent, m.text);
        for (final c in m.calls) {
          out.add(
            ToolItem(c.id)
              ..name = 'mcp__${appId}__${cleanLabel(c.name)}'
              ..status = c.status == ToolStatus.done ? 'completed' : 'failed'
              ..rawInput = c.safeArgs
              ..content = [TextContent(c.output?.text ?? '')],
          );
        }
    }
  }
  return out;
}

/// Сообщения для модели по ключу из записи любого вида. Действия агента ACP
/// становятся строками текста: таких инструментов у модели может не быть.
List<Object?> messagesOfSaved(SavedChat c, List<Object?> body, String Function(ToolItem t) titleOf) {
  if (c.api) return body;
  final out = <ChatMessage>[];
  void add(ChatRole r, String s) {
    if (s.trim().isEmpty) return;
    final last = out.lastOrNull;
    if (last != null && last.role == r) {
      last.text = '${last.text}\n\n$s';
    } else {
      out.add(ChatMessage(r, text: s));
    }
  }

  for (final i in itemsOfSaved(c, body, '')) {
    switch (i) {
      case MessageItem(role: AgentRole.user):
        add(ChatRole.user, _plain(i));
      case MessageItem(role: AgentRole.agent):
        add(ChatRole.assistant, _plain(i));
      case ToolItem():
        add(ChatRole.assistant, '[${titleOf(i)}${i.status == 'failed' ? ': не получилось' : ''}]');
      case MessageItem() || PlanItem() || NoticeItem():
        break;
    }
  }
  return [for (final m in out) m.toJson()];
}

String _plain(MessageItem m) => [
  for (final p in m.parts)
    switch (p) {
      TextContent() => p.text.toString(),
      FileContent() => '[${p.name}]',
      ImageContent() => '[картинка]',
      _ => '',
    },
].where((s) => s.isNotEmpty).join('\n');

/// Сколько раз писал человек.
int userTurns(List<AgentItem> items) => items.where((i) => i is MessageItem && i.role == AgentRole.user).length;

/// Пояснение, с которым разговор переходит к агенту в другом проекте.
String movedNote(SavedChat from) =>
    'Разговор начат в другом проекте${from.projectTitle.isEmpty ? '' : ' («${from.projectTitle}»)'}. '
    'Номера, названия и результаты действий из него относятся к тому проекту: в открытом сейчас проверяй их заново.';

/// Запись разговора текстом: её получает агент, который сам его не помнит.
String transcriptOf(List<AgentItem> items, String Function(ToolItem t) titleOf, {int max = 60000}) {
  final lines = <String>[];
  for (final i in items) {
    switch (i) {
      case MessageItem(role: AgentRole.user):
        lines.add('Пользователь: ${_plain(i)}');
      case MessageItem(role: AgentRole.agent):
        lines.add('Агент: ${_plain(i)}');
      case ToolItem():
        final out = [
          for (final c in i.content)
            if (c is TextContent) c.text.toString(),
        ].join('\n').trim();
        lines.add(
          '[Действие: ${titleOf(i)}${i.status == 'failed' ? ', не получилось' : ''}]'
          '${out.isEmpty ? '' : '\n${_head(out, 400)}'}',
        );
      case MessageItem() || PlanItem() || NoticeItem():
        break;
    }
  }
  var from = lines.length, size = 0;
  while (from > 0 && size + lines[from - 1].length <= max) {
    size += lines[--from].length;
  }
  if (from == lines.length && lines.isNotEmpty) return '[начало пропущено]\n${lines.last.substring(lines.last.length - max)}';
  return [if (from > 0) '[начало пропущено]', ...lines.skip(from)].join('\n\n');
}

String _head(String s, int max) => s.length > max ? '${s.substring(0, max)}…' : s;

// ---- элементы ACP ----------------------------------------------------------

const _maxText = 6000; // столько же показывает панель

/// Элемент в JSON. Картинки не сохраняются. [terminal] — вывод терминала.
Map<String, Object?> agentItemToJson(AgentItem i, {String? Function(String id)? terminal}) {
  Object? part(AgentContent c, {int? max}) {
    String cut(String s) => max == null ? s : _head(s, max);
    return switch (c) {
      TextContent() => {'text': cut(c.text.toString())},
      ImageContent() => {'file': 'картинка не сохранилась'},
      FileContent() => {'file': c.name, 'uri': c.uri},
      DiffContent() => {'diff': c.path, 'old': ?(c.oldText == null ? null : _head(c.oldText!, _maxText)), 'new': _head(c.newText, _maxText)},
      TerminalContent() => {'text': _head(terminal?.call(c.id) ?? '', _maxText)},
    };
  }

  Object? raw(Object? v) {
    if (v == null) return null;
    final s = v is String ? v : jsonEncode(v);
    if (s.length <= _maxText) return v;
    // от больших аргументов остаются короткие поля: по ним строится название
    return v is Map
        ? {for (final e in v.entries) '${e.key}': e.value is num || e.value is bool ? e.value : _head('${e.value}', 300)}
        : _head(s, _maxText);
  }

  return switch (i) {
    MessageItem() => {
      't': i.role.name,
      'parts': [for (final p in i.parts) part(p)],
    },
    ToolItem() => {
      't': 'tool',
      'id': i.id,
      'title': i.title,
      'name': i.name,
      'kind': i.kind,
      'status': i.status,
      if (i.locations.isNotEmpty) 'locations': i.locations,
      'in': ?raw(i.rawInput),
      if (i.content.isEmpty) 'out': ?raw(i.rawOutput),
      if (i.content.isNotEmpty) 'content': [for (final c in i.content) part(c, max: _maxText)],
    },
    PlanItem() => {
      't': 'plan',
      'id': i.id,
      'markdown': ?i.markdown,
      'entries': [
        for (final e in i.entries) {'content': e.text, 'status': e.status, 'priority': e.priority},
      ],
    },
    NoticeItem() => {
      't': 'notice',
      'text': i.text,
      'severity': i.severity,
      if (i.detail.isNotEmpty) 'detail': i.detail,
    },
  };
}

AgentItem? agentItemFromJson(Object? json) {
  final j = asJson(json);
  List<AgentContent> parts(Object? v) => [
    for (final x in (v is List ? v : const []))
      if (x is Map)
        if (x['text'] is String)
          TextContent(x['text'] as String)
        else if (x['diff'] is String)
          DiffContent(x['diff'] as String, x['old'] as String?, '${x['new'] ?? ''}')
        else if (x['file'] != null)
          FileContent('${x['file']}', '${x['uri'] ?? ''}'),
  ];
  switch (j['t']) {
    case 'user' || 'agent' || 'thought':
      return MessageItem(AgentRole.values.byName('${j['t']}'))..parts.addAll(parts(j['parts']));
    case 'tool':
      return ToolItem('${j['id']}')
        ..title = '${j['title'] ?? ''}'
        ..name = '${j['name'] ?? ''}'
        ..kind = '${j['kind'] ?? 'other'}'
        ..status = j['status'] == 'completed' ? 'completed' : 'failed' // оборванное не продолжится
        ..locations = [for (final l in (j['locations'] is List ? j['locations']! as List : const [])) '$l']
        ..rawInput = j['in']
        ..rawOutput = j['out']
        ..content = parts(j['content']);
    case 'plan':
      return PlanItem('${j['id'] ?? ''}')
        ..markdown = j['markdown'] as String?
        ..entries = PlanItem.parse(j['entries']);
    case 'notice':
      return NoticeItem('${j['text'] ?? ''}', severity: '${j['severity'] ?? 'info'}', detail: '${j['detail'] ?? ''}');
  }
  return null;
}
