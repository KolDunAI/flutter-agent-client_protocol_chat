// Заметки, которыми управляет агент: свои инструменты, панель, управление
// снаружи и доступ с планшета. Папки платформ создаёт `flutter create .`.
import 'dart:io';

import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final dir = await getApplicationSupportDirectory();
  runApp(
    MaterialApp(
      // всё, что ниже, агент увидит на снимке окна
      builder: (_, child) => WindowShotRoot(child: child!),
      home: NotesPage(dir: dir),
    ),
  );
}

/// Состояние приложения. Агент и кнопки на экране меняют его одинаково.
class Notes extends ChangeNotifier {
  final items = <String>[];

  void add(String s) {
    items.add(s);
    notifyListeners();
  }

  void remove(int i) {
    if (i < 0 || i >= items.length) throw ArgumentError('нет заметки $i, всего ${items.length}');
    items.removeAt(i);
    notifyListeners();
  }
}

/// Что умеет агент в этом приложении — здесь и начинается подстройка под своё.
List<AgentTool> noteTools(Notes notes) => [
  AgentTool(
    name: 'list_notes',
    description: 'Все заметки с номерами, начиная с 0.',
    readOnly: true, // ничего не меняет — выполняется без вопроса
    title: (_) => 'Читает заметки',
    run: (_) async => ToolOutput(
      notes.items.isEmpty ? 'Заметок нет' : [for (final (i, s) in notes.items.indexed) '$i: $s'].join('\n'),
    ),
  ),
  AgentTool(
    name: 'add_note',
    description: 'Добавить заметку в конец списка.',
    parameters: const {
      'type': 'object',
      'properties': {
        'text': {'type': 'string'},
      },
      'required': ['text'],
    },
    title: (a) => 'Добавляет заметку: ${a['text']}',
    run: (a) async {
      notes.add('${a['text']}');
      return const ToolOutput('Добавлено');
    },
  ),
  AgentTool(
    name: 'remove_note',
    description: 'Удалить заметку по номеру из list_notes.',
    parameters: const {
      'type': 'object',
      'properties': {
        'index': {'type': 'integer'},
      },
      'required': ['index'],
    },
    title: (a) => 'Удаляет заметку ${a['index']}',
    run: (a) async {
      notes.remove((a['index']! as num).toInt());
      return const ToolOutput('Удалено');
    },
  ),
];

class NotesPage extends StatefulWidget {
  const NotesPage({super.key, required this.dir});

  /// Папка данных приложения.
  final Directory dir;

  @override
  State<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends State<NotesPage> {
  static const app = AcpAppInfo(id: 'agent-notes', title: 'Заметки');
  final notes = Notes();
  late final store = FileAgentStore(File('${widget.dir.path}/agents.json'));
  late final folders = workspacesIn(Directory('${widget.dir.path}/agent'));

  late final system = AgentSystem(
    app: app,
    store: store,
    workspace: folders,
    projectKey: 'notes',
    tools: [...noteTools(notes), screenshotTool()],
    systemPrompt: 'Ты помогаешь вести заметки. Перед правкой прочитай список через list_notes.',
    contextProvider: () => 'Заметок: ${notes.items.length}',
  );
  late final bridge = AcpBridge(app: app, store: store, agent: () => system.bridgeAgent, workspace: folders);
  late final control = AppControl.supported ? AppControl(store: store, endpoint: system.endpoint) : null;

  @override
  void initState() {
    super.initState();
    // включает их человек в настройках агента; дальше они стартуют сами
    if (bridge.enabled) bridge.start();
    if (control?.enabled ?? false) control!.start();
  }

  @override
  void dispose() {
    control?.dispose();
    bridge.dispose();
    system.dispose();
    notes.dispose();
    super.dispose();
  }

  late final _panel = AgentPanel(
    system: system,
    bridge: bridge,
    control: control,
    contextLabel: () => 'Заметок: ${notes.items.length}',
    contextListenable: notes,
    ui: AgentUi(
      introText: 'Агент читает и правит ваши заметки. Чем подключиться?',
      suggestions: const ['Составь список покупок на неделю', 'Убери повторы'],
      openUrl: (u) => launchUrl(u, mode: LaunchMode.externalApplication),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final list = ListenableBuilder(
      listenable: notes,
      builder: (_, _) => ListView(
        children: [
          for (final (i, s) in notes.items.indexed)
            ListTile(
              title: Text(s),
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: 'Удалить',
                onPressed: () => notes.remove(i),
              ),
            ),
        ],
      ),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Заметки')),
      floatingActionButtonLocation: FloatingActionButtonLocation.startFloat,
      floatingActionButton: FloatingActionButton(
        tooltip: 'Добавить заметку',
        onPressed: () => notes.add('Заметка ${notes.items.length + 1}'),
        child: const Icon(Icons.add),
      ),
      body: LayoutBuilder(
        builder: (_, c) => c.maxWidth < 700
            ? Column(children: [Expanded(child: list), const Divider(height: 1), Expanded(flex: 2, child: _panel)])
            : Row(
                children: [
                  Expanded(child: list),
                  const VerticalDivider(width: 1),
                  SizedBox(width: 400, child: _panel),
                ],
              ),
      ),
    );
  }
}
