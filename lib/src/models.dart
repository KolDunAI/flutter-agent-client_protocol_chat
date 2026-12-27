import 'package:flutter/foundation.dart';

import 'api.dart';
import 'connection.dart';

enum ModelKind { free, paid, unknown }

/// Модель из каталога сервиса.
@immutable
class ModelInfo {
  const ModelInfo(
    this.id, {
    this.name = '',
    this.kind = ModelKind.unknown,
    this.vision,
    this.tools,
    this.context,
    this.promptPrice,
    this.completionPrice,
  });

  final String id;
  final String name;
  final ModelKind kind;
  final bool? vision;
  final bool? tools;
  final int? context;

  /// Доллары за один токен; null — цена неизвестна или зависит от запроса.
  final double? promptPrice, completionPrice;

  static bool freeId(String id) => id.endsWith(':free') || id == 'openrouter/free';

  /// Разбор записи `/models`; null — модель не для чата.
  /// Поля сверх `id` есть у OpenRouter, у остальных чаще только `id`.
  static ModelInfo? parse(Object? j, {String providerId = 'custom'}) {
    if (j is! Map || j['id'] is! String) return null;
    final id = j['id'] as String;
    final arch = j['architecture'] is Map ? j['architecture'] as Map : const {};
    final out = arch['output_modalities'], input = arch['input_modalities'];
    // музыка, картинки, эмбеддинги — не чат
    if (out is List && !out.contains('text')) return null;
    if (out is List && out.contains('audio')) return null;
    final ends = j['endpoints'];
    if (ends is List && ends.isNotEmpty && !ends.any((e) => '$e'.endsWith('/chat/completions'))) return null;
    if (out == null && _notChat.hasMatch(id)) return null;

    double? price(Object? v) {
      final n = double.tryParse('$v');
      return n == null || n < 0 ? null : n; // у маршрутизаторов цена «-1»: зависит от запроса
    }

    final pr = j['pricing'] is Map ? j['pricing'] as Map : null;
    final p = price(pr?['prompt']), c = price(pr?['completion']);
    final ModelKind kind;
    if (freeId(id) || (pr != null && p == 0 && c == 0)) {
      kind = ModelKind.free;
    } else if (pr != null || providerId == 'openai') {
      kind = ModelKind.paid;
    } else {
      kind = ModelKind.unknown;
    }
    final params = j['supported_parameters'];
    return ModelInfo(
      id,
      name: '${j['name'] ?? ''}',
      kind: kind,
      vision: input is List ? input.contains('image') : null,
      tools: params is List ? params.contains('tools') : null,
      context: (j['context_length'] as num?)?.toInt(),
      promptPrice: p,
      completionPrice: c,
    );
  }

  static final _notChat = RegExp(
    r'embed|whisper|tts|dall-e|moderation|realtime|transcribe|gpt-image|chatgpt-image|sora|gpt-audio|^(babbage|davinci)|rerank',
    caseSensitive: false,
  );
}

/// Каталог моделей сервиса с памятью на 10 минут.
class ModelCatalog {
  ModelCatalog._();
  static const _ttl = Duration(minutes: 10);
  static final _cache = <String, (DateTime, List<ModelInfo>)>{};

  @visibleForTesting
  static void clear() => _cache.clear();

  static String _key(ChatConnection c) => '${c.baseUrl}|${c.apiKey.hashCode}';

  static Future<List<ModelInfo>> load(ChatConnection c, {bool refresh = false, HttpFactory? http}) async {
    final hit = _cache[_key(c)];
    if (!refresh && hit != null && DateTime.now().difference(hit.$1) < _ttl) return hit.$2;
    final list = await ChatApi(c, http: http).models();
    _cache[_key(c)] = (DateTime.now(), list);
    return list;
  }

  /// Запасной список OpenRouter на случай, когда каталог не загрузился.
  /// Бесплатные модели там часто меняются, поэтому главный источник — живой каталог.
  static const fallback = [
    ModelInfo('openrouter/free', name: 'Любая бесплатная', kind: ModelKind.free),
    ModelInfo('z-ai/glm-5.3:free', name: 'GLM 5.3', kind: ModelKind.free, vision: false, tools: true, context: 1048576),
    ModelInfo(
      'prime-intellect/intellect-4:free',
      name: 'INTELLECT-4',
      kind: ModelKind.free,
      vision: false,
      tools: true,
      context: 1048576,
    ),
    ModelInfo(
      'nvidia/nemotron-3.5-super-vl:free',
      name: 'Nemotron 3.5 Super VL',
      kind: ModelKind.free,
      vision: true,
      tools: true,
      context: 1000000,
    ),
    ModelInfo(
      'google/gemma-4-31b-it:free',
      name: 'Gemma 4 31B',
      kind: ModelKind.free,
      vision: true,
      tools: true,
      context: 262144,
    ),
  ];
}
