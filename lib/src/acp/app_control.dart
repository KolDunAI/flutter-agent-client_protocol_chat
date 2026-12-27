/// Управление приложением снаружи: Claude Code (или другой клиент MCP) на этом
/// же ПК вызывает инструменты открытого окна.
///
/// Приложение слушает 127.0.0.1 со случайным портом и ключом и кладёт их в
/// `~/.<id приложения>/control-<pid>.json` (окон может быть несколько);
/// прокладка `mcp/app_mcp.mjs` читает файл.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../message.dart';
import 'acp_client.dart' show AcpAppInfo;
import 'mcp_server.dart';
import 'store.dart';

/// Приложение с проектами: реализуйте и добавьте [projectTools], чтобы
/// снаружи можно было выбирать, с каким проектом работать.
abstract class ProjectHost {
  Future<List<Map<String, Object?>>> listProjects();
  Map<String, Object?>? currentProject();
  Future<void> openProject(String nameOrPath);
  Future<void> newProject(String name);
  Future<void> closeProject();
  Future<void> saveProject();
}

List<AgentTool> projectTools(ProjectHost h) {
  ToolOutput json(Object? v) => ToolOutput(const JsonEncoder.withIndent(' ').convert(v));
  Map<String, Object?> one(String name, String description) => {
    'type': 'object',
    'properties': {
      name: {'type': 'string', 'description': description},
    },
    'required': [name],
  };
  return [
    AgentTool(
      name: 'list_projects',
      description: 'Проекты приложения и открытый сейчас проект.',
      readOnly: true,
      run: (_) async => json({'open': h.currentProject(), 'projects': await h.listProjects()}),
    ),
    AgentTool(
      name: 'open_project',
      description: 'Открыть проект. Открытый до этого сохраняется и закрывается.',
      parameters: one('project', 'имя или путь из list_projects'),
      run: (a) async {
        await h.openProject('${a['project']}');
        return json({'open': h.currentProject()});
      },
    ),
    AgentTool(
      name: 'new_project',
      description: 'Создать пустой проект и открыть его. Открытый до этого сохраняется и закрывается.',
      parameters: one('name', 'имя проекта'),
      run: (a) async {
        await h.newProject('${a['name']}');
        return json({'open': h.currentProject()});
      },
    ),
    AgentTool(
      name: 'save_project',
      description: 'Сохранить открытый проект.',
      run: (_) async {
        await h.saveProject();
        return json({'saved': h.currentProject()});
      },
    ),
    AgentTool(
      name: 'close_project',
      description: 'Сохранить и закрыть открытый проект.',
      run: (_) async {
        await h.closeProject();
        return const ToolOutput('Проект сохранён и закрыт');
      },
    ),
  ];
}

class AppControl extends ChangeNotifier {
  AppControl({required this.store, required this.endpoint, this.enabledByDefault = false, Directory? dir})
    : dir = dir ?? _defaultDir(endpoint.app);

  static Directory _defaultDir(AcpAppInfo app) {
    final e = Platform.environment;
    return Directory(e['AGENT_APP_CONTROL_DIR'] ?? '${e['USERPROFILE'] ?? e['HOME'] ?? '.'}/.${app.id}');
  }

  static bool get supported => !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  final AgentStore store;

  /// Значение [enabled], пока человек его не менял.
  final bool enabledByDefault;
  final McpEndpoint endpoint;
  final Directory dir;
  McpHttpServer? _http;
  String? error;
  Future<void> _work = Future.value();

  bool get enabled => (store.read('acp.control') ?? enabledByDefault) == true;
  bool get running => _http != null;
  File get _file => File('${dir.path}/control-$pid.json');

  set enabled(bool v) {
    store.write('acp.control', v);
    unawaited(v ? start() : stop());
  }

  Future<void> start() => _work = _work.then((_) async {
    if (_http != null) return;
    try {
      final h = _http = await McpHttpServer.start(endpoint.handle);
      await dir.create(recursive: true);
      await _file.writeAsString(jsonEncode({'title': endpoint.app.title, 'url': h.url, 'token': h.token, 'pid': pid}), flush: true);
      error = null;
    } on Object catch (e) {
      await _http?.close();
      _http = null;
      error = '$e';
    }
    if (!_disposed) notifyListeners();
  });

  Future<void> stop() => _work = _work.then((_) async {
    final h = _http;
    _http = null;
    await h?.close();
    try {
      if (h != null) await _file.delete();
    } on Object {
      // файла нет
    }
    if (!_disposed) notifyListeners();
  });

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
  }
}
