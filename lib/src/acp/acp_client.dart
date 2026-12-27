/// Клиентская сторона Agent Client Protocol v1 (agentclientprotocol.com):
/// методы агента, согласование возможностей и методы, которые агент
/// вызывает у нас. Состояние переписки — в [AgentSystem].
library;

import 'dart:async';

import '../api.dart' show Json;
import 'json_rpc.dart';

Json asJson(Object? v) => v is Map ? v.cast<String, Object?>() : <String, Object?>{};
List<Json> asJsonList(Object? v) => [
  for (final x in (v is List ? v : const []))
    if (x is Map) x.cast<String, Object?>(),
];

/// Как приложение представляется агенту.
class AcpAppInfo {
  const AcpAppInfo({required this.id, required this.title, this.version = '1.0.0'});

  /// Короткое имя: латиница, цифры, `_` и `-`. Под ним агент видит инструменты.
  final String id;
  final String title;
  final String version;
}

/// Методы клиента, которые вызывает агент.
abstract class AcpClientDelegate {
  void onSessionUpdate(String sessionId, Json update);
  Future<Json> requestPermission(Json params, RpcCall call);
  Future<Json> readTextFile(Json params);
  Future<Json> writeTextFile(Json params);
  Future<Json> terminalCreate(Json params, RpcCall call);
  Future<Json> terminalOutput(Json params);
  Future<Json> terminalWaitForExit(Json params, RpcCall call);
  Future<Json> terminalKill(Json params);
  Future<Json> terminalRelease(Json params);
  Future<Json> createElicitation(Json params, RpcCall call);
  void onElicitationComplete(String elicitationId);
  void onAuthStatus(Json status);

  /// Мост на ПК не смог запустить агента.
  void onBridgeError(String message);
  Future<Json> mcpMessage(Json params);
  void onClosed();
}

class AcpAuthMethod {
  AcpAuthMethod(Json j)
    : id = '${j['id']}',
      name = '${j['name'] ?? j['id']}',
      description = j['description'] as String? ?? '',
      type = j['type'] as String? ?? 'agent',
      args = [for (final a in (j['args'] as List? ?? const [])) '$a'],
      env = {for (final e in (j['env'] as Map? ?? const {}).entries) '${e.key}': '${e.value}'};
  final String id, name, description, type;
  final List<String> args;
  final Map<String, String> env;
  bool get terminal => type == 'terminal';
}

class AcpClient {
  AcpClient(MessageChannel channel, this.delegate) {
    peer = RpcPeer(channel, onRequest: _request, onNotification: _notification, onClosed: delegate.onClosed);
  }

  static const protocolVersion = 1;

  final AcpClientDelegate delegate;
  late final RpcPeer peer;

  Json capabilities = const {};
  Json agentInfo = const {};
  List<AcpAuthMethod> authMethods = const [];

  Json get _session => asJson(capabilities['sessionCapabilities']);
  bool _has(Json j, String k) => j[k] != null && j[k] != false;

  bool get canLoad => capabilities['loadSession'] == true;
  bool get canResume => _has(_session, 'resume');
  bool get canList => _has(_session, 'list');
  bool get canClose => _has(_session, 'close');
  bool get canDelete => _has(_session, 'delete');
  bool get canSetTitle => _has(_session, 'title');
  bool get canSystemPrompt => _has(_session, 'systemPrompt');
  bool get canLogout => _has(asJson(capabilities['auth']), 'logout');
  bool get canAuthStatus => _has(asJson(capabilities['auth']), 'status');
  bool get promptImages => asJson(capabilities['promptCapabilities'])['image'] == true;
  bool get promptEmbedded => asJson(capabilities['promptCapabilities'])['embeddedContext'] == true;
  bool get mcpHttp => asJson(capabilities['mcpCapabilities'])['http'] == true;
  String get title => '${agentInfo['title'] ?? agentInfo['name'] ?? 'Агент'}';

  Future<void> initialize({required bool localFiles, required bool terminalAuth, required AcpAppInfo app}) async {
    final r = asJson(
      await peer.request('initialize', {
        'protocolVersion': protocolVersion,
        'clientCapabilities': {
          'auth': {'terminal': terminalAuth},
          // файлы и команды — только если агент на этом же компьютере
          'fs': {'readTextFile': localFiles, 'writeTextFile': localFiles},
          'terminal': localFiles,
          'elicitation': {'form': <String, Object?>{}, 'url': <String, Object?>{}},
          'plan': <String, Object?>{},
          'session': {
            'configOptions': {'boolean': <String, Object?>{}},
            'compaction': <String, Object?>{},
            'notices': <String, Object?>{},
          },
        },
        'clientInfo': {'name': app.id, 'title': app.title, 'version': app.version},
      }),
    );
    final v = (r['protocolVersion'] as num?)?.toInt() ?? 0;
    if (v != protocolVersion) {
      throw RpcError(RpcError.internal, 'Агент говорит на версии протокола $v, а приложение — на $protocolVersion');
    }
    capabilities = asJson(r['agentCapabilities']);
    agentInfo = asJson(r['agentInfo']);
    authMethods = [for (final m in asJsonList(r['authMethods'])) AcpAuthMethod(m)];
  }

  Future<void> authenticate(String methodId) => peer.request('authenticate', {'methodId': methodId});
  Future<void> logout() => peer.request('logout', {});
  Future<Json> authStatus() async => asJson(await peer.request('auth/status', {}));

  Json _setup(String cwd, List<Json> mcp, String? systemPrompt) => {
    'cwd': cwd,
    'mcpServers': mcp,
    if (systemPrompt != null && canSystemPrompt)
      'systemPrompt': {
        'mode': 'append',
        'content': [
          {'type': 'text', 'text': systemPrompt},
        ],
      },
  };

  Future<Json> newSession(String cwd, List<Json> mcp, {String? systemPrompt}) async =>
      asJson(await peer.request('session/new', _setup(cwd, mcp, systemPrompt)));
  Future<Json> loadSession(String id, String cwd, List<Json> mcp, {String? systemPrompt}) async =>
      asJson(await peer.request('session/load', {'sessionId': id, ..._setup(cwd, mcp, systemPrompt)}));
  Future<Json> resumeSession(String id, String cwd, List<Json> mcp, {String? systemPrompt}) async =>
      asJson(await peer.request('session/resume', {'sessionId': id, ..._setup(cwd, mcp, systemPrompt)}));

  /// Все страницы списка сеансов рабочей папки (не больше 20 страниц).
  Future<List<Json>> listSessions(String cwd) async {
    final out = <Json>[];
    String? cursor;
    for (var i = 0; i < 20; i++) {
      final r = asJson(await peer.request('session/list', {'cwd': cwd, 'cursor': ?cursor}));
      out.addAll(asJsonList(r['sessions']));
      cursor = r['nextCursor'] as String?;
      if (cursor == null) break;
    }
    return out;
  }

  Future<void> deleteSession(String id) async {
    try {
      await peer.request('session/delete', {'sessionId': id});
    } on RpcError catch (e) {
      if (e.code != RpcError.notFound) rethrow; // уже удалён
    }
  }

  Future<void> closeSession(String id) => peer.request('session/close', {'sessionId': id});
  Future<String> setTitle(String id, String title) async =>
      '${asJson(await peer.request('session/set_title', {'sessionId': id, 'title': title}))['title'] ?? title}';

  Future<String> prompt(String id, List<Json> blocks) async =>
      '${asJson(await peer.request('session/prompt', {'sessionId': id, 'prompt': blocks}))['stopReason'] ?? 'end_turn'}';
  void cancel(String id) => peer.notify('session/cancel', {'sessionId': id});

  Future<void> setMode(String id, String mode) =>
      peer.request('session/set_mode', {'sessionId': id, 'modeId': mode});
  Future<List<Json>> setConfigOption(String id, String configId, Object value) async => asJsonList(
    asJson(
      await peer.request('session/set_config_option', {
        'sessionId': id,
        'configId': configId,
        if (value is bool) 'type': 'boolean',
        'value': value,
      }),
    )['configOptions'],
  );

  void _notification(String method, Json p) {
    switch (method) {
      case 'session/update':
        delegate.onSessionUpdate('${p['sessionId']}', asJson(p['update']));
      case 'elicitation/complete':
        delegate.onElicitationComplete('${p['elicitationId']}');
      case 'auth/status_update':
        delegate.onAuthStatus(p);
      case '_agent_chat/error':
        delegate.onBridgeError('${p['message']}');
    }
  }

  Future<Object?> _request(String method, Json p, RpcCall call) => switch (method) {
    'session/request_permission' => delegate.requestPermission(p, call),
    'fs/read_text_file' => delegate.readTextFile(p),
    'fs/write_text_file' => delegate.writeTextFile(p),
    'terminal/create' => delegate.terminalCreate(p, call),
    'terminal/output' => delegate.terminalOutput(p),
    'terminal/wait_for_exit' => delegate.terminalWaitForExit(p, call),
    'terminal/kill' => delegate.terminalKill(p),
    'terminal/release' => delegate.terminalRelease(p),
    'elicitation/create' => delegate.createElicitation(p, call),
    '_agent_chat/mcp' => delegate.mcpMessage(p),
    _ => throw RpcError(RpcError.methodNotFound, 'Метод $method не поддерживается'),
  };

  Future<void> close() => peer.close();
}
