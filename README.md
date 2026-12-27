# agent_client_protocol_chat

Система ИИ-агента для приложения Flutter: панель с разговором, подключение агентов и инструменты вашего приложения.
Берёте целиком или по частям, поведение и вид подстраиваете под себя.

- **Агенты по [Agent Client Protocol](https://agentclientprotocol.com)**: Claude, Codex, Gemini и другие из реестра, своя
  команда или сервер по WebSocket. Сеансы, планы, режимы, разрешения, файлы, команды, вход в аккаунт.
- **Модели по ключу API**: OpenRouter, OpenAI, Ollama, LM Studio и любой OpenAI-совместимый сервис. Выбор из бесплатных
  и платных моделей с ценами.
- **Инструменты приложения**: описываете их один раз, вызывать могут и те и другие.
- **Снимок окна**: агент видит интерфейс так же, как человек; ключи на снимке закрыты.
- **Управление снаружи**: Claude Code на том же ПК вызывает инструменты открытого окна.
- **Доступ с планшета**: приложение на телефоне или планшете работает с агентом, запущенным на ПК.

| | Windows, macOS, Linux | Android, iOS |
|---|---|---|
| Модель по ключу API | да | да |
| Агент ACP на этом устройстве | да | нет |
| Агент ACP через ПК или WebSocket | да | да |
| Управление снаружи | да | нет |

Веб не поддерживается. Проверялось на Windows и Android; вход в аккаунт агента через консоль есть только на Windows,
на других системах войдите в программе самого агента.

## Подключить

```yaml
dependencies:
  agent_client_protocol_chat:
    git: https://github.com/KolDunAI/flutter-agent-client_protocol_chat.git
```

Нужны Dart 3.14 и пакет `material_ui`: приложения на старом `package:flutter/material.dart` увидят панель в стандартных
цветах. Агентам Claude, Codex и Gemini нужен [Node.js](https://nodejs.org) на компьютере. На macOS запуск программ
требует выключить App Sandbox, на Android нужно разрешение `INTERNET`, а для связи с ПК по `ws://` — ещё и
разрешённый незашифрованный трафик.

```dart
const app = AcpAppInfo(id: 'my-app', title: 'Моё приложение');
final store = FileAgentStore(File('${dir.path}/agents.json'));

final system = AgentSystem(
  app: app,
  store: store,
  workspace: workspacesIn(Directory('${dir.path}/agent')),
  systemPrompt: 'Ты помогаешь вести заметки.',
  contextProvider: () => 'Открыта заметка: ${note.title}',
  tools: [
    AgentTool(
      name: 'add_note',
      description: 'Добавить заметку.',
      parameters: {
        'type': 'object',
        'properties': {'text': {'type': 'string'}},
        'required': ['text'],
      },
      title: (a) => 'Добавляет заметку: ${a['text']}',
      run: (a) async {
        notes.add('${a['text']}');
        return const ToolOutput('Добавлено');
      },
    ),
  ],
);

AgentPanel(system: system); // готовая панель
```

`system` держите выше дерева виджетов и закройте `dispose()`. Полный пример с заметками лежит в `example`:

```
cd example
flutter create .
flutter run
```

## Подстроить под своё приложение

| Что | Где |
|---|---|
| Что агент умеет | `tools`. `readOnly: true` выполняется без вопроса, остальное с разрешения человека |
| Что агент знает | `systemPrompt` и `contextProvider`: справка уходит с каждым сообщением, в разговоре не видна |
| Правки можно отменить, вопросы не нужны | `approveToolsByDefault: true`; человек меняет это в настройках |
| Проекты | `openProject(key, title: …)`: у каждого проекта своя папка и свои разговоры. `key` не должен меняться |
| История | `history`, `projectTitles`; своё окно — `chatHistory()`, `openChat`, `readChat` |
| Где хранить настройки | свой `AgentStore`; готовые — `FileAgentStore` и `MemoryAgentStore` |
| Тексты, примеры запросов, окна, ссылки | `AgentUi` |
| Цвета | `Theme.of(context).colorScheme` |
| Картинки к сообщению | `attachments`: снимок экрана, файл, камера |
| Своя панель вместо готовой | слушайте `AgentSystem`: `items`, `asks`, `state`, `send`, `stop` |

Инструменты могут вернуть картинки: `ToolOutput('Готово', images: [png])`. Вызовы идут по очереди, даже если
приложением управляют сразу изнутри и снаружи.

## История разговоров

Разговоры сохраняются сами, и с агентами ACP, и с моделями по ключу. Кнопка с часами в панели показывает их по проектам:
открытый первым, ниже остальные. Разговор можно прочитать без подключения, продолжить, переименовать и удалить.

Разговор из другого проекта продолжается копией в открытом: агент получает его запись с первым сообщением, исходный не
меняется. Так же продолжается разговор, который агент уже забыл или который вёл другой агент.

С `FileAgentStore` записи лежат рядом с его файлом, в папке `chats`. С другим хранилищем укажите папку, иначе история
живёт до закрытия приложения:

```dart
AgentSystem(
  history: AgentChatHistory(() => Directory('${dir.path}/chats')),
  projectTitles: () => {for (final p in projects) p.id: p.name}, // нынешние названия
  ...
);
```

Записи не шифруются. Картинок и ключей API в них нет, длинные ответы инструментов ACP обрезаются.

## Снимок окна

```dart
MaterialApp(builder: (_, child) => WindowShotRoot(child: child!), home: ...);

AgentSystem(tools: [screenshotTool(), ...myTools], ...);
```

Агент получает инструмент `screenshot`: всё окно или его часть. Снимается только само приложение, другие программы в
кадр не попадают, свёрнутое окно не снимается. Встроенные виды платформы (веб-страница, карта) на снимке могут быть
пустыми.

Снимок делается без вопроса и уходит агенту и его сервису. Поля с ключами и ссылками в окнах библиотеки закрываются
сами, а свои пароли и личные данные оборачивайте в `HiddenOnShot(child: ...)`: на снимке они серые.

## Управление из Claude Code

```dart
final control = AppControl(store: store, endpoint: system.endpoint);
if (control.enabled) control.start();
AgentPanel(system: system, control: control); // переключатель в настройках
```

Скопируйте `mcp/app_mcp.mjs` к себе и добавьте в `.mcp.json` проекта:

```json
{"mcpServers": {"my-app": {"command": "node", "args": ["mcp/app_mcp.mjs", "my-app"]}}}
```

Последний аргумент — `id` из `AcpAppInfo`. Если в приложении есть проекты, реализуйте `ProjectHost` и передайте
`system.endpoint.withTools(projectTools(host))`: снаружи можно будет открывать и сохранять их.

## Доступ с планшета

```dart
final bridge = AcpBridge(app: app, store: store, agent: () => system.bridgeAgent, workspace: folders);
if (bridge.enabled) bridge.start();
AgentPanel(system: system, bridge: bridge);
```

На ПК человек включает доступ в настройках агента и вводит показанную ссылку на планшете. Инструменты при этом
выполняются на планшете, в его приложении.

## Только чат по ключу

`AgentChatController`, `AgentChatView` и `ConnectionForm` работают без остальной системы:

```dart
final chat = AgentChatController(
  connection: ChatConnection.fromJson(saved) ?? const ChatConnection(),
  onConnectionChanged: (c) => save(c.toJson()),
);
AgentChatView(controller: chat);
```

## Безопасность

- Ключи и настройки `FileAgentStore` пишет в файл без шифрования. Нужна защита — сделайте свой `AgentStore`.
- В рабочей папке агент читает и пишет без вопросов, поэтому дайте ему отдельную папку. Файлы вне её и команды,
  которые агент запускает через приложение, требуют разрешения. Собственные инструменты агента подчиняются его режиму.
- Управление снаружи и доступ с планшета выключены, пока их не включит человек. Управление слушает только этот ПК, ключ
  лежит в `~/.<id>/`.
- Кто знает ссылку для планшета, может запускать агента на ПК. Связь не шифруется: только в своей сети.

## Проверка

`flutter test`; для проверки управления снаружи нужен Node.js. Живой каталог моделей:
`flutter test test/live_test.dart --dart-define=LIVE=true` (ключ не нужен). Строки интерфейса — на русском.
