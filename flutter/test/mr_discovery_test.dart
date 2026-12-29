import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mr_desk_discovery.dart';
import 'package:flutter_hbb/desktop/widgets/mr_technician_chrome.dart';

void main() {
  test('Discovery fills the fifth slot without resizing existing cards', () {
    expect(mrDeskDiscoveryWidth(1380, 236), 388);
    expect(mrDeskDiscoveryWidth(1232, 236), 240);
    expect(mrDeskDiscoveryWidth(1000, 236), 236);
    expect(mrDeskDiscoveryWidth(200, 200), 200);
  });

  testWidgets('Discovery opens a single local tab, preserves home and remote tabs',
      (tester) async {
    for (final brightness in Brightness.values) {
      var opened = false, selected = false;
      var activations = 0;
      const remote = MrDeskSession(1, '123456');
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: Scaffold(body: StatefulBuilder(builder: (context, setState) {
          void open() => setState(() { opened = true; selected = true; });
          return Column(children: [
            SizedBox(height: 36, child: MrDeskSessionHeader(
              sessions: const [remote],
              placeholder: TextButton(onPressed: () => setState(() => selected = false),
                child: const Text('Nova sessão')),
              labelFor: (session) => session.peerId,
              onActivate: (_) => activations++,
              newWindowEnabled: true, onOpen: () async {},
              dragArea: const SizedBox.expand(),
              localTab: opened ? MrDeskDiscoveryTab(selected: selected,
                onSelect: open, onClose: () => setState(() {
                  opened = false; selected = false;
                })) : null,
            )),
            Expanded(child: IndexedStack(index: selected ? 1 : 0,
              sizing: StackFit.expand, children: [
                Center(child: SizedBox(width: 388, height: 196,
                  child: MrDeskDiscoveryCard(onOpen: open))),
                if (opened) const MrDeskDiscoveryPage(),
              ])),
          ]);
        })),
      ));
      await tester.pumpAndSettle();
      expect(find.text('123456'), findsOneWidget);
      expect(find.byType(MrDeskDiscoveryTab), findsNothing);
      await tester.tap(find.text('Saiba mais'));
      await tester.pumpAndSettle();
      expect(find.byType(MrDeskDiscoveryTab), findsOneWidget);
      expect(find.text('Bem-vindo ao MRDesk'), findsOneWidget);
      expect(find.text('Acesso remoto'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('123456'), findsOneWidget);
      await tester.tap(find.text('123456'));
      expect(activations, 1);

      await tester.ensureVisible(find.text('Log in'));
      await tester.tap(find.text('Log in'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Nenhuma credencial'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);

      await tester.tap(find.text('Nova sessão'));
      await tester.pumpAndSettle();
      expect(find.text('Saiba mais').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Saiba mais'));
      await tester.pumpAndSettle();
      expect(find.byType(MrDeskDiscoveryTab), findsOneWidget);
      await tester.tap(find.byTooltip('Fechar Discovery'));
      await tester.pumpAndSettle();
      expect(find.byType(MrDeskDiscoveryPage), findsNothing);
      expect(find.byType(MrDeskDiscoveryTab), findsNothing);
      expect(find.text('123456'), findsOneWidget);
      expect(find.text('Saiba mais').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('bundled Discovery paint artwork is readable and fits both themes',
      (tester) async {
    await tester.runAsync(() async {
      final asset = await rootBundle.load(mrDeskDiscoveryPaintAsset);
      expect(asset.lengthInBytes, greaterThan(0));
    });
    for (final brightness in Brightness.values) {
      for (final width in [236.0, 388.0]) {
        var taps = 0;
        await tester.pumpWidget(MaterialApp(theme: ThemeData(brightness: brightness),
          home: Scaffold(body: Center(child: SizedBox(width: width, height: 196,
            child: MrDeskDiscoveryCard(onOpen: () => taps++),
          ))),
        ));
        await tester.pumpAndSettle();
        expect(find.byWidgetPredicate((widget) => widget is Image &&
            widget.image == const AssetImage(mrDeskDiscoveryPaintAsset)), findsOneWidget);
        await tester.tap(find.text('Saiba mais'));
        expect(taps, 1);
        expect(tester.takeException(), isNull);
      }
    }
  });
}
