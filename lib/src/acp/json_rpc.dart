/// Двусторонний JSON-RPC 2.0 поверх любого канала сообщений: обе стороны
/// ACP и вызывают методы, и отвечают на них.
library;

import 'dart:async';
import 'dart:convert';

class RpcError implements Exception {
  const RpcError(this.code, this.message, [this.data]);
  final int code;
  final String message;
  final Object? data;

  static const parse = -32700;
  static const invalidRequest = -32600;
  static const methodNotFound = -32601;
  static const invalidParams = -32602;
  static const internal = -32603;

  // коды ACP
  static const authRequired = -32000;
  static const notFound = -32002;
  static const cancelled = -32800;

  Map<String, Object?> toJson() => {'code': code, 'message': message, 'data': ?data};

  /// Текст ошибки вместе с подробностями агента (`data.details` и т. п.).
  String get text {
    final d = data;
    final extra = d is String
        ? d
        : d is Map
        ? (d['details'] ?? d['message'])
        : null;
    return extra is String && extra.isNotEmpty && !message.contains(extra) ? '$message: $extra' : message;
  }

  @override
  String toString() => text;
}

/// Канал целых сообщений (строка = одно сообщение JSON).
abstract class MessageChannel {
  Stream<String> get incoming;
  void send(String message);
  Future<void> close();

  /// Почему канал закрылся (stderr агента, код выхода) — для показа.
  String? get closeReason => null;
}

typedef RpcRequestHandler = Future<Object?> Function(String method, Map<String, Object?> params, RpcCall call);
typedef RpcNotificationHandler = void Function(String method, Map<String, Object?> params);

/// Входящий запрос; [cancelled] завершается по `$/cancel_request`.
class RpcCall {
  RpcCall(this.id);
  final Object id;
  final _cancel = Completer<void>();
  Future<void> get cancelled => _cancel.future;
  bool get isCancelled => _cancel.isCompleted;
}

class RpcPeer {
  RpcPeer(this.channel, {required this.onRequest, required this.onNotification, this.onClosed}) {
    _sub = channel.incoming.listen(_receive, onDone: _done, onError: (Object _) => _done());
  }

  final MessageChannel channel;
  final RpcRequestHandler onRequest;
  final RpcNotificationHandler onNotification;
  final void Function()? onClosed;

  late final StreamSubscription<String> _sub;
  final _pending = <Object, Completer<Object?>>{};
  final _calls = <Object, RpcCall>{};
  int _next = 0;
  bool _closed = false;
  bool get isClosed => _closed;

  Future<Object?> request(String method, Map<String, Object?> params) => start(method, params).$2;

  /// Запрос и его номер: номер нужен, чтобы отменить его.
  (int, Future<Object?>) start(String method, Map<String, Object?> params) {
    final id = _next++;
    if (_closed) return (id, Future.error(_lost()));
    final c = Completer<Object?>();
    _pending[id] = c;
    _send({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params});
    return (id, c.future);
  }

  void notify(String method, Map<String, Object?> params) {
    if (!_closed) _send({'jsonrpc': '2.0', 'method': method, 'params': params});
  }

  void cancelRequest(int id) => notify(r'$/cancel_request', {'requestId': id});

  RpcError _lost() {
    final why = channel.closeReason;
    return RpcError(RpcError.internal, 'Связь с агентом прервана${why == null || why.isEmpty ? '' : ': $why'}');
  }

  void _send(Map<String, Object?> m) => channel.send(jsonEncode(m));

  void _receive(String line) {
    if (line.trim().isEmpty) return;
    Object? m;
    try {
      m = jsonDecode(line);
    } on FormatException {
      return; // посторонний вывод агента в stdout — не сообщение
    }
    if (m is! Map) return;
    final id = m['id'];
    final method = m['method'];
    if (method is String) {
      final raw = m['params'];
      final params = raw is Map ? raw.cast<String, Object?>() : <String, Object?>{};
      if (id == null) {
        if (method == r'$/cancel_request') {
          final call = _calls[params['requestId']];
          if (call != null && !call.isCancelled) call._cancel.complete();
          return;
        }
        onNotification(method, params);
      } else {
        unawaited(_serve(id as Object, method, params));
      }
      return;
    }
    final c = _pending.remove(id);
    if (c == null) return;
    final e = m['error'];
    if (e is Map) {
      c.completeError(RpcError((e['code'] as num?)?.toInt() ?? RpcError.internal, '${e['message'] ?? 'ошибка'}', e['data']));
    } else {
      c.complete(m['result']);
    }
  }

  Future<void> _serve(Object id, String method, Map<String, Object?> params) async {
    final call = _calls[id] = RpcCall(id);
    Map<String, Object?> out;
    try {
      final r = await onRequest(method, params, call);
      out = {'jsonrpc': '2.0', 'id': id, 'result': r ?? <String, Object?>{}};
    } on RpcError catch (e) {
      out = {'jsonrpc': '2.0', 'id': id, 'error': e.toJson()};
    } on Object catch (e) {
      out = {'jsonrpc': '2.0', 'id': id, 'error': RpcError(RpcError.internal, '$e').toJson()};
    } finally {
      _calls.remove(id);
    }
    if (!_closed) _send(out);
  }

  void _done() {
    if (_closed) return;
    _closed = true;
    final e = _lost();
    for (final c in _pending.values) {
      c.completeError(e);
    }
    _pending.clear();
    for (final c in _calls.values) {
      if (!c.isCancelled) c._cancel.complete();
    }
    onClosed?.call();
  }

  Future<void> close() async {
    await channel.close();
    _done();
    await _sub.cancel();
  }
}
