// Живой каталог OpenRouter, без ключа: --dart-define=LIVE=true
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';

void main() {
  const live = bool.fromEnvironment('LIVE');
  test('каталог OpenRouter', skip: !live, () async {
    HttpOverrides.global = null;
    final all = await ModelCatalog.load(const ChatConnection());
    final free = all.where((m) => m.kind == ModelKind.free).toList();
    // ignore: avoid_print
    print('бесплатных ${free.length}, платных ${all.length - free.length}\n${free.map((m) => m.id).join('\n')}');
    expect(free, isNotEmpty);
    expect(all.length, greaterThan(free.length));
    for (final f in ModelCatalog.fallback) {
      expect(all.map((m) => m.id), contains(f.id), reason: 'запасной список устарел');
    }
  });
  test('неверный ключ даёт понятную ошибку', skip: !live, () async {
    HttpOverrides.global = null;
    await expectLater(
      const ChatConnection(apiKey: 'sk-or-v1-invalid').let((c) => ChatApi(c).checkKey()),
      throwsA(isA<ChatApiException>().having((e) => e.status, 'status', 401)),
    );
  });
}

extension<T> on T {
  R let<R>(R Function(T) f) => f(this);
}
