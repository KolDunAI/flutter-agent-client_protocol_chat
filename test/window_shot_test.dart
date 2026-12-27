// Снимок окна: ключи закрыты, свёрнутое окно не снимается.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:agent_client_protocol_chat/agent_client_protocol_chat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  Future<WindowShot> shoot(WidgetTester t) async {
    WindowShot? r;
    Object? err;
    await t.runAsync(() async {
      unawaited(captureWindow(maxSide: 200).then<void>((v) => r = v, onError: (Object e) => err = e));
    });
    for (var i = 0; i < 100 && r == null && err == null; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (err != null) throw err!;
    return r!;
  }

  testWidgets('ключ закрыт на снимке и снова виден после него', (t) async {
    t.view.physicalSize = const Size(200, 100);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const red = Color(0xFFFF0000);
    await t.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: WindowShotRoot(
          child: Row(
            children: [
              SizedBox(
                width: 100,
                height: 100,
                child: HiddenOnShot(
                  child: ColoredBox(color: red, child: SizedBox.expand()),
                ),
              ),
              SizedBox(width: 100, height: 100, child: ColoredBox(color: red)),
            ],
          ),
        ),
      ),
    );
    final s = await shoot(t);
    expect(s.window, const Size(200, 100));
    late ByteData px;
    await t.runAsync(() async {
      final c = await ui.instantiateImageCodec(s.png);
      px = (await (await c.getNextFrame()).image.toByteData())!;
    });
    expect(px.getUint32((50 * 200 + 50) * 4), 0x808080FF);
    expect(px.getUint32((50 * 200 + 150) * 4), 0xFF0000FF);
    await t.pump();
    final cover = t.widget<DecoratedBox>(
      find.descendant(of: find.byType(HiddenOnShot), matching: find.byType(DecoratedBox)),
    );
    expect((cover.decoration as BoxDecoration).color, isNull);
  });

  testWidgets('поле ключа API закрывается само', (t) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: ConnectionForm(onSubmit: (_) {})),
        ),
      ),
    );
    expect(
      find.ancestor(of: find.byKey(const ValueKey('chatKey')), matching: find.byType(HiddenOnShot)),
      findsOneWidget,
    );
  });

  testWidgets('инструмент: часть окна и ошибка в region', (t) async {
    t.view.physicalSize = const Size(200, 100);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      WindowShotRoot(
        child: MaterialApp(home: ColoredBox(color: const Color(0xFF00FF00))),
      ),
    );
    ToolOutput? out;
    await t.runAsync(() async {
      unawaited(
        screenshotTool()
            .run({
              'region': {'x': 150, 'y': 0, 'width': 100, 'height': 50},
              'max_size': 200,
            })
            .then<void>((v) => out = v),
      );
    });
    for (var i = 0; i < 100 && out == null; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 40));
    }
    expect(out!.images, hasLength(1));
    expect((jsonDecode(out!.text) as Map)['region'], {'x': 150, 'y': 0, 'width': 50, 'height': 50});
    await expectLater(screenshotTool().run({'region': 'всё'}), throwsArgumentError);
  });

  testWidgets('нет окна — понятная ошибка', (t) async {
    await t.pumpWidget(const SizedBox());
    await expectLater(shoot(t), throwsA(isA<StateError>()));
  });
}
