import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/widgets/mrdesk_update_notice.dart';
import 'package:flutter_hbb/desktop/widgets/mr_technician_news.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('card download status is version-scoped and does not grant installation', () {
    const available = MrDeskUpdateResult('available', '0.4.6', '0.4.7');
    const wrong = MrDeskDownloadStatus('0.4.8', 'verified');
    const downloading = MrDeskDownloadStatus('0.4.7', 'downloading');
    const verified = MrDeskDownloadStatus('0.4.7', 'verified');
    expect(mrDeskDownloadFor(available, wrong), isNull);
    expect(mrDeskDownloadFor(const MrDeskUpdateResult('current', '0.4.7', '0.4.7'), verified), isNull);
    expect(mrDeskDownloadFor(available, downloading)?.pending, isTrue);
    expect(downloading.verified, isFalse);
    expect(verified.pending, isFalse);
    expect(mrDeskDownloadFor(available, verified)?.verified, isTrue);
    expect(const MrDeskDownloadStatus('0.4.7', 'paused').pending, isTrue);
    expect(const MrDeskDownloadStatus('0.4.7', 'authenticode').pending, isTrue);
  });

  testWidgets('status card reflects automatic download in both themes', (tester) async {
    addTearDown(() {
      mrDeskLastUpdate.value = null;
      mrDeskDownloadStatus.value = null;
    });
    for (final brightness in Brightness.values) {
      mrDeskLastUpdate.value = const MrDeskUpdateResult('available', '0.4.6', '0.4.7');
      mrDeskDownloadStatus.value = const MrDeskDownloadStatus('0.4.7', 'downloading');
      await tester.pumpWidget(MaterialApp(theme: ThemeData(brightness: brightness),
        home: Scaffold(body: MrTechnicianNews(onOpenDiscovery: () {}))));
      expect(find.text('Atualização disponível'), findsOneWidget);
      expect(find.text('0.4.6 → 0.4.7'), findsOneWidget);
      expect(find.text('Baixando em segundo plano'), findsOneWidget);
      expect(find.text('Ver detalhes'), findsOneWidget);
      expect(tester.takeException(), isNull);
      mrDeskDownloadStatus.value = const MrDeskDownloadStatus('0.4.7', 'verified');
      await tester.pump();
      expect(find.text('Download validado'), findsOneWidget);
      mrDeskLastUpdate.value = const MrDeskUpdateResult('current', '0.4.7', '0.4.7');
      await tester.pump();
      expect(find.text('Versão atualizada'), findsOneWidget);
      expect(find.text('Verificar atualizações'), findsOneWidget);
      expect(find.text('Download validado'), findsNothing);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('pre-download requires a confirmed ordinary process token', () {
    expect(mrDeskAllowsPreDownload(false), isTrue);
    expect(mrDeskAllowsPreDownload(true), isFalse);
    expect(mrDeskAllowsPreDownload(null), isFalse);
  });
}
