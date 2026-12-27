// ACP-клиент с поддельным агентом: сеансы, поток, разрешения, файлы, мост.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';
import 'package:flutter_test/flutter_test.dart';

typedef J = Map<String, Object?>;

/// Два связанных конца канала в памяти.
class Pipe extends MessageChannel {
  Pipe._();
  final _in = StreamController<String>();
  late final Pipe other;
  static (Pipe, Pipe) pair() {
    final a = Pipe._(), b = Pipe._();
    a.other = b;
    b.other = a;
    return (a, b);
  }

  @override
  Stream<String> get incoming => _in.stream;
  @override
  String? get closeReason => null;
  @override
  void send(String m) {
    if (!other._in.isClosed) other._in.add(m);
  }

  @override
  Future<void> close() async {
    if (!_in.isClosed) unawaited(_in.close());
    if (!other._in.isClosed) unawaited(other._in.close());
  }
}

class FakeAgent {
  FakeAgent(MessageChannel ch, {this.version = 1, this.auth = false}) {
    peer = RpcPeer(ch, onRequest: _request, onNotification: (m, p) {
      if (m == 'session/cancel') cancelled.complete();
    });
  }
  late final RpcPeer peer;
  final int version;
  bool auth;

  /// Агент не помнит прошлых сеансов.
  bool forgot = false;
  final calls = <(String, J)>[];
  final cancelled = Completer<void>();
  Future<String> Function(FakeAgent a, J p)? onPrompt;

  J last(String m) => calls.lastWhere((c) => c.$1 == m).$2;
  void update(J u, {String s = 's1'}) => peer.notify('session/update', {'sessionId': s, 'update': u});
  void say(String t) => update({
    'sessionUpdate': 'agent_message_chunk',
    'content': {'type': 'text', 'text': t},
  });
  Future<J> ask(String m, J p) async => ((await peer.request(m, {'sessionId': 's1', ...p}))! as Map).cast();

  Future<Object?> _request(String m, J p, RpcCall call) async {
    calls.add((m, p));
    switch (m) {
      case 'initialize':
        return {
          'protocolVersion': version,
          'agentInfo': {'name': 'fake', 'title': 'Поддельный'},
          'agentCapabilities': {
            'loadSession': true,
            'promptCapabilities': {'image': true, 'embeddedContext': true},
            'mcpCapabilities': {'http': true},
            'sessionCapabilities': {'list': <String, Object?>{}, 'close': <String, Object?>{}},
          },
          'authMethods': [
            {'id': 'key', 'name': 'Вход'},
          ],
        };
      case 'authenticate':
        auth = false;
        return null;
      case 'session/new':
        if (auth) throw const RpcError(RpcError.authRequired, 'auth');
        return {'sessionId': 's1'};
      case 'session/load' when forgot:
        throw const RpcError(RpcError.internal, 'нет такого');
      case 'session/load':
        update({
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': 'раньше'},
        }, s: '${p['sessionId']}');
        return <String, Object?>{};
      case 'session/list':
        return {
          'sessions': [
            {'sessionId': 's0', 'cwd': p['cwd'], 'title': 'Старый'},
          ],
        };
      case 'session/prompt':
        return {'stopReason': await onPrompt!(this, p)};
      case 'session/close':
        return null;
    }
    throw const RpcError(RpcError.methodNotFound, 'нет');
  }
}

const app = AcpAppInfo(id: 'demo', title: 'Демо');

AgentTool tool(String name, {bool readOnly = false}) =>
    AgentTool(name: name, description: name, readOnly: readOnly, run: (_) async => ToolOutput('ok $name'));

void main() {
  late Directory dir;
  late AgentStore settings;
  late AgentSystem c;
  late FakeAgent agent;
  var version = 1;
  var auth = false;

  setUp(() async {
    HttpOverrides.global = null;
    version = 1;
    auth = false;
    dir = Directory.systemTemp.createTempSync('bs_acp');
    settings = MemoryAgentStore();
    Directory('${dir.path}/ws').createSync();
    c = AgentSystem(
      app: app,
      store: settings,
      tools: [tool('add'), tool('look', readOnly: true)],
      approveToolsByDefault: true,
      contextProvider: () => 'Открыто: Т',
      projectKey: '${dir.path}/m',
      workspace: (_) async => Directory('${dir.path}/ws'),
      channelFactory: (_, _) async {
        final (a, b) = Pipe.pair();
        agent = FakeAgent(b, version: version, auth: auth);
        return a;
      },
    );
  });
  tearDown(() async {
    await c.disconnect();
    c.dispose();
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows ещё держит файл
    }
  });

  Future<T> waitAsk<T extends AgentAsk>() async {
    for (var i = 0; i < 200; i++) {
      final a = c.asks.whereType<T>().firstOrNull;
      if (a != null) return a;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('нет запроса $T; ${c.asks} ${c.error}');
  }

  test('разговор: поток, инструмент, план, расход, возобновление', () async {
    await c.connect();
    expect(c.state, AgentState.ready, reason: '${c.error}');
    final init = agent.last('initialize');
    expect(init['protocolVersion'], 1);
    final mcp = (agent.last('session/new')['mcpServers']! as List).single as Map;
    expect(mcp['url'], startsWith('http://127.0.0.1:'));
    agent.onPrompt = (a, p) async {
      a.say('При');
      a.say('вет');
      a.update({'sessionUpdate': 'tool_call', 'toolCallId': 't', 'title': 'Ищу\u202E', 'status': 'in_progress'});
      a.update({'sessionUpdate': 'tool_call_update', 'toolCallId': 't', 'status': 'completed'});
      a.update({
        'sessionUpdate': 'plan',
        'entries': [
          {'content': 'Шаг', 'status': 'completed', 'priority': 'high'},
        ],
      });
      a.update({'sessionUpdate': 'usage_update', 'used': 10, 'size': 100});
      a.update({'sessionUpdate': 'from_future'});
      return 'end_turn';
    };
    await c.send('Здравствуй');
    final blocks = (agent.last('session/prompt')['prompt']! as List).cast<Map<Object?, Object?>>();
    expect(blocks.first['text'], 'Здравствуй');
    expect((blocks.last['resource']! as Map)['uri'], kContextUri);
    expect(c.items.whereType<MessageItem>().map((m) => m.text), ['Здравствуй', 'Привет']);
    final t = c.items.whereType<ToolItem>().single;
    expect((t.title, t.status), ('Ищу', 'completed'));
    expect(c.items.whereType<PlanItem>().single.entries.single.text, 'Шаг');
    expect((c.usedTokens, c.contextSize, c.running), (10, 100, false));
    // переподключение открывает тот же разговор
    await c.disconnect();
    await c.connect();
    expect(agent.last('session/load')['sessionId'], 's1');
    expect(c.items.whereType<MessageItem>().single.text, 'раньше');
    expect((await c.sessions()).single.title, 'Старый');
  });

  test('разрешения: ответ, автоответ для модели, отмена', () async {
    await c.connect();
    const opts = [
      {'optionId': 'y', 'name': 'Да', 'kind': 'allow_once'},
      {'optionId': 'n', 'name': 'Нет', 'kind': 'reject_once'},
    ];
    final got = <Object?>[];
    agent.onPrompt = (a, p) async {
      Future<void> ask(J call) async =>
          got.add((await a.ask('session/request_permission', {'toolCall': call, 'options': opts}))['outcome']);
      await ask({'toolCallId': 'm', 'name': 'mcp__demo__add'});
      // чужой инструмент с похожим названием спрашиваем
      final other = ask({
        'toolCallId': 'x',
        'title': 'mcp__demo__add',
        'name': 'Bash',
        'rawInput': {'command': 'dir'},
      });
      await other;
      await ask({'toolCallId': 'z', 'title': 'Ещё'});
      return a.cancelled.isCompleted ? 'cancelled' : 'end_turn';
    };
    final turn = c.send('делай');
    final a = await waitAsk<PermissionAsk>();
    expect(got.single, {'outcome': 'selected', 'optionId': 'y'});
    expect(a.detail, 'dir');
    a.reply('n');
    for (var i = 0; i < 100 && got.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(got[1], {'outcome': 'selected', 'optionId': 'n'});
    await waitAsk<PermissionAsk>();
    await c.stop();
    await turn;
    expect(got[2], {'outcome': 'cancelled'});
    expect(c.asks, isEmpty);
    expect(c.running, isFalse);
  });

  test('файлы: своя папка свободно, чужое и служебное — с вопросом', () async {
    await c.connect();
    final ws = Directory('${dir.path}/ws').absolute.path;
    await agent.ask('fs/write_text_file', {'path': '$ws/a/b.txt', 'content': 'раз\nдва\nтри'});
    expect(await agent.ask('fs/read_text_file', {'path': '$ws/a/b.txt', 'line': 2, 'limit': 1}), {'content': 'два'});
    Future<Object?> denied(String m, J p) async {
      final r = agent.ask(m, p).then<Object?>((_) => 'пропустили', onError: (Object e) => e);
      (await waitAsk<PermissionAsk>()).reply('no');
      return r;
    }

    File('${dir.path}/secret.txt').writeAsStringSync('x');
    expect(await denied('fs/read_text_file', {'path': '$ws/../secret.txt'}), isA<RpcError>());
    expect(await denied('fs/write_text_file', {'path': '$ws/../new.txt', 'content': ''}), isA<RpcError>());
    expect(await denied('fs/write_text_file', {'path': '$ws/.claude/settings.json', 'content': ''}), isA<RpcError>());
    expect(File('${dir.path}/new.txt').existsSync(), isFalse);
    await expectLater(agent.ask('fs/read_text_file', {'path': 'a.txt'}), throwsA(isA<RpcError>()));
  });

  test('терминал: вопрос, вывод, код', () async {
    await c.connect();
    final args = Platform.isWindows ? ['/c', 'echo hi& exit 3'] : ['-c', 'echo hi; exit 3'];
    final r = agent.ask('terminal/create', {'command': Platform.isWindows ? 'cmd' : 'sh', 'args': args});
    final a = await waitAsk<PermissionAsk>();
    expect(a.detail, contains('echo hi'));
    a.reply('once');
    final id = (await r)['terminalId'];
    expect(await agent.ask('terminal/wait_for_exit', {'terminalId': id}), {'exitCode': 3, 'signal': null});
    expect((await agent.ask('terminal/output', {'terminalId': id}))['output'], contains('hi'));
    await agent.ask('terminal/release', {'terminalId': id});
    await expectLater(agent.ask('terminal/output', {'terminalId': id}), throwsA(isA<RpcError>()));
  });

  test('формы и ссылки', () async {
    await c.connect();
    final r = agent.ask('elicitation/create', {
      'mode': 'form',
      'message': 'Как?',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'n': {'type': 'integer', 'minimum': 2},
          's': {'type': 'string', 'enum': ['a', 'b'], 'default': 'b'},
        },
        'required': ['n'],
      },
    });
    final f = await waitAsk<FormAsk>();
    expect(f.fields.first.check(), isNotNull);
    f.fields.first.value = '1';
    expect(f.fields.first.check(), isNotNull);
    f.fields.first.value = '5';
    expect(f.fields.first.check(), isNull);
    f.accept();
    expect(await r, {
      'action': 'accept',
      'content': {'n': 5, 's': 'b'},
    });
    await expectLater(
      agent.ask('elicitation/create', {'mode': 'url', 'message': '', 'url': 'file:///c:/x', 'elicitationId': '1'}),
      throwsA(isA<RpcError>()),
    );
  });

  test('вход и чужая версия протокола', () async {
    auth = true;
    await c.connect();
    expect(c.state, AgentState.needAuth);
    expect(await c.signIn(c.client!.authMethods.single), isNull);
    expect(c.state, AgentState.ready);
    await c.disconnect();
    version = 2;
    await c.connect();
    expect(c.state, AgentState.failed);
    expect(c.error, contains('верси'));
  });

  test('мост: ключ, папка, инструменты с планшета', () async {
    late FakeAgent far;
    final bridge = AcpBridge(
      app: app,
      store: settings,
      agent: () => AgentConfig.builtin.first,
      workspace: (slug) async => Directory('${dir.path}/b_$slug')..createSync(),
      channelFactory: (_, _) async {
        final (a, b) = Pipe.pair();
        far = FakeAgent(b);
        return a;
      },
    );
    await bridge.start(address: InternetAddress.loopbackIPv4, port: 0);
    expect(bridge.error, isNull);
    final url = 'ws://127.0.0.1:${bridge.port}/acp';
    await expectLater(WebSocketChannel.connect(url, 'нет'.length.toString()), throwsA(anything));
    final tablet = AgentSystem(
      app: app,
      tools: [tool('add'), tool('look')],
      workspace: (_) async => dir,
      store: MemoryAgentStore()
        ..write('acp.agents', [
          AgentConfig(id: 'pc', name: 'ПК', kind: AgentKind.remote, url: url, token: bridge.token).toJson(),
        ])
        ..write('acp.selected', 'pc'),
    );
    await tablet.connect();
    expect(tablet.state, AgentState.ready, reason: '${tablet.error}');
    expect(((far.last('initialize')['clientCapabilities']! as Map)['terminal']), isFalse);
    final p = far.last('session/new');
    expect(p['cwd'], contains('b_'));
    final srv = (p['mcpServers']! as List).single as Map;
    // агент на ПК зовёт инструмент модели, открытой на планшете
    final http = HttpClient();
    final q = await http.postUrl(Uri.parse('${srv['url']}'));
    q.headers.set('authorization', '${((srv['headers'] as List).single as Map)['value']}');
    q.add(utf8.encode(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'})));
    final res = await utf8.decodeStream(await q.close());
    expect(((jsonDecode(res) as Map)['result'] as Map)['tools'], hasLength(2));
    http.close(force: true);
    await tablet.disconnect();
    tablet.dispose();
    await bridge.stop();
    bridge.dispose();
  });

  test('настройки агентов', () {
    expect(splitArgs('-y "a b" \'c\' d'), ['-y', 'a b', 'c', 'd']);
    expect(AgentConfig.parseLink('ws://192.168.1.5:8790/acp#abc'), ('ws://192.168.1.5:8790/acp', 'abc'));
    expect(AgentConfig.parseLink('http://x'), isNull);
    const a = AgentConfig(id: 'x', name: 'X', command: 'c', args: ['1'], env: {'A': 'b'});
    expect(AgentConfig.fromJson(jsonDecode(jsonEncode(a.toJson())))!.toJson(), a.toJson());
    expect(cleanLabel('rm\u202E -rf\u200B'), 'rm -rf');
  });
}
