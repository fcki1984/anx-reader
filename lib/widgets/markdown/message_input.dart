import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/markdown/markdown_input.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The chat and thought composers share the same soft-keyboard action and
/// hardware shortcuts. A newline in pasted Markdown is never a submit action.
class MessageInput extends StatelessWidget {
  const MessageInput({
    super.key,
    required this.controller,
    required this.decoration,
    required this.onSend,
    this.focusNode,
    this.maxLines = 5,
    this.style,
    this.readOnly = false,
  });

  final MarkdownInputController controller;
  final InputDecoration decoration;
  final VoidCallback onSend;
  final FocusNode? focusNode;
  final int maxLines;
  final TextStyle? style;
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    final enterSends = Prefs().enterSendsMessage;
    return Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) {
        final key = event.logicalKey;
        if (key != LogicalKeyboardKey.enter &&
            key != LogicalKeyboardKey.numpadEnter) {
          return KeyEventResult.ignored;
        }
        final keyboard = HardwareKeyboard.instance;
        final value = controller.value;
        if (!value.composing.isCollapsed ||
            keyboard.isAltPressed ||
            keyboard.isMetaPressed ||
            keyboard.isControlPressed) {
          // Let the IME confirm a candidate without submitting this message.
          return KeyEventResult.skipRemainingHandlers;
        }
        if (event is KeyDownEvent && !readOnly) {
          if (keyboard.isShiftPressed != enterSends) {
            onSend();
          } else {
            // Operate in visible offsets so editing in a heading keeps its
            // Markdown prefix. The controller also updates the saved draft.
            final range = value.selection.isValid
                ? value.selection
                : TextSelection.collapsed(offset: value.text.length);
            controller.value = TextEditingValue(
              text: range.textBefore(value.text) +
                  '\n' +
                  range.textAfter(value.text),
              selection: TextSelection.collapsed(offset: range.start + 1),
            );
          }
        }
        return KeyEventResult.handled;
      },
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        style: style,
        readOnly: readOnly,
        minLines: 1,
        maxLines: maxLines,
        keyboardType: TextInputType.multiline,
        textInputAction:
            enterSends ? TextInputAction.send : TextInputAction.newline,
        onSubmitted: enterSends && !readOnly ? (_) => onSend() : null,
        decoration: decoration.copyWith(
          suffixIconConstraints:
              const BoxConstraints(minWidth: 0, minHeight: 0),
          suffixIcon: MarkdownSourceButton(controller),
        ),
      ),
    );
  }
}
