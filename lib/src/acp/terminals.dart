/// Команды, которые агент запускает через клиента (terminal/*).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'json_rpc.dart';
import 'transports.dart';

/// Вывод терминала без управляющих последовательностей.
String stripAnsi(String s) => s
    .replaceAll(RegExp(r'\x1B\][^\x07\x1B]*(\x07|\x1B\\)?'), '')
    .replaceAll(RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]'), '')
    .replaceAll(RegExp(r'\x1B.'), '')
    .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '');

class AgentTerminal extends ChangeNotifier {
  AgentTerminal(this.id, this.command, this._p, this.limit) {
    void take(Stream<List<int>> s) {
      _open++;
      s.transform(const Utf8Decoder(allowMalformed: true)).listen(_append, onDone: _streamDone, onError: (Object _) {});
    }

    take(_p.stdout);
    take(_p.stderr);
    unawaited(_p.stdin.close().catchError((Object _) {}));
  }

  final String id;
  final String command;
  final Process _p;
  final int limit;
  int _open = 0;
  String output = '';
  bool truncated = false;
  int? exitCode;
  final _exit = Completer<int>();
  Future<int> get done => _exit.future;
  bool get running => exitCode == null;

  void _append(String s) {
    output += s;
    // длина в байтах UTF-8; режем с начала по границе символа
    if (output.length * 3 > limit) {
      final b = utf8.encode(output);
      if (b.length > limit) {
        var from = b.length - limit;
        while (from < b.length && (b[from] & 0xC0) == 0x80) {
          from++;
        }
        output = utf8.decode(b.sublist(from));
        truncated = true;
      }
    }
    notifyListeners();
  }

  Future<void> _streamDone() async {
    if (--_open > 0) return;
    exitCode = await _p.exitCode;
    if (!_exit.isCompleted) _exit.complete(exitCode);
    notifyListeners();
  }

  Map<String, Object?> get status => {'exitCode': exitCode, 'signal': null};

  Future<void> kill() async {
    if (running) await killTree(_p);
  }
}

class AgentTerminals {
  final _all = <String, AgentTerminal>{};
  final _released = <String>{};
  int _next = 1;

  /// Для показа: освобождённый терминал продолжает отображаться.
  AgentTerminal? view(String id) => _all[id];

  AgentTerminal _get(Object? id) {
    final t = _all['$id'];
    if (t == null || _released.contains('$id')) throw RpcError(RpcError.notFound, 'Нет терминала $id');
    return t;
  }

  Future<AgentTerminal> create({
    required String command,
    required List<String> args,
    required Map<String, String> env,
    required String cwd,
    int? limit,
  }) async {
    Process p;
    try {
      // без списка аргументов command — строка для оболочки
      p = args.isEmpty && command.contains(' ')
          ? Platform.isWindows
                ? await Process.start('powershell', ['-NoProfile', '-Command', command], workingDirectory: cwd, environment: env)
                : await Process.start('/bin/sh', ['-c', command], workingDirectory: cwd, environment: env)
          : await Process.start(command, args, workingDirectory: cwd, environment: env);
    } on ProcessException catch (e) {
      throw RpcError(RpcError.internal, 'Команда не запустилась: ${e.message}');
    }
    final id = 'term_${_next++}';
    return _all[id] = AgentTerminal(id, [command, ...args].join(' '), p, (limit ?? 1 << 20).clamp(1024, 8 << 20));
  }

  Map<String, Object?> output(Object? id) {
    final t = _get(id);
    return {'output': t.output, 'truncated': t.truncated, if (!t.running) 'exitStatus': t.status};
  }

  Future<Map<String, Object?>> wait(Object? id, RpcCall call) async {
    final t = _get(id);
    await Future.any([t.done, call.cancelled]);
    if (t.running) throw const RpcError(RpcError.cancelled, 'Request cancelled');
    return t.status;
  }

  Future<void> kill(Object? id) => _get(id).kill();

  Future<void> release(Object? id) async {
    final t = _get(id);
    _released.add(t.id);
    await t.kill();
  }

  Future<void> closeAll() async {
    for (final t in _all.values) {
      await t.kill();
    }
  }
}
