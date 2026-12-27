/// Описание агентов ACP: как их запускать и где они живут.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import '../connection.dart';

enum AgentKind {
  /// Процесс на этом компьютере, stdin/stdout.
  local,

  /// WebSocket: [AcpBridge] на ПК или другой сервер ACP.
  remote,

  /// Модель по ключу API: разговор ведёт само приложение, без ACP.
  api,
}

@immutable
class AgentConfig {
  const AgentConfig({
    required this.id,
    required this.name,
    this.kind = AgentKind.local,
    this.command = '',
    this.args = const [],
    this.env = const {},
    this.url = '',
    this.token = '',
    this.description = '',
    this.cwd = '',
    this.api,
  });

  final String id;
  final String name;
  final AgentKind kind;
  final String command;
  final List<String> args;
  final Map<String, String> env;

  /// Для [AgentKind.remote]: ws:// или wss://.
  final String url;
  final String token;
  final String description;

  /// Рабочая папка на сервере (для чужого сервера ACP по WebSocket).
  final String cwd;

  /// Для [AgentKind.api]: адрес, ключ и модель.
  final ChatConnection? api;

  AgentConfig.byKey(this.id, ChatConnection this.api)
    : name = api.model,
      kind = AgentKind.api,
      command = '',
      args = const [],
      env = const {},
      url = '',
      token = '',
      description = '',
      cwd = '';

  String get subtitle => switch (kind) {
    AgentKind.remote => url,
    AgentKind.api => 'По ключу · ${api!.providerId == 'custom' ? api!.baseUrl : api!.provider.name}',
    AgentKind.local => [command, ...args].join(' '),
  };

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'kind': kind.name,
    if (command.isNotEmpty) 'command': command,
    if (args.isNotEmpty) 'args': args,
    if (env.isNotEmpty) 'env': env,
    if (url.isNotEmpty) 'url': url,
    if (token.isNotEmpty) 'token': token,
    if (description.isNotEmpty) 'description': description,
    if (cwd.isNotEmpty) 'cwd': cwd,
    'api': ?api?.toJson(),
  };

  static AgentConfig? fromJson(Object? j) {
    if (j is! Map || j['id'] is! String) return null;
    if (j['kind'] == 'api') {
      final c = ChatConnection.fromJson(j['api']);
      return c == null ? null : AgentConfig.byKey(j['id'] as String, c);
    }
    return AgentConfig(
      id: j['id'] as String,
      name: '${j['name'] ?? j['id']}',
      kind: j['kind'] == 'remote' ? AgentKind.remote : AgentKind.local,
      command: '${j['command'] ?? ''}',
      args: [for (final a in (j['args'] as List? ?? const [])) '$a'],
      env: {for (final e in (j['env'] as Map? ?? const {}).entries) '${e.key}': '${e.value}'},
      url: '${j['url'] ?? ''}',
      token: '${j['token'] ?? ''}',
      description: '${j['description'] ?? ''}',
      cwd: '${j['cwd'] ?? ''}',
    );
  }

  /// Готовые варианты, доступные без сети; остальное — из реестра ACP.
  static const builtin = [
    AgentConfig(
      id: 'claude-acp',
      name: 'Claude Agent',
      command: 'npx',
      args: ['-y', '@agentclientprotocol/claude-agent-acp@latest'],
      description: 'Claude от Anthropic, вход тот же, что в Claude Code',
    ),
    AgentConfig(
      id: 'codex-acp',
      name: 'Codex',
      command: 'npx',
      args: ['-y', '@agentclientprotocol/codex-acp@latest'],
      description: 'Codex от OpenAI',
    ),
    AgentConfig(
      id: 'gemini',
      name: 'Gemini CLI',
      command: 'npx',
      args: ['-y', '@google/gemini-cli@latest', '--acp'],
      description: 'Gemini от Google',
    ),
  ];

  /// Ссылка подключения, которую показывает мост на ПК:
  /// `ws://192.168.1.5:8790/acp#ключ`.
  static (String, String)? parseLink(String s) {
    final u = Uri.tryParse(s.trim());
    if (u == null || !(u.isScheme('ws') || u.isScheme('wss')) || u.host.isEmpty) return null;
    return (u.removeFragment().toString(), Uri.decodeComponent(u.fragment));
  }
}

/// Агенты на этом устройстве запускаются только на компьютере.
bool get canRunLocalAgents => !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

/// Общий реестр агентов ACP: берём те, что ставятся через npx.
Future<List<AgentConfig>> fetchAgentRegistry() async {
  final http = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final req = await http.getUrl(Uri.parse('https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json'));
    final res = await req.close().timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) throw HttpException('ответ ${res.statusCode}');
    final j = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
    return parseRegistry(j);
  } finally {
    http.close(force: true);
  }
}

@visibleForTesting
List<AgentConfig> parseRegistry(Map<Object?, Object?> j) => [
  for (final a in (j['agents'] as List? ?? const []))
    if (a is Map && a['distribution'] is Map && (a['distribution'] as Map)['npx'] is Map)
      () {
        final n = (a['distribution'] as Map)['npx'] as Map;
        return AgentConfig(
          id: '${a['id']}',
          name: '${a['name'] ?? a['id']}',
          command: 'npx',
          args: ['-y', '${n['package']}', for (final x in (n['args'] as List? ?? const [])) '$x'],
          env: {for (final e in (n['env'] as Map? ?? const {}).entries) '${e.key}': '${e.value}'},
          description: '${a['description'] ?? ''}',
        );
      }(),
];

/// Разбор строки аргументов с кавычками (поле «Команда» в настройках).
List<String> splitArgs(String s) {
  final out = <String>[];
  final cur = StringBuffer();
  String? quote;
  var has = false;
  for (final ch in s.split('')) {
    if (quote != null) {
      if (ch == quote) {
        quote = null;
      } else {
        cur.write(ch);
      }
    } else if (ch == '"' || ch == "'") {
      quote = ch;
      has = true;
    } else if (ch.trim().isEmpty) {
      if (has || cur.isNotEmpty) out.add(cur.toString());
      cur.clear();
      has = false;
    } else {
      cur.write(ch);
    }
  }
  if (has || cur.isNotEmpty) out.add(cur.toString());
  return out;
}

String joinArgs(List<String> a) =>
    a.map((x) => x.isEmpty || x.contains(RegExp(r'\s')) ? '"$x"' : x).join(' ');

/// Программа и начало аргументов: `npx` разворачивается в `node npx-cli.js`,
/// чтобы аргументы не проходили через cmd.exe.
Future<(String, List<String>)> resolveCommand(String command, List<String> args, [Map<String, String> env = const {}]) async {
  if (!Platform.isWindows) return (command, args);
  final path = env['PATH'] ?? env['Path'] ?? Platform.environment['PATH'] ?? Platform.environment['Path'] ?? '';
  if (command == 'npx') {
    final node = await _which('node', path);
    if (node != null) {
      final cli = '${File(node).parent.path}\\node_modules\\npm\\bin\\npx-cli.js';
      if (await File(cli).exists()) return (node, [cli, ...args]);
    }
    final npx = await _which('npx', path);
    if (npx == null) throw const FileSystemException('Не найден Node.js (нужен npx): установите его с nodejs.org');
    return (npx, args);
  }
  return (await _which(command, path) ?? command, args);
}

/// Окружение запуска. Claude Code уже стоит на ПК — адаптер берёт его и не
/// скачивает свою копию (сотни мегабайт).
Future<Map<String, String>> launchEnv(AgentConfig a) async {
  if (!Platform.isWindows ||
      a.env.containsKey('CLAUDE_CODE_EXECUTABLE') ||
      Platform.environment.containsKey('CLAUDE_CODE_EXECUTABLE') ||
      !a.args.any((x) => x.contains('claude-agent-acp'))) {
    return a.env;
  }
  final path = a.env['PATH'] ?? a.env['Path'] ?? Platform.environment['PATH'] ?? Platform.environment['Path'] ?? '';
  final home = Platform.environment['USERPROFILE'] ?? '';
  final exe = await _which('claude.exe', '$path;$home\\.local\\bin');
  return exe == null ? a.env : {...a.env, 'CLAUDE_CODE_EXECUTABLE': exe, 'npm_config_omit': 'optional'};
}

Future<String?> _which(String name, String path) async {
  if (name.contains('\\') || name.contains('/')) return await File(name).exists() ? name : null;
  final exts = name.contains('.') ? [''] : ['.exe', '.cmd', '.bat'];
  for (final dir in path.split(';')) {
    if (dir.trim().isEmpty) continue;
    for (final e in exts) {
      final f = File('${dir.trim().replaceAll('"', '')}\\$name$e');
      if (await f.exists()) return f.path;
    }
  }
  return null;
}
