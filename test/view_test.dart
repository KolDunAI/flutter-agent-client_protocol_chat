import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as h;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';

h.Client server() => MockClient((r) async {
  if (r.url.path.endsWith('/models')) {
    return h.Response(
      jsonEncode({
        'data': [
          {'id': 'free/one:free', 'name': 'Free One', 'context_length': 128000, 'supported_parameters': ['tools']},
          {
            'id': 'paid/two',
            'name': 'Paid Two',
            'pricing': {'prompt': '0.000001', 'completion': '0.000002'},
            'architecture': {
              'input_modalities': ['text', 'image'],
              'output_modalities': ['text'],
            },
          },
        ],
      }),
      200,
    );
  }
  return h.Response.bytes(
    utf8.encode(
      jsonEncode({
        'choices': [
          {
            'message': {'content': '# Ответ\n- **пункт**\n```\nкод\n```'},
          },
        ],
      }),
    ),
    200,
    headers: {'content-type': 'application/json'},
  );
});

void main() {
  setUp(ModelCatalog.clear);
  for (final size in const [Size(1000, 800), Size(360, 640)]) {
    testWidgets('ключ → модель из списка → разговор $size', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final c = AgentChatController(http: server);
      addTearDown(c.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: c,
              builder: (_, _) => c.connection.isReady
                  ? AgentChatView(controller: c)
                  : SingleChildScrollView(child: ConnectionForm(http: server, onSubmit: (x) => c.connection = x)),
            ),
          ),
        ),
      );
      await t.tap(find.text('Подключить'));
      await t.pump();
      expect(find.text('Введите ключ'), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('chatKey')), 'sk-1');
      await t.tap(find.text('Выбрать'));
      await t.pumpAndSettle();
      expect(find.text('Free One'), findsOneWidget);
      expect(find.text('Paid Two'), findsNothing);
      await t.tap(find.text('Платные · 1'));
      await t.pumpAndSettle();
      expect(find.textContaining(r'$1 / $2 за 1 млн'), findsOneWidget);
      await t.tap(find.text('Paid Two'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Подключить'));
      await t.tap(find.text('Подключить'));
      await t.pumpAndSettle();
      expect(c.connection.model, 'paid/two');
      expect(c.connection.vision, isTrue);

      await t.enterText(find.byKey(const ValueKey('chatInput')), 'привет');
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(find.text('привет'), findsOneWidget);
      expect(find.text('код'), findsOneWidget);
      // смена модели на введённую вручную
      await t.tap(find.byKey(const ValueKey('chatModelButton')));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField).last, 'my/model');
      await t.pumpAndSettle();
      await t.tap(find.text('Взять «my/model»'));
      await t.pumpAndSettle();
      expect(c.connection.model, 'my/model');
      expect(c.connection.apiKey, 'sk-1');
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('запрос без ответа уходит новой модели вместе с картинкой', (t) async {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
    );
    final seen = <Map<Object?, Object?>>[];
    h.Response json(Object o, [int code = 200]) =>
        h.Response.bytes(utf8.encode(jsonEncode(o)), code, headers: {'content-type': 'application/json'});
    final c = AgentChatController(
      connection: const ChatConnection(apiKey: 'k', model: 'old/one', vision: true),
      retryDelay: Duration.zero,
      http: () => MockClient((r) async {
        if (r.url.path.endsWith('/models')) return json({'data': <Object?>[]});
        final q = jsonDecode(r.body) as Map;
        seen.add(q);
        return q['model'] == 'new/two'
            ? json({
                'choices': [
                  {
                    'message': {'content': 'вижу гитару'},
                  },
                ],
              })
            : json({
                'error': {'message': 'limit'},
              }, 429);
      }),
    );
    await t.pumpWidget(MaterialApp(home: Scaffold(body: AgentChatView(controller: c))));
    unawaited(c.send('сделай гитару', images: [png]));
    await t.pumpAndSettle();
    expect(c.error!.status, 429);
    final before = seen.length;

    await t.tap(find.text('Другая модель'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).last, 'new/two');
    await t.pumpAndSettle();
    await t.tap(find.text('Взять «new/two»'));
    await t.pumpAndSettle();
    expect(seen.length, before + 1);
    expect(jsonEncode(seen.last), allOf(contains('сделай гитару'), contains('data:image/png')));
    expect(find.textContaining('вижу гитару', findRichText: true), findsWidgets);
    expect(c.messages.where((m) => m.role == ChatRole.user).length, 1);
    expect(find.text('Отправить снова'), findsNothing);

    // подключение сменили в настройках: сам запрос не уходит, но есть кнопка
    c.connection = c.connection.withModel('old/one');
    unawaited(c.send('ещё одну', images: [png]));
    await t.pumpAndSettle();
    final n = seen.length;
    c.connection = c.connection.withModel('new/two');
    await t.pumpAndSettle();
    expect(seen.length, n);
    await t.tap(find.text('Отправить снова'));
    await t.pumpAndSettle();
    expect(seen.length, n + 1);
    expect(c.unanswered, isFalse);

    // слепой модели запрос с картинкой не отдаём
    c.connection = c.connection.withModel('blind', const ModelInfo('blind', vision: false));
    unawaited(c.send('и эту', images: [png]));
    await t.pumpAndSettle();
    expect(seen.length, n + 1);
    expect(find.text('Эта модель не видит картинок'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('название руками: опечатка — предупреждение, повтор — подключение', (t) async {
    ChatConnection? got;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ConnectionForm(http: server, onSubmit: (x) => got = x)),
      ),
    );
    await t.enterText(find.byKey(const ValueKey('chatKey')), 'sk-1');
    await t.enterText(find.byKey(const ValueKey('chatModel')), 'free/one');
    await t.tap(find.text('Подключить'));
    await t.pumpAndSettle();
    expect(got, isNull);
    expect(find.textContaining('нет в списке'), findsOneWidget);
    await t.tap(find.text('Подключить'));
    await t.pumpAndSettle();
    expect(got!.model, 'free/one');
    // ключ не переходит к другому сервису
    await t.tap(find.text('OpenAI'));
    await t.pump();
    expect(t.widget<TextField>(find.byKey(const ValueKey('chatKey'))).controller!.text, '');
  });

  testWidgets('ключ OpenRouter при выбранном OpenAI: сервис меняется сам, мусор вокруг ключа убирается', (t) async {
    ChatConnection? got;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: ConnectionForm(http: server, onSubmit: (x) => got = x)),
        ),
      ),
    );
    final key = 'sk-or-v1-${'0' * 64}';
    await t.tap(find.text('OpenAI'));
    await t.pump();
    await t.enterText(find.byKey(const ValueKey('chatKey')), ' Bearer ${key.substring(0, 30)} \u200B${key.substring(30)}" ');
    await t.pump();
    expect(find.textContaining('Это ключ OpenRouter'), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('chatModel')), 'free/one:free');
    await t.ensureVisible(find.text('Подключить'));
    await t.tap(find.text('Подключить'));
    await t.pumpAndSettle();
    expect((got!.providerId, got!.apiKey), ('openrouter', key));
    // сокращённый ключ из списка на сайте
    await t.enterText(find.byKey(const ValueKey('chatKey')), 'sk-or-v1-000...000');
    await t.ensureVisible(find.text('Проверить'));
    await t.tap(find.text('Проверить'));
    await t.pumpAndSettle();
    expect(find.textContaining('сокращённый ключ'), findsOneWidget);
  });

  test('отказ по ключу называет сервис и неполный ключ', () async {
    final api = ChatApi(
      const ChatConnection(apiKey: 'sk-or-v1-0000', model: 'm'),
      http: () => MockClient((_) async => h.Response('{"error":{"message":"User not found."}}', 401)),
    );
    await expectLater(
      api.checkKey(),
      throwsA(
        isA<ChatApiException>().having(
          (e) => e.detail,
          'detail',
          allOf(contains('Отказал OpenRouter: User not found.'), contains('скопирован не целиком'), isNot(contains('0000'))),
        ),
      ),
    );
  });
}
