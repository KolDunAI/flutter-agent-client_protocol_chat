import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'connection.dart';
import 'message.dart';

/// Вид картинки по первым байтам: PNG, JPEG или WebP.
String imageMime(Uint8List b) => b.length > 3 && b[0] == 0xFF && b[1] == 0xD8
    ? 'image/jpeg'
    : b.length > 11 && b[0] == 0x52 && b[8] == 0x57
    ? 'image/webp'
    : 'image/png';

/// Разговор с моделью: история, вызов инструментов, разрешения.
/// Держите его выше дерева виджетов, чтобы разговор переживал перестройку.
// ignore_for_file: prefer_initializing_formals
class AgentChatController extends ChangeNotifier {
  AgentChatController({
    ChatConnection connection = const ChatConnection(),
    this.tools = const [],
    this.systemPrompt = '',
    this.contextProvider,
    this.onConnectionChanged,
    this.onHistoryChanged,
    this.http,
    this.autoApprove = false,
    this.maxSteps = 60,
    this.retryDelay = const Duration(seconds: 3),
  }) : _connection = connection;

  List<AgentTool> tools;
  String systemPrompt;

  /// Справка о состоянии приложения; прикладывается к каждому сообщению
  /// человека, но в разговоре не показывается.
  final String? Function()? contextProvider;

  /// Человек сменил модель — сохраните подключение.
  void Function(ChatConnection c)? onConnectionChanged;

  /// Ход закончен — можно сохранить [exportHistory].
  void Function()? onHistoryChanged;
  final HttpFactory? http;

  /// Не спрашивать про инструменты, которые что-то меняют.
  bool autoApprove;

  /// Сколько обращений к модели допустимо на одно сообщение человека.
  final int maxSteps;
  final Duration retryDelay;

  ChatConnection _connection;
  ChatConnection get connection => _connection;
  set connection(ChatConnection c) {
    _connection = c;
    _pictureLimit = _keepImages;
    error = null;
    notifyListeners();
    onConnectionChanged?.call(c);
  }

  final messages = <ChatMessage>[];
  ChatApiException? error;

  /// Что происходит, когда ответа ещё нет («Жду лимит…»).
  String? status;
  bool get busy => _cancel != null;
  bool get stopping => _cancel?.isCancelled ?? false;
  CancelToken? _cancel;

  /// Размер последнего запроса и расход за разговор.
  int contextTokens = 0;
  double cost = 0;

  /// Вызов, который ждёт решения человека.
  ToolCall? pending;
  Completer<bool>? _decision;

  AgentTool? toolOf(ToolCall c) => tools.where((t) => t.name == c.name).firstOrNull;

  String titleOf(ToolCall c) {
    final t = toolOf(c)?.title?.call(c.safeArgs);
    return t == null || t.isEmpty ? c.name : t;
  }

  Timer? _tick;
  bool _disposed = false;

  /// Поток ответа собирается в один кадр.
  void _touch() => _tick ??= Timer(const Duration(milliseconds: 33), () {
    _tick = null;
    if (!_disposed) notifyListeners();
  });

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  Future<void> send(String text, {List<Uint8List> images = const []}) async {
    if (busy || (text.trim().isEmpty && images.isEmpty)) return;
    // новая картинка — новая попытка её показать
    if (images.isNotEmpty) _pictureLimit = math.max(1, _pictureLimit);
    messages.add(ChatMessage(ChatRole.user, text: text.trim(), images: [...images], context: contextProvider?.call()));
    await _run();
  }

  /// Можно продолжить с того места, где ход оборвался.
  bool get canRetry => !busy && messages.any((m) => m.role == ChatRole.user);

  /// Последний ход оборвался ошибкой, которую уже убрала смена подключения.
  bool _broken = false;

  /// Последний запрос человека остался без ответа: ошибка, остановка или
  /// приложение закрыли. Его можно отправить снова через [retry].
  bool get unanswered {
    if (busy) return false;
    final last = messages.where((m) => m.role != ChatRole.notice).lastOrNull;
    return last != null && (_broken || last.role == ChatRole.user || last.calls.isNotEmpty);
  }

  Future<void> retry() async {
    if (!canRetry) return;
    _pictureLimit = _keepImages;
    await _run();
  }

  void stop() {
    _cancel?.cancel();
    decide(false);
    notifyListeners();
  }

  /// Ответ на [pending].
  void decide(bool allow, {bool always = false}) {
    if (always) autoApprove = true;
    final d = _decision;
    _decision = null;
    pending = null;
    if (d != null && !d.isCompleted) d.complete(allow);
    notifyListeners();
  }

  /// Новый разговор.
  void clear() {
    stop();
    messages.clear();
    _broken = false;
    _pictureLimit = _keepImages;
    error = null;
    contextTokens = 0;
    cost = 0;
    notifyListeners();
    onHistoryChanged?.call();
  }

  List<Object?> exportHistory() => [for (final m in messages) m.toJson()];

  void restoreHistory(Object? json) {
    if (busy) return;
    _broken = false;
    messages
      ..clear()
      ..addAll([for (final j in (json is List ? json : const [])) ?ChatMessage.fromJson(j)]);
    notifyListeners();
  }

  void _notice(String s) => messages.add(ChatMessage(ChatRole.notice, text: s));

  Future<void> _run() async {
    final cancel = _cancel = CancelToken();
    error = null;
    notifyListeners();
    try {
      for (var step = 0; ; step++) {
        if (step >= maxSteps) {
          _notice('Агент сделал $maxSteps шагов подряд и остановился. Напишите «продолжай», если нужно.');
          break;
        }
        final m = await _answer(cancel);
        if (m.calls.isEmpty) break;
        for (final c in m.calls) {
          await _runTool(c, cancel);
        }
        if (cancel.isCancelled) break;
      }
    } on ChatCancelled {
      // остановил человек
    } on ChatApiException catch (e) {
      error = e;
    } on Object catch (e) {
      // непредвиденный сбой тоже виден в чате, а не обрывает его молча
      error = ChatApiException('Сбой в чате', detail: '$e');
    } finally {
      _broken = error != null;
      status = null;
      if (identical(_cancel, cancel)) _cancel = null;
      notifyListeners();
      if (!_disposed) onHistoryChanged?.call();
    }
  }

  /// Сколько раз повторить запрос, пока связи нет: с паузами до 15 секунд это
  /// полторы минуты и больше. Если сервис уже начал отвечать, повторов меньше:
  /// каждый может стоить запроса из дневного лимита.
  static const _offlineRetries = 8, _cutRetries = 5;

  /// Сколько раз повторить запрос при временном отказе самого сервиса. Паузы
  /// удваиваются до 30 секунд, вместе это дольше минутного лимита.
  static const _refusalRetries = 5;

  /// Дольше не ждём, даже если сервис просит: пусть решает человек.
  static const _longestWait = Duration(seconds: 65);

  Future<ChatMessage> _answer(CancelToken cancel) async {
    final start = messages.length;
    final torn = <ChatMessage>[];
    try {
      return await _attempts(cancel, torn);
    } on Object {
      // целого ответа нет: остаётся самый длинный из оборванных
      final last = messages.length > start ? messages.last : null;
      final best = torn.fold(last, (a, b) => a == null || b.text.length > a.text.length ? b : a);
      if (best != null && !identical(best, last)) {
        if (last != null) messages.remove(last);
        messages.add(best);
      }
      rethrow;
    }
  }

  /// Ответ модели с повторами. В [torn] попадают ответы, оборванные связью.
  Future<ChatMessage> _attempts(CancelToken cancel, List<ChatMessage> torn) async {
    final conn = _connection;
    final api = ChatApi(conn, http: http);
    if (conn.vision == false && messages.lastWhere((m) => m.role == ChatRole.user).images.isNotEmpty) {
      throw const ChatApiException(
        'Эта модель не видит картинок',
        detail: 'К запросу приложена картинка. Выберите модель, которая их видит: запрос уйдёт ей сам.',
      );
    }
    var body = buildRequest();
    final limit = _pictureLimit;
    ChatApiException? refused; // отказ, после которого убраны картинки
    var lost = 0, cuts = 0; // сбои связи: все и посреди ответа
    for (var attempt = 0; ; attempt++) {
      final m = ChatMessage(ChatRole.assistant, model: conn.model);
      messages.add(m);
      try {
        final (usage, reason) = await api.complete(
          messages: body,
          tools: conn.tools == false ? const [] : tools,
          into: m,
          onDelta: () {
            status = null;
            _touch();
          },
          cancel: cancel,
        );
        if (usage != null) {
          contextTokens = usage.prompt + usage.completion;
          cost += usage.cost ?? 0;
        }
        if (refused != null) {
          final note = _pictureLimit > 0
              ? 'Сервис не принял столько картинок сразу. Теперь модель видит только одну: последнюю приложенную, а если её нет — последний снимок.'
              : 'Сервис не принял картинки, модель ответила без них. Можно выбрать другую модель.';
          messages.insert(
            messages.indexOf(m),
            ChatMessage(ChatRole.notice, text: [note, if (refused.detail.isNotEmpty) refused.detail].join('\n')),
          );
        }
        if (m.isEmpty) {
          messages.remove(m);
          _notice('Модель ничего не ответила. Попробуйте ещё раз или выберите другую модель.');
        } else if (reason == 'length' && m.calls.isEmpty) {
          _notice('Ответ оборвался: модель упёрлась в предел длины.');
        } else if (reason == 'content_filter') {
          _notice('Сервис остановил ответ своим фильтром.');
        }
        return m;
      } on Object catch (e) {
        m.calls.clear(); // недописанные вызовы выполнять нельзя
        if (m.isEmpty || m.text.trim().isEmpty) messages.remove(m);
        if (e is ChatApiException && e.link != null) {
          lost++;
          if (e.link == LinkTrouble.cut) cuts++;
          if (lost <= _offlineRetries && cuts <= _cutRetries) {
            // начатый ответ не продолжить, модель напишет его заново
            if (messages.remove(m)) torn.add(m);
            attempt--; // на сбои самого сервиса свой счёт
            status = '${e.message}. Жду и повторяю, попытка ${lost + 1}…';
            notifyListeners();
            await _pause(retryDelay * math.min(lost, 5), cancel);
            continue;
          }
          if (refused != null) _pictureLimit = limit;
          throw ChatApiException(
            e.message,
            link: e.link,
            detail: [
              if (e.detail.isNotEmpty) e.detail,
              'Повторы не помогли. Запрос сохранён: нажмите «Повторить», когда связь наладится.',
            ].join('\n'),
          );
        }
        var wait = retryDelay * math.min(1 << math.min(attempt, 4), 10);
        final asked = e is ChatApiException ? e.retryAfter : null;
        if (asked != null && asked > wait) wait = asked;
        final again = e is ChatApiException && e.temporary && attempt < _refusalRetries && wait <= _longestWait;
        if (!again) {
          if (e is ChatApiException && m.isEmpty && _picturesSent > 0 && _mayBePictures(e)) {
            // картинки остаются в истории, и без этого отказ повторялся бы вечно
            refused ??= e;
            _pictureLimit = _picturesSent > 1 ? 1 : 0;
            if (_pictureLimit == 0 && messages.lastWhere((m) => m.role == ChatRole.user).images.isNotEmpty) {
              // просьба без своей картинки бессмысленна: не строим вслепую
              throw ChatApiException(
                'Сервис отклонил запрос с картинкой',
                status: refused.status,
                detail: [
                  refused.message,
                  if (refused.detail.isNotEmpty) refused.detail,
                  'Модель её не увидела. Повторите, выберите другую модель или опишите словами.',
                ].join('\n'),
              );
            }
            body = buildRequest();
            attempt = -1;
            status = 'Сервис не принял картинки. Повторяю…';
            notifyListeners();
            continue;
          }
          if (refused != null) {
            _pictureLimit = limit; // дело было не в картинках
            if (e is ChatApiException) throw refused;
          }
          if (e is ChatApiException && e.temporary && _picturesSent > 0) {
            throw ChatApiException(
              e.message,
              status: e.status,
              retryAfter: e.retryAfter,
              detail: [
                if (e.detail.isNotEmpty) e.detail,
                'Картинка осталась в разговоре. Нажмите «Повторить» чуть позже или выберите другую модель.',
              ].join('\n'),
            );
          }
          rethrow;
        }
        if (messages.remove(m)) torn.add(m);
        status = '${e.message}. Автоповтор ${attempt + 1} из $_refusalRetries…';
        notifyListeners();
        await _pause(wait, cancel);
      }
    }
  }

  static Future<void> _pause(Duration d, CancelToken cancel) async {
    await Future.any([Future<void>.delayed(d), cancel.future]);
    if (cancel.isCancelled) throw const ChatCancelled();
  }

  Future<void> _runTool(ToolCall c, CancelToken cancel) async {
    void end(ToolOutput o) {
      c.output = o;
      c.status = o.isError ? ToolStatus.failed : ToolStatus.done;
      notifyListeners();
    }

    if (cancel.isCancelled) return end(const ToolOutput('Остановлено пользователем', isError: true));
    final t = toolOf(c);
    if (t == null) return end(ToolOutput('Нет инструмента ${c.name}', isError: true));
    final Map<String, Object?> args;
    try {
      args = c.parse();
    } on FormatException catch (e) {
      return end(ToolOutput('Аргументы не разобрать как JSON: ${e.message}', isError: true));
    }
    if (!t.readOnly && !autoApprove) {
      c.status = ToolStatus.waiting;
      pending = c;
      final d = _decision = Completer<bool>();
      notifyListeners();
      if (!await d.future) {
        return end(ToolOutput(cancel.isCancelled ? 'Остановлено пользователем' : 'Пользователь не разрешил', isError: true));
      }
    }
    c.status = ToolStatus.running;
    notifyListeners();
    try {
      end(await t.run(args));
    } on Object catch (e) {
      end(ToolOutput('$e', isError: true));
    }
  }

  // ---- запрос --------------------------------------------------------------

  /// Сколько последних картинок уходит в модель: каждая стоит токенов.
  static const _keepImages = 4;

  /// То же с поправкой на отказы сервиса: у каждого свой предел.
  int _pictureLimit = _keepImages;
  int _picturesSent = 0;

  /// Похоже ли, что отказ из-за картинок. Временный сбой сюда не входит:
  /// иначе модель ответила бы, так и не увидев исправную картинку.
  static bool _mayBePictures(ChatApiException e) =>
      !e.temporary && const [400, 404, 413, 415, 422].contains(e.status);

  static const _maxToolText = 60000;

  /// Какие картинки уйдут в модель: (сообщение или вызов, номер в нём).
  /// Сначала приложенные человеком: по ним идёт работа, и снимки модели не
  /// должны их вытеснять. Для самого свежего снимка остаётся одно место.
  Set<(Object, int)> _choosePictures(List<ChatMessage> list) {
    // неизвестно, видит ли модель картинки, — пробуем: отказ покажет чат
    final limit = _connection.vision == false ? 0 : _pictureLimit;
    final own = [
      for (final m in list.reversed)
        for (var k = m.images.length - 1; k >= 0; k--) (m as Object, k),
    ];
    final shots = [
      for (final m in list.reversed)
        for (final c in m.calls.reversed)
          for (var k = (c.output?.images.length ?? 0) - 1; k >= 0; k--) (c as Object, k),
    ];
    final first = own.take(limit > 1 && shots.isNotEmpty ? limit - 1 : limit).toList();
    final out = {...first, ...shots.take(limit - first.length)};
    _picturesSent = out.length;
    return out;
  }

  /// История в формате chat/completions, урезанная под контекст модели.
  @visibleForTesting
  List<Json> buildRequest() {
    final list = [for (final m in messages) if (m.role != ChatRole.notice) m];
    final short = <ToolCall>{};
    final limit = _connection.contextLength;
    if (limit != null) {
      // четверть — на ответ; кириллица — примерно три знака на токен
      final room = math.max(2000, limit * 3 ~/ 4) * 3 - systemPrompt.length - _toolsSize;
      while (list.fold<int>(0, (s, m) => s + _size(m)) > room) {
        final next = list.indexWhere((m) => m.role == ChatRole.user, 1);
        if (next <= 0) break;
        list.removeRange(0, next);
      }
      // один длинный ход: сокращаем старые ответы инструментов
      if (list.fold<int>(0, (s, m) => s + _size(m)) > room) {
        final calls = [for (final m in list) ...m.calls];
        short.addAll(calls.take(math.max(0, calls.length - 6)));
      }
    }
    final pics = _choosePictures(list);
    final out = [
      for (final m in list)
        if (m.role == ChatRole.user) _user(m, pics) else ..._assistant(m, pics, short),
    ];
    return [
      if (systemPrompt.isNotEmpty) {'role': 'system', 'content': systemPrompt},
      ...out,
    ];
  }

  late final int _toolsSize = tools.fold(0, (s, t) => s + t.description.length + jsonEncode(t.parameters).length);

  static int _size(ChatMessage m) =>
      m.text.length +
      (m.context?.length ?? 0) +
      m.images.length * 4000 +
      m.calls.fold<int>(
        0,
        (s, c) => s + c.arguments.length + math.min<int>(c.output?.text.length ?? 0, _maxToolText) + (c.output?.images.length ?? 0) * 4000,
      );

  static Json _image(Uint8List b) {
    return {
      'type': 'image_url',
      'image_url': {'url': 'data:${imageMime(b)};base64,${base64Encode(b)}'},
    };
  }

  static Json _user(ChatMessage m, Set<(Object, int)> chosen) {
    final pics = [for (final (k, i) in m.images.indexed) if (chosen.contains((m, k))) i];
    final text = [
      ?m.context,
      if (m.text.isNotEmpty) m.text,
      if (m.images.length > pics.length) '[Картинок не показано: ${m.images.length - pics.length}]',
    ].join('\n\n');
    return {
      'role': 'user',
      'content': pics.isEmpty
          ? text
          : [
              {'type': 'text', 'text': text.isEmpty ? 'Посмотри на картинку' : text},
              for (final i in pics) _image(i),
            ],
    };
  }

  List<Json> _assistant(ChatMessage m, Set<(Object, int)> chosen, Set<ToolCall> short) {
    final pics = [
      for (final c in m.calls)
        for (final (k, i) in (c.output?.images ?? const <Uint8List>[]).indexed)
          if (chosen.contains((c, k))) (c.name, i),
    ];
    bool hidden(ToolCall c) => (c.output?.images.isNotEmpty ?? false) && !chosen.contains((c, c.output!.images.length - 1));
    // размышления возвращаются только той модели, которая их написала
    final same = m.model == _connection.model;
    return [
      {
        'role': 'assistant',
        'content': m.text.isEmpty && m.calls.isNotEmpty ? null : m.text,
        if (same && m.reasoningDetails.isNotEmpty) 'reasoning_details': m.reasoningDetails,
        if (same && m.reasoningField != null && m.calls.isNotEmpty) m.reasoningField!: m.reasoning,
        if (m.calls.isNotEmpty)
          'tool_calls': [
            for (final c in m.calls)
              {
                'id': c.id,
                'type': 'function',
                'function': {'name': c.name, 'arguments': _validArgs(c)},
                'extra_content': ?c.extra,
              },
          ],
      },
      for (final c in m.calls)
        {
          'role': 'tool',
          'tool_call_id': c.id,
          'content': [
            _cut(c.output?.text ?? 'Прервано', short.contains(c) ? 400 : _maxToolText),
            if (hidden(c))
              _pictureLimit == 0 || _connection.vision == false
                  ? '[Картинка не показана: эта модель их не видит. Проверяй по тексту и числам.]'
                  : '[Старая картинка убрана из разговора. Нужна снова — вызови инструмент ещё раз.]',
          ].join('\n'),
        },
      // картинку в ответе инструмента API не принимает — она идёт следом
      if (pics.isNotEmpty)
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Картинки от инструментов: ${{for (final p in pics) p.$1}.join(', ')}'},
            for (final p in pics) _image(p.$2),
          ],
        },
    ];
  }

  static String _cut(String s, int max) => s.length <= max ? s : '${s.substring(0, max)}\n[обрезано]';

  /// Битый JSON в истории сервис не примет.
  static String _validArgs(ToolCall c) {
    try {
      return c.arguments.trim().isEmpty ? '{}' : (jsonDecode(c.arguments) is Map ? c.arguments : '{}');
    } on FormatException {
      return '{}';
    }
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _decision?.complete(false);
    _decision = null;
    _tick?.cancel();
    _disposed = true;
    super.dispose();
  }
}
