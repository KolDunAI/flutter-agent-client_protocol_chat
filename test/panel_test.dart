// Готовая панель: агент ACP и модель по ключу, широкая и узкая.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'acp_test.dart' show FakeAgent, Pipe, app;

/// Сервис: на первый запрос вызывает инструмент, потом отвечает.
http.Client server(List<Map<String, Object?>> seen) => MockClient((r) async {
  http.Response json(Object o) =>
      http.Response.bytes(utf8.encode(jsonEncode(o)), 200, headers: {'content-type': 'application/json'});
  if (r.url.path.endsWith('/models')) {
    return json({
      'data': [
        {'id': 'z/free:free', 'name': 'Бесплатная', 'context_length': 200000, 'supported_parameters': ['tools']},
      ],
    });
  }
  final q = (jsonDecode(r.body) as Map).cast<String, Object?>();
  seen.add(q);
  final last = (q['messages']! as List).last as Map;
  return json({
    'choices': [
      {
        'message': last['role'] == 'tool'
            ? {'content': 'Заметка **добавлена**.'}
            : {
                'content': 'Сейчас.',
                'tool_calls': [
                  {
                    'id': 'c1',
                    'function': {'name': 'add_note', 'arguments': '{"text":"молоко"}'},
                  },
                ],
              },
      },
    ],
  });
});

void main() {
  setUp(ModelCatalog.clear);
  for (final size in const [Size(420, 800), Size(340, 600)]) {
    late Directory dir;
    late List<String> notes;
    late AgentSystem a;
    late AgentStore store;
    final key = GlobalKey();

    Future<void> beat(WidgetTester t, [int n = 1]) async {
      for (var i = 0; i < n; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
      }
    }

    Future<void> shot(WidgetTester t, String name) async {
      final out = Platform.environment['AGENT_TEST_OUT'];
      if (out == null) return;
      await t.runAsync(() async {
        final im = await (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio: 1.5);
        final d = await im.toByteData(format: ui.ImageByteFormat.png);
        File('$out/${name}_${size.width.round()}.png').writeAsBytesSync(d!.buffer.asUint8List());
      });
    }

    Future<void> open(
      WidgetTester t, {
      Future<MessageChannel> Function(AgentConfig a, String cwd)? channel,
      HttpFactory? chatHttp,
    }) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      dir = Directory.systemTemp.createTempSync('agent_panel');
      notes = [];
      store = MemoryAgentStore();
      a = AgentSystem(
        app: app,
        store: store,
        workspace: (_) async => dir,
        channelFactory: channel,
        chatHttp: chatHttp,
        contextProvider: () => 'Заметок: ${notes.length}',
        tools: [
          AgentTool(
            name: 'add_note',
            description: 'Добавить заметку.',
            parameters: const {
              'type': 'object',
              'properties': {
                'text': {'type': 'string'},
              },
              'required': ['text'],
            },
            title: (a) => 'Добавляет заметку: ${a['text']}',
            run: (a) async {
              notes.add('${a['text']}');
              return const ToolOutput('ok');
            },
          ),
        ],
      );
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            home: Scaffold(
              body: AgentPanel(
                system: a,
                ui: const AgentUi(suggestions: ['Добавь заметку']),
                contextLabel: () => 'Заметок: ${notes.length}',
                bridge: AcpBridge(app: app, store: store, agent: () => a.bridgeAgent, workspace: (_) async => dir),
                control: AppControl(store: store, endpoint: a.endpoint, dir: dir),
              ),
            ),
          ),
        ),
      );
      await beat(t);
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      unawaited(a.disconnect());
      await beat(t, 3);
      a.dispose();
      await t.runAsync(() => dir.delete(recursive: true));
    }

    testWidgets('агент ACP $size', (t) async {
      late FakeAgent far;
      await open(
        t,
        channel: (_, _) async {
          final (x, y) = Pipe.pair();
          far = FakeAgent(y);
          return x;
        },
      );
      await shot(t, 'start');
      await t.tap(find.text('Claude Agent'));
      for (var i = 0; i < 20 && a.state != AgentState.ready; i++) {
        await beat(t);
      }
      expect(a.state, AgentState.ready, reason: '${a.error}');
      await beat(t);
      expect(find.text('Заметок: 0'), findsOneWidget);
      final answer = Completer<String>();
      far.onPrompt = (f, p) async {
        f.update({
          'sessionUpdate': 'tool_call',
          'toolCallId': '1',
          'title': 'mcp',
          'name': 'mcp__demo__add_note',
          'rawInput': {'text': 'хлеб'},
          'status': 'completed',
        });
        f.say('## Готово\n\n- **раз** `код`\n- два');
        unawaited(
          f
              .ask('session/request_permission', {
                'toolCall': {
                  'toolCallId': '2',
                  'title': 'Запуск',
                  'rawInput': {'command': 'del /q *'},
                },
                'options': [
                  {'optionId': 'y', 'name': 'Разрешить раз', 'kind': 'allow_once'},
                  {'optionId': 'n', 'name': 'Нет', 'kind': 'reject_once'},
                ],
              })
              .then((r) => answer.complete('${r['outcome']}')),
        );
        await answer.future;
        return 'end_turn';
      };
      await t.enterText(find.byKey(const ValueKey('agentInput')), 'привет');
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await beat(t, 2);
      expect(find.text('del /q *'), findsOneWidget);
      expect(find.text('Добавляет заметку: хлеб'), findsOneWidget);
      await shot(t, 'acp');
      await t.tap(find.text('Разрешить раз'));
      await beat(t, 2);
      expect(await answer.future, contains('y'));
      expect(a.running, isFalse);

      await t.tap(find.byTooltip('История разговоров'));
      await beat(t, 2);
      expect(find.text('Старый'), findsOneWidget);
      expect(find.text('привет'), findsWidgets);
      await t.tap(find.text('Закрыть'));
      await beat(t);
      await t.tap(find.byTooltip('Настройки агента'));
      await beat(t, 2);
      expect(find.text('Доступ с планшета'), findsOneWidget);
      expect(find.text('Управление из Claude Code на этом ПК'), findsOneWidget);
      await shot(t, 'settings');
      expect(t.takeException(), isNull);
      await t.ensureVisible(find.text('Готово').last);
      await t.tap(find.text('Готово').last);
      await beat(t);
      await close(t);
    }, skip: !canRunLocalAgents);

    testWidgets('модель по ключу $size', (t) async {
      final seen = <Map<String, Object?>>[];
      await open(t, chatHttp: () => server(seen));
      await t.ensureVisible(find.text('По ключу API'));
      await t.tap(find.text('По ключу API'));
      await beat(t);
      await t.enterText(find.byKey(const ValueKey('chatKey')), 'test-key');
      await t.ensureVisible(find.text('Выбрать'));
      await t.tap(find.text('Выбрать'));
      await beat(t, 2);
      await t.ensureVisible(find.text('Бесплатная'));
      await t.tap(find.text('Бесплатная'));
      await beat(t, 2);
      await t.ensureVisible(find.text('Подключить'));
      await t.tap(find.text('Подключить'));
      await beat(t, 2);
      expect(a.selected!.api!.model, 'z/free:free');

      await t.enterText(find.byKey(const ValueKey('chatInput')), 'запиши молоко');
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 20 && a.chat!.pending == null; i++) {
        await beat(t);
      }
      await beat(t);
      expect(notes, isEmpty, reason: 'изменение ждёт разрешения');
      await shot(t, 'key');
      await t.tap(find.text('Разрешить'));
      for (var i = 0; i < 40 && (seen.length < 2 || a.chat!.busy); i++) {
        await beat(t);
      }
      await beat(t, 2);
      expect(notes, ['молоко']);
      expect(a.chat!.messages.last.text, 'Заметка **добавлена**.');
      expect(jsonEncode(seen.first['messages']), contains('Заметок: 0'));
      expect(t.takeException(), isNull);
      final saved = (await a.history.list()).single;
      expect((saved.title, saved.agentName), ('запиши молоко', 'z/free:free'));
      expect(jsonEncode([saved.toJson(), (await a.history.load(saved.id))!.$2]), isNot(contains('test-key')));

      // разговор из другого проекта продолжается в этом
      await a.openProject('б', title: 'Второй');
      await beat(t, 2);
      await t.tap(find.byTooltip('История разговоров'));
      await beat(t, 2);
      expect(find.text('Без проекта'), findsOneWidget);
      await shot(t, 'history');
      await t.tap(find.byTooltip('Действия с разговором'));
      await beat(t);
      await t.tap(find.text('Прочитать'));
      await beat(t, 2);
      expect(find.text('Добавляет заметку: молоко'), findsOneWidget);
      await shot(t, 'read');
      await t.tap(find.text('Продолжить здесь'));
      await beat(t, 3);
      expect(find.text('запиши молоко'), findsOneWidget);
      expect((await a.history.list()), hasLength(1), reason: 'пока ничего не написано, копии нет');
      await t.enterText(find.byKey(const ValueKey('chatInput')), 'ещё');
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 20 && a.chat!.pending == null; i++) {
        await beat(t);
      }
      a.chat!.decide(true);
      await beat(t, 3);
      expect(jsonEncode(seen.last['messages']), allOf(contains('запиши молоко'), contains('другом проекте')));
      final groups = await a.chatHistory();
      expect([for (final g in groups) (g.title, g.current, g.chats.length)], [('Второй', true, 1), ('Без проекта', false, 1)]);
      expect(t.takeException(), isNull);
      await close(t);
    });
  }

  test('настройки переживают перезапуск', () {
    final dir = Directory.systemTemp.createTempSync('agent_store');
    addTearDown(() => dir.deleteSync(recursive: true));
    final f = File('${dir.path}/sub/agents.json');
    FileAgentStore(f)
      ..write('a', {'b': 1})
      ..write('c', 2)
      ..write('c', null);
    expect(FileAgentStore(f).read('a'), {'b': 1});
    expect(FileAgentStore(f).read('c'), isNull);
    f.writeAsStringSync('{');
    expect(FileAgentStore(f).read('a'), isNull);
  });
}
