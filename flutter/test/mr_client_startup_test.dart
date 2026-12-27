import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/desktop/widgets/mr_client_startup.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late bool enabled;
  late List<bool> writes;

  setUp(() {
    enabled = false;
    writes = [];
    messenger.setMockMethodCallHandler(mrClientStartupChannel, (call) async {
      if (call.method == 'setEnabled') {
        enabled = call.arguments as bool;
        writes.add(enabled);
      } else if (call.method == 'startInTray') {
        return enabled;
      } else if (call.method != 'status') {
        throw MissingPluginException();
      }
      return {
        'status': enabled ? 'enabled' : 'disabled',
        'path': r'C:\MRDesk-Cliente.exe',
      };
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(mrClientStartupChannel, null);
  });

  Future<void> openSettings(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: MrClientStartupSetting()),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('default off and cancel do not register startup', (tester) async {
    await openSettings(tester);
    expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        false,
      );
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        false,
      );
  });

  testWidgets('explicit consent registers and opt-out removes', (tester) async {
    await openSettings(tester);
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ativar'));
    await tester.pumpAndSettle();
    expect(writes, [true]);
    expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        true,
      );
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    expect(writes, [true, false]);
    expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        false,
      );
  });

  test('manual close never changes logon or requests autostart', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(mrClientStartupChannel, (call) async {
      calls.add(call.method);
      return true;
    });
    expect(await hideMrClientToTray(), isTrue);
    expect(await hideMrClientToTray(), isTrue);
    expect(calls, ['hideToTray', 'hideToTray']);
  });

  test('tray failure and unavailable channel are distinct', () async {
    messenger.setMockMethodCallHandler(mrClientStartupChannel, (_) async => false);
    expect(await hideMrClientToTray(), isFalse);
    messenger.setMockMethodCallHandler(mrClientStartupChannel, (_) async {
      throw PlatformException(code: 'tray');
    });
    expect(await hideMrClientToTray(), isFalse);
    messenger.setMockMethodCallHandler(mrClientStartupChannel, null);
    expect(await hideMrClientToTray(), isNull);
  });

  test('background launch requires affirmative native response', () async {
    expect(await requestMrClientTrayStart(), false);
    enabled = true;
    expect(await requestMrClientTrayStart(), true);
    messenger.setMockMethodCallHandler(mrClientStartupChannel, (call) async {
      throw PlatformException(code: 'startup');
    });
    expect(await requestMrClientTrayStart(), false);
  });
}
