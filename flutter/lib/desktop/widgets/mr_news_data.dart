import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

String cnpjDigits(String input) =>
    input.toUpperCase().replaceAll(RegExp(r'[./\s-]'), '');

String formatCompanyId(String input) {
  final id = cnpjDigits(input);
  final out = StringBuffer();
  const separators = {2: '.', 5: '.', 8: '/', 12: '-'};
  for (var i = 0; i < id.length; i++) {
    out.write(separators[i] ?? '');
    out.write(id[i]);
  }
  return out.toString();
}

bool validCompanyId(String input) {
  final id = cnpjDigits(input);
  if (!RegExp(r'^[A-Z0-9]{12}[0-9]{2}$').hasMatch(id) ||
      id.split('').toSet().length == 1) return false;
  for (final end in [12, 13]) {
    var sum = 0;
    for (var i = 0; i < end; i++) {
      sum += (id.codeUnitAt(i) - 48) * (2 + (end - i - 1) % 8);
    }
    final mod = sum % 11;
    if (id.codeUnitAt(end) - 48 != (mod < 2 ? 0 : 11 - mod)) return false;
  }
  return true;
}

class CardFailure implements Exception {
  const CardFailure(this.message);
  final String message;
}

Future<String> _read(http.Client client, Uri url, {bool company = false}) async {
  if (url.scheme != 'https' || url.host.isEmpty || url.userInfo.isNotEmpty) {
    throw const FormatException();
  }
  final response = await client.send(http.Request('GET', url)..followRedirects = false);
  if (response.statusCode != 200) {
    if (company && response.statusCode == 404) {
      throw const CardFailure('CNPJ não encontrado.');
    }
    if (company && response.statusCode == 400) {
      throw const CardFailure('CNPJ não aceito pela BrasilAPI.');
    }
    if (response.statusCode == 429) {
      throw const CardFailure('Limite atingido. Tente mais tarde.');
    }
    throw const CardFailure('Serviço indisponível.');
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response.stream) {
    if (bytes.length + chunk.length > 2097152) throw const FormatException();
    bytes.add(chunk);
  }
  return utf8.decode(bytes.takeBytes());
}

Future<Map<String,String>> consultCompany(http.Client client, String value) async {
  if (!validCompanyId(value)) throw const CardFailure('Confira o CNPJ informado.');
  final id = cnpjDigits(value);
  final url = Uri.https('brasilapi.com.br', '/api/cnpj/v1/$id');
  final raw = await _read(client, url, company: true).timeout(const Duration(seconds: 12));
  final data = jsonDecode(raw) as Map<String,dynamic>;
  String field(String key) => data[key]?.toString().trim() ?? '';
  String join(List<String> parts, String separator) =>
      parts.where((p) => p.isNotEmpty).join(separator);
  if (cnpjDigits(field('cnpj')) != id || field('razao_social').isEmpty) {
    throw const CardFailure('Resposta inválida da BrasilAPI.');
  }
  final cep = field('cep');
  return {
    'Razão social': field('razao_social'),
    'Nome fantasia': field('nome_fantasia'),
    'CNPJ': formatCompanyId(id),
    'Situação cadastral': field('descricao_situacao_cadastral'),
    'Endereço': join([join([field('descricao_tipo_de_logradouro'),field('logradouro')], ' '),
      field('numero'),field('complemento'),field('bairro')], ', '),
    'Município / UF': join([field('municipio'),field('uf')], ' / '),
    'CEP': cep.length == 8 ? '${cep.substring(0,5)}-${cep.substring(5)}' : cep,
    'Atividade principal': join([field('cnae_fiscal'),field('cnae_fiscal_descricao')], ' · '),
  };
}

// Personal reader only. Keep these endpoints out of the team build.
final personalTechnologyFeed = Uri.parse(
  'https://news.google.com/rss/search?q=tecnologia&hl=pt-BR&gl=BR&ceid=BR:pt-419',
);
const personalWeatherCity = 'Magé, RJ';
final personalWeatherEndpoint = Uri.https('api.open-meteo.com', '/v1/forecast', {
  'latitude': '-22.65278',
  'longitude': '-43.04056',
});

class TechStory {
  const TechStory(this.title, this.publisher, this.url, this.cover);
  final String title, publisher;
  final Uri url;
  final Uri? cover;
}

Uri? _https(String? value) {
  final url = Uri.tryParse(value?.trim() ?? '');
  if (url == null || url.scheme != 'https' || url.host.isEmpty ||
      url.userInfo.isNotEmpty || url.port != 443) return null;
  return url;
}

List<TechStory> parseTechFeed(String xml) {
  if (RegExp(r'<!DOCTYPE|<!ENTITY',caseSensitive:false).hasMatch(xml)) {
    throw const FormatException();
  }
  final stories = <TechStory>[];
  final seen = <Uri>{};
  for (final item in XmlDocument.parse(xml).findAllElements('item')) {
    final url = _https(item.getElement('link')?.innerText);
    final title = item.getElement('title')?.innerText.trim() ?? '';
    if (url == null || title.isEmpty || !seen.add(url)) continue;
    final publisher = item.getElement('source')?.innerText.trim() ?? '';
    Uri? cover;
    for (final child in item.childElements) {
      final type = child.getAttribute('type') ?? '';
      if (child.name.local == 'thumbnail' ||
          (child.name.local == 'content' && child.name.prefix == 'media') ||
          (child.name.local == 'enclosure' && type.startsWith('image/'))) {
        cover = _https(child.getAttribute('url'));
        if (cover != null) break;
      }
    }
    // Google News often appends the publisher already shown above the headline.
    final suffix = ' - $publisher';
    final headline = publisher.isNotEmpty && title.endsWith(suffix) &&
            title.length > suffix.length
        ? title.substring(0, title.length - suffix.length)
        : title;
    stories.add(TechStory(headline, publisher.isEmpty ? url.host : publisher, url, cover));
    if (stories.length == 5) break;
  }
  return stories;
}

Future<List<TechStory>> readTechFeed(http.Client client, Uri endpoint) async =>
    parseTechFeed(await _read(client, endpoint).timeout(const Duration(seconds:12)));

class NewsWeather {
  const NewsWeather(this.city, this.temperature, this.low, this.high, this.rain, this.code);
  final String city;
  final int temperature, low, high, rain, code;
}

Future<NewsWeather> readWeather(http.Client client, Uri endpoint, String city) async {
  final uri = endpoint.replace(queryParameters: {
    ...endpoint.queryParameters, 'current':'temperature_2m,weather_code',
    'daily':'temperature_2m_min,temperature_2m_max,precipitation_probability_max',
    'forecast_days':'1','timezone':'auto','temperature_unit':'celsius',
  });
  final raw = await _read(client, uri).timeout(const Duration(seconds:12));
  final data = jsonDecode(raw) as Map<String,dynamic>;
  int today(String key) => (data['daily'][key][0] as num).round();
  return NewsWeather(city, (data['current']['temperature_2m'] as num).round(),
      today('temperature_2m_min'), today('temperature_2m_max'),
      today('precipitation_probability_max'), (data['current']['weather_code'] as num).toInt());
}
