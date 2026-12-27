import 'package:material_ui/material_ui.dart';

/// Обёртка окна: приложение может подставить свой стиль.
typedef ChatDialogBuilder = Widget Function(BuildContext context, String title, Widget child);

/// Показать [child] в окне приложения или в обычном [Dialog].
Future<T?> showChatDialog<T>(BuildContext context, String title, Widget child, {ChatDialogBuilder? builder}) =>
    showDialog<T>(
      context: context,
      builder: (ctx) =>
          builder?.call(ctx, title, child) ??
          Dialog(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 8),
                    child,
                  ],
                ),
              ),
            ),
          ),
    );
