import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as h;

import 'connection.dart';
import 'message.dart';
import 'models.dart';

typedef HttpFactory = h.Client Function();
typedef Json = Map<String, Object?>;

/// Сбой связи, а не отказ сервиса.
enum LinkTrouble {
  /// Соединиться не удалось или связь пропала до начала ответа.
  offline,

  /// Связь оборвалась или замолчала, когда сервис уже принял запрос:
  /// повтор может стоить ещё одного запроса.
  cut,
}

/// Ошибка сервиса понятными словами; [detail] — что ответил сервер.
class ChatApiException implements Exception {
  const ChatApiException(this.message, {this.status, this.detail = '', this.retryAfter, this.link});
  final String message;
  final int? status;
  final String detail;
  final Duration? retryAfter;

  /// Не null — дело в связи, и тот же запрос пройдёт, когда она вернётся.
  final LinkTrouble? link;

  /// Стоит ли повторить тот же запрос.
  bool get temporary => status == 429 || status == 408 || (status != null && status! >= 500) || _saysTemporary(status, detail);

  /// Сбой поставщика за посредником приходит с любым кодом, даже 400, и узнать
  /// его можно только по словам: «… is temporarily unavailable».
  static bool _saysTemporary(int? status, String detail) =>
      !const [401, 402, 403].contains(status) &&
      RegExp(r'temporar(y|ily)|overloaded|try again', caseSensitive: false).hasMatch(detail);

  @override
  String toString() => detail.isEmpty ? message : '$message\n$detail';
}

/// Отмена запроса.
class CancelToken {
  final _c = Completer<void>();
  bool get isCancelled => _c.isCompleted;
  Future<void> get future => _c.future;
  void cancel() {
    if (!_c.isCompleted) _c.complete();
  }
}

class ChatCancelled implements Exception {
  const ChatCancelled();
}

class ChatUsage {
  const ChatUsage({this.prompt = 0, this.completion = 0, this.cost});
  final int prompt, completion;

  /// Доллары; сообщает OpenRouter.
  final double? cost;
}

/// Что известно о ключе.
class KeyStatus {
  const KeyStatus({this.freeRequestsLeft, this.freeRequestsLimit, this.dollarsLeft});
  final int? freeRequestsLeft, freeRequestsLimit;

  /// Остаток предела расходов именно этого ключа (не баланс счёта).
  final double? dollarsLeft;
}

/// Клиент OpenAI-совместимого API: `/models` и `/chat/completions`.
class ChatApi {
  ChatApi(this.connection, {HttpFactory? http}) : _http = http ?? h.Client.new;
  final ChatConnection connection;
  final HttpFactory _http;

  Uri _uri(String path) => Uri.parse('${connection.baseUrl}$path');

  String get _key => ChatConnection.cleanKey(connection.apiKey);

  Map<String, String> get _headers => {
    if (_key.isNotEmpty) 'Authorization': 'Bearer $_key',
  };

  Future<Json> _get(String path) async {
    final c = _http();
    try {
      final r = await c.get(_uri(path), headers: _headers).timeout(const Duration(seconds: 25));
      final text = utf8.decode(r.bodyBytes, allowMalformed: true);
      if (r.statusCode != 200) throw _error(r.statusCode, text, r.headers);
      final j = jsonDecode(text);
      if (j is! Map) throw const FormatException();
      return j.cast<String, Object?>();
    } on Object catch (e) {
      throw _wrap(e);
    } finally {
      c.close();
    }
  }

  Future<List<ModelInfo>> models() async {
    final j = await _get('/models');
    return [
      for (final m in (j['data'] is List ? j['data']! as List : const []))
        ?ModelInfo.parse(m, providerId: connection.providerId),
    ];
  }

  /// Проверить ключ, не тратя токены. Бросает [ChatApiException].
  Future<KeyStatus> checkKey() async {
    if (connection.providerId != 'openrouter') {
      await _get('/models');
      return const KeyStatus();
    }
    final d = (await _get('/key'))['data'];
    if (d is! Map) return const KeyStatus();
    final f = d['free_model_daily_requests'];
    return KeyStatus(
      freeRequestsLeft: f is Map ? (f['remaining'] as num?)?.toInt() : null,
      freeRequestsLimit: f is Map ? (f['limit'] as num?)?.toInt() : null,
      dollarsLeft: (d['limit_remaining'] as num?)?.toDouble(),
    );
  }

  /// Один ответ модели. [into] пополняется по мере поступления, после каждой
  /// порции зовётся [onDelta]. Возвращает расход и причину остановки.
  Future<(ChatUsage?, String?)> complete({
    required List<Json> messages,
    required List<AgentTool> tools,
    required ChatMessage into,
    required void Function() onDelta,
    required CancelToken cancel,
  }) async {
    if (cancel.isCancelled) throw const ChatCancelled();
    final client = _http();
    // закрытие клиента обрывает и ожидание ответа, и поток
    unawaited(cancel.future.then((_) => client.close()));
    final acc = _Accumulator(into);
    var answered = false;
    try {
      final req = h.Request('POST', _uri('/chat/completions'))
        ..headers.addAll({..._headers, 'Content-Type': 'application/json', 'Accept': 'text/event-stream'})
        ..body = jsonEncode({
          'model': connection.model,
          'messages': messages,
          'stream': true,
          'stream_options': {'include_usage': true},
          if (tools.isNotEmpty)
            'tools': [
              for (final t in tools)
                {
                  'type': 'function',
                  'function': {'name': t.name, 'description': t.description, 'parameters': t.parameters},
                },
            ],
        });
      final res = await _race(client.send(req).timeout(const Duration(minutes: 5)), cancel);
      answered = true;
      if (res.statusCode != 200) {
        final text = await _race(res.stream.bytesToString().timeout(const Duration(seconds: 30)), cancel);
        throw _error(res.statusCode, text, res.headers);
      }
      if ((res.headers['content-type'] ?? '').contains('application/json')) {
        // сервер не умеет в поток и ответил целиком
        final j = jsonDecode(await _race(res.stream.bytesToString().timeout(const Duration(minutes: 5)), cancel));
        acc.add(j is Map ? j.cast<String, Object?>() : const {});
        onDelta();
      } else {
        final done = Completer<void>();
        final sub = res.stream
            .timeout(const Duration(minutes: 5))
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())
            .listen(
              (l) {
                if (done.isCompleted || !l.startsWith('data:')) return; // «: OPENROUTER PROCESSING» и пустые
                final data = l.substring(5).trim();
                if (data == '[DONE]') return done.complete();
                try {
                  final j = jsonDecode(data);
                  if (j is Map) acc.add(j.cast<String, Object?>());
                  onDelta();
                } on ChatApiException catch (e) {
                  done.completeError(e);
                } on FormatException {
                  // битая строка потока
                } on Object catch (e) {
                  // неожиданный вид ответа: иначе чат ждал бы конца потока впустую
                  if (!done.isCompleted) done.completeError(e);
                }
              },
              onError: (Object e) {
                if (!done.isCompleted) done.completeError(e);
              },
              onDone: () {
                if (!done.isCompleted) done.complete();
              },
              cancelOnError: true,
            );
        try {
          await _race(done.future, cancel);
        } finally {
          unawaited(sub.cancel().catchError((Object _) {}));
        }
      }
      acc.finish();
      return (acc.usage, acc.finishReason);
    } on Object catch (e) {
      if (cancel.isCancelled) throw const ChatCancelled();
      throw _wrap(e, answered: answered);
    } finally {
      client.close();
    }
  }

  static Future<T> _race<T>(Future<T> f, CancelToken cancel) {
    unawaited(f.then((_) {}, onError: (Object _) {})); // проигравшая ошибка не должна всплыть
    return Future.any([f, cancel.future.then((_) => throw const ChatCancelled())]);
  }

  Object _wrap(Object e, {bool answered = false}) => switch (e) {
    ChatApiException() || ChatCancelled() => e,
    TimeoutException() => ChatApiException('Сервис не ответил вовремя', detail: _host, link: _local ? null : LinkTrouble.cut),
    FormatException() => const ChatApiException('Сервис ответил непонятно: это точно OpenAI-совместимый адрес?'),
    _ => ChatApiException(
      answered ? 'Связь с $_host оборвалась' : 'Нет связи с $_host',
      detail: _clean('$e'),
      link: !_mayRecover(e)
          ? null
          : answered
          ? LinkTrouble.cut
          : LinkTrouble.offline,
    ),
  };

  String get _host => Uri.parse(connection.baseUrl).host;

  /// Свой сервер рядом: молчит — значит считает, отказал — значит не запущен.
  bool get _local => ChatConnection.isLocalHost(_host);

  /// Пройдёт ли сбой сам. Негодный сертификат и ошибка в коде — нет.
  bool _mayRecover(Object e) {
    if (e is! Exception) return false;
    final s = '$e';
    return !s.contains('CERTIFICATE_VERIFY_FAILED') && !(_local && s.contains('refused'));
  }

  /// Ключ не должен попасть на экран, даже если сервер его повторил.
  String _clean(String s) {
    final k = _key;
    final t = (k.isEmpty ? s : s.replaceAll(k, '•••')).trim();
    return t.length > 600 ? '${t.substring(0, 600)}…' : t;
  }

  ChatApiException _error(int status, String body, Map<String, String> headers) {
    String detail = body;
    try {
      final j = jsonDecode(body);
      final e = j is Map ? j['error'] ?? j : null;
      if (e is Map) {
        detail = _errorText(e);
      } else if (e is String) {
        detail = e;
      }
    } on FormatException {
      if (body.trimLeft().startsWith('<')) detail = '';
    }
    if (status == 401) {
      // кто отказал и что видно по самому ключу
      final id = connection.providerId;
      detail = [
        'Отказал ${id == 'custom' ? Uri.parse(connection.baseUrl).host : connection.provider.name}: $detail',
        ?connection.keyProblem,
        if (_key.isEmpty) 'Ключ не введён.',
        if (id == 'openrouter' && _key.startsWith('sk-or-v1-') && _key.length != 73)
          'В ключе ${_key.length} символов, а у OpenRouter их 73: похоже, он скопирован не целиком.',
      ].join('\n');
    }
    if (status == 429 && _daily.hasMatch(body)) {
      return ChatApiException(
        'Дневной лимит запросов исчерпан: выберите другую модель или продолжите завтра',
        status: status,
        detail: _clean(detail),
        retryAfter: const Duration(days: 1), // повторы не помогут
      );
    }
    return describeError(status, _clean(detail), retryAfter: _retryAfter(headers));
  }

  /// Дневной лимит бесплатных моделей OpenRouter.
  static final _daily = RegExp('free-models-per-day|free_tier_daily');

  /// Сколько ждать: `Retry-After` или, у минутного лимита OpenRouter, время
  /// сброса. Далёкому сбросу не верим: часы устройства могут врать.
  static Duration? _retryAfter(Map<String, String> headers) {
    final after = int.tryParse(headers['retry-after'] ?? '');
    if (after != null) return Duration(seconds: after);
    final reset = int.tryParse(headers['x-ratelimit-reset'] ?? '');
    if (reset == null || headers['x-ratelimit-remaining'] != '0') return null;
    final left = Duration(milliseconds: reset - DateTime.now().millisecondsSinceEpoch);
    return left.isNegative || left > const Duration(minutes: 1) ? null : left;
  }

  /// Что ответил посредник и, если есть, сам поставщик модели.
  static String _errorText(Map<Object?, Object?> e) {
    final meta = e['metadata'];
    return [
      '${e['message'] ?? ''}',
      if (meta is Map && meta['raw'] != null) meta['raw'] is String ? '${meta['raw']}' : jsonEncode(meta['raw']),
    ].where((x) => x.isNotEmpty).join('\n');
  }

  static ChatApiException describeError(int? status, String detail, {Duration? retryAfter}) => ChatApiException(
    switch (status) {
      400 || 404 || 422 || null when ChatApiException._saysTemporary(status, detail) => 'У сервиса временный сбой',
      400 || 422 => 'Сервис не принял запрос',
      401 => 'Ключ не подошёл: проверьте его в настройках',
      402 => 'На счёте не хватает средств',
      403 => 'Доступ к этой модели закрыт',
      404 => 'Такой модели нет или она не умеет того, что нужно агенту',
      408 || 504 => 'Модель не успела ответить',
      413 => 'Разговор слишком длинный для этой модели',
      429 => 'Исчерпан лимит запросов: подождите или выберите другую модель',
      final s? when s >= 500 => 'У сервиса временный сбой',
      _ => 'Сервис вернул ошибку${status == null ? '' : ' $status'}',
    },
    status: status,
    detail: detail,
    retryAfter: retryAfter,
  );
}

/// Собирает ответ из кусочков потока.
class _Accumulator {
  _Accumulator(this.m);
  final ChatMessage m;
  ChatUsage? usage;
  String? finishReason;
  final _byIndex = <int, ToolCall>{};

  void add(Json j) {
    final err = j['error'];
    if (err != null) {
      final code = err is Map ? int.tryParse('${err['code']}') : null;
      throw ChatApi.describeError(code, err is Map ? ChatApi._errorText(err) : '$err');
    }
    final u = j['usage'];
    if (u is Map) {
      usage = ChatUsage(
        prompt: (u['prompt_tokens'] as num?)?.toInt() ?? 0,
        completion: (u['completion_tokens'] as num?)?.toInt() ?? 0,
        cost: (u['cost'] as num?)?.toDouble(),
      );
    }
    final ch = j['choices'];
    if (ch is! List || ch.isEmpty || ch.first is! Map) return;
    final c = ch.first as Map;
    if (c['finish_reason'] is String) finishReason = c['finish_reason'] as String;
    final d = c['delta'] ?? c['message'];
    if (d is! Map) return;
    m.text += _text(d['content']);
    final details = d['reasoning_details'];
    if (details is List) {
      for (final x in details) {
        if (x is Map) _detail(x.cast<String, Object?>());
      }
    }
    if (d['reasoning'] is String) {
      m.reasoning += d['reasoning'] as String;
    } else if (d['reasoning_content'] is String) {
      m.reasoning += d['reasoning_content'] as String;
      m.reasoningField = 'reasoning_content';
    }
    final calls = d['tool_calls'];
    if (calls is List) {
      for (final x in calls) {
        if (x is Map) _call(x);
      }
    }
  }

  static String _text(Object? c) => switch (c) {
    String() => c,
    List() => [for (final p in c) if (p is Map && p['text'] is String) p['text'] as String].join(),
    _ => '',
  };

  /// Соседние куски одного блока склеиваются, порядок блоков сохраняется.
  void _detail(Json x) {
    final last = m.reasoningDetails.lastOrNull;
    const grow = ['text', 'summary', 'data'];
    if (last != null && last['type'] == x['type'] && last['index'] == x['index'] && x['index'] != null) {
      for (final e in x.entries) {
        if (grow.contains(e.key) && e.value is String && last[e.key] is String) {
          last[e.key] = '${last[e.key]}${e.value}';
        } else if (e.value != null) {
          last[e.key] = e.value;
        }
      }
    } else {
      m.reasoningDetails.add({...x});
    }
  }

  void _call(Map<Object?, Object?> x) {
    final f = x['function'] is Map ? x['function'] as Map : const {};
    final id = '${x['id'] ?? ''}', name = '${f['name'] ?? ''}';
    // без index: новый id — новый вызов, иначе продолжение последнего
    final i = (x['index'] as num?)?.toInt() ?? (id.isNotEmpty || m.calls.isEmpty ? m.calls.length : m.calls.length - 1);
    var t = _byIndex[i];
    // часть сервисов шлёт все параллельные вызовы с одним index
    if (t == null || (id.isNotEmpty && name.isNotEmpty && t.id.isNotEmpty && t.id != id)) {
      m.calls.add(t = _byIndex[i] = ToolCall());
    }
    if (t.id.isEmpty) t.id = id;
    if (t.name.isEmpty) t.name = name;
    final a = f['arguments'];
    if (a is String) t.arguments += a;
    if (a is Map) t.arguments = jsonEncode(a);
    if (x['extra_content'] != null) t.extra = x['extra_content'];
  }

  void finish() {
    m.calls.removeWhere((c) => c.name.isEmpty);
    for (final (i, c) in m.calls.indexed) {
      if (c.id.isEmpty) c.id = 'call_${DateTime.now().microsecondsSinceEpoch}_$i';
    }
  }
}
