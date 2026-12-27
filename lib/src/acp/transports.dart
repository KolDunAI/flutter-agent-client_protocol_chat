/// Каналы ACP: процесс агента (stdio) и WebSocket.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'agent_config.dart';
import 'json_rpc.dart';

/// stdio: одно сообщение JSON на строку, stderr — журнал агента.
class StdioChannel extends MessageChannel {
  StdioChannel._(this._p) {
    _p.stdout.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen(
      _in.add,
      onDone: () async {
        // дождаться stderr и кода: они объясняют, почему агент закрылся
        final code = await _p.exitCode.timeout(const Duration(seconds: 2), onTimeout: () => 0);
        if (!_closing && code != 0) _exit = 'код выхода $code';
        await _in.close();
      },
      onError: (Object _) {},
    );
    _p.stderr.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen((l) {
      log.add(l);
      if (log.length > 200) log.removeAt(0);
    }, onError: (Object _) {});
    _p.stdin.done.catchError((Object _) {}); // агент закрыл stdin
  }

  static Future<StdioChannel> start(AgentConfig a, {required String cwd}) async {
    final (exe, args) = await resolveCommand(a.command, a.args, a.env);
    return StdioChannel._(await Process.start(exe, args, workingDirectory: cwd, environment: await launchEnv(a)));
  }

  final Process _p;
  final _in = StreamController<String>();
  final log = <String>[];
  String? _exit;
  bool _closing = false;

  @override
  Stream<String> get incoming => _in.stream;

  @override
  String? get closeReason {
    final tail = log.where((l) => l.trim().isNotEmpty).toList();
    final t = tail.length > 6 ? tail.sublist(tail.length - 6) : tail;
    return [?_exit, ...t].join('\n');
  }

  @override
  void send(String message) {
    if (_closing) return;
    _p.stdin.add(utf8.encode('$message\n'));
  }

  @override
  Future<void> close() async {
    if (_closing) return;
    _closing = true;
    try {
      await _p.stdin.close();
    } on Object {
      // уже закрыт
    }
    // агент завершается сам по концу stdin; завис — снимаем всё дерево
    await _p.exitCode.timeout(const Duration(seconds: 2), onTimeout: () async {
      await killTree(_p);
      return -1;
    });
  }
}

/// Завершить процесс вместе с дочерними (npx запускает агента внутри себя).
Future<void> killTree(Process p) async {
  if (Platform.isWindows) {
    try {
      await Process.run('taskkill', ['/PID', '${p.pid}', '/T', '/F']);
      return;
    } on ProcessException {
      // ниже — обычным способом
    }
  }
  p.kill();
}

/// WebSocket: каждое текстовое сообщение — одно сообщение JSON-RPC.
class WebSocketChannel extends MessageChannel {
  WebSocketChannel(this._ws) {
    _ws.pingInterval = const Duration(seconds: 20);
    _ws.listen((m) {
      if (m is String) _in.add(m);
    }, onDone: _in.close, onError: (Object _) {});
  }

  static Future<WebSocketChannel> connect(String url, String token) async {
    final u = Uri.tryParse(url);
    if (u == null || !(u.isScheme('ws') || u.isScheme('wss'))) {
      throw const FormatException('адрес агента должен начинаться с ws:// или wss://');
    }
    final ws = await WebSocket.connect(
      url,
      headers: {if (token.isNotEmpty) 'Authorization': 'Bearer $token'},
    ).timeout(const Duration(seconds: 15));
    return WebSocketChannel(ws);
  }

  final WebSocket _ws;
  final _in = StreamController<String>();

  @override
  Stream<String> get incoming => _in.stream;

  @override
  String? get closeReason => _ws.closeReason;

  @override
  void send(String message) => _ws.add(message);

  @override
  Future<void> close() async {
    await _ws.close().timeout(const Duration(seconds: 2), onTimeout: () => null);
  }
}
