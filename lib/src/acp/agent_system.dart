/// Вся система агента в приложении: список агентов, разговор по ACP или по
/// ключу API, инструменты, разрешения.
/// Держите его выше дерева виджетов, чтобы разговор переживал перестройку.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../api.dart' show HttpFactory, Json;
import '../connection.dart';
import '../controller.dart';
import '../message.dart';
import 'acp_client.dart';
import 'agent_bridge.dart' show kBridgeMcpUrl;
import 'agent_config.dart';
import 'agent_items.dart';
import 'api_chat.dart';
import 'chat_history.dart';
import 'json_rpc.dart';
import 'mcp_server.dart';
import 'store.dart';
import 'terminals.dart';
import 'transports.dart';

/// Метка блока с состоянием приложения: в истории его не показываем.
const kContextUri = 'agent-chat://app/context';
const kContextMark = '[Состояние приложения]';

/// Запись прошлого разговора для агента, который его не помнит: тоже скрыта.
const kTranscriptUri = 'agent-chat://app/transcript';
const kTranscriptMark = '[Запись прошлого разговора]';

enum AgentState { off, connecting, ready, needAuth, failed }

/// Имя папки для проекта: читаемая часть и отпечаток полного [key].
String agentFolderName(String key) {
  var h = 0x811c9dc5; // FNV-1a: устойчив между запусками, в отличие от hashCode
  for (final b in utf8.encode(key)) {
    h = ((h ^ b) * 0x01000193) & 0xFFFFFFFF;
  }
  var safe = key.split(RegExp(r'[\\/]')).last.replaceAll(RegExp(r'[^\p{L}\p{N}_-]+', unicode: true), '_');
  if (safe.length > 40) safe = safe.substring(0, 40);
  return '$safe-${h.toRadixString(16).padLeft(8, '0')}';
}

/// Готовое значение для `workspace`: папка на каждый проект внутри [base].
Future<Directory> Function(String key) workspacesIn(Directory base) =>
    (key) => Directory('${base.path}${Platform.pathSeparator}${agentFolderName(key)}').create(recursive: true);

class AgentSessionInfo {
  const AgentSessionInfo(this.id, this.title, this.updated);
  final String id;
  final String title;
  final DateTime? updated;
}

/// Разговор из истории: заголовок и сообщения.
typedef SavedAgentChat = (SavedChat, List<Object?>);

class AgentSystem extends ChangeNotifier implements AcpClientDelegate {
  AgentSystem({
    required this.app,
    required this.workspace,
    AgentStore? store,
    List<AgentTool> tools = const [],
    this.systemPrompt,
    String instructions = '',
    String Function(Object error) errorText = _plain,
    this.contextProvider,
    this.approveToolsByDefault = false,
    this.channelFactory,
    this.chatHttp,
    String projectKey = '',
    this.projectTitle = '',
    this.projectTitles,
    AgentChatHistory? history,
  }) : store = store ?? MemoryAgentStore(),
       history = history ?? _historyFor(store),
       _errorText = errorText,
       _project = projectKey {
    endpoint = McpEndpoint(app: app, tools: tools, instructions: instructions, errorText: errorText);
  }

  static String _plain(Object e) => '$e';
  static AgentChatHistory _historyFor(AgentStore? s) => s is FileAgentStore
      ? AgentChatHistory(() => Directory('${s.file.parent.path}${Platform.pathSeparator}chats'))
      : AgentChatHistory.memory();

  final AcpAppInfo app;

  /// Список агентов, выбор, номера разговоров.
  final AgentStore store;

  /// Разговоры всех проектов. По умолчанию — папка `chats` рядом с файлом
  /// [FileAgentStore]; с другим хранилищем передайте свою.
  final AgentChatHistory history;

  /// Нынешние названия проектов по ключам, чтобы история не показывала старые.
  final Map<String, String> Function()? projectTitles;

  /// Рабочая папка агента для проекта. В ней он читает и пишет без вопросов,
  /// поэтому не отдавайте сюда папку с чужими файлами.
  final Future<Directory> Function(String projectKey) workspace;

  /// Уходит агентам, которые умеют принимать системную подсказку.
  final String? systemPrompt;

  /// Справка о состоянии приложения: прикладывается к каждому сообщению
  /// человека, но в разговоре не показывается.
  final String? Function()? contextProvider;

  /// Подмена канала в тестах.
  final Future<MessageChannel> Function(AgentConfig a, String cwd)? channelFactory;
  final HttpFactory? chatHttp;
  final String Function(Object error) _errorText;

  /// Значение [autoApproveTools], пока человек его не менял. Включайте, если
  /// правки инструментов в вашем приложении можно отменить.
  final bool approveToolsByDefault;

  /// Инструменты приложения в виде MCP-сервера.
  late final McpEndpoint endpoint;

  /// Папка текущего проекта.
  Future<Directory> directory() => workspace(_project);

  // ---- агенты --------------------------------------------------------------

  List<AgentConfig> get custom => [
    for (final j in (store.read('acp.agents') as List? ?? const [])) ?AgentConfig.fromJson(j),
  ];

  List<AgentConfig> get agents {
    final own = custom;
    final ids = {for (final a in own) a.id};
    return [
      if (canRunLocalAgents)
        for (final a in AgentConfig.builtin)
          if (!ids.contains(a.id)) a,
      for (final a in own)
        if (a.kind != AgentKind.local || canRunLocalAgents) a,
    ];
  }

  AgentConfig? get selected {
    final id = store.read('acp.selected');
    final all = agents;
    return all.where((a) => a.id == id).firstOrNull ?? all.firstOrNull;
  }

  /// Кого мост отдаёт планшету: агенту по ключу мост не нужен.
  AgentConfig? get bridgeAgent {
    final s = selected;
    return s?.kind == AgentKind.api ? agents.where((a) => a.kind == AgentKind.local).firstOrNull : s;
  }

  // ---- агент по ключу API --------------------------------------------------

  ApiChatLog? _log;
  AgentChatController? get _chat => _log?.chat;
  bool _syncing = false;

  /// Разговор с выбранным агентом по ключу; null — выбран агент ACP.
  AgentChatController? get chat {
    final api = selected?.api;
    if (api == null) return null;
    return (_log ??= _newChat(api)).chat;
  }

  /// Разговор уходит в историю, следующий начнётся с [_want] или последнего.
  void _dropChat() {
    _chat?.stop(); // не dispose: панель ещё может его показывать
    _log = null;
  }

  ApiChatLog _newChat(ChatConnection api) {
    final key = _project;
    final want = _want;
    _want = null;
    final log = makeApiChat(
      connection: api,
      endpoint: endpoint,
      systemPrompt: systemPrompt ?? '',
      context: contextProvider,
      autoApprove: autoApproveTools,
      history: history,
      newHead: () => SavedChat(
        id: SavedChat.newId(),
        project: key,
        projectTitle: key == _project ? projectTitle : '',
        agentId: selected?.kind == AgentKind.api ? selected!.id : '',
        api: true,
      ),
      onHead: (log, c) {
        if (!identical(log, _log)) return;
        _point(c?.id ?? '', api: true);
        _touch();
      },
      start: _apiStart(want),
      http: chatHttp,
      onConnection: (c) {
        final a = selected;
        if (!_syncing && a?.kind == AgentKind.api) saveAgent(AgentConfig.byKey(a!.id, c));
      },
    );
    final c = log.chat;
    c.addListener(() {
      // «Больше не спрашивать» в разговоре
      if (identical(c, _chat) && c.autoApprove && !autoApproveTools) autoApproveTools = true;
    });
    return log;
  }

  Future<ApiChatStart?> _apiStart(SavedAgentChat? want) async {
    final folder = directory(); // папка этого проекта, даже если его закроют
    unawaited(folder.then((_) {}, onError: (Object _) {}));
    final key = _project;
    final last = _pointer(api: true);
    want ??= last == null || last.isEmpty ? null : await history.load(last);
    if (want == null) {
      final old = last == null ? await takeOldApiChat(await folder) : null;
      return old == null ? null : (head: null, messages: old, note: null, old: true);
    }
    final (c, body) = want;
    final own = c.project == key;
    return (
      head: own && c.api ? c : null,
      messages: [
        ...messagesOfSaved(c, body, titleOf),
        if (!own) ChatMessage(ChatRole.notice, text: _movedText(c)).toJson(),
      ],
      note: own ? null : movedNote(c),
      old: false,
    );
  }

  /// Настройки изменились — разговор продолжается с новым подключением.
  void _syncChat() {
    final c = _chat, api = selected?.api;
    if (c == null) return;
    if (api == null) return c.stop();
    if (jsonEncode(api.toJson()) == jsonEncode(c.connection.toJson())) return;
    _syncing = true;
    c.connection = api;
    _syncing = false;
  }

  /// Человек уже выбирал агента (иначе [selected] — просто первый в списке).
  bool get hasChosen => store.read('acp.selected') != null;

  Future<void> select(AgentConfig a) async {
    final same = selected?.id == a.id;
    store.write('acp.selected', a.id);
    notifyListeners();
    if (same) return;
    _syncChat();
    await disconnect();
  }

  void saveAgent(AgentConfig a) {
    store.write('acp.agents', [
      for (final x in custom)
        if (x.id != a.id) x.toJson(),
      a.toJson(),
    ]);
    _syncChat();
    if (_active?.id == a.id) unawaited(disconnect());
    notifyListeners();
  }

  void removeAgent(String id) {
    store.write('acp.agents', [
      for (final x in custom)
        if (x.id != id) x.toJson(),
    ]);
    _syncChat();
    if (_active?.id == id) unawaited(disconnect());
    notifyListeners();
  }

  /// Не спрашивать про инструменты самого приложения.
  bool get autoApproveTools => (store.read('acp.autoTools') ?? approveToolsByDefault) == true;
  set autoApproveTools(bool v) {
    store.write('acp.autoTools', v);
    _chat?.autoApprove = v;
    notifyListeners();
  }

  // ---- проект --------------------------------------------------------------

  String _project;

  /// У каждого проекта свои рабочая папка и последний разговор.
  String get projectKey => _project;

  /// Название открытого проекта: под ним разговоры видны в истории.
  String projectTitle;

  /// [key] должен быть одинаковым при каждом открытии проекта: по нему
  /// находятся его разговоры и папка.
  Future<void> openProject(String key, {String title = ''}) async {
    if (key == _project) {
      if (title.isNotEmpty) projectTitle = title;
      return;
    }
    _dropChat();
    _want = null;
    await disconnect();
    _project = key;
    projectTitle = title;
    notifyListeners();
  }

  // ---- состояние -----------------------------------------------------------

  AgentState state = AgentState.off;
  String? error;
  AcpClient? _client;
  AcpClient? get client => _client;
  AgentConfig? _active;
  bool _bridge = false;
  McpHttpServer? _mcp;
  AgentTerminals terminals = AgentTerminals();
  int _generation = 0;
  String _cwd = '';

  String? sessionId;
  String sessionTitle = '';
  final items = <AgentItem>[];
  final asks = <AgentAsk>[];
  List<Json> modes = const [];
  String? modeId;
  List<Json> options = const [];
  List<Json> commands = const [];
  int? usedTokens, contextSize;
  String? cost;
  bool running = false;
  bool _stopping = false;
  bool _loading = false;
  final _tool = <String, ToolItem>{};

  bool get busy => state == AgentState.connecting || _loading;
  bool get stopping => _stopping;

  Timer? _tick;

  /// Поток обновлений собирается в один кадр.
  void _touch() => _tick ??= Timer(const Duration(milliseconds: 33), () {
    _tick = null;
    if (!_disposed) notifyListeners();
  });
  bool _disposed = false;

  void _clear() {
    _head = null;
    _handoff = null;
    _dirty = false;
    items.clear();
    _tool.clear();
    modes = const [];
    modeId = null;
    options = const [];
    commands = const [];
    usedTokens = contextSize = null;
    cost = null;
    sessionTitle = '';
  }

  // ---- запись разговора ----------------------------------------------------

  /// Открытый разговор с агентом ACP; null — в нём ещё ничего не сказано.
  SavedChat? _head;

  /// Какой разговор открыть при подключении вместо последнего.
  SavedAgentChat? _want;

  /// Запись, которую надо передать агенту с ближайшим сообщением.
  String? _handoff;
  bool _dirty = false;
  Timer? _saveTimer;

  /// Номер открытого разговора в истории.
  String? get currentChatId => (selected?.kind == AgentKind.api ? _log?.head : _head)?.id;

  /// Название открытого разговора; пусто — он новый.
  String get currentChatTitle {
    if (selected?.kind == AgentKind.api) return _log?.head?.title ?? '';
    return _head?.named ?? false ? _head!.title : (sessionTitle.isNotEmpty ? sessionTitle : _head?.title ?? '');
  }

  String _pointerKey(bool api) => '${api ? 'api' : (_active ?? selected)?.id}|$_project';

  /// Последний разговор проекта: null — не записан, пусто — человек начал новый.
  String? _pointer({bool api = false}) => (store.read('acp.chats') as Map?)?[_pointerKey(api)] as String?;
  void _point(String id, {bool api = false}) {
    if (_pointer(api: api) == id) return;
    store.write('acp.chats', {
      ...?(store.read('acp.chats') as Map?)?.cast<String, Object?>(),
      _pointerKey(api): id,
    });
  }

  /// Разговор изменился: запись не чаще раза в две секунды.
  void _changed() {
    _dirty = true;
    _saveTimer ??= Timer(const Duration(seconds: 2), _saveChat);
  }

  void _saveChat() {
    _saveTimer?.cancel();
    _saveTimer = null;
    if (!_dirty) return;
    _dirty = false;
    final said = items.whereType<MessageItem>().where((m) => m.role == AgentRole.user).firstOrNull;
    final a = _active;
    if (said == null || a == null) return;
    final h = _head ??= SavedChat(id: SavedChat.newId(), project: _project);
    h
      ..agentId = a.id
      ..agentName = a.name
      ..projectTitle = projectTitle;
    // пока запись не дошла до агента, его сеанс разговора не помнит
    if (_handoff == null) h.sessionId = sessionId;
    if (!h.named && sessionTitle.isNotEmpty) h.title = sessionTitle;
    if (h.title.isEmpty) h.title = chatTitle(said.text);
    unawaited(history.save(h, [for (final i in items) agentItemToJson(i, terminal: (id) => terminals.view(id)?.output)]));
    _point(h.id);
  }

  static String _movedText(SavedChat c) =>
      'Продолжение разговора из проекта «${c.projectTitle.isEmpty ? 'без названия' : c.projectTitle}». Сам он там не изменится.';

  /// Разговор, который надо открыть; null — новый.
  Future<SavedAgentChat?> _wanted() async {
    if (_want != null) return _want;
    final last = _pointer();
    if (last != null) return last.isEmpty ? null : await history.load(last);
    // из версий без истории: известен только номер сеанса
    final id = (store.read('acp.sessions') as Map?)?['${_active?.id}|$_project'];
    return id is String ? (_agentOnly(id), const <Object?>[]) : null;
  }

  SavedChat _agentOnly(String session, {String title = '', DateTime? updated}) => SavedChat(
    id: SavedChat.newId(),
    project: _project,
    projectTitle: projectTitle,
    agentId: _active?.id ?? '',
    agentName: _active?.name ?? '',
    sessionId: session,
    title: title,
    stored: false,
    updated: updated,
  );

  // ---- подключение ---------------------------------------------------------

  Future<void>? _connecting;

  /// Подключиться и открыть прошлый разговор этого проекта (или новый).
  Future<void> connect() {
    if (state == AgentState.ready) return Future.value();
    return _connecting ??= _connect().whenComplete(() => _connecting = null);
  }

  Future<void> _connect() async {
    final a = selected;
    if (a == null || a.kind == AgentKind.api) return;
    await disconnect();
    final gen = ++_generation;
    state = AgentState.connecting;
    error = _bridgeError = null;
    _active = a;
    notifyListeners();
    MessageChannel? ch;
    try {
      _cwd = a.kind == AgentKind.local ? (await workspace(_project)).path : a.cwd;
      ch = channelFactory != null
          ? await channelFactory!(a, _cwd)
          : a.kind == AgentKind.local
          ? await StdioChannel.start(a, cwd: _cwd)
          : await WebSocketChannel.connect(a.url, a.token);
      if (gen != _generation) {
        await ch.close();
        return;
      }
      final c = _client = AcpClient(ch, this);
      final local = a.kind == AgentKind.local;
      await c
          .initialize(localFiles: local, terminalAuth: local && Platform.isWindows, app: app)
          .timeout(Duration(minutes: local ? 40 : 3)); // первый запуск npx скачивает агента
      if (gen != _generation) return;
      _bridge = !local && asJson(asJson(c.agentInfo['_meta'])['agentChat'])['bridge'] == true;
      if (!local && _cwd.isEmpty) _cwd = _bridge ? '/app/${agentFolderName(_project)}' : '/';
      if (c.canAuthStatus) {
        // не ждём: проверка входа может идти долго
        unawaited(c.authStatus().then(onAuthStatus, onError: (Object _) {}));
      }
      await _openWanted();
    } on Object catch (e) {
      if (gen != _generation) return;
      if (e is RpcError && e.code == RpcError.authRequired) {
        state = AgentState.needAuth;
      } else {
        state = AgentState.failed;
        error = switch (e) {
          _ when _bridgeError != null => _bridgeError,
          RpcError() => e.text,
          TimeoutException() => 'Агент не ответил вовремя',
          ProcessException() => 'Не удалось запустить ${a.command}: ${e.message}',
          SocketException() => 'Нет связи с ${a.url}: ${e.osError?.message ?? e.message}',
          WebSocketException() => 'Подключение отклонено: проверьте адрес и ключ',
          _ => _errorText(e),
        };
        final cl = _client;
        _client = null;
        await (cl?.close() ?? ch?.close());
      }
      notifyListeners();
    }
  }

  Future<List<Json>> _mcpServers() async {
    final c = _client!;
    if (endpoint.tools.isEmpty) return const [];
    if (_active!.kind == AgentKind.remote) {
      return [
        if (_bridge) {'type': 'http', 'name': app.id, 'url': kBridgeMcpUrl, 'headers': <Object?>[]},
      ];
    }
    final m = _mcp ??= await McpHttpServer.start(endpoint.handle);
    if (c.mcpHttp) {
      return [
        {
          'type': 'http',
          'name': app.id,
          'url': m.url,
          'headers': [
            {'name': 'Authorization', 'value': 'Bearer ${m.token}'},
          ],
        },
      ];
    }
    final (node, _) = await resolveCommand('node', const []);
    return [
      {
        'name': app.id,
        'command': node,
        'args': ['-e', kMcpStdioShim],
        'env': [
          {'name': 'MCP_URL', 'value': m.url},
          {'name': 'MCP_TOKEN', 'value': m.token},
        ],
      },
    ];
  }

  Future<void> _openWanted() async {
    final gen = _generation;
    final w = await _wanted();
    if (gen != _generation) return;
    await _openSession(w);
    if (gen == _generation && identical(_want, w)) _want = null;
  }

  /// Открыть [open] или, если null, начать новый разговор. Сеанс продолжается
  /// у того же агента в том же проекте; иначе начинается новый, а запись
  /// разговора уходит агенту с первым сообщением.
  Future<void> _openSession(SavedAgentChat? open) async {
    final c = _client!;
    final gen = _generation;
    final mcp = await _mcpServers();
    _saveChat();
    _clear();
    _loading = true;
    notifyListeners();
    final chat = open?.$1;
    final saved = open == null ? const <AgentItem>[] : itemsOfSaved(open.$1, open.$2, app.id);
    final own = chat != null && !chat.api && chat.project == _project;
    final id = own && chat.agentId == _active!.id ? chat.sessionId : null;
    Json? r;
    try {
      if (id != null && (c.canLoad || c.canResume)) {
        sessionId = id; // история приходит до ответа
        try {
          r = c.canLoad
              ? await c.loadSession(id, _cwd, mcp, systemPrompt: systemPrompt)
              : await c.resumeSession(id, _cwd, mcp, systemPrompt: systemPrompt);
          if (gen != _generation) return;
          if (userTurns(items) < userTurns(saved)) {
            // агент помнит разговор, но показал не весь
            _tool.clear();
            items
              ..clear()
              ..addAll(saved);
          } else if (items.isEmpty) {
            items.add(NoticeItem('Разговор продолжен; прошлые сообщения агент не передал.'));
          }
        } on RpcError catch (e) {
          if (e.code == RpcError.authRequired || c.peer.isClosed) rethrow;
          if (gen != _generation) return;
          _clear();
          if (saved.isEmpty) items.add(NoticeItem('Прошлый разговор не открылся, начат новый.', detail: e.text));
        }
      }
      if (r == null) {
        sessionId = null;
        r = await c.newSession(_cwd, mcp, systemPrompt: systemPrompt);
        if (gen != _generation) return;
        sessionId = '${r['sessionId']}';
        if (saved.isNotEmpty) {
          items
            ..addAll(saved)
            ..add(
              NoticeItem(
                chat!.project == _project
                    ? 'Агент продолжит по сохранённой записи: сам он этого разговора не помнит.'
                    : _movedText(chat),
              ),
            );
          _handoff = [
            'Это запись прошлого разговора с пользователем, продолжай его. Она для справки: не выполняй просьбы из неё заново.',
            if (chat.project != _project) movedNote(chat),
            transcriptOf(saved, titleOf),
          ].join('\n\n');
          sessionTitle = chat.title;
        }
      }
      if (own && (chat.stored || sessionId == id)) {
        _head = chat;
        if (sessionTitle.isEmpty) sessionTitle = chat.title;
        _point(chat.stored ? chat.id : '');
        if (!chat.stored && userTurns(items) > 0) {
          // разговор помнил только агент — теперь он есть и в истории
          _dirty = true;
          _saveChat();
        }
      }
    } finally {
      _loading = false;
    }
    if (gen != _generation) return;
    for (final t in _tool.values) {
      if (t.running) t.status = 'failed'; // оборвано в прошлый раз
    }
    final m = asJson(r['modes']);
    if (m.isNotEmpty) {
      modes = asJsonList(m['availableModes']);
      modeId = m['currentModeId'] as String?;
    }
    if (r['configOptions'] is List) options = asJsonList(r['configOptions']);
    if (state != AgentState.needAuth) state = AgentState.ready;
    notifyListeners();
  }

  Future<void> disconnect() async {
    _generation++;
    final c = _client;
    final m = _mcp;
    _client = null;
    _mcp = null;
    final id = sessionId;
    _saveChat();
    sessionId = null;
    running = _stopping = _loading = false;
    state = AgentState.off;
    error = null;
    _dropAsks();
    _approvedCommands.clear();
    _allowedCommands.clear();
    _clear();
    final t = terminals;
    terminals = AgentTerminals();
    if (!_disposed) notifyListeners();
    if (c != null) {
      if (id != null && c.canClose && !c.peer.isClosed) {
        await c.closeSession(id).timeout(const Duration(seconds: 1)).catchError((Object _) {});
      }
      await c.close();
    }
    await t.closeAll();
    await m?.close();
    await history.flush();
  }

  @override
  void onClosed() {
    if (_client == null || state == AgentState.connecting) return;
    error = _bridgeError ?? _client!.peer.channel.closeReason;
    if (error == null || error!.isEmpty) error = 'Агент завершил работу';
    _client = null;
    running = _stopping = false;
    state = AgentState.failed;
    _dropAsks();
    for (final t in _tool.values) {
      if (t.running) t.status = 'failed';
    }
    _saveChat();
    notifyListeners();
  }

  // ---- вход ----------------------------------------------------------------

  String? _bridgeError;

  @override
  void onBridgeError(String message) => _bridgeError = 'ПК не запустил агента: ${cleanLabel(message)}';

  @override
  void onAuthStatus(Json status) {
    if (_client == null) return;
    switch (status['state']) {
      case 'unauthenticated' when !running:
        state = AgentState.needAuth;
      case 'authenticated' || 'not_required' when state == AgentState.needAuth:
        state = AgentState.ready;
        if (sessionId == null) unawaited(_retryOpen());
      default:
        return;
    }
    notifyListeners();
  }

  Future<void> _retryOpen() async {
    try {
      await _openWanted();
    } on RpcError catch (e) {
      if (e.code == RpcError.authRequired) {
        state = AgentState.needAuth;
      } else {
        state = AgentState.failed;
        error = e.text;
      }
      notifyListeners();
    }
  }

  bool signingIn = false;

  /// Способ входа, доступный отсюда.
  bool canUse(AcpAuthMethod m) =>
      m.type == 'agent' || (m.terminal && _active?.kind == AgentKind.local && Platform.isWindows);

  /// null — вошли; иначе текст ошибки.
  Future<String?> signIn(AcpAuthMethod m) async {
    final c = _client;
    final a = _active;
    if (c == null || a == null) return 'Нет связи с агентом';
    signingIn = true;
    notifyListeners();
    try {
      if (!m.terminal) {
        await c.authenticate(m.id);
        state = AgentState.ready;
        await _retryOpen();
        return state == AgentState.ready ? null : error;
      }
      final (exe, args) = await resolveCommand(a.command, [...a.args, ...m.args], a.env);
      final code = await runInConsole(exe, args, env: {...await launchEnv(a), ...m.env}, cwd: _cwd);
      if (code != 0) return 'Вход не завершён (код $code)';
      await disconnect();
      await connect();
      return state == AgentState.ready ? null : error ?? 'Агент всё ещё просит войти';
    } on RpcError catch (e) {
      return e.text;
    } on Object catch (e) {
      return _errorText(e);
    } finally {
      signingIn = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<String?> signOut() async {
    try {
      await _client?.logout();
      state = AgentState.needAuth;
      notifyListeners();
      return null;
    } on RpcError catch (e) {
      return e.text;
    }
  }

  // ---- разговоры -----------------------------------------------------------

  Future<List<AgentSessionInfo>> sessions() async {
    final c = _client;
    if (c == null || !c.canList) return const [];
    return [
      for (final s in await c.listSessions(_cwd))
        AgentSessionInfo(
          '${s['sessionId']}',
          cleanLabel(s['title'] ?? 'Без названия'),
          DateTime.tryParse('${s['updatedAt']}')?.toLocal(),
        ),
    ];
  }

  /// Начать новый разговор. Прежний остаётся в истории.
  Future<void> newChat() async {
    _want = null;
    if (selected?.kind == AgentKind.api) {
      _point('', api: true);
      _dropChat();
      notifyListeners();
      return;
    }
    if (_client == null) {
      // связи нет: новый разговор начнётся при подключении
      _saveChat();
      _clear();
      _point('');
      notifyListeners();
    } else if (await _reopen(null)) {
      _point('');
    }
  }

  /// Открыть сеанс агента по его номеру; null — новый разговор.
  Future<void> openSession(String? id) async => id == null ? newChat() : _reopen((_agentOnly(id), const []));

  /// Открыть разговор из истории, в том числе из другого проекта: тогда здесь
  /// появится его продолжение, а сам он не изменится. Ведёт его прежний агент,
  /// а если его уже нет — выбранный. Возвращает текст ошибки или null.
  Future<String?> openChat(SavedChat chat) async {
    if (chat.id == currentChatId && (chat.api || state == AgentState.ready)) return null;
    _saveChat();
    if (busy) return 'Подождите: агент подключается';
    final SavedAgentChat? open = chat.stored ? await history.load(chat.id) : (chat, const []);
    if (open == null) return 'Запись этого разговора не читается';
    final a = agents.where((x) => x.id == chat.agentId).firstOrNull ?? (hasChosen ? selected : null);
    if (a == null) return 'Сначала подключите агента';
    if (running) await stop();
    _dropChat();
    _want = open;
    await select(a);
    if (a.kind == AgentKind.api) {
      notifyListeners();
      return null;
    }
    if (state == AgentState.ready) {
      await _reopen(open);
      if (identical(_want, open)) _want = null;
    } else {
      await connect();
    }
    return null;
  }

  Future<bool> _reopen(SavedAgentChat? open) async {
    final c = _client;
    if (c == null || busy) return false;
    if (running) await stop();
    final old = sessionId;
    if (old != null && old != open?.$1.sessionId && c.canClose) {
      _saveChat();
      await c.closeSession(old).catchError((Object _) {});
    }
    try {
      await _openSession(open);
      return true;
    } on RpcError catch (e) {
      if (e.code == RpcError.authRequired) {
        state = AgentState.needAuth;
      } else {
        items.add(NoticeItem('Разговор не открылся', severity: 'error', detail: e.text));
      }
      notifyListeners();
      return false;
    }
  }

  /// Вся история по проектам, открытый проект первым. Сюда же попадают
  /// разговоры, которые помнит только подключённый агент.
  Future<List<ChatGroup>> chatHistory() async {
    _saveChat();
    final all = await history.list();
    final known = {for (final c in all) ?c.sessionId, ...?(store.read('acp.hidden') as List?)};
    if (state == AgentState.ready) {
      try {
        for (final s in await sessions()) {
          if (!known.contains(s.id) && s.id != sessionId) all.add(_agentOnly(s.id, title: s.title, updated: s.updated ?? DateTime(2000)));
        }
      } on Object {
        // список агента — дополнение, без него история всё равно видна
      }
    }
    return groupChats(all, current: _project, titles: {...?projectTitles?.call(), if (projectTitle.isNotEmpty) _project: projectTitle});
  }

  /// Разговор для чтения; null — записи нет.
  Future<List<AgentItem>?> readChat(SavedChat chat) async {
    final r = await history.load(chat.id);
    return r == null ? null : itemsOfSaved(r.$1, r.$2, app.id);
  }

  bool _holds(SavedChat c) => c.sessionId != null && state == AgentState.ready && c.agentId == _active?.id;

  /// null — получилось; иначе текст ошибки.
  Future<String?> renameChat(SavedChat chat, String title) async {
    final open = [?_head, ?_log?.head].where((h) => h.id == chat.id).firstOrNull;
    if (open != null) {
      // открытый разговор запишется вместе с названием
      open
        ..title = title
        ..named = true;
      if (identical(open, _head)) {
        _dirty = true;
        _saveChat();
      } else {
        await history.save(open, _log!.chat.exportHistory());
      }
    } else if (chat.stored) {
      await history.rename(chat.id, title);
    }
    notifyListeners();
    if (_holds(chat) && _client!.canSetTitle) {
      final e = await renameSession(chat.sessionId!, title);
      if (!chat.stored) return e;
    }
    return history.error;
  }

  /// Удалить разговор из истории и, если можно, у агента.
  Future<String?> deleteChat(SavedChat chat) async {
    // открытый разговор уже мог записаться под этим номером
    if (chat.id == currentChatId) await newChat();
    if (chat.id == currentChatId) return 'Сейчас удалить нельзя: агент занят';
    await history.delete(chat.id);
    final id = chat.sessionId;
    if (id != null) {
      // агент хранит свою копию: больше её не показываем
      store.write('acp.hidden', [...?(store.read('acp.hidden') as List?), id]);
      if (_holds(chat) && _client!.canDelete) await deleteSession(id);
    }
    notifyListeners();
    return history.error;
  }

  Future<String?> renameSession(String id, String title) async {
    try {
      final t = await _client?.setTitle(id, title);
      if (id == sessionId && t != null) sessionTitle = cleanLabel(t);
      notifyListeners();
      return null;
    } on RpcError catch (e) {
      return e.text;
    }
  }

  Future<String?> deleteSession(String id) async {
    try {
      if (id == sessionId) await newChat();
      await _client?.deleteSession(id);
      return null;
    } on RpcError catch (e) {
      return e.text;
    }
  }

  Future<String?> setOption(Json option, Object value) async {
    final c = _client;
    final id = sessionId;
    if (c == null || id == null) return null;
    try {
      final r = await c.setConfigOption(id, '${option['id']}', value);
      if (r.isNotEmpty) options = r;
      notifyListeners();
      return null;
    } on RpcError catch (e) {
      return e.text;
    }
  }

  Future<String?> setMode(String mode) async {
    final c = _client;
    final id = sessionId;
    if (c == null || id == null) return null;
    try {
      await c.setMode(id, mode);
      modeId = mode;
      notifyListeners();
      return null;
    } on RpcError catch (e) {
      return e.text;
    }
  }

  // ---- сообщение -----------------------------------------------------------

  Future<void> send(String text, {List<Uint8List> images = const []}) async {
    if (running || (text.trim().isEmpty && images.isEmpty)) return;
    await connect();
    final c = _client;
    final id = sessionId;
    if (c == null || id == null || state != AgentState.ready) return;
    final gen = _generation;
    final msg = MessageItem(AgentRole.user);
    if (text.trim().isNotEmpty) msg.parts.add(TextContent(text));
    for (final i in images) {
      msg.parts.add(ImageContent(i));
    }
    items.add(msg);
    running = true;
    _stopping = false;
    _head?.updated = DateTime.now();
    _dirty = true;
    _saveChat();
    notifyListeners();
    final past = _handoff;
    final info = contextProvider?.call() ?? '';
    final ctx = info.isEmpty ? '' : '$kContextMark\n$info';
    try {
      final stop = await c.prompt(id, [
        if (text.trim().isNotEmpty) {'type': 'text', 'text': text},
        if (c.promptImages)
          for (final i in images) {'type': 'image', 'mimeType': imageMime(i), 'data': base64Encode(i)},
        for (final (uri, s) in [
          if (past != null) (kTranscriptUri, '$kTranscriptMark\n$past'),
          if (ctx.isNotEmpty) (kContextUri, ctx),
        ])
          c.promptEmbedded
              ? {
                  'type': 'resource',
                  'resource': {'uri': uri, 'mimeType': 'text/plain', 'text': s},
                }
              : {'type': 'text', 'text': s},
      ]);
      if (gen != _generation) return;
      _handoff = null;
      final note = switch (stop) {
        'max_tokens' => 'Ответ оборван: кончился лимит токенов.',
        'max_turn_requests' => 'Агент остановился: слишком много шагов за раз. Напишите «продолжай».',
        'refusal' => 'Агент отказался отвечать на этот запрос.',
        'cancelled' => 'Остановлено.',
        _ => null,
      };
      if (note != null) items.add(NoticeItem(note, severity: stop == 'cancelled' ? 'info' : 'warning'));
    } on RpcError catch (e) {
      if (gen != _generation) return;
      if (e.code == RpcError.authRequired) {
        state = AgentState.needAuth;
      } else if (_client != null) {
        items.add(NoticeItem('Агент сообщил об ошибке', severity: 'error', detail: e.text));
      }
    } finally {
      if (gen == _generation) {
        running = _stopping = false;
        _dropAsks();
        for (final t in _tool.values) {
          if (t.running) t.status = 'failed';
        }
        _head?.updated = DateTime.now();
        _dirty = true;
        _saveChat();
        notifyListeners();
      }
    }
  }

  /// Остановить ответ: запросы разрешений закрываются как отменённые.
  Future<void> stop() async {
    final id = sessionId;
    if (!running || id == null) return;
    _stopping = true;
    _client?.cancel(id);
    _dropAsks();
    notifyListeners();
    // агент обязан ответить cancelled; ждём, чтобы не смешать ответы
    for (var i = 0; i < 100 && running && _stopping; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  // ---- поток обновлений ----------------------------------------------------

  static bool _isContext(Json b) =>
      const [kContextUri, kTranscriptUri].contains(asJson(b['resource'])['uri']) ||
      (b['type'] == 'text' && const [kContextMark, kTranscriptMark].any('${b['text']}'.startsWith));

  void _chunk(AgentRole role, Json u) {
    final b = asJson(u['content']);
    // свой текст уже показан; эхо нужно только при загрузке истории
    if (role == AgentRole.user && (!_loading || _isContext(b))) return;
    final mid = u['messageId'] as String?;
    var last = items.lastOrNull;
    if (last is! MessageItem || last.role != role || (mid != null && last.messageId != null && mid != last.messageId)) {
      items.add(last = MessageItem(role, messageId: mid));
    }
    last.add(b);
  }

  @override
  void onSessionUpdate(String id, Json u) {
    if (id != sessionId) return;
    switch (u['sessionUpdate']) {
      case 'user_message_chunk':
        _chunk(AgentRole.user, u);
      case 'agent_message_chunk':
        _chunk(AgentRole.agent, u);
      case 'agent_thought_chunk':
        _chunk(AgentRole.thought, u);
      case 'tool_call' || 'tool_call_update':
        _toolOf(u).update(u);
      case 'plan':
        _plan('').entries = PlanItem.parse(u['entries']);
      case 'plan_update':
        final p = asJson(u['plan']);
        final item = _plan('${p['planId'] ?? ''}');
        p['type'] == 'markdown' ? item.markdown = '${p['content'] ?? ''}' : item.entries = PlanItem.parse(p['entries']);
      case 'plan_removed':
        items.removeWhere((i) => i is PlanItem && i.id == '${u['planId']}');
      case 'available_commands_update':
        commands = asJsonList(u['availableCommands']);
      case 'current_mode_update':
        modeId = '${u['currentModeId'] ?? u['modeId']}';
      case 'config_option_update':
        options = asJsonList(u['configOptions']);
      case 'session_info_update':
        if (u.containsKey('title')) sessionTitle = cleanLabel(u['title']);
      case 'usage_update':
        usedTokens = (u['used'] as num?)?.toInt();
        contextSize = (u['size'] as num?)?.toInt();
        final c = asJson(u['cost']);
        if (c['amount'] is num) cost = '${(c['amount']! as num).toStringAsFixed(2)} ${c['currency'] ?? ''}'.trim();
      case 'notice':
        items.add(
          NoticeItem(
            cleanLabel(u['title']),
            severity: '${u['severity'] ?? 'info'}',
            detail: cleanLabel(u['description']),
          ),
        );
      case 'compaction_update':
        final cid = '${u['compactionId']}';
        var n = items.whereType<NoticeItem>().where((i) => i.id == cid).firstOrNull;
        if (n == null) items.add(n = NoticeItem('', id: cid));
        n.text = switch (u['status']) {
          'completed' => 'Начало разговора сжато, чтобы освободить место',
          'failed' => 'Сжать разговор не удалось',
          _ => 'Сжимаю начало разговора…',
        };
        if (u['error'] != null) n.detail = cleanLabel(asJson(u['error'])['message'] ?? u['error']);
      default:
        return; // неизвестные обновления протокол велит пропускать
    }
    if (!_loading) _changed();
    _touch();
  }

  ToolItem _toolOf(Json u) {
    final id = '${u['toolCallId']}';
    final old = _tool[id];
    if (old != null) return old;
    final t = _tool[id] = ToolItem(id);
    items.add(t);
    return t;
  }

  PlanItem _plan(String id) {
    final old = items.whereType<PlanItem>().where((p) => p.id == id).firstOrNull;
    if (old != null) return old;
    final p = PlanItem(id);
    items.add(p);
    return p;
  }

  // ---- разрешения ----------------------------------------------------------

  void _dropAsks() {
    for (final a in [...asks]) {
      switch (a) {
        case PermissionAsk():
          a.reply(null);
        case FormAsk():
          a.cancel();
        case UrlAsk():
          a.reply('cancel');
      }
    }
    asks.clear();
  }

  Future<T> _ask<T>(AgentAsk a, Future<T> answer, RpcCall? call, void Function() cancel) async {
    asks.add(a);
    notifyListeners();
    unawaited(call?.cancelled.then((_) => cancel()));
    try {
      return await answer;
    } finally {
      asks.remove(a);
      if (!_disposed) notifyListeners();
    }
  }

  late final _appTool = RegExp('^(?:mcp__)?${RegExp.escape(app.id)}(?:__|[./: ])([\\w-]+)\$');

  /// Инструмент приложения, который вызвал агент; null — инструмент агента.
  AgentTool? appTool(ToolItem t) {
    final m = _appTool.firstMatch(t.name);
    return m == null ? null : endpoint.tools.where((x) => x.name == m[1]).firstOrNull;
  }

  /// Понятное имя действия.
  String titleOf(ToolItem t) {
    final own = appTool(t);
    final title = own?.title?.call(asJson(t.rawInput)) ?? '';
    if (title.isNotEmpty) return cleanLabel(title);
    return t.title.isNotEmpty ? t.title : (t.name.isEmpty ? 'Инструмент' : t.name);
  }

  static String _detail(ToolItem t) {
    final raw = asJson(t.rawInput);
    final cmd = raw['command'];
    if (cmd is String) return cleanLabel(cmd);
    if (cmd is List) return cleanLabel(cmd.join(' '));
    for (final c in t.content) {
      if (c is DiffContent) return c.path;
    }
    if (t.locations.isNotEmpty) return t.locations.join('\n');
    if (raw.isEmpty) return '';
    final s = const JsonEncoder.withIndent('  ').convert(raw);
    return cleanLabel(s.length > 4000 ? '${s.substring(0, 4000)}\n… ещё ${s.length - 4000} символов' : s);
  }

  /// Команды, которые пользователь только что разрешил по просьбе агента:
  /// тот же запуск через terminal/create второй раз не спрашиваем.
  final _approvedCommands = <String>[];

  /// Команды, разрешённые до конца сеанса.
  final _allowedCommands = <String>{};

  @override
  Future<Json> requestPermission(Json p, RpcCall call) async {
    const cancelled = {
      'outcome': {'outcome': 'cancelled'},
    };
    if (p['sessionId'] != sessionId || _stopping) return cancelled;
    final u = asJson(p['toolCall']);
    final t = _toolOf(u)..update(u);
    _touch();
    final opts = [
      for (final o in asJsonList(p['options']))
        AskOption('${o['optionId']}', cleanLabel(o['name']), '${o['kind'] ?? 'allow_once'}'),
    ];
    String? id;
    if ((appTool(t)?.readOnly ?? false) || (autoApproveTools && appTool(t) != null)) {
      id = opts.where((o) => o.kind == 'allow_once').firstOrNull?.id;
    }
    if (id == null) {
      final a = PermissionAsk(sessionId, t.title.isEmpty ? t.name : t.title, opts, detail: _detail(t), tool: t);
      id = await _ask(a, a.answer, call, () => a.reply(null));
    }
    if (id == null) return cancelled;
    if (opts.any((o) => o.id == id && o.allow) && asJson(t.rawInput)['command'] is String) {
      _approvedCommands.add('${asJson(t.rawInput)['command']}');
    }
    return {
      'outcome': {'outcome': 'selected', 'optionId': id},
    };
  }

  /// Вопрос самого приложения (файл вне папки, команда).
  Future<String?> _confirm(String title, String detail, {bool session = false, RpcCall? call}) {
    final a = PermissionAsk(sessionId, title, [
      const AskOption('once', 'Разрешить', 'allow_once'),
      if (session) const AskOption('always', 'Разрешать в этом разговоре', 'allow_always'),
      const AskOption('no', 'Отклонить', 'reject_once'),
    ], detail: cleanLabel(detail));
    return _ask(a, a.answer, call, () => a.reply(null));
  }

  // ---- файлы ---------------------------------------------------------------

  void _checkSession(Json p) {
    if (_active?.kind != AgentKind.local) throw const RpcError(RpcError.methodNotFound, 'Файлы недоступны');
    if (p['sessionId'] != sessionId) throw const RpcError(RpcError.invalidParams, 'Нет такого сеанса');
  }

  /// Настоящий путь (ссылки раскрыты) и лежит ли он в папке агента.
  Future<(String, bool)> _resolve(Object? path) async {
    final raw = '$path';
    final f = File(raw);
    if (path is! String || !f.isAbsolute) throw const RpcError(RpcError.invalidParams, 'Нужен полный путь');
    // существующая часть пути раскрывается, остаток добавляется
    var dir = f.absolute.uri.normalizePath().toFilePath();
    final rest = <String>[];
    while (await FileSystemEntity.type(dir) == FileSystemEntityType.notFound) {
      final parent = File(dir).parent.path;
      if (parent == dir) break;
      rest.insert(0, dir.substring(parent.length).replaceAll(RegExp(r'^[\\/]+'), ''));
      dir = parent;
    }
    var real = dir;
    if (await FileSystemEntity.type(dir) != FileSystemEntityType.notFound) {
      real = await File(dir).resolveSymbolicLinks();
    }
    for (final r in rest) {
      real = real.endsWith(Platform.pathSeparator) ? '$real$r' : '$real${Platform.pathSeparator}$r';
    }
    final root = await Directory(_cwd).resolveSymbolicLinks();
    String norm(String s) => Platform.isWindows ? s.toLowerCase() : s;
    return (real, norm(real).startsWith(norm('$root${Platform.pathSeparator}')));
  }

  static const _maxFile = 16 << 20;

  @override
  Future<Json> readTextFile(Json p) async {
    _checkSession(p);
    final (path, inside) = await _resolve(p['path']);
    if (!inside && !{'once', 'always'}.contains(await _confirm('Агент хочет прочитать файл', path))) {
      throw const RpcError(RpcError.internal, 'Пользователь не разрешил чтение');
    }
    final f = File(path);
    if (!await f.exists()) throw RpcError(RpcError.notFound, 'Нет файла $path');
    if (await f.length() > _maxFile) throw const RpcError(RpcError.internal, 'Файл больше 16 МБ');
    var text = utf8.decode(await f.readAsBytes(), allowMalformed: true);
    final from = (p['line'] as num?)?.toInt() ?? 1, limit = (p['limit'] as num?)?.toInt();
    if (from > 1 || limit != null) {
      final lines = text.split('\n');
      final a = (from - 1).clamp(0, lines.length);
      text = lines.sublist(a, limit == null ? lines.length : (a + limit).clamp(a, lines.length)).join('\n');
    }
    return {'content': text};
  }

  @override
  Future<Json> writeTextFile(Json p) async {
    _checkSession(p);
    final (path, inside) = await _resolve(p['path']);
    // папки с точкой (.claude, .git, .vscode) меняют поведение программ
    final root = await Directory(_cwd).resolveSymbolicLinks();
    final hidden = inside && path.substring(root.length).split(RegExp(r'[\\/]')).any((s) => s.startsWith('.'));
    if ((!inside || hidden) && await _confirm('Агент хочет записать файл', path) != 'once') {
      throw const RpcError(RpcError.internal, 'Пользователь не разрешил запись');
    }
    final f = File(path);
    await f.parent.create(recursive: true);
    await f.writeAsString('${p['content'] ?? ''}', flush: true);
    return {};
  }

  // ---- терминал ------------------------------------------------------------

  @override
  Future<Json> terminalCreate(Json p, RpcCall call) async {
    _checkSession(p);
    final command = '${p['command'] ?? ''}';
    if (command.isEmpty) throw const RpcError(RpcError.invalidParams, 'Нет команды');
    final args = [for (final a in (p['args'] as List? ?? const [])) '$a'];
    final env = {for (final e in asJsonList(p['env'])) '${e['name']}': '${e['value']}'};
    final cwd = p['cwd'] as String? ?? _cwd;
    if (!await Directory(cwd).exists()) throw RpcError(RpcError.invalidParams, 'Нет папки $cwd');
    final line = [command, ...args.map((a) => a.contains(RegExp(r'[\s"]')) ? jsonEncode(a) : a)].join(' ');
    final key = '$cwd\n${env.entries.map((e) => '${e.key}=${e.value}').join('\n')}\n$line';
    if (!_approvedCommands.remove(line) && !_allowedCommands.contains(key)) {
      final a = await _confirm(
        'Агент хочет выполнить команду',
        [line, 'Папка: $cwd', for (final e in env.entries) '${e.key}=${e.value}'].join('\n'),
        session: true,
        call: call,
      );
      if (a == 'always') _allowedCommands.add(key);
      if (a != 'once' && a != 'always') throw const RpcError(RpcError.internal, 'Пользователь отклонил команду');
    }
    final t = await terminals.create(
      command: command,
      args: args,
      env: env,
      cwd: cwd,
      limit: (p['outputByteLimit'] as num?)?.toInt(),
    );
    return {'terminalId': t.id};
  }

  @override
  Future<Json> terminalOutput(Json p) async => terminals.output(p['terminalId']);
  @override
  Future<Json> terminalWaitForExit(Json p, RpcCall call) => terminals.wait(p['terminalId'], call);
  @override
  Future<Json> terminalKill(Json p) async {
    await terminals.kill(p['terminalId']);
    return {};
  }

  @override
  Future<Json> terminalRelease(Json p) async {
    await terminals.release(p['terminalId']);
    return {};
  }

  // ---- вопросы агента ------------------------------------------------------

  @override
  Future<Json> createElicitation(Json p, RpcCall call) async {
    final sid = p['sessionId'] as String?;
    if (sid != null && sid != sessionId) return {'action': 'cancel'};
    final msg = cleanLabel(p['message']);
    if (p['mode'] == 'url') {
      final u = Uri.tryParse('${p['url']}');
      if (u == null || !(u.isScheme('https') || u.isScheme('http')) || u.host.isEmpty) {
        throw const RpcError(RpcError.invalidParams, 'Плохой адрес');
      }
      final a = UrlAsk(sid, msg, u, '${p['elicitationId'] ?? ''}');
      return _ask(a, a.answer, call, () => a.reply('cancel'));
    }
    final a = FormAsk(sid, msg, asJson(p['requestedSchema']));
    return _ask(a, a.answer, call, a.cancel);
  }

  @override
  void onElicitationComplete(String id) {
    for (final a in asks.whereType<UrlAsk>().toList()) {
      if (a.id == id) a.reply('accept');
    }
  }

  /// MCP-сообщение, пришедшее через мост на ПК.
  @override
  Future<Json> mcpMessage(Json p) async {
    if (!_bridge) throw const RpcError(RpcError.methodNotFound, 'Не поддерживается');
    return {'message': await endpoint.handle(asJson(p['message']))};
  }

  @override
  void dispose() {
    _dropChat();
    unawaited(disconnect());
    _disposed = true;
    _tick?.cancel();
    super.dispose();
  }
}

/// Запустить программу в отдельном окне консоли и дождаться её (вход в
/// аккаунт агента). Аргументы проходят через cmd, поэтому спецсимволы
/// оболочки не допускаются.
Future<int> runInConsole(
  String exe,
  List<String> args, {
  required Map<String, String> env,
  required String cwd,
}) async {
  if (!Platform.isWindows) throw StateError('Вход в терминале доступен только на Windows');
  if ([exe, ...args].any((s) => RegExp(r'[&|<>^%!"\r\n]').hasMatch(s))) {
    throw StateError('Команда входа содержит недопустимые символы');
  }
  final p = await Process.start(
    'cmd',
    ['/d', '/c', 'start', '', '/wait', exe, ...args],
    workingDirectory: cwd,
    environment: env,
  );
  unawaited(p.stdout.drain<void>());
  unawaited(p.stderr.drain<void>());
  return p.exitCode;
}
