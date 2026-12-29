import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mr_news_data.dart';
import 'package:flutter_hbb/desktop/widgets/mr_news_icons.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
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
      expect(request.url.toString(), 'https://brasilapi.com.br/api/cnpj/v1/00000000000191');
      return http.Response.bytes(utf8.encode(jsonEncode({
        'cnpj': calls == 1 ? '00000000000191' : '00000000000190',
        'razao_social': 'Organização', 'cep':'70040912',
      })),200);
    });
    addTearDown(client.close);
    await expectLater(consultCompany(client,'123'),throwsA(isA<CardFailure>()));
    expect(calls,0);
    final data = await consultCompany(client,'00.000.000/0001-91');
    expect(data['Razão social'],'Organização');
    expect(data['CEP'],'70040-912');
    await expectLater(consultCompany(client,'00000000000191'),throwsA(isA<CardFailure>()));
  });

  test('RSS ignores unsafe URLs and duplicates and keeps covers optional', () {
    const feed = '''<rss xmlns:media="http://search.yahoo.com/mrss/"><channel>
    <item><title>Ignore</title><link>file:///tmp/test</link></item>
    <item><title>Teste</title><link>https://example.org/a</link>
    <media:thumbnail url="https://example.org/a.png"/></item>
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
