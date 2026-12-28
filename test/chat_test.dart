import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as h;
import 'package:http/testing.dart';
import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';

const conn = ChatConnection(apiKey: 'sk-test', model: 'm/x', vision: true, tools: true, contextLength: 100000);

h.StreamedResponse sse(List<Object> chunks, {bool done = true}) => h.StreamedResponse(
  Stream.fromIterable([
    utf8.encode(': OPENROUTER PROCESSING\n\n'),
    for (final c in chunks) utf8.encode('data: ${jsonEncode(c)}\n\n'),
    if (done) utf8.encode('data: [DONE]\n\n'),
  ]),
  200,
  headers: {'content-type': 'text/event-stream'},
);

Map<String, Object?> delta(Map<String, Object?> d, [String? finish]) => {
  'choices': [
    {'delta': d, 'finish_reason': finish},
  ],
};

/// Сервер по сценарию: каждый запрос берёт следующий ответ.
class Script {
  Script(this.replies);
  final List<FutureOr<h.StreamedResponse> Function()> replies;
  final requests = <Map<String, Object?>>[];
  h.Client client() => MockClient.streaming((r, body) async {
    expect(r.headers['Authorization'], 'Bearer sk-test');
    expect('${r.url}', 'https://openrouter.ai/api/v1/chat/completions');
    requests.add((jsonDecode(await body.bytesToString()) as Map).cast());
    return replies[requests.length - 1]();
  });
}

final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2]);

AgentChatController make(Script s, {List<AgentTool>? tools, bool auto = true, ChatConnection c = conn}) =>
    AgentChatController(
      connection: c,
      http: s.client,
      autoApprove: auto,
      retryDelay: Duration.zero,
      systemPrompt: 'sys',
      contextProvider: () => 'ctx',
      tools:
          tools ??
          [AgentTool(name: 'draw', description: 'd', run: (a) async => ToolOutput('drew ${a['n']}', images: [png]))],
    );

void main() {
  test('поток, вызов инструмента из кусочков, размышления и картинка возвращаются модели', () async {
    final s = Script([
      () => sse([
        delta({
          'reasoning': 'ду',
          'reasoning_details': [
            {'type': 'reasoning.text', 'index': 0, 'text': 'ду'},
          ],
        }),
        delta({
          'reasoning': 'маю',
          'reasoning_details': [
            {'type': 'reasoning.text', 'index': 0, 'text': 'маю', 'signature': 's'},
          ],
        }),
        delta({
          'tool_calls': [
            {
              'index': 0,
              'id': 'a',
              'function': {'name': 'draw', 'arguments': '{"n"'},
            },
          ],
        }),
        delta({
          'tool_calls': [
            {
              'index': 0,
              'function': {'arguments': ':3}'},
            },
          ],
        }, 'tool_calls'),
        {
          'choices': <Object>[],
          'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'cost': 0.5},
        },
      ]),
      () => sse([
        delta({'content': 'Гото'}),
        delta({'content': 'во'}, 'stop'),
      ]),
    ]);
    final c = make(s);
    await c.send('рисуй');
    expect(c.error, isNull);
    expect(c.messages.last.text, 'Готово');
    expect(c.messages[1].reasoning, 'думаю');
    expect(c.contextTokens, 15);
    expect(c.cost, 0.5);
    final m = s.requests[1]['messages']! as List;
    expect([for (final x in m) (x as Map)['role']], ['system', 'user', 'assistant', 'tool', 'user']);
    expect((m[1] as Map)['content'], 'ctx\n\nрисуй');
    expect((m[2] as Map)['reasoning_details'], [
      {'type': 'reasoning.text', 'index': 0, 'text': 'думаю', 'signature': 's'},
    ]);
    expect((m[3] as Map)['content'], 'drew 3');
    expect((m[3] as Map)['tool_call_id'], 'a');
    expect(jsonEncode(m[4]), contains('data:image/png;base64,'));
    // другой модели чужие размышления не отдаём, слепой — картинки
    c.connection = conn.withModel('other', const ModelInfo('other', vision: false));
    final again = jsonEncode(c.buildRequest());
    expect(again, isNot(contains('reasoning')));
    expect(again, isNot(contains('image_url')));
  });

  test('параллельные вызовы: с одним index и без index', () async {
    Map<String, Object?> call(String id, int n, {bool index = true}) => delta({
      'tool_calls': [
        {
          if (index) 'index': 0,
          'id': id,
          'function': {'name': 'draw', 'arguments': '{"n":$n}'},
        },
      ],
    });
    for (final index in [true, false]) {
      final s = Script([
        () => sse([call('a', 1, index: index), call('b', 2, index: index)]),
        () => sse([delta({'content': 'ок'})]),
      ]);
      final c = make(s);
      await c.send('x');
      expect([for (final t in c.messages[1].calls) t.output!.text], ['drew 1', 'drew 2']);
    }
  });

  test('битые аргументы и незнакомый инструмент — ошибка для модели, а не сбой', () async {
    Map<String, Object?> call(int i, String name, String args) => {
      'index': i,
      'id': 'c$i',
      'function': {'name': name, 'arguments': args},
    };
    final s = Script([
      () => sse([
        delta({
          'tool_calls': [call(0, 'draw', '{"n":'), call(1, 'nope', '{}')],
        }),
      ]),
      () => sse([delta({'content': 'ок'})]),
    ]);
    final c = make(s);
    await c.send('x');
    expect(c.messages[1].calls.every((t) => t.status == ToolStatus.failed), isTrue);
    final sent = ((s.requests[1]['messages']! as List)[2] as Map)['tool_calls'] as List;
    expect(((sent.first as Map)['function'] as Map)['arguments'], '{}');
  });

  test('разрешение: отказ и «больше не спрашивать»', () async {
    h.StreamedResponse ask() => sse([
      delta({
        'tool_calls': [
          {
            'index': 0,
            'id': 'a',
            'function': {'name': 'draw', 'arguments': '{"n":1}'},
          },
        ],
      }),
    ]);
    final s = Script([ask, ask, ask, () => sse([delta({'content': 'ок'})])]);
    final c = make(s, auto: false);
    final run = c.send('x');
    Future<void> until(bool Function() f) async {
      while (!f()) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    await until(() => c.pending != null);
    c.decide(false);
    await until(() => c.pending != null);
    c.decide(true, always: true);
    await run;
    final calls = [for (final m in c.messages) ...m.calls];
    expect([for (final t in calls) t.output!.isError], [true, false, false]);
  });

  test('остановка обрывает поток, недописанный вызов не выполняется', () async {
    final body = StreamController<List<int>>();
    final s = Script([
      () => h.StreamedResponse(body.stream, 200, headers: {'content-type': 'text/event-stream'}),
      () => sse([delta({'content': 'дальше'})]),
    ]);
    final c = make(s);
    final run = c.send('x');
    body.add(utf8.encode('data: ${jsonEncode(delta({'content': 'нач'}))}\n\n'));
    body.add(
      utf8.encode(
        'data: ${jsonEncode(delta({
          'tool_calls': [
            {
              'index': 0,
              'id': 'a',
              'function': {'name': 'draw', 'arguments': '{'},
            },
          ],
        }))}\n\n',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    c.stop();
    await run.timeout(const Duration(seconds: 2));
    expect(c.busy, isFalse);
    expect(c.error, isNull);
    expect(c.messages.last.text, 'нач');
    expect(c.messages.last.calls, isEmpty);
    await c.send('y');
    expect(c.messages.last.text, 'дальше');
  });

  test('ошибки: повтор при 429, понятный текст, ключ не показывается, сбой посреди потока', () async {
    h.StreamedResponse fail(int code, String msg) => h.StreamedResponse(
      Stream.value(
        utf8.encode(
          jsonEncode({
            'error': {'code': code, 'message': msg},
          }),
        ),
      ),
      code,
      headers: {'content-type': 'application/json'},
    );
    final s = Script([
      () => fail(429, 'slow down'),
      () => sse([delta({'content': 'ок'})]),
      () => fail(401, 'bad key sk-test'),
      for (var i = 0; i < 6; i++)
        () => sse([
          delta({'content': 'полов'}),
          {
            'error': {'code': 502, 'message': 'upstream'},
            'choices': [
              {'delta': {'content': ''}, 'finish_reason': 'error'},
            ],
          },
        ]),
    ]);
    final c = make(s);
    await c.send('x');
    expect(c.messages.last.text, 'ок');
    await c.send('y');
    expect(c.error!.status, 401);
    expect('${c.error}', isNot(contains('sk-test')));
    expect(c.messages.last.role, ChatRole.user);
    await c.retry();
    expect(c.error!.status, 502);
    expect([for (final m in c.messages) m.text], ['x', 'ок', 'y', 'полов']);
    expect(s.requests.length, 9);
  });

  int pictures(Map<String, Object?> request) => 'image_url":'.allMatches(jsonEncode(request)).length;
  h.StreamedResponse refuse(int code, String why) =>
      h.StreamedResponse(Stream.value(utf8.encode('{"error":{"message":"$why"}}')), code);
  h.StreamedResponse say(String t) => sse([delta({'content': t})]);

  final jpg = Uint8List.fromList([0xFF, 0xD8, 7, 7]);
  h.StreamedResponse draw() => sse([
    delta({
      'tool_calls': [
        {
          'index': 0,
          'id': 'a',
          'function': {'name': 'draw', 'arguments': '{"n":1}'},
        },
      ],
    }),
  ]);

  test('много картинок: остаётся последняя приложенная, и разговор идёт дальше', () async {
    final s = Script([() => refuse(400, 'too many images'), () => say('вижу одну'), () => say('дальше')]);
    final c = make(s);
    await c.send('смотри', images: [png, png, jpg]);
    expect(c.error, isNull);
    expect([for (final m in c.messages) m.role], [ChatRole.user, ChatRole.notice, ChatRole.assistant]);
    expect(c.messages[1].text, contains('too many images'));
    expect(jsonEncode(s.requests[1]), contains('data:image/jpeg'), reason: 'остаётся самая новая');
    await c.send('а теперь');
    expect([for (final r in s.requests) pictures(r)], [3, 1, 1]);
  });

  test('картинку не приняли: модель не отвечает вслепую, разговор не сломан, повтор шлёт её снова', () async {
    final s = Script([
      () => refuse(400, 'no images'),
      () => refuse(400, 'no images'),
      () => say('без неё'),
      () => say('вижу'),
    ]);
    final c = make(s);
    await c.send('гитара по фото', images: [jpg]);
    expect(c.error!.message, contains('с картинкой'));
    expect(c.error!.detail, contains('no images'));
    await c.retry();
    expect(c.error, isNotNull);
    await c.send('ладно, словами');
    expect(c.error, isNull);
    await c.send('новая', images: [jpg]);
    expect(c.messages.last.text, 'вижу');
    expect([for (final r in s.requests) pictures(r)], [1, 1, 0, 1]);
  });

  // Ответ OpenRouter с живой проверки: сломана проверка у поставщика, а не картинка.
  const outage = {
    'message': 'Provider returned error',
    'metadata': {'raw': '{"error":{"message":"content safety screening is temporarily unavailable"}}'},
  };
  final outages = <String, h.StreamedResponse Function()>{
    for (final code in [400, 502, 503])
      'код $code': () => h.StreamedResponse(Stream.value(utf8.encode(jsonEncode({'error': outage}))), code),
    'внутри потока 200': () => sse([
      {
        'error': {...outage, 'code': 'provider_error'},
      },
    ]),
    'внутри ответа 200': () => h.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode({'error': {...outage, 'code': 400}}))),
      200,
      headers: {'content-type': 'application/json'},
    ),
  };
  outages.forEach((name, fail) {
    test('временный сбой, $name: картинка остаётся, вслепую модель не отвечает', () async {
      final s = Script([for (var i = 0; i < 6; i++) fail, () => say('вижу'), () => say('помню')]);
      final c = make(s);
      await c.send('гитара по фото', images: [jpg]);
      expect(c.error!.message, 'У сервиса временный сбой');
      expect(c.error!.detail, allOf(contains('safety screening'), contains('Повторить')));
      expect(c.messages.single.role, ChatRole.user);
      await c.retry();
      expect(c.messages.last.text, 'вижу');
      await c.send('дальше');
      expect([for (final r in s.requests) pictures(r)], List.filled(8, 1));
    });
  });

  test('снимки инструментов не вытесняют фото человека', () async {
    final s = Script([for (var i = 0; i < 6; i++) draw, () => say('готово')]);
    final c = make(s);
    await c.send('гитара по фото', images: [jpg]);
    for (final r in s.requests) {
      expect('data:image/jpeg'.allMatches(jsonEncode(r)).length, 1);
    }
    expect(pictures(s.requests.last), 4);
    expect(jsonEncode(s.requests.last), contains('Старая картинка убрана'));
  });

  test('видит ли модель картинки, неизвестно: картинка уходит', () async {
    for (final saved in [
      {'provider': 'custom', 'baseUrl': 'https://openrouter.ai/api/v1', 'key': 'sk-test', 'model': 'm'},
      {'provider': 'custom', 'baseUrl': 'https://openrouter.ai/api/v1', 'key': 'sk-test', 'model': 'm', 'vision': false},
    ]) {
      final s = Script([() => say('вижу')]);
      await make(s, c: ChatConnection.fromJson(saved)!).send('x', images: [jpg]);
      expect(pictures(s.requests.single), 1);
    }
  });

  test('отказ не из-за картинок: видна первая ошибка, картинки остаются', () async {
    final s = Script([draw, () => refuse(400, 'первая'), () => refuse(400, 'вторая'), () => say('ок')]);
    final c = make(s);
    await c.send('x');
    expect(c.error!.detail, 'первая');
    expect(c.messages.where((m) => m.role == ChatRole.notice), isEmpty);
    await c.retry();
    expect([for (final r in s.requests) pictures(r)], [0, 1, 0, 1]);
  });

  test('лимит модели: 5 автоповторов на каждый шаг, дневной лимит не повторяется', () async {
    h.StreamedResponse limit(String text, [Map<String, String> headers = const {}]) => h.StreamedResponse(
      Stream.value(
        utf8.encode(
          jsonEncode({
            'error': {'code': 429, 'message': text},
          }),
        ),
      ),
      429,
      headers: {'content-type': 'application/json', ...headers},
    );
    h.StreamedResponse busy() => limit('m/x is temporarily rate-limited upstream');
    final s = Script([for (var i = 0; i < 5; i++) busy, draw, for (var i = 0; i < 5; i++) busy, () => say('готово')]);
    final c = make(s);
    final seen = <String?>{};
    c.addListener(() => seen.add(c.status));
    await c.send('x');
    expect(c.error, isNull);
    expect(c.messages.last.text, 'готово');
    expect(seen.whereType<String>(), contains(endsWith('Автоповтор 5 из 5…')));

    for (final (reply, message) in [
      (() => limit('Rate limit exceeded: free-models-per-day'), startsWith('Дневной лимит')),
      (() => limit('busy', {'retry-after': '3600'}), startsWith('Исчерпан лимит')),
    ]) {
      final s = Script([reply]);
      final c = make(s);
      await c.send('x');
      expect(s.requests.length, 1);
      expect(c.error!.message, message);
    }
  });

  test('связи нет: чат ждёт её и отвечает, картинка на месте', () async {
    h.StreamedResponse offline() => throw h.ClientException('SocketException: Failed host lookup');
    final s = Script([for (var i = 0; i < 8; i++) offline, () => say('ок')]);
    final c = make(s);
    final seen = <String?>{};
    c.addListener(() => seen.add(c.status));
    await c.send('x', images: [jpg]);
    expect(c.error, isNull);
    expect(c.messages.last.text, 'ок');
    expect(seen, contains('Нет связи с openrouter.ai. Жду и повторяю, попытка 2…'));
    expect([for (final r in s.requests) pictures(r)], everyElement(1));
  });

  test('связь так и не вернулась: ошибка, запрос можно повторить', () async {
    var up = false;
    var n = 0;
    final c = AgentChatController(
      connection: conn,
      retryDelay: Duration.zero,
      http: () => MockClient.streaming((_, _) async {
        n++;
        return up ? say('ок') : throw h.ClientException('нет сети');
      }),
    );
    await c.send('x');
    expect(n, 9);
    expect(c.error!.message, 'Нет связи с openrouter.ai');
    expect(c.error!.detail, contains('Запрос сохранён'));
    up = true;
    await c.retry();
    expect(c.error, isNull);
    expect([for (final m in c.messages) m.text], ['x', 'ок']);
  });

  test('связь рвётся посреди ответа: ответ приходит заново, обрывки не копятся', () async {
    FutureOr<h.StreamedResponse> Function() torn(String text) =>
        () => h.StreamedResponse(
          () async* {
            yield utf8.encode('data: ${jsonEncode(delta({'content': text}))}\n\n');
            throw h.ClientException('Connection closed while receiving data');
          }(),
          200,
          headers: {'content-type': 'text/event-stream'},
        );
    var c = make(Script([torn('При'), () => say('Привет')]));
    await c.send('x');
    expect(c.error, isNull);
    expect([for (final m in c.messages) m.text], ['x', 'Привет']);

    // не вернулась: остаётся самый длинный обрывок, повторов мало
    final s = Script([torn('а'), torn('абв'), for (var i = 0; i < 4; i++) torn('б')]);
    c = make(s);
    await c.send('x');
    expect(s.requests.length, 6);
    expect(c.error!.message, 'Связь с openrouter.ai оборвалась');
    expect([for (final m in c.messages) m.text], ['x', 'абв']);
  });

  test('пока связи нет, запрос можно остановить', () async {
    final c = AgentChatController(
      connection: conn,
      retryDelay: const Duration(minutes: 1),
      http: () => MockClient.streaming((_, _) async => throw h.ClientException('нет сети')),
    );
    final run = c.send('x');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    c.stop();
    await run.timeout(const Duration(seconds: 5));
    expect(c.error, isNull);
    expect(c.unanswered, isTrue);
  });

  test('что само не пройдёт, не повторяется: сертификат, свой выключенный сервер', () async {
    for (final (url, text) in [
      ('https://openrouter.ai/api/v1', 'HandshakeException: CERTIFICATE_VERIFY_FAILED'),
      ('http://192.168.1.5:1234/v1', 'Connection refused'),
    ]) {
      var n = 0;
      final c = AgentChatController(
        connection: ChatConnection(providerId: 'custom', baseUrl: url, model: 'm'),
        retryDelay: Duration.zero,
        http: () => MockClient.streaming((_, _) async {
          n++;
          throw h.ClientException(text);
        }),
      );
      await c.send('x');
      expect(n, 1);
      expect(c.error, isNotNull);
    }
  });

  test('настоящие обрывы: до ответа, посреди ответа, потом ответ', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    String chunk(String s) => '${utf8.encode(s).length.toRadixString(16)}\r\n$s\r\n';
    String data(String text) => chunk('data: ${jsonEncode(delta({'content': text}))}\n\n');
    const head = 'HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n';
    var n = 0;
    server.listen((s) {
      final turn = ++n;
      var answered = false;
      s.listen((_) async {
        if (answered) return;
        answered = true;
        if (turn == 2) s.write('$head${data('При')}');
        if (turn == 3) s.write('$head${data('Привет')}${chunk('data: [DONE]\n\n')}0\r\n\r\n');
        await s.flush();
        s.destroy();
      }, onError: (Object _) {});
    });
    final c = AgentChatController(
      connection: ChatConnection(providerId: 'custom', baseUrl: 'http://127.0.0.1:${server.port}/v1', model: 'm'),
      retryDelay: Duration.zero,
    );
    await c.send('x');
    expect(c.error, isNull);
    expect(n, 3);
    expect([for (final m in c.messages) m.text], ['x', 'Привет']);
  });

  test('непонятный ответ сервиса — ошибка в чате, а не вечное ожидание', () async {
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    final s = Script([() => h.StreamedResponse(body.stream, 200, headers: {'content-type': 'text/event-stream'})]);
    final c = make(s);
    final run = c.send('x');
    body.add(utf8.encode('data: {"usage":{"prompt_tokens":"много"}}\n\n'));
    await run.timeout(const Duration(seconds: 5));
    expect(c.error, isNotNull);
    expect(c.busy, isFalse);
  });

  test('сервер без потока отвечает целиком', () async {
    final s = Script([
      () => h.StreamedResponse(
        Stream.value(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': 'привет'},
                  'finish_reason': 'stop',
                },
              ],
            }),
          ),
        ),
        200,
        headers: {'content-type': 'application/json'},
      ),
    ]);
    final c = make(s);
    await c.send('x');
    expect(c.messages.last.text, 'привет');
  });

  test('история сохраняется; длинная — урезается целыми ходами', () async {
    final s = Script([
      () => sse([
        delta({
          'tool_calls': [
            {
              'index': 0,
              'id': 'a',
              'function': {'name': 'draw', 'arguments': '{"n":1}'},
            },
          ],
        }),
      ]),
      () => sse([delta({'content': 'ок'})]),
    ]);
    final c = make(s);
    await c.send('x');
    final d = make(Script([]))..restoreHistory(jsonDecode(jsonEncode(c.exportHistory())));
    expect(d.messages[1].calls.single.output!.text, 'drew 1');
    expect(d.messages.last.text, 'ок');

    final long = make(Script([]), c: const ChatConnection(apiKey: 'k', model: 'm', contextLength: 4000));
    for (var i = 0; i < 10; i++) {
      long.messages
        ..add(ChatMessage(ChatRole.user, text: 'q$i ${'я' * 2000}'))
        ..add(ChatMessage(ChatRole.assistant, text: 'a$i'));
    }
    final r = long.buildRequest();
    expect(r.length, lessThan(12));
    expect(r[1]['role'], 'user');
    expect('${r.last['content']}', 'a9');
  });

  test('каталог: бесплатные, платные, не чат', () {
    ModelInfo? p(Map<String, Object?> j, [String prov = 'openrouter']) => ModelInfo.parse(j, providerId: prov);
    expect(p({'id': 'a/b:free'})!.kind, ModelKind.free);
    expect(p({'id': 'a', 'pricing': {'prompt': '0', 'completion': '0'}})!.kind, ModelKind.free);
    final auto = p({'id': 'openrouter/auto', 'pricing': {'prompt': '-1', 'completion': '-1'}})!;
    expect((auto.kind, auto.promptPrice), (ModelKind.paid, null));
    expect(
      p({
        'id': 'google/lyria',
        'pricing': {'prompt': '0', 'completion': '0'},
        'architecture': {
          'output_modalities': ['text', 'audio'],
        },
      }),
      isNull,
    );
    expect(p({'id': 'text-embedding-3-small'}, 'openai'), isNull);
    expect(p({'id': 'gpt-x'}, 'openai')!.kind, ModelKind.paid);
    expect(p({'id': 'qwen3:8b'}, 'custom')!.kind, ModelKind.unknown);
    expect(priceLabel(0.00000125), r'$1,25');
    expect(priceLabel(0.00001), r'$10');
  });

  test('адрес и ключ', () {
    String? n(String s) => ChatConnection.normalizeUrl(s);
    expect(n('localhost:11434'), 'http://localhost:11434/v1');
    expect(n('192.168.1.5:1234/v1/'), 'http://192.168.1.5:1234/v1');
    expect(n('api.deepseek.com'), 'https://api.deepseek.com/v1');
    expect(n('https://x.y/api/v1/chat/completions'), 'https://x.y/api/v1');
    expect(n('ftp://x'), isNull);
    expect(n(''), isNull);
    expect('$conn', isNot(contains('sk-test')));
    expect(conn.toJson(includeKey: false).toString(), isNot(contains('sk-test')));
    expect(ChatConnection.fromJson(conn.toJson())!.apiKey, 'sk-test');
  });
}
