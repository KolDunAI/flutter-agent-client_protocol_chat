import 'dart:convert';
import 'dart:typed_data';

/// Ответ инструмента: текст для модели и, если нужно, картинки.
class ToolOutput {
  const ToolOutput(this.text, {this.images = const [], this.isError = false});
  final String text;
  final List<Uint8List> images;
  final bool isError;
}

/// Инструмент приложения, который модель может вызвать.
class AgentTool {
  const AgentTool({
    required this.name,
    required this.description,
    required this.run,
    this.parameters = const {'type': 'object', 'properties': <String, Object?>{}},
    this.readOnly = false,
    this.title,
  });

  /// Латиница, цифры, `_` и `-`.
  final String name;
  final String description;

  /// JSON Schema аргументов.
  final Map<String, Object?> parameters;
  final Future<ToolOutput> Function(Map<String, Object?> args) run;

  /// Ничего не меняет — выполняется без вопроса.
  final bool readOnly;

  /// Понятное имя действия для человека.
  final String Function(Map<String, Object?> args)? title;
}

enum ToolStatus { waiting, running, done, failed }

/// Вызов инструмента внутри ответа модели.
class ToolCall {
  ToolCall({this.id = '', this.name = '', this.arguments = ''});
  String id;
  String name;

  /// JSON от модели, как пришёл.
  String arguments;

  /// Служебные поля сервиса, которые надо вернуть без изменений.
  Object? extra;
  ToolStatus status = ToolStatus.running;
  ToolOutput? output;

  /// Аргументы; [FormatException], если модель прислала не объект.
  Map<String, Object?> parse() {
    if (arguments.trim().isEmpty) return {};
    final v = jsonDecode(arguments);
    if (v is! Map) throw const FormatException('аргументы должны быть объектом JSON');
    return v.cast<String, Object?>();
  }

  Map<String, Object?> get safeArgs {
    try {
      return parse();
    } on FormatException {
      return const {};
    }
  }
}

enum ChatRole { user, assistant, notice }

class ChatMessage {
  ChatMessage(this.role, {this.text = '', this.images = const [], this.context, this.model});

  final ChatRole role;
  String text;
  List<Uint8List> images;

  /// Скрытая от человека справка о состоянии приложения.
  final String? context;

  /// Какая модель ответила.
  final String? model;

  String reasoning = '';

  /// Имя поля, если размышления надо вернуть строкой (`reasoning_content`).
  String? reasoningField;
  List<Map<String, Object?>> reasoningDetails = [];
  List<ToolCall> calls = [];

  bool get isEmpty => text.trim().isEmpty && reasoning.trim().isEmpty && calls.isEmpty && images.isEmpty;

  /// Картинки в запись не попадают: они тяжёлые.
  Map<String, Object?> toJson() => {
    'role': role.name,
    if (text.isNotEmpty) 'text': text,
    if (images.isNotEmpty) 'images': images.length,
    'context': ?context,
    'model': ?model,
    if (reasoning.isNotEmpty) 'reasoning': reasoning,
    'reasoningField': ?reasoningField,
    if (reasoningDetails.isNotEmpty) 'reasoningDetails': reasoningDetails,
    if (calls.isNotEmpty)
      'calls': [
        for (final c in calls)
          {
            'id': c.id,
            'name': c.name,
            'args': c.arguments,
            'extra': ?c.extra,
            if (c.output != null) 'out': c.output!.text,
            if (c.output?.isError ?? true) 'error': true,
          },
      ],
  };

  static ChatMessage? fromJson(Object? j) {
    if (j is! Map) return null;
    final role = ChatRole.values.where((r) => r.name == j['role']).firstOrNull;
    if (role == null) return null;
    final lost = j['images'] is num && role == ChatRole.user;
    return ChatMessage(
        role,
        text: '${j['text'] ?? ''}${lost ? '\n[картинка из прошлого сеанса не сохранилась]' : ''}'.trim(),
        context: j['context'] as String?,
        model: j['model'] as String?,
      )
      ..reasoning = '${j['reasoning'] ?? ''}'
      ..reasoningField = j['reasoningField'] as String?
      ..reasoningDetails = [
        for (final d in (j['reasoningDetails'] as List? ?? const []))
          if (d is Map) d.cast<String, Object?>(),
      ]
      ..calls = [
        for (final c in (j['calls'] as List? ?? const []))
          if (c is Map)
            ToolCall(id: '${c['id']}', name: '${c['name']}', arguments: '${c['args'] ?? ''}')
              ..extra = c['extra']
              ..output = ToolOutput('${c['out'] ?? 'Прервано'}', isError: c['error'] == true)
              ..status = c['error'] == true ? ToolStatus.failed : ToolStatus.done,
      ];
  }
}
