// Управление снаружи: файл с адресом, ключ, прокладка mcp/app_mcp.mjs.
import 'dart:convert';
import 'dart:io';

import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';
import 'package:flutter_test/flutter_test.dart';

class _Host implements ProjectHost {
  final log = <String>[];
  String? open;
  @override
  Map<String, Object?>? currentProject() => open == null ? null : {'name': open};
  @override
  Future<List<Map<String, Object?>>> listProjects() async => [{'name': 'Гитара', 'path': 'g.bsk'}];
  @override
  Future<void> openProject(String p) async => open = p;
  @override
  Future<void> newProject(String n) async => open = n;
  @override
  Future<void> closeProject() async => open == null ? throw StateError('Проект не открыт') : open = null;
  @override
  Future<void> saveProject() async => log.add('save');
}

void main() {
  test('файл, прокладка, выключение', () async {
    final home = Directory.systemTemp.createTempSync('agent_home');
    addTearDown(() => home.deleteSync(recursive: true));
    final host = _Host();
    final ctl = AppControl(
      store: MemoryAgentStore(),
      endpoint: McpEndpoint(app: const AcpAppInfo(id: 'demo', title: 'Демо'), tools: projectTools(host)),
      dir: Directory('${home.path}/.demo'),
    );
    Future<(int, String)> shim(String tool, [String args = '{}']) async {
      final r = await Process.run(
        'node',
        ['mcp/app_mcp.mjs', 'demo', 'call', tool, args],
        environment: {'AGENT_APP_CONTROL_DIR': '${home.path}/.demo'},
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      return (r.exitCode, '${r.stdout}${r.stderr}');
    }

    expect(ctl.enabled, isFalse, reason: 'без согласия человека выключено');
    var (code, out) = await shim('list_projects');
    expect((code, out.contains('не запущено')), (1, true));
    await ctl.start();
    // след упавшего окна не мешает
    File('${home.path}/.demo/control-1.json')
      ..writeAsStringSync('{"url":"http://127.0.0.1:59998/mcp","token":"x"}')
      ..setLastModifiedSync(DateTime.now().add(const Duration(minutes: 1)));
    (code, out) = await shim('open_project', '{"project":"Гитара"}');
    expect(code, 0, reason: out);
    expect(host.open, 'Гитара');
    expect((await shim('open_project')).$1, 1);
    (code, out) = await shim('close_project');
    expect(code, 0, reason: out);
    (code, out) = await shim('close_project');
    expect((code, out.contains('Проект не открыт')), (1, true));

    // как сервер MCP
    final p = await Process.start(
      'node',
      ['mcp/app_mcp.mjs', 'demo'],
      environment: {'AGENT_APP_CONTROL_DIR': '${home.path}/.demo'},
    );
    for (final (i, m) in ['initialize', 'tools/list', 'tools/call'].indexed) {
      p.stdin.add(utf8.encode('${jsonEncode({'jsonrpc': '2.0', 'id': i, 'method': m, 'params': {'name': 'app_status'}})}\n'));
    }
    await p.stdin.close();
    final lines = await p.stdout.transform(utf8.decoder).transform(const LineSplitter()).toList();
    expect(lines, hasLength(3));
    expect(lines[1], allOf(contains('app_status'), contains('new_project')));
    expect(lines[2], allOf(contains('Демо: запущено'), contains('new_project')));

    await ctl.stop();
    File('${home.path}/.demo/control-1.json').deleteSync();
    expect(Directory('${home.path}/.demo').listSync(), isEmpty);
    expect((await shim('list_projects')).$1, 1);
    ctl.dispose();
  });
}
