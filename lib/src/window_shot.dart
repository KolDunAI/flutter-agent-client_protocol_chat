/// Снимок окна приложения для агента: ровно то, что видит пользователь,
/// вместе с открытыми окнами и меню. Снимается само дерево виджетов,
/// поэтому другие программы поверх окна не мешают и в кадр не попадают.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'message.dart';

final _windowKey = GlobalKey(debugLabel: 'windowShot');
final _covering = ValueNotifier(false);

/// Корень того, что попадает в снимок; в приложении один. Ставьте в
/// `MaterialApp.builder`, чтобы в кадр попадали и окна с меню.
class WindowShotRoot extends StatelessWidget {
  const WindowShotRoot({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => RepaintBoundary(key: _windowKey, child: child);
}

/// Ключи, пароли и ссылки доступа: на время снимка закрываются плашкой.
class HiddenOnShot extends StatelessWidget {
  const HiddenOnShot({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: _covering,
    builder: (_, on, child) => DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(color: on ? const Color(0xFF808080) : null),
      child: child,
    ),
    child: child,
  );
}

class WindowShot {
  const WindowShot(this.png, this.window, this.region, this.scale);
  final Uint8List png;

  /// Размер окна и снятая часть в точках интерфейса.
  final Size window;
  final Rect region;

  /// Пикселей картинки на точку интерфейса.
  final double scale;
}

/// Снимок окна или его части [region] (в точках интерфейса); длинная сторона
/// картинки не больше [maxSide].
Future<WindowShot> captureWindow({Rect? region, int maxSide = 1600}) async {
  await _settle();
  RenderRepaintBoundary target() {
    final r = _windowKey.currentContext?.findRenderObject();
    if (r is! RenderRepaintBoundary || !r.hasSize || r.size.shortestSide < 1) {
      throw StateError('Окно приложения свёрнуто, ещё не нарисовано или не обёрнуто в WindowShotRoot');
    }
    return r;
  }

  target();
  _covering.value = true;
  try {
    // без кадра с плашками снимать нельзя
    if (!await _frame()) {
      throw StateError('Окно приложения сейчас не рисуется (свёрнуто или экран выключен): разверните его и повторите');
    }
    final box = target();
    final all = Offset.zero & box.size;
    final part = region == null ? all : region.intersect(all);
    if (part.width < 1 || part.height < 1) {
      throw ArgumentError('region вне окна: окно ${all.width.round()}×${all.height.round()}');
    }
    // мельче — чётче, но не больше 3 пикселей на точку и 8192 на всё окно
    final scale = [maxSide / part.longestSide, 3.0, 8192 / all.longestSide].reduce(math.min);
    var img = await box.toImage(pixelRatio: scale);
    try {
      if (part != all) {
        final w = math.max(1, (part.width * scale).round()), h = math.max(1, (part.height * scale).round());
        final rec = ui.PictureRecorder();
        Canvas(rec).drawImage(img, -part.topLeft * scale, Paint());
        final pic = rec.endRecording();
        final cut = await pic.toImage(w, h);
        pic.dispose();
        img.dispose();
        img = cut;
      }
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      return WindowShot(data!.buffer.asUint8List(), all.size, part, scale);
    } finally {
      img.dispose();
    }
  } finally {
    _covering.value = false;
  }
}

Future<bool> _frame() async {
  final b = SchedulerBinding.instance;
  final done = Completer<bool>();
  b.addPostFrameCallback((_) {
    if (!done.isCompleted) done.complete(true);
  });
  b.scheduleForcedFrame();
  return done.future.timeout(const Duration(seconds: 2), onTimeout: () => false);
}

/// Даёт закончиться анимациям и перерисовке после правки, но не ждёт
/// бесконечных индикаторов.
Future<void> _settle() async {
  final b = SchedulerBinding.instance;
  var quiet = 0;
  for (var i = 0; i < 30 && quiet < 4; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    quiet = b.hasScheduledFrame || b.transientCallbackCount > 0 ? 0 : quiet + 1;
  }
}

double _r(double v) => (v * 1000).round() / 1000;

/// Инструмент `screenshot`. Выполняется без вопроса, а картинка уходит
/// агенту и его сервису: оборачивайте секреты в [HiddenOnShot].
AgentTool screenshotTool() => AgentTool(
  name: 'screenshot',
  readOnly: true,
  title: (_) => 'Смотрит на окно',
  description:
      'Скриншот окна приложения, как его видит пользователь, вместе с открытыми окнами и меню. '
      'region увеличивает часть окна. Ключи и пароли закрыты серым.',
  parameters: const {
    'type': 'object',
    'properties': {
      'region': {
        'type': 'object',
        'description': 'часть окна в точках интерфейса (размер окна есть в ответе); без неё — всё окно',
        'properties': {
          'x': {'type': 'number'},
          'y': {'type': 'number'},
          'width': {'type': 'number'},
          'height': {'type': 'number'},
        },
        'required': ['x', 'y', 'width', 'height'],
      },
      'max_size': {
        'type': 'integer',
        'description': 'длинная сторона картинки в пикселях, 200–4000 (по умолчанию 1600)',
      },
    },
  },
  run: (a) async {
    Rect? region;
    if (a['region'] case final Map<Object?, Object?> m) {
      double n(String k) => m[k] is num ? (m[k]! as num).toDouble() : throw ArgumentError('region.$k: нужно число');
      region = Rect.fromLTWH(n('x'), n('y'), n('width'), n('height'));
    } else if (a['region'] != null) {
      throw ArgumentError('region: нужен объект {x, y, width, height}');
    }
    final size = a['max_size'] ?? 1600;
    if (size is! num) throw ArgumentError('max_size: нужно число');
    final s = await captureWindow(region: region, maxSide: size.toInt().clamp(200, 4000));
    return ToolOutput(
      const JsonEncoder.withIndent(' ').convert({
        'window': {'width': _r(s.window.width), 'height': _r(s.window.height)},
        'region': {
          'x': _r(s.region.left),
          'y': _r(s.region.top),
          'width': _r(s.region.width),
          'height': _r(s.region.height),
        },
        'pixels_per_point': _r(s.scale),
      }),
      images: [s.png],
    );
  },
);
