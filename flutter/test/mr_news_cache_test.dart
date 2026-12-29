import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mr_news_cache.dart';
import 'package:flutter_hbb/desktop/widgets/mr_news_data.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

final _photo = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAPAAAAB4CAIAAABD1OhwAAAA+0lEQVR42u3SAQ0AMAjAsHMRKEQssrBBSCthWWT1gyu+BBgaDA2GBkNjaDA0GBoMDYbG0GBoMDQYGgyNocHQYGgwNBgaQ4OhwdBgaDA0hgZDg6HB0GBoDA2GBkODocHQGBoMDYYGQ2NoMDQYGgwNhsbQYGgwNBgaDI2hwdBgaDA0GBpDg6HB0GBoMDSGBkODocHQYGgMDYYGQ4OhwdAYGgwNhgZDg6ExNBgaDA2GxtBgaDA0GBoMjaHB0GBoMDQYGkODocHQYGgwNIYGQ4OhwdBgaAwNhgZDg6HB0BgaDA2GBkODoTE0GBoMDYbG0GBoMDQYGgyNocHQsMsA9yoCMqvsyVMAAAAASUVORK5CYII=');

TechStory _story(int index) => TechStory('Notícia $index', 'Portal',
    Uri.parse('https://portal.example.com/article/$index'),
    Uri.parse('https://cdn.example.com/photo/$index.png'));

http.Response _picture() => http.Response.bytes(
    _photo, 200, headers: {'content-type': 'image/png'});

String _rss(List<String> items) => '<rss><channel>${items.join()}</channel></rss>';

String _rssItem(String title, String link, String photo, {String? source}) =>
    '<item><title>$title</title><link>$link</link>'
    '${source == null ? '' : '<source url="$source">G1</source>'}'
    '<enclosure url="$photo" type="image/png"/></item>';

http.Response _rssResponse(List<String> items) => http.Response(_rss(items), 200,
    headers: {'content-type': 'application/rss+xml; charset=utf-8'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('validates real bytes, not merely a nonempty image URL or HTTP 200', () async {
    expect(await normalizeNewsPhoto(_photo), isNotNull);
    expect(await normalizeNewsPhoto(Uint8List.fromList([1, 2, 3])), isNull);
    final client = MockClient((_) async =>
        http.Response('not a picture', 200, headers: {'content-type': 'image/png'}));
    expect(await downloadNewsPhoto(client, _story(1).cover!), isNull);
    client.close();
    final generic = MockClient((_) async =>
        http.Response.bytes(_photo, 200, headers: {'content-type': 'application/octet-stream'}));
    expect(await downloadNewsPhoto(generic, _story(1).cover!), isNotNull);
    generic.close();
  });

  test('rejects unsafe redirect, oversized and non-image responses', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      if (request.url.path == '/redirect') {
        return http.Response('', 302, headers: {'location': 'https://127.0.0.1/a'});
      }
      if (request.url.path == '/large') {
        return http.Response('', 200, headers: {
          'content-type': 'image/png', 'content-length': '99999999',
        });
      }
      return http.Response('HTML', 200, headers: {'content-type': 'text/html'});
    });
    for (final endpoint in ['redirect', 'large', 'html']) {
      expect(await downloadNewsPhoto(client,
          Uri.parse('https://cdn.example.com/$endpoint')), isNull);
    }
    expect(requests, 3);
    client.close();
  });

  test('skips unavailable photos and fills five slots from subsequent articles', () async {
    final all = List.generate(9, _story);
    final result = await selectIllustratedStories(all, createClient: () =>
        MockClient((request) async {
          if (request.url.host == 'cdn.example.com' &&
              request.url.pathSegments.last != '0.png' &&
              request.url.pathSegments.last != '1.png') return _picture();
          return http.Response('', 404);
        }));
    expect(result.map((entry) => entry.story.url),
        all.skip(2).take(5).map((entry) => entry.url));
    expect(result.every((entry) => entry.photo.isNotEmpty), isTrue);
  });

  test('failed original cover falls back to metadata of the exact article', () async {
    final story = _story(2);
    final result = await selectIllustratedStories([story], createClient: () =>
        MockClient((request) async {
          if (request.url == story.cover) return http.Response('', 403);
          if (request.url == story.url) {
            return http.Response('<meta property="og:image" content="https://cdn.example.com/alternative.png">',
                200, headers: {'content-type': 'text/html'});
          }
          if (request.url.path == '/alternative.png') return _picture();
          return http.Response('', 404);
        }));
    expect(result.single.story.url, story.url);
    expect(result.single.photo, isNotEmpty);
  });

  test('a failed attempt is not cached forever and can recover', () async {
    var online = false;
    final story = _story(3);
    http.Client client() => MockClient((request) async =>
        online && request.url == story.cover ? _picture() : http.Response('', 503));
    expect(await selectIllustratedStories([story], createClient: client), isEmpty);
    online = true;
    expect((await selectIllustratedStories([story], createClient: client)).single.story.url,
        story.url);
  });

  test('cache survives a new instance, empty refresh, and isolated corrupt entry', () async {
    final dir = await Directory.systemTemp.createTemp('mrdesk-news-test');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/cache.json');
    final cache = NewsPhotoCache(file);
    final now = DateTime.utc(2026, 12, 29, 12);
    final photo = (await normalizeNewsPhoto(_photo))!;
    final entries = [IllustratedStory(_story(1), photo), IllustratedStory(_story(2), photo)];
    await cache.write(NewsPhotoSnapshot(now, entries));
    await cache.write(NewsPhotoSnapshot(now, []));
    final saved = await NewsPhotoCache(file).read(now.add(const Duration(minutes: 1)));
    expect(saved?.stories.map((e) => e.story.url), entries.map((e) => e.story.url));
    expect(saved?.stories.first.photo, isNotEmpty);
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    json['items'][0]['photo'] = 'not-base64';
    await file.writeAsString(jsonEncode(json));
    expect((await cache.read(now))?.stories.single.story.url, _story(2).url);
    expect(await cache.read(now.add(const Duration(hours: 25))), isNull);
    expect(await cache.read(now.subtract(const Duration(seconds: 1))), isNull);
  });

  test('feed limit remains compatible and supports reserve headlines', () {
    final xml = '<rss><channel>${List.generate(12, (i) =>
        '<item><title>Notícia $i</title><link>https://portal.example.com/$i</link></item>').join()}</channel></rss>';
    expect(parseTechFeed(xml), hasLength(5));
    expect(parseTechFeed(xml, limit: 20), hasLength(12));
    expect(() => parseTechFeed(xml, limit: 21), throwsArgumentError);
  });

  test('full Google News result does not query any reserve publisher', () async {
    final calls = <Uri>[];
    final snapshot = await refreshNewsPhotos(personalTechnologyFeed,
        createClient: () => MockClient((request) async {
      calls.add(request.url);
      if (request.url == personalTechnologyFeed) {
        return _rssResponse(List.generate(5, (i) => _rssItem('Google $i',
            'https://news.google.com/rss/articles/$i',
            'https://cdn.example.com/$i.png', source: 'https://g1.globo.com')));
      }
      if (request.url.host == 'cdn.example.com') return _picture();
      return http.Response('', 404);
    }));
    expect(snapshot.stories, hasLength(5));
    expect(snapshot.stories.map((e) => e.story.title),
        List.generate(5, (i) => 'Google $i'));
    expect(calls.every((u) => u.host == 'cdn.example.com' ||
        u == personalTechnologyFeed), isTrue);
    expect(snapshot.diagnostics['reserve_valid'], 0);
  });

  test('incomplete Google photos retain priority and reserve fills only empty slots', () async {
    final snapshot = await refreshNewsPhotos(personalTechnologyFeed,
        createClient: () => MockClient((request) async {
      final url = request.url;
      if (url == personalTechnologyFeed) {
        return _rssResponse([
          _rssItem('Tecnologia principal', 'https://news.google.com/rss/articles/primary',
              'https://cdn.example.com/valid.png', source: 'https://g1.globo.com'),
          _rssItem('Google sem foto', 'https://news.google.com/rss/articles/broken',
              'https://cdn.example.com/broken.png', source: 'https://g1.globo.com'),
        ]);
      }
      if (url.host == 'g1.globo.com' && url.path == '/rss/g1/tecnologia/') {
        return _rssResponse([
          _rssItem('Tecnologia principal', 'https://g1.globo.com/tecnologia/noticia/duplicate',
              'https://cdn.example.com/duplicate.png'),
          ...List.generate(4, (i) => _rssItem('Reserva $i',
              'https://g1.globo.com/tecnologia/noticia/$i', 'https://cdn.example.com/$i.png')),
        ]);
      }
      if (url.host == 'cdn.example.com' && url.path != '/broken.png') return _picture();
      return http.Response('', 404);
    }));
    expect(snapshot.stories, hasLength(5));
    expect(snapshot.stories.first.story.url,
        Uri.parse('https://news.google.com/rss/articles/primary'));
    expect(snapshot.stories.skip(1).map((e) => e.story.url.host),
        everyElement('g1.globo.com'));
    expect(snapshot.stories.skip(1).map((e) => e.story.title),
        List.generate(4, (i) => 'Reserva $i'));
    expect(snapshot.diagnostics['primary_valid'], 1);
    expect(snapshot.diagnostics['reserve_valid'], 4);
  });

  test('failed Google feed recovers from independent official sources with safe diagnostics', () async {
    final calls = <Uri>[];
    final snapshot = await refreshNewsPhotos(personalTechnologyFeed,
        createClient: () => MockClient((request) async {
      final url = request.url;
      calls.add(url);
      if (url == personalTechnologyFeed) return http.Response('', 503);
      if (url.host == 'g1.globo.com') {
        return http.Response('', 302, headers: {
          'location': 'https://unapproved.example.com/rss',
        });
      }
      if (url.host == 'rss.uol.com.br') {
        return _rssResponse([
          _rssItem('Economia 1', 'http://economia.uol.com.br/noticias/1',
              'http://cdn.example.com/uol.png'),
          _rssItem('Outro portal', 'https://unapproved.example.com/article',
              'https://cdn.example.com/other.png'),
        ]);
      }
      if (url.host == 'admin.cnnbrasil.com.br') {
        return _rssResponse([
          _rssItem('Tecnologia 1', 'https://www.cnnbrasil.com.br/tecnologia/1/',
              'https://cdn.example.com/cnn.png'),
          _rssItem('Esporte', 'https://www.cnnbrasil.com.br/esportes/1/',
              'https://cdn.example.com/sports.png'),
        ]);
      }
      if (url.host == 'cdn.example.com') return _picture();
      return http.Response('', 503);
    }));
    expect(snapshot.stories.map((e) => e.story.publisher), ['UOL Economia', 'CNN Brasil']);
    expect(snapshot.stories.map((e) => e.story.url.toString()), [
      'https://economia.uol.com.br/noticias/1',
      'https://www.cnnbrasil.com.br/tecnologia/1/',
    ]);
    expect(calls.any((url) => url.host == 'unapproved.example.com'), isFalse);
    expect(calls.every((url) => url.scheme == 'https'), isTrue);
    expect(calls.any((url) => url.path == '/sports.png' || url.path == '/other.png'), isFalse);
    expect(snapshot.diagnostics['primary_request_failed'], isTrue);
    expect(snapshot.diagnostics['reserve_sources'], {
      'G1': -1, 'UOL Economia': 1, 'PEGN': -1, 'CNN Brasil': 1,
    });
    final dir = await Directory.systemTemp.createTemp('mrdesk-news-status-test');
    addTearDown(() => dir.delete(recursive: true));
    final cache = NewsPhotoCache(File('${dir.path}/cache.json'));
    await cache.writeStatus(snapshot, displayed: snapshot.stories.length);
    final raw = await File('${dir.path}/personal-status.json').readAsString();
    final status = jsonDecode(raw) as Map;
    expect(status['displayed'], 2);
    expect(status['reserve_valid'], 2);
    expect(raw, isNot(contains('https://')));
    expect(raw, isNot(contains('Economia 1')));
  });

}
