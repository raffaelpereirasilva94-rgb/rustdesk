import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mr_news_data.dart';
import 'package:flutter_hbb/desktop/widgets/mr_news_icons.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('UOL publisher logo is restricted to authentic HTTPS UOL origins', () {
    for (final url in ['https://uol.com.br', 'https://economia.uol.com.br',
      'https://www.uol.com.br']) {
      expect(mrPublisherFallbackLogo(Uri.parse(url)), mrUolPublisherLogo);
    }
    for (final url in ['https://cnn.com.br', 'https://uol.com.br.example.org',
      'https://notuol.com.br', 'http://uol.com.br', 'https://uol.com.br:8443',
      'https://user@uol.com.br']) {
      expect(mrPublisherFallbackLogo(Uri.parse(url)), isNull);
    }
    expect(mrPublisherFallbackLogo(null), isNull);
    expect(mrUolPublisherLogo, contains('viewBox="0 0 116.53 41.66"'));
    expect(mrUolPublisherLogo, contains('#ff8000'));
  });

  test('CNPJ format, leading zeros and check digits', () {
    expect(formatCompanyId('00000000000191'), '00.000.000/0001-91');
    expect(validCompanyId('00.000.000/0001-91'), isTrue);
    expect(validCompanyId('00.000.000/0001-90'), isFalse);
    expect(validCompanyId('00000000000000'), isFalse);
    expect(validCompanyId('12.ABC.345/01DE-35'), isTrue);
  });

  test('company lookup validates locally and only displays the requested record', () async {
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      if (request.url.host == 'publica.cnpj.ws') {
        expect(request.url.toString(), 'https://publica.cnpj.ws/cnpj/00000000000191');
        return http.Response(jsonEncode({
          'estabelecimento': {
            'cnpj':'00000000000191',
            'inscricoes_estaduais': [
              {'inscricao_estadual':'00123456', 'ativo':true, 'estado':{'sigla':'RJ'}},
              {'inscricao_estadual':'987654', 'ativo':false, 'estado':{'sigla':'SP'}},
            ],
          },
        }),200);
      }
      expect(request.url.toString(), 'https://brasilapi.com.br/api/cnpj/v1/00000000000191');
      return http.Response.bytes(utf8.encode(jsonEncode({
        'cnpj': calls == 1 ? '00000000000191' : '00000000000190',
        'razao_social': 'Organização', 'cep':'70040912',
        'cnae_fiscal': 6422100, 'cnae_fiscal_descricao': 'Bancos múltiplos',
        'cnaes_secundarios': [
          {'codigo': 6201501, 'descricao': 'Desenvolvimento de programas'},
          {'codigo': 0, 'descricao': ''},
        ],
      })),200);
    });
    addTearDown(client.close);
    await expectLater(consultCompany(client,'123'),throwsA(isA<CardFailure>()));
    expect(calls,0);
    final data = await consultCompany(client,'00.000.000/0001-91');
    expect(data['Razão social'],'Organização');
    expect(data['CEP'],'70040-912');
    expect(data['Inscrição estadual (IE)'], 'RJ · 00123456 · Ativa\nSP · 987654 · Inativa');
    expect(data['CNAE principal'], '6422-1/00 · Bancos múltiplos');
    expect(data['CNAEs secundários'], '6201-5/01 · Desenvolvimento de programas');
    await expectLater(consultCompany(client,'00000000000191'),throwsA(isA<CardFailure>()));
    expect(calls,3);
  });

  test('IE failure does not hide BrasilAPI data or assert exemption', () async {
    final client = MockClient((request) async {
      if (request.url.host == 'publica.cnpj.ws') return http.Response('',429);
      return http.Response.bytes(utf8.encode(jsonEncode({
        'cnpj':'00000000000191', 'razao_social':'Organização',
      })),200, headers: {'content-type': 'application/json; charset=utf-8'});
    });
    addTearDown(client.close);
    final data = await consultCompany(client,'00000000000191');
    expect(data['Razão social'],'Organização');
    expect(data['Inscrição estadual (IE)'],contains('Limite de consulta'));
  });

  test('IE requires matching establishment and distinguishes no data', () async {
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      return http.Response(jsonEncode({
        'estabelecimento': {
          'cnpj': calls == 1 ? '00000000000190' : '00000000000191',
          'inscricoes_estaduais': [],
        },
      }),200);
    });
    addTearDown(client.close);
    expect(await readCompanyStateRegistrations(client,'00000000000191'),
        'IE indisponível para consulta.');
    expect(await readCompanyStateRegistrations(client,'00000000000191'),
        'Nenhuma IE retornada pela base.');
  });

  test('RSS ignores unsafe URLs and duplicates and keeps covers optional', () {
    const feed = '''<rss xmlns:media="http://search.yahoo.com/mrss/"><channel>
    <item><title>Ignore</title><link>file:///tmp/test</link></item>
    <item><title>Teste</title><link>https://example.org/a</link>
    <media:group><media:thumbnail url="https://example.org/a.png"/></media:group></item>
    <item><title>Duplicado</title><link>https://example.org/a</link></item>
    <item><title>Outra</title><link>https://example.org/b</link></item>
    </channel></rss>''';
    final items = parseTechFeed(feed);
    expect(items.length,2);
    expect(items.first.cover?.path,'/a.png');
    expect(items.last.cover,isNull);
    expect(() => parseTechFeed('<!DOCTYPE rss><rss/>'),throwsFormatException);
  });

  test('personal RSS keeps article URL and avoids doubling the publisher', () async {
    final client = MockClient((request) async {
      expect(request.url.toString(),
          'https://news.google.com/rss/search?q=tecnologia&hl=pt-BR&gl=BR&ceid=BR:pt-419');
      return http.Response.bytes(utf8.encode(
          '<rss><channel><item><title>Inovação - Jornal</title>'
          '<source>Jornal</source><link>https://news.google.com/rss/articles/example</link>'
          '</item></channel></rss>'), 200);
    });
    addTearDown(client.close);
    final entry = (await readTechFeed(client, personalTechnologyFeed)).single;
    expect(entry.title, 'Inovação');
    expect(entry.publisher, 'Jornal');
    expect(entry.url.host, 'news.google.com');
    expect(entry.cover, isNull);
  });

  test('RSS description supplies an actual article link and optional image', () {
    const feed = '''<rss><channel><item>
      <title>Notícia</title><link>https://news.google.com/rss/articles/abc</link>
      <source url="https://www.example.org">Jornal</source>
      <description><![CDATA[<a href="https://example.org/story">Notícia</a>
        <img src="https://cdn.example.org/cover.jpg">]]></description>
      </item></channel></rss>''';
    final story = parseTechFeed(feed).single;
    expect(story.articleUrl.toString(), 'https://example.org/story');
    expect(story.cover.toString(), 'https://cdn.example.org/cover.jpg');
    expect(story.url.host, 'news.google.com');
  });

  test('article image prefers public OG metadata and accepts relative sources', () {
    final base = Uri.parse('https://example.org/news/story');
    expect(parseArticleImage(
        '<meta name="twitter:image" content="/twitter.jpg">'
        '<meta property="og:image" content="../main.jpg">', base).toString(),
        'https://example.org/main.jpg');
    expect(parseArticleImage(
        '<meta property="og:image" content="https://127.0.0.1/image">'
        '<article><figure><img src="/photo.jpg"></figure></article>', base)
        .toString(), 'https://example.org/photo.jpg');
    expect(parseArticleImage('<meta property="og:image" content="file:///a.png">', base), isNull);
  });

  test('article resolves ordinary publisher redirect without blocking carousel', () async {
    final story = TechStory('Notícia', 'Jornal',
        Uri.parse('https://news.google.com/rss/articles/abc'), null,
        publisherSite: Uri.parse('https://www.example.org'));
    final calls = <Uri>[];
    final client = MockClient((request) async {
      calls.add(request.url);
      expect(request.followRedirects, isFalse);
      if (request.url.host == 'news.google.com') {
        return http.Response('', 302, headers: {'location': 'https://example.org/story'});
      }
      return http.Response('<meta property="og:image" content="https://cdn.example.org/cover.jpg">',
          200, headers: {'content-type': 'text/html; charset=utf-8'});
    });
    addTearDown(client.close);
    expect((await readStoryImage(client, story)).toString(), 'https://cdn.example.org/cover.jpg');
    expect(calls.map((url) => url.host), ['news.google.com', 'example.org']);
  });

  test('article does not follow unrelated redirects or use Google logo', () async {
    final story = TechStory('Notícia', 'Jornal',
        Uri.parse('https://news.google.com/rss/articles/abc'), null,
        publisherSite: Uri.parse('https://example.org'));
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      expect(request.url.host, 'news.google.com');
      return calls == 1
        ? http.Response('', 302, headers: {'location': 'https://other.org/article'})
        : http.Response('<meta property="og:image" content="https://news.google.com/logo.jpg">',
            200, headers: {'content-type': 'text/html'});
    });
    addTearDown(client.close);
    expect(await readStoryImage(client, story), isNull);
    expect(await readStoryImage(client, story), isNull);
    expect(calls, 2);
  });

  test('publisher RSS matches the exact Google headline beyond the first five items', () async {
    final story = TechStory('Notícia de tecnologia', 'PEGN',
        Uri.parse('https://news.google.com/rss/articles/example'), null,
        publisherSite: Uri.parse('https://revistapegn.globo.com'));
    final unrelated = List.generate(7, (i) =>
        '<item><title>Outra $i</title><link>https://revistapegn.globo.com/other$i</link>'
        '<media:content medium="image" url="https://cdn.example.org/wrong$i.jpg"/></item>').join();
    final feed = '<rss xmlns:media="http://search.yahoo.com/mrss/"><channel>$unrelated'
        '<item><title>Notícia de tecnologia</title>'
        '<link>https://revistapegn.globo.com/article</link>'
        '<media:content medium="image" url="https://cdn.example.org/correct.jpg"/>'
        '</item></channel></rss>';
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      expect(request.url.toString(), 'https://revistapegn.globo.com/rss/pegn');
      expect(request.followRedirects, isFalse);
      return http.Response.bytes(utf8.encode(feed), 200,
          headers: {'content-type': 'application/rss+xml; charset=utf-8'});
    });
    addTearDown(client.close);
    expect((await readStoryImage(client, story)).toString(), 'https://cdn.example.org/correct.jpg');
    expect(calls, 1);
  });

  test('publisher RSS rejects other headlines, unrelated hosts and ambiguous matches', () {
    final story = TechStory('Technology', 'Journal',
        Uri.parse('https://news.google.com/rss/articles/example'), null,
        publisherSite: Uri.parse('https://g1.globo.com'));
    String feed(String items) => '<rss><channel>$items</channel></rss>';
    String item(String title, String link) => '<item><title>$title</title>'
        '<link>$link</link></item>';
    expect(matchPublisherStory(feed(item('Different', 'https://g1.globo.com/a')), story), isNull);
    expect(matchPublisherStory(feed(item('Technology', 'https://other.example.org/a')), story), isNull);
    expect(matchPublisherStory(feed(
        item('Technology', 'https://g1.globo.com/a') +
        item('Technology', 'https://g1.globo.com/b')), story), isNull);
    expect(matchPublisherStory('<!DOCTYPE rss><rss/>', story), isNull);
  });

  group('G1 bounded supplementary feeds', () {
    const national = 'https://g1.globo.com/rss/g1/';
    const technology = 'https://g1.globo.com/rss/g1/tecnologia/';
    const regional = 'https://g1.globo.com/rss/g1/sp/sorocaba-jundiai/';
    const title = 'Tecnologia em Sorocaba';
    const rightLink = 'https://g1.globo.com/sp/sorocaba-jundiai/noticia/article.ghtml';
    const correctImage = 'https://cdn.example.org/correct.jpeg';
    final story = TechStory(title, 'G1',
        Uri.parse('https://news.google.com/rss/articles/g1'), null,
        publisherSite: Uri.parse('https://g1.globo.com'));
    String item(String headline, String link, String image) =>
        '<item><title>$headline</title><link>$link</link>'
        '<media:content medium="image" url="$image"/></item>';
    http.Response feed(String items) => http.Response.bytes(utf8.encode(
        '<rss xmlns:media="http://search.yahoo.com/mrss/"><channel>$items</channel></rss>'),
        200, headers: {'content-type': 'application/xml; charset=utf-8'});

    test('national miss recovers exact regional media image', () async {
      final calls = <String>[];
      final client = MockClient((request) async {
        final url = request.url.toString();
        calls.add(url);
        expect(request.followRedirects, isFalse);
        if (url == national || url == technology) {
          return feed(item('Outra notícia', 'https://g1.globo.com/other',
              'https://cdn.example.org/wrong.jpeg'));
        }
        expect(url, regional);
        return feed(item(title, rightLink, correctImage));
      });
      addTearDown(client.close);
      expect((await readStoryImage(client, story)).toString(), correctImage);
      expect(calls.first, national);
      expect(calls.skip(1), unorderedEquals([technology, regional]));
    });

    test('national match preserves existing behavior without extra requests', () async {
      final calls = <String>[];
      final client = MockClient((request) async {
        calls.add(request.url.toString());
        return feed(item(title, rightLink, correctImage));
      });
      addTearDown(client.close);
      expect((await readStoryImage(client, story)).toString(), correctImage);
      expect(calls, [national]);
    });

    test('technology feed recovers image when national and regional fail', () async {
      final calls = <String>[];
      final client = MockClient((request) async {
        final url = request.url.toString();
        calls.add(url);
        if (url == technology) return feed(item(title, rightLink, correctImage));
        return http.Response('', 503);
      });
      addTearDown(client.close);
      expect((await readStoryImage(client, story)).toString(), correctImage);
      expect(calls.first, national);
      expect(calls.skip(1), unorderedEquals([technology, regional]));
    });

    test('different matching article links across supplements are rejected', () async {
      final calls = <String>[];
      final client = MockClient((request) async {
        final url = request.url.toString();
        calls.add(url);
        if (url == national) return feed('');
        if (url == technology) return feed(item(title,
            'https://g1.globo.com/tech', 'https://cdn.example.org/tech.jpeg'));
        if (url == regional) return feed(item(title, rightLink, correctImage));
        expect(request.url, story.url);
        return http.Response('<html></html>', 200,
            headers: {'content-type': 'text/html'});
      });
      addTearDown(client.close);
      expect(await readStoryImage(client, story), isNull);
      expect(calls.first, national);
      expect(calls.skip(1).take(2), unorderedEquals([technology, regional]));
      expect(calls.last, story.url.toString());
    });

    test('ambiguous national result cannot be overridden by secondary feeds', () async {
      final calls = <String>[];
      final client = MockClient((request) async {
        final url = request.url.toString();
        calls.add(url);
        if (url == national) return feed(item(title, rightLink, correctImage) +
            item(title, 'https://g1.globo.com/other', 'https://cdn.example.org/wrong.jpeg'));
        expect(request.url, story.url);
        return http.Response('<html></html>', 200,
            headers: {'content-type': 'text/html'});
      });
      addTearDown(client.close);
      expect(await readStoryImage(client, story), isNull);
      expect(calls, [national, story.url.toString()]);
    });
  });

  test('publisher RSS uses its description image and preserves original Google link', () {
    final story = TechStory('Notícia', 'G1',
        Uri.parse('https://news.google.com/rss/articles/a'), null,
        publisherSite: Uri.parse('https://g1.globo.com'));
    final match = matchPublisherStory('''<rss><channel><item>
      <title>Notícia</title><link>https://g1.globo.com/story</link>
      <description><![CDATA[<img src="https://cdn.example.org/main.jpg">]]></description>
      </item></channel></rss>''', story);
    expect(match?.url, story.url);
    expect(match?.articleUrl.toString(), 'https://g1.globo.com/story');
    expect(match?.cover.toString(), 'https://cdn.example.org/main.jpg');
  });

  test('publisher RSS without image resolves metadata on matched article only', () async {
    final story = TechStory('Notícia', 'CNN',
        Uri.parse('https://news.google.com/rss/articles/a'), null,
        publisherSite: Uri.parse('https://www.cnnbrasil.com.br'));
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add(request.url.toString());
      if (request.url.path == '/feed/') {
        expect(request.url.host, 'admin.cnnbrasil.com.br');
        expect(request.followRedirects, isFalse);
        return http.Response.bytes(utf8.encode(
            '<rss><channel><item><title>Notícia</title>'
            '<link>https://www.cnnbrasil.com.br/story</link>'
            '</item></channel></rss>'), 200);
      }
      return http.Response('<meta property="og:image" content="https://cdn.example.org/main.jpg">',
          200, headers: {'content-type': 'text/html'});
    });
    addTearDown(client.close);
    expect((await readStoryImage(client, story)).toString(), 'https://cdn.example.org/main.jpg');
    expect(calls, ['https://admin.cnnbrasil.com.br/feed/', 'https://www.cnnbrasil.com.br/story']);
  });

  test('unavailable publisher feed falls back to normal Google handling', () async {
    final story = TechStory('Notícia', 'UOL',
        Uri.parse('https://news.google.com/rss/articles/a'), null,
        publisherSite: Uri.parse('https://economia.uol.com.br'));
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add(request.url.host);
      if (request.url.host == 'rss.uol.com.br') return http.Response('', 503);
      return http.Response('<html></html>', 200, headers: {'content-type': 'text/html'});
    });
    addTearDown(client.close);
    expect(await readStoryImage(client, story), isNull);
    expect(calls, ['rss.uol.com.br', 'news.google.com']);
  });

  test('CNN body thumbnails use article OG image first, retaining same-story fallback', () async {
    final story = TechStory('Notícia de café', 'CNN Brasil',
        Uri.parse('https://news.google.com/rss/articles/cnn'), null,
        publisherSite: Uri.parse('https://www.cnnbrasil.com.br'));
    final calls = <String>[];
    var metadataAvailable = true;
    final client = MockClient((request) async {
      calls.add(request.url.toString());
      if (request.url.path == '/feed/') {
        expect(request.url.host, 'admin.cnnbrasil.com.br');
        expect(request.followRedirects, isFalse);
        return http.Response.bytes(utf8.encode('''<rss xmlns:content="http://purl.org/rss/1.0/modules/content/">
          <channel><item><title>Notícia de café</title>
          <link>https://www.cnnbrasil.com.br/agro/story/</link>
          <content:encoded><![CDATA[<img src="https://admin.cnnbrasil.com.br/thumb.jpg?w=200">]]></content:encoded>
          </item></channel></rss>'''), 200);
      }
      if (!metadataAvailable) return http.Response('', 403);
      return http.Response(
          '<meta property="og:image" content="https://admin.cnnbrasil.com.br/main.jpg">',
          200, headers: {'content-type': 'text/html'});
    });
    addTearDown(client.close);
    final images = await readStoryImages(client, story);
    expect(images.map((image) => image.toString()), [
      'https://admin.cnnbrasil.com.br/main.jpg',
      'https://admin.cnnbrasil.com.br/thumb.jpg?w=200',
    ]);
    expect(calls, ['https://admin.cnnbrasil.com.br/feed/',
      'https://www.cnnbrasil.com.br/agro/story/']);
    metadataAvailable = false;
    expect((await readStoryImage(client, story)).toString(),
        'https://admin.cnnbrasil.com.br/thumb.jpg?w=200');
  });

  test('Blue Studio listing matches exact heading and photo despite Google prefix', () async {
    final story = TechStory('Agência de Comunicação - Tecnologia no transporte', 'Estadão Blue Studio',
        Uri.parse('https://news.google.com/rss/articles/estadao'), null,
        publisherSite: Uri.parse('https://bluestudio.estadao.com.br'));
    const markup = '''<ul>
      <li><a href="/agencia-de-comunicacao/outra/"><h2>Outra notícia</h2>
      <img alt="Outra notícia" src="/wrong1.jpg"></a></li>
      <li><a href="https://unrelated.example.org/story"><h2>Tecnologia no transporte</h2>
      <img alt="Tecnologia no transporte" src="https://unrelated.example.org/wrong2.jpg"></a></li>
      <li><a href="/agencia-de-comunicacao/knewin-dino/transporte/">
      <img alt="Logomarca" src="/logo.jpg"><h2>Tecnologia no transporte</h2>
      <img alt="Tecnologia no transporte" src="/main.jpg"></a></li>
      </ul>''';
    final matched = matchBlueStudioStory(markup, story);
    expect(matched?.url, story.url);
    expect(matched?.articleUrl.toString(),
        'https://bluestudio.estadao.com.br/agencia-de-comunicacao/knewin-dino/transporte/');
    expect(matched?.cover.toString(), 'https://bluestudio.estadao.com.br/main.jpg');
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      expect(request.url.toString(), 'https://bluestudio.estadao.com.br/agencia-de-comunicacao/');
      return http.Response.bytes(utf8.encode(markup), 200, headers: {'content-type': 'text/html'});
    });
    addTearDown(client.close);
    expect((await readStoryImage(client, story)).toString(),
        'https://bluestudio.estadao.com.br/main.jpg');
    expect(calls, 1);
  });

  test('Blue Studio listing does not accept ambiguous headlines or unrelated image alt', () {
    final story = TechStory('Agência de Comunicação - Notícia', 'Estadão Blue Studio',
        Uri.parse('https://news.google.com/rss/articles/estadao'), null,
        publisherSite: Uri.parse('https://bluestudio.estadao.com.br'));
    const first = '<a href="/agencia-de-comunicacao/a"><h2>Notícia</h2>'
        '<img alt="Logomarca" src="/logo.jpg"></a>';
    const second = '<a href="/agencia-de-comunicacao/b"><h2>Notícia</h2>'
        '<img alt="Notícia" src="/other.jpg"></a>';
    expect(matchBlueStudioStory(first, story)?.cover, isNull);
    expect(matchBlueStudioStory(first + second, story), isNull);
  });

  test('personal forecast uses Magé and reads current and daily values', () async {
    final client = MockClient((request) async {
      expect(request.url.host, 'api.open-meteo.com');
      expect(request.url.path, '/v1/forecast');
      expect(request.url.queryParameters['latitude'], '-22.65278');
      expect(request.url.queryParameters['longitude'], '-43.04056');
      expect(request.url.queryParameters['timezone'], 'auto');
      expect(request.url.queryParameters['forecast_days'], '1');
      return http.Response(jsonEncode({
        'current': {'temperature_2m': 26.0, 'weather_code': 0},
        'daily': {
          'temperature_2m_min': [25.9],
          'temperature_2m_max': [33.2],
          'precipitation_probability_max': [95],
        },
      }), 200);
    });
    addTearDown(client.close);
    final w = await readWeather(client, personalWeatherEndpoint, personalWeatherCity);
    expect(w.city, 'Magé, RJ');
    expect([w.temperature, w.low, w.high, w.rain, w.code], [26, 26, 33, 95, 0]);
  });

  test('V6 retains original weather artwork and both CNPJ icons', () {
    expect(mrNewsIcons['weather'], contains('#ffbe46'));
    expect(mrNewsIcons.keys,containsAll(['building','magnifying-glass']));
  });
}
