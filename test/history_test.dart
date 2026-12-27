// История: разговоры переживают перезапуск, группируются по проектам и
// продолжаются в другом проекте.
import 'dart:convert';
import 'dart:io';

import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'acp_test.dart' show FakeAgent, Pipe, app;

void main() {
  late Directory dir;
  late FakeAgent agent;
  late List<Map<String, Object?>> asked;
  var forgot = false;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('acp_history');
    asked = [];
    forgot = false;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  /// Приложение, запущенное заново на той же папке.
  AgentSystem start({String project = 'а', String title = 'Лампа', Map<String, String> titles = const {}}) => AgentSystem(
    app: app,
    store: FileAgentStore(File('${dir.path}/agents.json')),
    projectKey: project,
    projectTitle: title,
    projectTitles: () => titles,
    workspace: workspacesIn(Directory('${dir.path}/agent')),
    channelFactory: (_, _) async {
      final (a, b) = Pipe.pair();
      agent = FakeAgent(b)
        ..forgot = forgot
        ..onPrompt = (a, p) async {
          a.say('ответ');
          return 'end_turn';
        };
      return a;
    },
    chatHttp: () => MockClient((r) async {
      asked.add((jsonDecode(r.body) as Map).cast());
      return http.Response.bytes(
        utf8.encode('{"choices":[{"message":{"content":"от модели"}}]}'),
        200,
        headers: {'content-type': 'application/json'},
      );
    }),
  );
  Future<void> stop(AgentSystem a) async {
    await a.disconnect();
    a.dispose();
  }

  List<String> said(AgentSystem a) => [for (final m in a.items.whereType<MessageItem>()) m.text];
  String prompt() => jsonEncode(agent.last('session/prompt')['prompt']);
  final key = AgentConfig.byKey('k', const ChatConnection(apiKey: 'секрет', model: 'm/x'));

  test('ACP: новый разговор не стирает прежний, история видна без агента', () async {
    var a = start();
    await a.send('первый вопрос');
    final first = a.currentChatId;
    await a.newChat();
    expect(a.items, isEmpty);
    await a.send('второй');
    await stop(a);

    a = start(titles: {'а': 'Лампа 2'}, title: '');
    expect(a.state, AgentState.off);
    final g = (await a.chatHistory()).single;
    expect((g.title, g.current), ('Лампа 2', true));
    expect([for (final c in g.chats) c.title], ['второй', 'первый вопрос']);
    final old = g.chats.last;
    expect([for (final m in (await a.readChat(old))!.whereType<MessageItem>()) m.text], ['первый вопрос', 'ответ']);
    expect(await a.openChat(old), isNull);
    expect((a.state, a.currentChatId), (AgentState.ready, first));
    expect(agent.last('session/load')['sessionId'], 's1');
    await stop(a);
  });

  test('ACP: из другого проекта — копия с записью разговора', () async {
    var a = start();
    await a.send('сделай лампу');
    await stop(a);
    a = start(project: 'б', title: 'Кот');
    final from = (await a.chatHistory()).single;
    expect((from.title, from.current), ('Лампа', false));
    expect(await a.openChat(from.chats.single), isNull);
    expect(agent.calls.map((c) => c.$1), isNot(contains('session/load')));
    expect(said(a), ['сделай лампу', 'ответ']);
    expect(await a.history.list(), hasLength(1));
    await a.send('теперь тут');
    expect(prompt(), allOf(contains('Пользователь: сделай лампу'), contains('другом проекте («Лампа»)')));
    await a.send('ещё');
    expect(prompt(), isNot(contains('сделай лампу')), reason: 'запись уходит один раз');
    final g = await a.chatHistory();
    expect([for (final x in g) (x.title, x.chats.length)], [('Кот', 2), ('Лампа', 1)], reason: 'с разговором, который помнит только агент');
    expect((await a.readChat(g.last.chats.single))!.whereType<MessageItem>(), hasLength(2), reason: 'исходный не изменился');
    expect(File('${dir.path}/chats/${a.currentChatId}.json').existsSync(), isTrue);

    // агент повторил меньше, чем записано: показываем запись
    await a.disconnect();
    await a.connect();
    expect(said(a), ['сделай лампу', 'ответ', 'теперь тут', 'ответ', 'ещё', 'ответ']);
    await stop(a);
  });

  test('ACP: агент забыл сеанс — разговор продолжается по записи', () async {
    var a = start();
    await a.send('раз');
    final id = a.currentChatId;
    await stop(a);
    forgot = true;
    a = start();
    await a.connect();
    expect(said(a), ['раз', 'ответ']);
    await a.send('два');
    expect(prompt(), contains('Пользователь: раз'));
    expect(a.currentChatId, id);
    expect(await a.history.list(), hasLength(1));
    await stop(a);
  });

  test('ключ API: разговор агента ACP продолжает модель и наоборот', () async {
    var a = start();
    await a.send('вопрос агенту');
    await a.disconnect();
    a.saveAgent(key);
    await a.select(key);
    a.chat;
    await a.chat!.send('вопрос модели');
    expect((await a.history.list()), hasLength(2));
    await stop(a);

    a = start(project: 'б', title: 'Кот')..removeAgent('claude');
    await a.select(key);
    final all = await a.history.list();
    // агента ACP у приложения «нет»: разговор ведёт выбранная модель
    final acp = all.firstWhere((c) => !c.api)..agentId = 'gone';
    await a.history.save(acp, (await a.history.load(acp.id))!.$2);
    expect(await a.openChat(acp), isNull);
    a.chat;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await a.chat!.send('дальше');
    final sent = jsonEncode(asked.last['messages']);
    expect(sent, allOf(contains('вопрос агенту'), contains('ответ'), contains('другом проекте')));
    for (final f in Directory('${dir.path}/chats').listSync().whereType<File>()) {
      expect(f.readAsStringSync(), isNot(contains('секрет')));
    }

    // и обратно: запись модели уходит агенту
    final api = all.firstWhere((c) => c.api)..agentId = AgentConfig.builtin.first.id;
    await a.history.save(api, (await a.history.load(api.id))!.$2);
    expect(await a.openChat(api), isNull);
    expect(said(a), ['вопрос модели', 'от модели']);
    await a.send('продолжай');
    expect(prompt(), contains('Агент: от модели'));
    await stop(a);
  });

  test('переименование, удаление, повреждённый файл, старая запись', () async {
    final folder = await workspacesIn(Directory('${dir.path}/agent'))('а');
    File('${folder.path}/api-chat.json').writeAsStringSync('[{"role":"user","text":"из старой версии"}]');
    final a = start()..saveAgent(key);
    await a.select(key);
    a.chat;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    var c = (await a.history.list()).single;
    expect(c.title, 'из старой версии');
    File('${dir.path}/chats/bad.json').writeAsStringSync('{');
    expect(await a.renameChat(c, 'Имя'), isNull);
    await a.chat!.send('ещё');
    c = (await a.history.list()).single;
    expect((c.title, c.id), ('Имя', a.currentChatId));
    expect(await a.deleteChat(c), isNull);
    expect(await a.history.list(), isEmpty);
    expect(a.chat!.messages, isEmpty);
    await stop(a);
  });
}
