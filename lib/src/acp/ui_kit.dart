/// Мелкие части интерфейса панели агента.
library;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../dialogs.dart';

/// Тексты и окна панели, которые приложение подстраивает под себя.
class AgentUi {
  const AgentUi({
    this.dialogBuilder,
    this.openUrl,
    this.introText = 'Агент работает с тем, что открыто в приложении. Чем подключиться?',
    this.emptyText = 'Напишите, что нужно сделать.',
    this.suggestions = const [],
    this.hint = 'Что сделать?',
    this.autoApproveTitle = 'Выполнять действия в приложении без вопросов',
    this.autoApproveNote = 'Касается только инструментов приложения. Об остальном агент спрашивает по своему режиму.',
  });

  /// Своё оформление окон; null — обычный [Dialog].
  final ChatDialogBuilder? dialogBuilder;

  /// Открыть адрес в браузере (например, через `url_launcher`). Человек перед
  /// этим видит полный адрес и подтверждает. null — адрес можно скопировать.
  final Future<bool> Function(Uri url)? openUrl;

  /// До первого подключения.
  final String introText;

  /// Пустой разговор и примеры запросов.
  final String emptyText;
  final List<String> suggestions;
  final String hint;

  /// Переключатель [AgentSystem.autoApproveTools] в настройках.
  final String autoApproveTitle, autoApproveNote;

  Future<T?> show<T>(BuildContext context, String title, Widget child) =>
      showChatDialog<T>(context, title, Material(type: MaterialType.transparency, child: child), builder: dialogBuilder);

  /// Вопрос с двумя ответами.
  Future<bool> confirm(BuildContext context, String title, Widget body, String yes) async =>
      await show<bool>(
        context,
        title,
        Builder(
          builder: (ctx) => DialogBody(
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(yes)),
            ],
            content: [body],
          ),
        ),
      ) ??
      false;

  /// Открыть ссылку только после показа полного адреса.
  Future<bool> openLink(BuildContext context, Uri url) async {
    if (!url.isScheme('http') && !url.isScheme('https')) return false;
    final open = openUrl;
    final ok = await confirm(
      context,
      'Открыть ${url.host}?',
      SelectableText('$url'),
      open == null ? 'Скопировать адрес' : 'Открыть в браузере',
    );
    if (!ok) return false;
    if (open != null) return open(url);
    await Clipboard.setData(ClipboardData(text: '$url'));
    return true;
  }
}

/// Содержимое окна и кнопки под ним.
class DialogBody extends StatelessWidget {
  const DialogBody({super.key, required this.content, required this.actions});
  final List<Widget> content, actions;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ...content,
      const SizedBox(height: 12),
      Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 6, children: actions),
    ],
  );
}

/// Заголовок раздела в окне.
class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14, bottom: 4),
    child: Text(text, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
  );
}

/// Кнопка-значок или, с [label], кнопка во всю ширину.
class AgentButton extends StatelessWidget {
  const AgentButton({
    super.key,
    required this.icon,
    required this.tooltip,
    this.label,
    this.primary = false,
    required this.onPressed,
  });
  final IconData icon;
  final String tooltip;
  final String? label;
  final bool primary;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final l = label;
    if (l == null) {
      return primary
          ? IconButton.filled(onPressed: onPressed, tooltip: tooltip, icon: Icon(icon))
          : IconButton(onPressed: onPressed, tooltip: tooltip, icon: Icon(icon, size: 20));
    }
    final text = Text(l, maxLines: 1, overflow: TextOverflow.ellipsis);
    return Tooltip(
      message: tooltip,
      child: primary
          ? FilledButton.icon(onPressed: onPressed, icon: Icon(icon, size: 18), label: text)
          : FilledButton.tonalIcon(onPressed: onPressed, icon: Icon(icon, size: 18), label: text),
    );
  }
}

/// Строка меню; без [value] — заголовок группы.
class MenuItem {
  const MenuItem({required String this.value, required this.label, this.checked = false});
  const MenuItem.header(this.label) : value = null, checked = false;
  final String? value;
  final String label;
  final bool checked;
}

/// Меню у виджета [context].
Future<String?> showAgentMenu(BuildContext context, List<MenuItem> items) {
  final box = context.findRenderObject()! as RenderBox;
  final all = Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
  return showMenu<String>(
    context: context,
    position: RelativeRect.fromRect(
      box.localToGlobal(Offset.zero, ancestor: all) & box.size,
      Offset.zero & all.size,
    ),
    items: [
      for (final i in items)
        i.value == null
            ? PopupMenuItem<String>(
                enabled: false,
                height: 32,
                child: Text(i.label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
              )
            : CheckedPopupMenuItem<String>(value: i.value, checked: i.checked, child: Text(i.label)),
    ],
  );
}
