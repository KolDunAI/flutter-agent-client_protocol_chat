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

/// Чат по ключу; разговор хранится в файле `api-chat.json` папки [dir].
AgentChatController makeApiChat({
  required ChatConnection connection,
  required McpEndpoint endpoint,
  required String systemPrompt,
  required String? Function()? context,
  required bool autoApprove,
  required void Function(ChatConnection c) onConnection,
  required Future<Directory> Function() dir,
  HttpFactory? http,
}) {
  final folder = dir(); // папка этого проекта, даже если его уже закрыли
  unawaited(folder.then((_) {}, onError: (Object _) {}));
  Future<File> file() async => File('${(await folder).path}${Platform.pathSeparator}api-chat.json');
  final chat = AgentChatController(
    connection: connection,
    tools: queuedTools(endpoint),
    systemPrompt: systemPrompt,
    contextProvider: context,
    autoApprove: autoApprove,
    onConnectionChanged: onConnection,
    http: http,
  );
  Future<void> saving = Future.value();
  chat.onHistoryChanged = () {
    final text = jsonEncode(chat.exportHistory());
    saving = saving.then((_) async {
      try {
        final f = await file();
        final tmp = File('${f.path}.tmp');
        await tmp.writeAsString(text, flush: true);
        await tmp.rename(f.path);
      } on Object {
        // разговор не сохранился — работе это не мешает
      }
    });
  };
  unawaited(() async {
    try {
      final f = await file();
      if (!await f.exists()) return;
      final j = jsonDecode(await f.readAsString());
      if (chat.messages.isEmpty) chat.restoreHistory(j);
    } on Object {
      // повреждённая запись — начинаем с чистого листа
    }
  }());
  return chat;
}
