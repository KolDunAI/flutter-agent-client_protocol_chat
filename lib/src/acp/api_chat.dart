/// Разговор по ключу API внутри [AgentSystem]: инструменты те же, что у
/// агентов ACP, и идут в одной с ними очереди.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../api.dart' show HttpFactory;
import '../connection.dart';
import '../controller.dart';
import '../message.dart';
import 'chat_history.dart';
import 'mcp_server.dart';

List<AgentTool> queuedTools(McpEndpoint e) => [
  for (final t in e.tools)
    AgentTool(
      name: t.name,
      description: t.description,
      parameters: t.parameters,
      readOnly: t.readOnly,
      title: t.title,
      run: (args) => e.call(t, args),
    ),
];

/// Разговор по ключу, который сам пишет себя в историю.
class ApiChatLog {
  ApiChatLog(this.chat, this.history, {this.head, required this.newHead, required this.onHead}) {
    chat.onHistoryChanged = save;
    chat.addListener(_onChange);
  }

  final AgentChatController chat;
  final AgentChatHistory history;

  /// Запись этого разговора; null — в нём ещё ничего не сказано.
  SavedChat? head;
  final SavedChat Function() newHead;

  /// Запись появилась или разговор очистили (null).
  final void Function(SavedChat? c) onHead;

  /// Уходит модели вместе с ближайшим сообщением человека.
  String? note;
  Timer? _timer;

  /// Длинный ход пишется и посередине: приложение могут закрыть.
  void _onChange() {
    if (chat.busy) _timer ??= Timer(const Duration(seconds: 2), save);
  }

  void save() {
    _timer?.cancel();
    _timer = null;
    final said = chat.messages.where((m) => m.role == ChatRole.user).firstOrNull;
    if (said == null) {
      if (chat.messages.isEmpty && head != null) onHead(head = null);
      return;
    }
    final fresh = newHead();
    final h = head ??= fresh;
    h
      ..agentName = chat.connection.model
      ..updated = DateTime.now();
    // пусто, когда проект или агент уже другой
    if (fresh.agentId.isNotEmpty) h.agentId = fresh.agentId;
    if (fresh.projectTitle.isNotEmpty) h.projectTitle = fresh.projectTitle;
    if (h.title.isEmpty) h.title = chatTitle(said.text);
    unawaited(history.save(h, chat.exportHistory()));
    onHead(h);
  }
}

/// С чего начать разговор: [head] — продолжить эту запись, null — новая.
typedef ApiChatStart = ({SavedChat? head, List<Object?> messages, String? note, bool old});

ApiChatLog makeApiChat({
  required ChatConnection connection,
  required McpEndpoint endpoint,
  required String systemPrompt,
  required String? Function()? context,
  required bool autoApprove,
  required void Function(ChatConnection c) onConnection,
  required AgentChatHistory history,
  required SavedChat Function() newHead,
  required void Function(ApiChatLog log, SavedChat? c) onHead,
  required Future<ApiChatStart?> start,
  HttpFactory? http,
}) {
  late final ApiChatLog log;
  final chat = AgentChatController(
    connection: connection,
    tools: queuedTools(endpoint),
    systemPrompt: systemPrompt,
    contextProvider: () {
      final parts = [?log.note, ?context?.call()].where((s) => s.isNotEmpty);
      log.note = null;
      return parts.isEmpty ? null : parts.join('\n\n');
    },
    autoApprove: autoApprove,
    onConnectionChanged: onConnection,
    http: http,
  );
  log = ApiChatLog(chat, history, newHead: newHead, onHead: (c) => onHead(log, c));
  unawaited(() async {
    try {
      final s = await start;
      if (s == null || chat.messages.isNotEmpty) return;
      log
        ..head = s.head
        ..note = s.note;
      chat.restoreHistory(s.messages);
      onHead(log, s.head);
      if (s.old) log.save(); // из прежней версии: сразу в историю
    } on Object {
      // запись не читается — начинаем с чистого листа
    }
  }());
  return log;
}

/// Разговор из прежних версий: лежал в папке проекта и был один. Переносится
/// в историю, файл остаётся рядом под другим именем.
Future<List<Object?>?> takeOldApiChat(Directory folder) async {
  final f = File('${folder.path}${Platform.pathSeparator}api-chat.json');
  if (!await f.exists()) return null;
  final j = jsonDecode(await f.readAsString());
  await f.rename('${folder.path}${Platform.pathSeparator}api-chat.old.json');
  return j is List && j.isNotEmpty ? j.cast<Object?>() : null;
}
