import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm3/xterm.dart';

void main() {
  testWidgets(
    'resizes and processes reverse scrolling while keeping IME input',
    (tester) async {
      final keyboardOutput = StringBuffer();
      final terminal = Terminal(maxLines: 2000, onOutput: keyboardOutput.write);
      final view = GlobalKey<TerminalViewState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalView(terminal, key: view, deleteDetection: true),
          ),
        ),
      );
      await tester.pump();
      view.currentState!.requestKeyboard();
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);

      tester.view.viewInsets = const FakeViewPadding(bottom: 220);
      addTearDown(tester.view.resetViewInsets);
      await tester.pump();
      terminal.write('\x1b[?1049h\x1b[2;12r\x1b[2;1H');
      for (var line = 0; line < 30; line++) {
        terminal.write('test\x1bM');
      }
      terminal.write('\x1b[r\x1b[?1049l');

      tester.view.resetViewInsets();
      await tester.pump();
      final current = TextEditingValue.fromJSON(
        tester.testTextInput.editingState!,
      );
      final typed = '${current.text}terminal input';
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: typed,
          selection: TextSelection.collapsed(offset: typed.length),
        ),
      );
      await tester.pump();
      expect(keyboardOutput.toString(), contains('terminal input'));
      expect(tester.takeException(), isNull);
    },
  );
}
