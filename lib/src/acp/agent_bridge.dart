/// Мост для планшета: планшет не может запустить агента сам, поэтому
/// приложение на ПК запускает его и связывает по WebSocket. Инструменты
/// приложения при этом остаются на планшете: вызовы MCP идут тем же каналом.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../api.dart' show Json;
import 'acp_client.dart';
import 'agent_config.dart';
import 'agent_items.dart' show cleanLabel;
import 'json_rpc.dart';
import 'mcp_server.dart';
import 'store.dart';
import 'transports.dart';

const kBridgePort = 8790;

/// Адрес, вместо которого мост на ПК подставляет свой MCP-сервер.
const kBridgeMcpUrl = 'http://agent-chat.bridge/mcp';

class AcpBridge extends ChangeNotifier {
  AcpBridge({required this.store, required this.app, required this.agent, required this.workspace, this.channelFactory});

  final AgentStore store;
  final AcpAppInfo app;

  /// Какого агента запускать для подключившихся.
  final AgentConfig? Function() agent;

  /// Папка сеанса по короткому имени проекта, которое прислал планшет.
  final Future<Directory> Function(String slug) workspace;
  final Future<MessageChannel> Function(AgentConfig a, String cwd)? channelFactory;

  HttpServer? _http;
  String? error;
  List<String> addresses = const [];
  final _links = <_BridgeLink>{};

  Json get _cfg => asJson(store.read('acp.bridge'));
  bool get enabled => _cfg['on'] == true;
  bool get running => _http != null;
  int get port => _http?.port ?? (_cfg['port'] as num?)?.toInt() ?? kBridgePort;
  String get token => '${_cfg['token'] ?? ''}';
  int get clients => _links.length;

  /// Ссылки, которые вводят на планшете.
  List<String> get links => [for (final a in addresses) 'ws://$a:$port/acp#$token'];

  void _save({bool? on, String? token}) => store.write('acp.bridge', {
    'on': on ?? enabled,
    'port': (_cfg['port'] as num?)?.toInt() ?? kBridgePort,
    'token': token ?? (this.token.isEmpty ? randomToken() : this.token),
  });

  Future<void> setEnabled(bool on) async {
    _save(on: on);
    on ? await start() : await stop();
  }

  /// Новый ключ: прежние подключения закрываются.
  Future<void> renewToken() async {
    _save(token: randomToken());
    if (running) {
      await stop();
      await start();
    }
    notifyListeners();
  }

  Future<void> start({InternetAddress? address, int? port}) async {
    if (_http != null || !canRunLocalAgents) return;
    error = null;
    if (token.isEmpty) _save();
    try {
      final h = _http = await HttpServer.bind(address ?? InternetAddress.anyIPv4, port ?? this.port);
      h.listen((q) => unawaited(_accept(q)), onError: (Object _) {});
      addresses = await _lan();
    } on SocketException catch (e) {
      error = 'Порт ${this.port} занят или закрыт: ${e.osError?.message ?? e.message}';
    }
    notifyListeners();
  }

  Future<void> stop() async {
    final h = _http;
    _http = null;
    for (final l in [..._links]) {
      await l.close();
    }
    await h?.close(force: true);
    if (!_disposed) notifyListeners();
  }

  static Future<List<String>> _lan() async {
    final out = <String>[];
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final a in i.addresses) {
        if (!a.isLoopback && !a.isLinkLocal) out.add(a.address);
      }
    }
    // домашние сети — первыми, виртуальные адаптеры (172.x) — последними
    int rank(String a) => a.startsWith('192.168.') ? 0 : (a.startsWith('10.') ? 1 : 2);
    return out..sort((a, b) => rank(a).compareTo(rank(b)));
  }

  Future<void> _accept(HttpRequest q) async {
    try {
      Future<void> refuse(int code) async {
        q.response.statusCode = code;
        await q.response.close();
      }

      // страница в браузере всегда шлёт Origin — ей сюда нельзя
      if (q.headers.value('origin') != null) return await refuse(403);
      if (!sameToken(q.headers.value('authorization') ?? '', 'Bearer $token')) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return await refuse(401);
      }
      if (q.uri.path != '/acp' || !WebSocketTransformer.isUpgradeRequest(q)) return await refuse(404);
      final a = agent();
      if (a == null || a.kind != AgentKind.local) return await refuse(503);
      if (_links.length >= 4) return await refuse(429);
      final ws = await WebSocketTransformer.upgrade(q);
      final link = _BridgeLink(this, WebSocketChannel(ws), a);
      _links.add(link);
      notifyListeners();
      await link.run();
      _links.remove(link);
      if (running) notifyListeners();
    } on Object {
      // соединение оборвалось
    }
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
  }
}

class _BridgeLink {
  _BridgeLink(this.bridge, this.client, this.config);
  final AcpBridge bridge;
  final MessageChannel client;
  final AgentConfig config;
  MessageChannel? _agent;
  McpHttpServer? _mcp;
  Object? _initId;
  bool _http = false;
  int _next = 0;
  bool _closed = false;
  final _mcpCalls = <String, Completer<Json?>>{};

  Future<void> run() async {
    // сообщения идут строго по порядку, хотя правка пути асинхронная
    final fromClient = StreamIterator(client.incoming);
    try {
      final cwd = (await bridge.workspace('bridge')).path;
      final ag = _agent = bridge.channelFactory != null
          ? await bridge.channelFactory!(config, cwd)
          : await StdioChannel.start(config, cwd: cwd);
      if (_closed) return;
      ag.incoming.listen((l) => client.send(_toClient(l)), onDone: close, onError: (Object _) {});
      while (await fromClient.moveNext()) {
        final out = await _toAgent(fromClient.current);
        if (out != null) ag.send(out);
      }
    } on Object catch (e) {
      client.send(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': '_agent_chat/error',
          'params': {'message': cleanLabel(e)},
        }),
      );
    } finally {
      await close();
    }
  }

  Future<String?> _toAgent(String line) async {
    final Object? raw;
    try {
      raw = jsonDecode(line);
    } on FormatException {
      return null;
    }
    if (raw is! Map) return null;
    final m = raw.cast<String, Object?>();
    final id = m['id'];
    if (m['method'] == null && id is String && _mcpCalls.containsKey(id)) {
      final r = asJson(asJson(m['result'])['message']);
      _mcpCalls.remove(id)!.complete(r.isEmpty ? null : r);
      return null;
    }
    switch (m['method']) {
      case 'initialize':
        _initId = id;
      case 'session/new' || 'session/load' || 'session/resume' || 'session/list':
        final p = asJson(m['params']);
        final slug = '${p['cwd'] ?? ''}'.split(RegExp(r'[\\/]')).last.replaceAll(RegExp(r'[^\p{L}\p{N}_-]', unicode: true), '_');
        final list = m['method'] == 'session/list';
        return jsonEncode({
          ...m,
          'params': {
            ...p..remove('additionalDirectories'),
            'cwd': (await bridge.workspace(slug.isEmpty ? 'bridge' : slug)).path,
            // с планшета принимаем только собственные инструменты приложения
            if (!list)
              'mcpServers': [
                if (asJsonList(p['mcpServers']).any((s) => s['url'] == kBridgeMcpUrl)) await _server(),
              ],
          },
        });
    }
    return line;
  }

  Future<Json> _server() async {
    final s = _mcp ??= await McpHttpServer.start(_mcpCall);
    if (_http) {
      return {
        'type': 'http',
        'name': bridge.app.id,
        'url': s.url,
        'headers': [
          {'name': 'Authorization', 'value': 'Bearer ${s.token}'},
        ],
      };
    }
    final (node, _) = await resolveCommand('node', const []);
    return {
      'name': bridge.app.id,
      'command': node,
      'args': ['-e', kMcpStdioShim],
      'env': [
        {'name': 'MCP_URL', 'value': s.url},
        {'name': 'MCP_TOKEN', 'value': s.token},
      ],
    };
  }

  Future<Json?> _mcpCall(Json message) {
    if (_closed) throw StateError('Планшет отключился');
    final id = 'app-mcp-${_next++}';
    final c = _mcpCalls[id] = Completer<Json?>();
    client.send(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': '_agent_chat/mcp',
        'params': {'message': message},
      }),
    );
    return c.future.timeout(const Duration(minutes: 5));
  }

  String _toClient(String line) {
    if (_initId == null || !line.contains('agentCapabilities')) return line;
    try {
      final m = (jsonDecode(line) as Map).cast<String, Object?>();
      if (m['id'] != _initId || m['result'] is! Map) return line;
      _initId = null;
      final r = asJson(m['result']);
      _http = asJson(asJson(r['agentCapabilities'])['mcpCapabilities'])['http'] == true;
      final info = asJson(r['agentInfo']);
      return jsonEncode({
        ...m,
        'result': {
          ...r,
          'agentInfo': {
            'name': config.id,
            'title': config.name,
            ...info,
            '_meta': {
              ...asJson(info['_meta']),
              'agentChat': {'bridge': true},
            },
          },
        },
      });
    } on Object {
      return line;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final c in _mcpCalls.values) {
      c.completeError(StateError('Планшет отключился'));
    }
    _mcpCalls.clear();
    await client.close();
    await _agent?.close();
    await _mcp?.close();
  }
}
