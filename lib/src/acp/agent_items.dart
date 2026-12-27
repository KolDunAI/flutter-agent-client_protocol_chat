/// Элементы переписки с агентом и запросы, ждущие ответа пользователя.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../api.dart' show Json;
import 'acp_client.dart';

/// Текст от агента без невидимых символов и смены направления письма:
/// ими можно подменить вид команды, пути или адреса.
String cleanLabel(Object? s) => '${s ?? ''}'.replaceAll(
  RegExp('[\u0000-\u0008\u000B-\u001F\u007F-\u009F\u061C\u200B-\u200F\u202A-\u202E\u2060-\u2069\uFEFF]'),
  '',
);

sealed class AgentItem {}

enum AgentRole { user, agent, thought }

class MessageItem extends AgentItem {
  MessageItem(this.role, {this.messageId});
  final AgentRole role;
  final String? messageId;
  final parts = <AgentContent>[];

  String get text => [
    for (final p in parts)
      if (p is TextContent) p.text.toString(),
  ].join('\n');

  void add(Json block) {
    if (block['type'] == 'text') {
      final t = '${block['text'] ?? ''}';
      final last = parts.lastOrNull;
      if (last is TextContent) {
        last.text.write(t);
      } else if (t.isNotEmpty) {
        parts.add(TextContent(t));
      }
      return;
    }
    final c = AgentContent.of(block);
    if (c != null) parts.add(c);
  }
}

sealed class AgentContent {
  /// Блок содержимого ACP (text, image, audio, resource, resource_link).
  static AgentContent? of(Json b) {
    switch (b['type']) {
      case 'text':
        return TextContent('${b['text'] ?? ''}');
      case 'image':
        try {
          return ImageContent(base64Decode('${b['data']}'.replaceAll(RegExp(r'\s'), '')));
        } on FormatException {
          return const FileContent('картинка не читается', '');
        }
      case 'audio':
        return const FileContent('Звук', '');
      case 'resource_link':
        return FileContent(cleanLabel(b['title'] ?? b['name'] ?? b['uri']), cleanLabel(b['uri']));
      case 'resource':
        final r = asJson(b['resource']);
        return FileContent(cleanLabel(r['uri']), cleanLabel(r['uri']), text: r['text'] as String?);
    }
    return null;
  }
}

class TextContent extends AgentContent {
  TextContent(String s) : text = StringBuffer(s);
  final StringBuffer text;
}

class ImageContent extends AgentContent {
  ImageContent(this.bytes);
  final Uint8List bytes;
}

class FileContent implements AgentContent {
  const FileContent(this.name, this.uri, {this.text});
  final String name;
  final String uri;
  final String? text;
}

/// Правка файла.
class DiffContent extends AgentContent {
  DiffContent(this.path, this.oldText, this.newText);
  final String path;
  final String? oldText;
  final String newText;
}

class TerminalContent extends AgentContent {
  TerminalContent(this.id);
  final String id;
}

class ToolItem extends AgentItem {
  ToolItem(this.id);
  final String id;
  String title = '';
  String name = '';
  String kind = 'other';
  String status = 'pending';
  List<AgentContent> content = const [];
  List<String> locations = const [];
  Object? rawInput;
  Object? rawOutput;

  bool get running => status == 'pending' || status == 'in_progress';

  void update(Json u) {
    if (u['title'] != null) title = cleanLabel(u['title']);
    if (u['kind'] is String) kind = u['kind']! as String;
    if (u['status'] is String) status = u['status']! as String;
    final n = u['name'] ?? asJson(asJson(u['_meta'])['claudeCode'])['toolName'];
    if (n is String) name = cleanLabel(n);
    if (u['content'] is List) {
      content = [
        for (final c in asJsonList(u['content']))
          ?switch (c['type']) {
            'content' => AgentContent.of(asJson(c['content'])),
            'diff' => DiffContent(cleanLabel(c['path']), c['oldText'] as String?, '${c['newText'] ?? ''}'),
            'terminal' => TerminalContent('${c['terminalId']}'),
            _ => null,
          },
      ];
    }
    if (u['locations'] is List) {
      locations = [
        for (final l in asJsonList(u['locations'])) '${cleanLabel(l['path'])}${l['line'] == null ? '' : ':${l['line']}'}',
      ];
    }
    if (u['rawInput'] != null) rawInput = u['rawInput'];
    if (u['rawOutput'] != null) rawOutput = u['rawOutput'];
  }
}

class PlanEntry {
  const PlanEntry(this.text, this.status, this.priority);
  final String text;
  final String status;
  final String priority;
}

class PlanItem extends AgentItem {
  PlanItem(this.id);

  /// Пусто — основной план сеанса.
  final String id;
  List<PlanEntry> entries = const [];
  String? markdown;

  static List<PlanEntry> parse(Object? v) => [
    for (final e in asJsonList(v))
      PlanEntry(cleanLabel(e['content']), '${e['status'] ?? 'pending'}', '${e['priority'] ?? 'medium'}'),
  ];
}

class NoticeItem extends AgentItem {
  NoticeItem(this.text, {this.severity = 'info', this.id, this.detail = ''});
  String text;
  String severity;
  final String? id;
  String detail;
}

/// Вопрос пользователю: разрешение, форма или ссылка.
sealed class AgentAsk {
  AgentAsk(this.sessionId);
  final String? sessionId;
}

class AskOption {
  const AskOption(this.id, this.name, this.kind);
  final String id;
  final String name;

  /// allow_once | allow_always | reject_once | reject_always
  final String kind;
  bool get allow => kind.startsWith('allow');
}

class PermissionAsk extends AgentAsk {
  PermissionAsk(super.sessionId, this.title, this.options, {this.detail = '', this.tool});
  final String title;

  /// Полностью: команда, путь, аргументы.
  final String detail;
  final List<AskOption> options;
  final ToolItem? tool;
  final _done = Completer<String?>();

  /// id варианта; null — отменено.
  Future<String?> get answer => _done.future;
  void reply(String? id) {
    if (!_done.isCompleted) _done.complete(id);
  }
}

class AskField {
  AskField(this.key, Json s, {required this.required})
    : type = '${s['type'] ?? 'string'}',
      title = cleanLabel(s['title'] ?? key),
      description = cleanLabel(s['description']),
      min = s['minimum'] as num?,
      max = s['maximum'] as num?,
      minLength = (s['minLength'] as num?)?.toInt(),
      maxLength = (s['maxLength'] as num?)?.toInt(),
      pattern = s['pattern'] as String?,
      minItems = (s['minItems'] as num?)?.toInt(),
      maxItems = (s['maxItems'] as num?)?.toInt(),
      options = _options(s['type'] == 'array' ? asJson(s['items']) : s),
      value = s['default'];

  static List<(String, String)> _options(Json s) {
    final titled = s['oneOf'] ?? s['anyOf'];
    if (titled is List) {
      return [for (final o in asJsonList(titled)) ('${o['const']}', cleanLabel(o['title'] ?? o['const']))];
    }
    final names = s['enumNames'] as List?;
    return [
      for (final (i, v) in (s['enum'] as List? ?? const []).indexed)
        ('$v', cleanLabel(names != null && i < names.length ? names[i] : v)),
    ];
  }

  final String key, type, title, description;
  final bool required;
  final num? min, max;
  final int? minLength, maxLength, minItems, maxItems;
  final String? pattern;
  final List<(String, String)> options;
  Object? value;

  /// null — годится; иначе текст ошибки.
  String? check() {
    final v = value;
    if (v == null || v == '' || (v is List && v.isEmpty)) return required ? 'Заполните поле' : null;
    switch (type) {
      case 'number' || 'integer':
        final n = v is num ? v : num.tryParse('$v'.replaceAll(',', '.'));
        if (n == null || (type == 'integer' && n != n.roundToDouble())) return 'Нужно число';
        if (min != null && n < min!) return 'Не меньше $min';
        if (max != null && n > max!) return 'Не больше $max';
      case 'array':
        final l = v is List ? v.length : 0;
        if (minItems != null && l < minItems!) return 'Выберите не меньше $minItems';
        if (maxItems != null && l > maxItems!) return 'Выберите не больше $maxItems';
      case 'string':
        final s = '$v';
        if (minLength != null && s.length < minLength!) return 'Не короче $minLength символов';
        if (maxLength != null && s.length > maxLength!) return 'Не длиннее $maxLength символов';
        if (pattern != null) {
          try {
            if (!RegExp(pattern!).hasMatch(s)) return 'Не подходит под формат';
          } on FormatException {
            // шаблон агента не разобрался: проверит сам агент
          }
        }
    }
    return null;
  }

  Object? get result => switch (type) {
    'number' => value is num ? value : num.tryParse('$value'.replaceAll(',', '.')),
    'integer' => (value is num ? value! as num : num.tryParse('$value'))?.toInt(),
    'boolean' => value == true,
    _ => value,
  };
}

class FormAsk extends AgentAsk {
  FormAsk(super.sessionId, this.message, Json schema)
    : fields = [
        for (final e in asJson(schema['properties']).entries)
          AskField(e.key, asJson(e.value), required: (schema['required'] as List?)?.contains(e.key) ?? false),
      ];
  final String message;
  final List<AskField> fields;
  final _done = Completer<Json>();
  Future<Json> get answer => _done.future;

  void accept() => _finish({
    'action': 'accept',
    'content': {
      for (final f in fields)
        if (f.type == 'boolean' ? f.value != null : f.value != null && f.value != '') f.key: f.result,
    },
  });
  void decline() => _finish({'action': 'decline'});
  void cancel() => _finish({'action': 'cancel'});
  void _finish(Json j) {
    if (!_done.isCompleted) _done.complete(j);
  }
}

class UrlAsk extends AgentAsk {
  UrlAsk(super.sessionId, this.message, this.url, this.id);
  final String message;
  final Uri url;
  final String id;
  final _done = Completer<Json>();
  Future<Json> get answer => _done.future;
  void reply(String action) {
    if (!_done.isCompleted) _done.complete({'action': action});
  }
}
