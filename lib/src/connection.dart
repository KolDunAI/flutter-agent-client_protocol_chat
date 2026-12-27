import 'package:flutter/foundation.dart';

import 'models.dart';

/// Готовый сервис с OpenAI-совместимым API.
@immutable
class ChatProvider {
  const ChatProvider(this.id, this.name, this.baseUrl, {this.keyUrl, this.needsKey = true, this.modelHint = ''});
  final String id;
  final String name;
  final String baseUrl;

  /// Страница, где человек получает ключ.
  final String? keyUrl;
  final bool needsKey;
  final String modelHint;

  static const openRouter = ChatProvider(
    'openrouter',
    'OpenRouter',
    'https://openrouter.ai/api/v1',
    keyUrl: 'https://openrouter.ai/keys',
    modelHint: 'z-ai/glm-5.3:free',
  );
  static const openAi = ChatProvider(
    'openai',
    'OpenAI',
    'https://api.openai.com/v1',
    keyUrl: 'https://platform.openai.com/api-keys',
  );

  /// Любой другой адрес: Ollama, LM Studio, vLLM, DeepSeek, Groq…
  static const custom = ChatProvider('custom', 'Свой адрес', '', needsKey: false);

  static const all = [openRouter, openAi, custom];
  /// Чей это ключ, если видно по началу; null — непонятно.
  static ChatProvider? byKey(String key) {
    final k = ChatConnection.cleanKey(key);
    if (k.startsWith('sk-or-')) return openRouter;
    return k.startsWith('sk-proj-') || k.startsWith('sk-svcacct-') ? openAi : null;
  }

  static ChatProvider byId(String? id) => all.firstWhere((p) => p.id == id, orElse: () => custom);
}

/// Чем подключаться: адрес, ключ, название модели.
@immutable
class ChatConnection {
  const ChatConnection({
    this.providerId = 'openrouter',
    this.baseUrl = 'https://openrouter.ai/api/v1',
    this.apiKey = '',
    this.model = '',
    this.vision,
    this.tools,
    this.contextLength,
  });

  final String providerId;
  final String baseUrl;
  final String apiKey;
  final String model;

  /// Умеет ли модель смотреть картинки и вызывать инструменты; null — неизвестно.
  final bool? vision;
  final bool? tools;
  final int? contextLength;

  ChatProvider get provider => ChatProvider.byId(providerId);
  bool get isReady => model.isNotEmpty && baseUrl.isNotEmpty && (apiKey.isNotEmpty || !provider.needsKey);
  bool get isFree => providerId == 'openrouter' && ModelInfo.freeId(model);

  /// Та же связь с другой моделью; свойства берутся из [info].
  ChatConnection withModel(String id, [ModelInfo? info]) => ChatConnection(
    providerId: providerId,
    baseUrl: baseUrl,
    apiKey: apiKey,
    model: id,
    vision: info?.vision,
    tools: info?.tools,
    contextLength: info?.context,
  );

  /// Без ключа — [includeKey] false: для журналов и обмена настройками.
  Map<String, Object?> toJson({bool includeKey = true}) => {
    'provider': providerId,
    'baseUrl': baseUrl,
    if (includeKey && apiKey.isNotEmpty) 'key': apiKey,
    'model': model,
    'vision': ?vision,
    'tools': ?tools,
    'context': ?contextLength,
  };

  static ChatConnection? fromJson(Object? j) {
    if (j is! Map || j['baseUrl'] is! String) return null;
    return ChatConnection(
      providerId: '${j['provider'] ?? 'custom'}',
      baseUrl: j['baseUrl'] as String,
      apiKey: '${j['key'] ?? ''}',
      model: '${j['model'] ?? ''}',
      // «не видит» верно только из каталога OpenRouter: для других сервисов
      // прежняя форма писала так всем, у кого не отметили галочку
      vision: j['vision'] == false && j['provider'] != 'openrouter' ? null : j['vision'] as bool?,
      tools: j['tools'] as bool?,
      contextLength: (j['context'] as num?)?.toInt(),
    );
  }

  /// Ключ без того, что цепляется при копировании: пробелов, переносов,
  /// невидимых символов, кавычек и слова Bearer.
  static String cleanKey(String s) => s
      .replaceFirst(RegExp(r'^\s*(Authorization:\s*)?Bearer\s+', caseSensitive: false), '')
      .replaceAll(RegExp('[\\s\u0000-\u001F\u007F-\u00A0\u00AD\u200B-\u200F\u2028-\u202F\u2060-\u2069\uFEFF"\'`«»“”‘’]'), '');

  /// Что с ключом заведомо не так; null — на вид годится.
  String? get keyProblem {
    final k = cleanKey(apiKey);
    if (k.isEmpty) return null;
    if (k.contains('...') || RegExp('[…*•]').hasMatch(k)) {
      return 'Это сокращённый ключ из списка. Целиком сервис показывает его один раз, при создании: создайте новый и скопируйте.';
    }
    if (RegExp(r'[^\x21-\x7E]').hasMatch(k)) return 'В ключе лишние символы: скопируйте его ещё раз';
    final own = ChatProvider.byKey(k);
    if (own != null && providerId != 'custom' && own.id != providerId) {
      return 'Это ключ ${own.name}, а выбран сервис ${provider.name}';
    }
    return null;
  }

  /// Ключ в текст не попадает.
  @override
  String toString() => 'ChatConnection($baseUrl, $model)';

  /// Приводит введённый адрес к виду `https://host/v1`; null — это не адрес.
  static String? normalizeUrl(String input) {
    var s = input.trim();
    if (s.isEmpty) return null;
    if (!s.contains('://')) {
      final host = s.split(RegExp('[/:]')).first;
      s = '${isLocalHost(host) ? 'http' : 'https'}://$s';
    }
    final u = Uri.tryParse(s);
    if (u == null || u.host.isEmpty || !(u.isScheme('http') || u.isScheme('https')) || u.userInfo.isNotEmpty) return null;
    var path = u.path.replaceFirst(RegExp(r'/+$'), '');
    path = path.replaceFirst(RegExp(r'/(chat/completions|models)$'), '');
    if (path.isEmpty) path = '/v1';
    return Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null, path: path).toString();
  }

  static bool isLocalHost(String h) =>
      h == 'localhost' ||
      h.endsWith('.local') ||
      RegExp(r'^(127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)').hasMatch(h);

  /// Ключ уйдёт по сети открытым текстом.
  bool get sendsKeyInClear {
    final u = Uri.tryParse(baseUrl);
    return apiKey.isNotEmpty && u != null && u.isScheme('http') && u.host != 'localhost' && !u.host.startsWith('127.');
  }
}
