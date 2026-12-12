import 'package:provider/provider.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import 'window.dart';
import 'ui/common/window_command_error.dart';
import 'window_entry.dart';
import 'window_registry.dart';
import 'window_manager.dart';

class DefaultWindowToolbar extends StatelessWidget {
  const DefaultWindowToolbar({super.key});

  @override
  Widget build(BuildContext context) {
    final entry = context.watch<WindowEntry>();
    final callbacks = TitlebarDragCallbacks.of(context);

    final manager = WindowManager.of(context)!;
    final isFocused = context.watch<WindowRegistry>().focusedEntry == entry;

    void maximize(bool value) {
      manager.requestFocus(entry);
      reportWindowCommand(
          'maximize', entry.id, manager.requestMaximized(entry.id, value));
    }

    return HeaderBar(
      title: entry.title,
      isActive: isFocused,
      isDraggable: true,
      isMinimizable: true,
      isMaximizable: !entry.maximized,
      isRestorable: entry.maximized,
      isClosable: true,
      onDragStart: (_, p0) => callbacks?.onDragStart(p0),
      onDrag: (_, p0) => callbacks?.onDrag(p0),
      onDragEnd: (_, p0) => callbacks?.onDragEnd(p0),
      onMinimize: (_) => reportWindowCommand(
          'minimize', entry.id, manager.requestMinimize(entry.id)),
      onMaximize: (_) => maximize(true),
      onRestore: (_) => maximize(false),
      onClose: (_) => reportWindowCommand(
          'close', entry.id, manager.requestClose(entry.id)),
    );
  }
}
