import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mr_desk_discovery.dart';

void main() {
  test('Discovery fills the fifth slot without resizing existing cards', () {
    expect(mrDeskDiscoveryWidth(1380, 236), 388);
    expect(mrDeskDiscoveryWidth(1232, 236), 240);
    expect(mrDeskDiscoveryWidth(1000, 236), 236);
    expect(mrDeskDiscoveryWidth(200, 200), 200);
  });

  testWidgets('Discovery opens MRDesk information and safe login availability',
      (tester) async {
    for (final brightness in Brightness.values) {
      for (final width in [236.0, 388.0]) {
        await tester.pumpWidget(MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(body: Center(child: SizedBox(
            width: width, height: 196, child: const MrDeskDiscoveryCard(),
          ))),
        ));
        await tester.pumpAndSettle();
        expect(find.text('MRDesk 1'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Saiba mais'));
        await tester.pumpAndSettle();
        expect(find.text('Discovery MRDesk 1'), findsOneWidget);
        expect(find.text('Acesso remoto'), findsOneWidget);
        expect(find.text('Log in'), findsOneWidget);
        await tester.tap(find.text('Log in'));
        await tester.pumpAndSettle();
        expect(find.text('Login MRDesk indisponível'), findsOneWidget);
        expect(find.byType(TextField), findsNothing);
        await tester.tap(find.text('Entendi'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Fechar'));
        await tester.pumpAndSettle();
        expect(find.text('Saiba mais'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
  });
}
