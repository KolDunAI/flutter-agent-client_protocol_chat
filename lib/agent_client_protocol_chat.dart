/// Система ИИ-агента для приложения Flutter.
///
/// Целиком: [AgentSystem] и панель [AgentPanel] — агенты по Agent Client
/// Protocol и модели по ключу API в одном месте, с инструментами приложения.
/// [AcpBridge] пускает к агенту на ПК планшет, [AppControl] даёт вызывать
/// инструменты приложения снаружи, [screenshotTool] показывает агенту окно.
///
/// Только чат по ключу API: [AgentChatController] и [AgentChatView].
library;

export 'src/acp/acp_client.dart' show AcpAppInfo, AcpAuthMethod, AcpClient, AcpClientDelegate, asJson, asJsonList;
export 'src/acp/agent_bridge.dart' show AcpBridge, kBridgePort;
export 'src/acp/agent_config.dart' hide parseRegistry, launchEnv, resolveCommand;
export 'src/acp/agent_items.dart';
export 'src/acp/agent_panel.dart' hide AgentItemView;
export 'src/acp/agent_settings.dart';
export 'src/acp/agent_system.dart' hide runInConsole;
export 'src/acp/app_control.dart';
export 'src/acp/chat_history.dart' show AgentChatHistory, ChatGroup, SavedChat;
export 'src/acp/chat_history_view.dart';
export 'src/acp/json_rpc.dart';
export 'src/acp/mcp_server.dart' show McpEndpoint, McpHandler, McpHttpServer, McpQueue;
export 'src/acp/store.dart';
export 'src/acp/terminals.dart';
export 'src/acp/transports.dart' show StdioChannel, WebSocketChannel;
export 'src/acp/ui_kit.dart' show AgentUi;
export 'src/api.dart';
export 'src/chat_view.dart' show AgentChatView, ChatAttachment;
export 'src/connection.dart';
export 'src/connection_form.dart';
export 'src/controller.dart';
export 'src/dialogs.dart' show ChatDialogBuilder, showChatDialog;
export 'src/markdown.dart' show ChatMarkdown, ChatCode;
export 'src/message.dart';
export 'src/model_picker.dart';
export 'src/models.dart';
export 'src/window_shot.dart';
