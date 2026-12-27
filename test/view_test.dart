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
