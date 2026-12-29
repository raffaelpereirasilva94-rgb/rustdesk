import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/mr_desk_icon_button.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mr_technician_chrome.dart';

void main() {
  test('device identity always uses the formatted remote ID', () {
    const id = '1418504372';
    final named = mrDeskDeviceIdentity(id, hostname: 'desktop-test');
    expect(named.title, '1 418 504 372');
    expect(named.tooltip, 'desktop-test • 1 418 504 372');
    expect(mrDeskDeviceIdentity('914464930').title, '914 464 930');
    expect(mrDeskDeviceIdentity('5100585').tooltip, '5 100 585');
    expect(mrDeskDeviceIdentity('server.example').title, 'server.example');
  });
  test('renamed device uses alias with original connection ID in tooltip', () {
    final alias = mrDeskDeviceIdentity('1418504372',
        alias: 'Cliente', hostname: 'desktop-test');
    expect(alias.title, 'Cliente');
    expect(alias.tooltip, 'Cliente • 1 418 504 372');
    expect(mrDeskDeviceIdentity('1418504372', alias: '01.932.449/0001-50').title,
        '01.932.449/0001-50');
    expect(mrDeskDeviceIdentity('1418504372', alias: '  ').title, '1 418 504 372');
  });

  test('recent search accepts alias, ID and CNPJ with or without punctuation', () {
    const id = '128118149';
    const alias = 'Loja 01.932.449/0001-50';
    for (final query in ['loja', 'LOJA', '01.932.449/0001-50',
        '01932449000150', '932449', '128118149', '128 118 149', '  ']) {
      expect(mrDeskRecentMatches(id, alias, query), isTrue, reason: query);
    }
    expect(mrDeskRecentMatches(id, '01932449000150', '01.932.449/0001-50'), isTrue);
    expect(mrDeskRecentMatches(id, alias, '01932449000151'), isFalse);
    expect(mrDeskRecentMatches(id, alias, 'Outra empresa'), isFalse);
  });

  test('recent history keeps every unique device in native order, including beyond 1000', () {
    final entries = List.generate(1250, (i) => (id: 'id$i', alias: 'Loja $i'));
    entries.add((id: 'id0', alias: 'Duplicate'));
    entries.add((id: '', alias: 'Invalid'));
    final all = mrDeskRecentDevices(entries, idOf: (p) => p.id,
        aliasOf: (p) => p.alias, query: '');
    expect(all.length, 1250);
    expect(all.first, entries.first);
    expect(all.last.id, 'id1249');
    final found = mrDeskRecentDevices(entries, idOf: (p) => p.id,
        aliasOf: (p) => p.alias, query: 'Loja 1249');
    expect(found.single.id, 'id1249');
  });

  testWidgets('recent history builds visible rows lazily in all display modes', (tester) async {
    for (final mode in MrDeskDeviceView.values) {
      var built = 0;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: MrDeskRecentHistory(
        key: ValueKey(mode), mode: mode, itemCount: 1250,
        itemBuilder: (_, i) {
          built++;
          return SizedBox(height: 60, child: Text('Peer $i'));
        },
      ))));
      expect(find.text('Peer 0'), findsOneWidget);
      expect(find.text('Peer 1249'), findsNothing);
      expect(built, lessThan(100));
      expect(tester.takeException(), isNull);
    }
  });

  test('six stable device colors and the news-only slate override', () {
    expect(MrDeskDeviceTone.values.length, 6);
    expect(mrDeskDeviceTone('128118149'), MrDeskDeviceTone.slateBlue);
    expect(mrDeskDeviceTone('162446795'), MrDeskDeviceTone.deepViolet);
    expect(mrDeskDeviceTone('5100585'), MrDeskDeviceTone.petroleumBlue);
    final tones = <MrDeskDeviceTone>{};
    for (var i = 0; i < 100; i++) {
      final id = '1234567$i';
      tones.add(mrDeskDeviceTone(id));
      expect(mrDeskDeviceTone(id, slateOnly: true), MrDeskDeviceTone.slateBlue);
    }
    expect(tones, MrDeskDeviceTone.values.toSet());
    expect(mrDeskDeviceTone('server.example'), MrDeskDeviceTone.slateBlue);
  });

  testWidgets('news discovered cards use slate without changing their layout',
      (tester) async {
    for (final mode in MrDeskDeviceView.values) {
      for (final id in ['162446795', '5100585']) {
        Size? originalSize;
        for (final slate in [false, true]) {
          await tester.pumpWidget(MaterialApp(home: Scaffold(body: Align(
            alignment: Alignment.topLeft, child: SizedBox(
              width: mode == MrDeskDeviceView.list ? 340 : 236,
              child: MrDeskDiscoveredCard(mode: mode, id: id, username: 'Rafael',
                hostname: 'PC', platform: 'Windows', online: true,
                favorite: false, tooltip: id, slateArtwork: slate,
                onTap: () {}, onActions: (_) {}, onFavorite: () {}),
            ),
          ))));
          await tester.pumpAndSettle();
          final card = find.byType(MrDeskDiscoveredCard);
          final artwork = find.descendant(of: card, matching: find.byWidgetPredicate(
            (widget) => widget is CustomPaint && widget.painter is MrDeskDeviceArtwork));
          final painter = tester.widget<CustomPaint>(artwork).painter as MrDeskDeviceArtwork;
          expect(painter.tone, slate ? MrDeskDeviceTone.slateBlue : mrDeskDeviceTone(id));
          originalSize ??= tester.getSize(card);
          expect(tester.getSize(card), originalSize);
          expect(find.byTooltip('Online'), findsOneWidget);
          expect(find.byTooltip('Adicionar aos favoritos'), findsOneWidget);
          expect(find.byTooltip('Mais opções'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      }
    }
  });

  test('discovered platform icons never mislabel an unknown OS as Windows', () {
    expect(MrDeskDiscoveredCard.platformAsset('Windows'), 'assets/win.svg');
    expect(MrDeskDiscoveredCard.platformAsset('Linux'), 'assets/linux.svg');
    expect(MrDeskDiscoveredCard.platformAsset('Mac OS'), 'assets/mac.svg');
    expect(MrDeskDiscoveredCard.platformAsset('Android'), 'assets/android.svg');
    expect(MrDeskDiscoveredCard.platformAsset('WebDesktop'), isNull);
    expect(MrDeskDiscoveredCard.platformAsset(''), isNull);
  });

  testWidgets('discovered cards display user, host, OS, ID and actions in both themes',
      (tester) async {
    var favorites = 0, actions = 0, taps = 0;
    for (final brightness in Brightness.values) {
      for (final mode in MrDeskDeviceView.values) {
        for (final width in mode == MrDeskDeviceView.list ? [340.0, 560.0] : [200.0, 236.0]) {
          await tester.pumpWidget(MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(body: Align(alignment: Alignment.topLeft, child: SizedBox(
              width: width, child: MrDeskDiscoveredCard(
                mode: mode, id: '128118149', username: 'Rafael',
                hostname: 'DESKTOP-TEST', platform: 'Windows', online: true,
                favorite: false, tooltip: '128 118 149',
                onTap: () { taps++; }, onActions: (_) { actions++; },
                onFavorite: () { favorites++; }, onConnect: () {}, onTransfer: () {},
              ),
            ))),
          ));
          await tester.pumpAndSettle();
          expect(find.text('Rafael'), findsOneWidget);
          expect(find.text('DESKTOP-TEST'), findsOneWidget);
          expect(find.text('Windows'), findsOneWidget);
          expect(find.text('128 118 149'), findsOneWidget);
          expect(find.byIcon(Icons.person_rounded), findsOneWidget);
          expect(find.byTooltip('Online'), findsOneWidget);
          expect(find.byTooltip('Adicionar aos favoritos'), findsOneWidget);
          expect(find.byTooltip('Mais opções'), findsOneWidget);
          if (mode == MrDeskDeviceView.list) {
            expect(find.byTooltip('Conectar'), findsOneWidget);
            expect(find.byTooltip('Transferir arquivos'), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
        }
      }
    }
    await tester.tap(find.byTooltip('Adicionar aos favoritos'));
    await tester.tap(find.byTooltip('Mais opções'));
    await tester.tap(find.text('Rafael'));
    expect(favorites, 1);
    expect(actions, 1);
    expect(taps, 1);
  });

  testWidgets('discovered card marks unknown status and missing profile metadata',
      (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Align(
      alignment: Alignment.topLeft, child: SizedBox(width: 236,
        child: MrDeskDiscoveredCard(mode: MrDeskDeviceView.largeIcons,
          id: '123', username: '', hostname: '', platform: '',
          online: false, favorite: true, tooltip: '123',
          onTap: () {}, onActions: (_) {}, onFavorite: () {}),
      ),
    ))));
    expect(find.byTooltip('Offline ou ainda não consultado'), findsOneWidget);
    expect(find.text('Usuário desconhecido'), findsOneWidget);
    expect(find.text('Máquina desconhecida'), findsOneWidget);
    expect(find.text('Sistema desconhecido'), findsOneWidget);
    expect(find.byTooltip('Remover dos favoritos'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('optional profile image keeps the connection badge on its avatar',
      (tester) async {
    final image = MemoryImage(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOQjl8GAAG5ASEphuGVAAAAAElFTkSuQmCC'));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Align(
      alignment: Alignment.topLeft, child: SizedBox(width: 236,
        child: MrDeskDiscoveredCard(mode: MrDeskDeviceView.largeIcons,
          id: '123', username: 'Rafael', hostname: 'PC', platform: 'Windows',
          online: true, favorite: false, tooltip: '123', avatarImage: image,
          onTap: () {}, onActions: (_) {}),
      ),
    ))));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(find.byKey(const ValueKey('mrdesk-discovered-online-dot')), findsOneWidget);
    expect(find.byTooltip('Online'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('maps native server state and stopped service', () {
    expect(mrDeskServerState(1, stopped: false), MrDeskServerState.ready);
    expect(mrDeskServerState(0, stopped: false), MrDeskServerState.connecting);
    expect(mrDeskServerState(-1, stopped: false), MrDeskServerState.disconnected);
    expect(mrDeskServerState(null, stopped: false), MrDeskServerState.unavailable);
    expect(mrDeskServerState(99, stopped: false), MrDeskServerState.unavailable);
    expect(mrDeskServerState(1, stopped: true), MrDeskServerState.disconnected);
  });
  test('card widths stay bounded and consistent', () {
    for (final w in [160.0, 320.0, 600.0, 1020.0, 1630.0]) {
      final width = mrDeskCardWidth(w);
      expect(width, greaterThan(0));
      expect(width, lessThanOrEqualTo(w));
      expect(width, lessThanOrEqualTo(320));
    }
    expect(mrDeskCardWidth(0), 0);
  });
  test('device view option round-trips and defaults to large icons', () {
    for (final mode in MrDeskDeviceView.values) {
      expect(mrDeskDeviceViewFromOption(mode.name), mode);
    }
    expect(mrDeskDeviceViewFromOption(''), MrDeskDeviceView.largeIcons);
    expect(mrDeskDeviceViewFromOption('invalid'), MrDeskDeviceView.largeIcons);
    expect(mrDeskDeviceArtworkRatio(MrDeskDeviceView.smallIcons),
        greaterThan(mrDeskDeviceArtworkRatio(MrDeskDeviceView.largeIcons)));
    for (final w in [160.0, 320.0, 1020.0, 1400.0]) {
      for (final mode in MrDeskDeviceView.values) {
        expect(mrDeskViewCardWidth(w, mode), inInclusiveRange(1, w));
      }
      expect(mrDeskViewCardWidth(w, MrDeskDeviceView.list), w);
    }
  });
  testWidgets('view selector changes all device sections without losing their items',
      (tester) async {
    var mode = MrDeskDeviceView.largeIcons;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(
      builder: (context, setState) => Column(children: [
        MrDeskDeviceViewSelector(value: mode,
            onChanged: (next) => setState(() => mode = next)),
        for (final section in ['recent', 'favorite', 'found'])
          MrDeskDeviceCollection(mode: mode, children: [
            SizedBox(key: ValueKey(section), height: 24),
            const SizedBox(height: 24),
          ]),
      ]),
    ))));
    expect(find.byType(Wrap), findsNWidgets(3));
    final large = tester.getSize(find.byKey(const ValueKey('recent'))).width;
    await tester.tap(find.byTooltip('Ícones pequenos'));
    await tester.pumpAndSettle();
    expect(mode, MrDeskDeviceView.smallIcons);
    expect(find.byType(Wrap), findsNWidgets(3));
    expect(tester.getSize(find.byKey(const ValueKey('recent'))).width,
        lessThanOrEqualTo(large));
    await tester.tap(find.byTooltip('Lista'));
    await tester.pumpAndSettle();
    expect(mode, MrDeskDeviceView.list);
    expect(find.byType(Wrap), findsNothing);
    expect(tester.getSize(find.byKey(const ValueKey('recent'))).width,
        greaterThan(large));
    for (final section in ['recent', 'favorite', 'found']) {
      expect(find.byKey(ValueKey(section)), findsOneWidget);
    }
    await tester.tap(find.byTooltip('Ícones grandes'));
    await tester.pumpAndSettle();
    expect(mode, MrDeskDeviceView.largeIcons);
    expect(tester.takeException(), isNull);
  });
  testWidgets('new session requests a separate home window on each click',
      (tester) async {
    var opened = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body:
      MrDeskNewSessionButton(enabled: true, onOpen: () async { opened++; }),
    )));
    final button = find.byTooltip('Nova sessão');
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(opened, 2);
    expect(find.byType(AlertDialog), findsNothing);
  });
  testWidgets('new session is disabled when outgoing connections are restricted',
      (tester) async {
    var opened = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body:
      MrDeskNewSessionButton(enabled: false, onOpen: () async { opened = true; }),
    )));
    expect(tester.widget<MrDeskIconButton>(find.byType(MrDeskIconButton)).onPressed, isNull);
    expect(opened, isFalse);
  });
  test('independent home launch has no destination and isolates event channels', () {
    expect(mrDeskHomeWindowArguments(), {mrDeskHomeWindowKey: true});
    expect(mrDeskHomeWindowArguments().containsKey('id'), isFalse);
    expect(mrDeskHomeWindowArguments().containsKey('password'), isFalse);
    expect(mrDeskHomeEventChannel(1), isNot(mrDeskHomeEventChannel(2)));
    expect(mrDeskHomeEventChannel(1), isNot('main'));
  });
  test('session list identity includes native window and peer', () {
    const first = [MrDeskSession(1, '123')];
    expect(mrDeskSameSessions(first, const [MrDeskSession(1, '123')]), isTrue);
    expect(mrDeskSameSessions(first, const [MrDeskSession(2, '123')]), isFalse);
    expect(mrDeskSameSessions(first, const []), isFalse);
  });
  test('home session ownership isolates windows and preserves native moves', () {
    final owners = MrDeskSessionOwners();
    final now = DateTime(2026, 11, 27);
    const a = MrDeskSession(11, '111');
    const b = MrDeskSession(12, '222');
    const c = MrDeskSession(12, '333');
    owners.assign('222', 2, now);
    owners.assign('333', 3, now);
    owners.reconcile([a, b, c], now, complete: true);
    expect(owners.forHome([a, b, c], 0), [a]);
    expect(owners.forHome([a, b, c], 2), [b]);
    expect(owners.forHome([a, b, c], 3), [c]);
    expect(owners.forHome([a, b, c], 4), isEmpty);
    const moved = MrDeskSession(19, '222');
    owners.reconcile([a, moved, c], now, complete: true);
    expect(owners.forHome([a, moved, c], 2), [moved]);
    owners.releaseHome(2);
    expect(owners.forHome([a, moved, c], 0), [a, moved]);
    expect(owners.forHome([a, moved, c], 3), [c]);
  });
  test('ownership survives incomplete snapshots and expires after remote close', () {
    final owners = MrDeskSessionOwners();
    final now = DateTime(2026, 11, 27);
    const session = MrDeskSession(10, '123');
    owners.assign('123', 2, now);
    owners.reconcile([], now, complete: true);
    expect(owners.ownerOf('123'), 2);
    owners.reconcile([session], now, complete: true);
    owners.reconcile([], now, complete: false);
    expect(owners.ownerOf('123'), 2);
    owners.reconcile([], now, complete: true);
    expect(owners.ownerOf('123'), 0);
    owners.assign('456', 3, now);
    owners.reconcile([], now.add(const Duration(seconds: 31)), complete: true);
    expect(owners.ownerOf('456'), 0);
  });
  testWidgets('session header scrolls without covering new-window action', (tester) async {
    var opened = 0;
    final sessions = List.generate(8, (i) => MrDeskSession(i + 1, '12345678$i'));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: 300, height: 36, child: Row(children: [
        MrDeskNewSessionButton(enabled: true, onOpen: () async { opened++; }),
        Expanded(child: MrDeskSessionTabs(sessions: sessions,
          labelFor: (s) => s.peerId, onActivate: (_) {})),
      ])),
    ))));
    expect(tester.takeException(), isNull);
    final button = find.byTooltip('Nova sessão');
    final tabs = find.byType(MrDeskSessionTabs);
    expect(tester.getRect(button).right, lessThanOrEqualTo(tester.getRect(tabs).left));
    await tester.drag(find.byType(SingleChildScrollView), const Offset(-180, 0));
    await tester.pumpAndSettle();
    await tester.tap(button);
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });
  testWidgets('real sessions replace the placeholder before the new-window button',
      (tester) async {
    var sessions = <MrDeskSession>[];
    var opened = 0;
    var focused = 0;
    MrDeskSession? activated;
    late StateSetter update;
    const first = MrDeskSession(1, '5100585');
    const second = MrDeskSession(2, '1279324151');
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: 320, height: 36, child: StatefulBuilder(
        builder: (context, setState) {
          update = setState;
          return MrDeskSessionHeader(sessions: sessions,
            placeholder: TextButton(onPressed: () => focused++,
                child: const Text('Nova sessão')),
            labelFor: (s) => s.peerId == first.peerId ? '5 100 585' : '1 279 324 151',
            onActivate: (s) => activated = s,
            newWindowEnabled: true, onOpen: () async { opened++; },
            dragArea: const SizedBox.expand());
        },
      )),
    ))));
    expect(find.text('Nova sessão'), findsOneWidget);
    await tester.tap(find.text('Nova sessão'));
    expect(focused, 1);
    update(() => sessions = [first]);
    await tester.pumpAndSettle();
    expect(find.text('Nova sessão'), findsNothing);
    expect(find.text('5 100 585'), findsOneWidget);
    final button = find.byTooltip('Nova sessão');
    expect(tester.getRect(find.byType(MrDeskSessionTabs)).right,
        lessThanOrEqualTo(tester.getRect(button).left));
    await tester.tap(find.text('5 100 585'));
    expect(activated, same(first));
    update(() => sessions = [first, second]);
    await tester.pumpAndSettle();
    expect(find.text('5 100 585'), findsOneWidget);
    expect(find.text('1 279 324 151'), findsOneWidget);
    await tester.tap(button);
    expect(opened, 1);
    expect(sessions.length, 2);
    update(() => sessions = [second]);
    await tester.pumpAndSettle();
    expect(find.text('5 100 585'), findsNothing);
    expect(find.text('Nova sessão'), findsNothing);
    update(() => sessions = []);
    await tester.pumpAndSettle();
    expect(find.text('Nova sessão'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('session tabs remain bounded and new window remains accessible',
      (tester) async {
    var opened = 0;
    final sessions = List.generate(8, (i) => MrDeskSession(i + 1, '12345678$i'));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: 180, height: 36, child: MrDeskSessionHeader(
        sessions: sessions, placeholder: const Text('Nova sessão'),
        labelFor: (s) => s.peerId, onActivate: (_) {},
        newWindowEnabled: true, onOpen: () async { opened++; },
        dragArea: const SizedBox.expand(),
      )),
    ))));
    final button = find.byTooltip('Nova sessão');
    expect(tester.getRect(find.byType(MrDeskSessionTabs)).right,
        lessThanOrEqualTo(tester.getRect(button).left));
    await tester.drag(find.byType(SingleChildScrollView), const Offset(-90, 0));
    await tester.pumpAndSettle();
    await tester.tap(button);
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });
  testWidgets('section headings omit recent title and found icon only',
      (tester) async {
    await tester.pumpWidget(MaterialApp(home: const Scaffold(body: Column(
      children: [
        MrDeskDeviceSectionHeading(key: ValueKey('recent-heading')),
        Text('recent-device'),
        MrDeskDeviceSectionHeading(title: 'Encontrados'),
        Text('found-device'),
        MrDeskDeviceSectionHeading(title: 'Favoritos', icon: Icons.star_border_rounded),
      ],
    ))));
    expect(find.text('Sessões recentes'), findsNothing);
    expect(tester.getSize(find.byKey(const ValueKey('recent-heading'))).height, 0);
    expect(find.byIcon(Icons.desktop_windows_outlined), findsNothing);
    expect(find.byIcon(Icons.radar_rounded), findsNothing);
    expect(find.text('Encontrados'), findsOneWidget);
    expect(find.text('Favoritos'), findsOneWidget);
    expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);
    expect(find.text('recent-device'), findsOneWidget);
    expect(find.text('found-device'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('Windows icon hover stays inside its own button in both themes', (tester) async {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      const first = ValueKey('hover-first');
      const second = ValueKey('hover-second');
      const disabled = ValueKey('hover-disabled');
      const hover = Color(0xFF5B7FE5);
      var clicks = 0;
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: const Offset(500, 400));
      try {
        Finder surface(Key key) => find.descendant(of: find.byKey(key),
            matching: find.byWidgetPredicate((w) => w is ColoredBox && w.color == hover));
        for (final material3 in [false, true]) {
          for (final brightness in Brightness.values) {
            await tester.pumpWidget(MaterialApp(theme: ThemeData(
              useMaterial3: material3, brightness: brightness, hoverColor: hover,
            ), home: Scaffold(body: Align(alignment: Alignment.topLeft,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                MrDeskIconButton(key: first, constraints: const BoxConstraints.tightFor(width: 36, height: 34),
                    padding: EdgeInsets.zero, icon: const Icon(Icons.remove), onPressed: () => clicks++),
                MrDeskIconButton(key: second, constraints: const BoxConstraints.tightFor(width: 36, height: 34),
                    padding: EdgeInsets.zero, icon: const Icon(Icons.close), onPressed: () {}),
                const MrDeskIconButton(key: disabled, constraints: BoxConstraints.tightFor(width: 36, height: 34),
                    padding: EdgeInsets.zero, icon: Icon(Icons.add), onPressed: null),
              ]),
            ))));
            await pointer.moveTo(const Offset(500, 400));
            await tester.pumpAndSettle();
            expect(surface(first), findsNothing);
            final bounds = tester.getRect(find.byKey(first));
            await pointer.moveTo(bounds.center);
            await tester.pumpAndSettle();
            expect(surface(first), findsOneWidget);
            expect(tester.getRect(surface(first)), bounds);
            expect(surface(second), findsNothing);
            expect(surface(disabled), findsNothing);
            await tester.tap(find.byKey(first));
            await tester.pumpAndSettle();
            await pointer.moveTo(tester.getCenter(find.byKey(second)));
            await tester.pumpAndSettle();
            expect(surface(first), findsNothing);
            expect(surface(second), findsOneWidget);
            await pointer.moveTo(tester.getCenter(find.byKey(disabled)));
            await tester.pumpAndSettle();
            expect(surface(second), findsNothing);
            expect(surface(disabled), findsNothing);
            expect(tester.takeException(), isNull);
          }
        }
        expect(clicks, 4);
      } finally {
        await pointer.removePointer();
      }
    } finally {
      // Flutter verifies debug invariants before addTearDown runs.
      debugDefaultTargetPlatformOverride = previousPlatform;
    }
  });
  testWidgets('wordmark matches approved symbol and typography', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: const Scaffold(body: MrDeskWordmark()),
    ));
    await tester.pumpAndSettle();
    final wordmark = find.byType(MrDeskWordmark);
    final mr = find.descendant(of: wordmark, matching: find.text('MR'));
    final desk = find.descendant(of: wordmark, matching: find.text('Desk'));
    final icon = find.descendant(of: wordmark, matching: find.byType(Image));
    expect(mr, findsOneWidget);
    expect(desk, findsOneWidget);
    expect(icon, findsOneWidget);
    final image = tester.widget<Image>(icon);
    expect(image.image, isA<AssetImage>());
    expect((image.image as AssetImage).assetName, 'assets/icon.png');
    expect(tester.getSize(icon), const Size(24, 24));
    expect(tester.getRect(icon).left - tester.getRect(mr).right, 4);
    expect(tester.getRect(desk).left - tester.getRect(icon).right, 4);
    for (final label in [mr, desk]) {
      final style = tester.widget<Text>(label).style!;
      expect(style.fontSize, 16);
      expect(style.fontFamily, 'Inter');
      expect(style.fontWeight, FontWeight.w600);
      expect(style.letterSpacing, -0.3);
      expect(style.color, const Color(0xFFFCFCFC));
    }
    expect(tester.takeException(), isNull);
  });
  testWidgets('wordmark and technician palette follow light and dark themes', (tester) async {
    for (final brightness in [Brightness.dark, Brightness.light, Brightness.dark]) {
      final dark = brightness == Brightness.dark;
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        themeMode: dark ? ThemeMode.dark : ThemeMode.light,
        home: const Scaffold(body: MrDeskWordmark()),
      ));
      // MaterialApp animates theme changes. Assert only after the transition.
      await tester.pumpAndSettle();
      final wordmark = find.byType(MrDeskWordmark);
      expect(Theme.of(tester.element(wordmark)).brightness, brightness);
      for (final label in ['MR', 'Desk']) {
        final text = tester.widget<Text>(find.descendant(
          of: wordmark, matching: find.text(label)));
        expect(text.style!.color,
            dark ? const Color(0xFFFCFCFC) : const Color(0xFF172033));
      }
      final palette = MrDeskTechnicianPalette(dark);
      expect(palette.background, dark ? const Color(0xFF0E1421) : const Color(0xFFF6F8FC));
      expect(palette.foreground, dark ? const Color(0xFFF8FAFC) : const Color(0xFF172033));
      expect(tester.takeException(), isNull);
    }
  });
  testWidgets('device ID is centered, highlighted and copy remains available', (tester) async {
    var copied = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: MrDeskLocalId(
      id: '128 118 149', onInfo: () {}, onCopy: () => copied = true,
    ))));
    final id = find.text('128 118 149');
    expect(find.text('Seu Dispositivo'), findsOneWidget);
    expect(find.text('Seu ID de atendimento'), findsNothing);
    final style = tester.widget<Text>(id).style!;
    expect(style.color, const Color(0xFF5B7FE5));
    expect(style.fontSize, 46);
    final group = find.byKey(const ValueKey('mrdesk-local-id-content'));
    expect(tester.getCenter(group).dx,
        closeTo(tester.getCenter(find.byType(MrDeskLocalId)).dx, 1));
    await tester.tap(find.byTooltip('Copiar ID'));
    expect(copied, isTrue);
  });
  testWidgets('identity stays centered while navigation is left aligned at different widths',
      (tester) async {
    const identity = ValueKey('mrdesk-local-id-content');
    const tabs = ValueKey('test-leading-tabs');
    const selector = ValueKey('test-view-selector');
    const frame = ValueKey('test-alignment-frame');
    for (final width in [560.0, 700.0, 800.0, 1100.0]) {
      await tester.binding.setSurfaceSize(Size(width + 20, 600));
      for (final id in ['128 118 149', '1 839 016 782', 'Gerando...']) {
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(
          child: SizedBox(key: frame, width: width, child: Column(children: [
            MrDeskLocalId(id: id, onInfo: () {}, onCopy: () {}),
            Padding(padding: const EdgeInsets.symmetric(horizontal: 24),
              child: MrDeskDeviceNavigation(
                tabs: Row(key: tabs, mainAxisSize: MainAxisSize.min, children: const [
                  SizedBox(width: 180, height: 43),
                  SizedBox(width: 120, height: 43),
                  SizedBox(width: 130, height: 43),
                ]),
                viewSelector: MrDeskDeviceViewSelector(key: selector,
                  value: MrDeskDeviceView.largeIcons, onChanged: (_) {}),
              )),
          ])),
        ))));
        final center = tester.getCenter(find.byKey(frame)).dx;
        expect(tester.getCenter(find.byKey(identity)).dx, closeTo(center, 1));
        expect(tester.getRect(find.byKey(tabs)).left,
            closeTo(tester.getRect(find.byKey(frame)).left + 24, 1));
        if (width - 48 >= 550) {
          expect(tester.getCenter(find.byKey(tabs)).dy,
              closeTo(tester.getCenter(find.byKey(selector)).dy, 1));
          expect(tester.getRect(find.byKey(tabs)).right,
              lessThan(tester.getRect(find.byKey(selector)).left));
        } else {
          expect(tester.getRect(find.byKey(selector)).top,
              greaterThanOrEqualTo(tester.getRect(find.byKey(tabs)).bottom));
        }
        expect(tester.getRect(find.byKey(selector)).right,
            closeTo(tester.getRect(find.byKey(frame)).right - 24, 1));
        expect(tester.takeException(), isNull);
      }
    }
    await tester.binding.setSurfaceSize(null);
  });
  testWidgets('view selector fits its reserved width in Material 2 and 3',
      (tester) async {
    const key = ValueKey('bounded-view-selector');
    for (final material3 in [false, true]) {
      for (final brightness in Brightness.values) {
        var selected = MrDeskDeviceView.largeIcons;
        await tester.pumpWidget(MaterialApp(
          theme: ThemeData(useMaterial3: material3, brightness: brightness),
          home: Scaffold(body: Align(alignment: Alignment.topRight,
            child: SizedBox(width: 113, child: Align(
              alignment: Alignment.centerRight,
              child: MrDeskDeviceViewSelector(key: key, value: selected,
                onChanged: (next) => selected = next),
            )),
          )),
        ));
        expect(tester.getSize(find.byKey(key)).width, 105);
        for (final label in ['Ícones grandes', 'Ícones pequenos', 'Lista']) {
          expect(tester.getSize(find.byTooltip(label)).width, 32);
        }
        await tester.tap(find.byTooltip('Lista'));
        expect(selected, MrDeskDeviceView.list);
        expect(tester.takeException(), isNull);
      }
    }
  });
  testWidgets('only ready status displays a check', (tester) async {
    for (final status in MrDeskServerState.values) {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body:
        MrDeskServerIndicator(status: status, publicServer: false))));
      expect(find.byIcon(Icons.check), status == MrDeskServerState.ready ? findsOneWidget : findsNothing);
      expect(find.byType(Tooltip), findsOneWidget);
    }
  });
}
