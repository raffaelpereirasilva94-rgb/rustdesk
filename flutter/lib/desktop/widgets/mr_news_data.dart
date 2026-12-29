import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:html/parser.dart' as html;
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
  final ie = await readCompanyStateRegistrations(client, id);
  return {
    'Razão social': field('razao_social'),
    'Nome fantasia': field('nome_fantasia'),
    'CNPJ': formatCompanyId(id),
    'Inscrição estadual (IE)': ie,
    'Situação cadastral': field('descricao_situacao_cadastral'),
    'Endereço': join([join([field('descricao_tipo_de_logradouro'),field('logradouro')], ' '),
      field('numero'),field('complemento'),field('bairro')], ', '),
    'Município / UF': join([field('municipio'),field('uf')], ' / '),
    'CEP': cep.length == 8 ? '${cep.substring(0,5)}-${cep.substring(5)}' : cep,
    'CNAE principal': formatCnae(field('cnae_fiscal'), field('cnae_fiscal_descricao')),
    if (data['cnaes_secundarios'] is List)
      'CNAEs secundários': (data['cnaes_secundarios'] as List)
          .whereType<Map<String, dynamic>>()
          .where((entry) => entry['codigo'] != null && entry['codigo'].toString() != '0')
          .map((entry) => formatCnae(entry['codigo'].toString(),
              entry['descricao']?.toString() ?? ''))
          .where((entry) => entry.isNotEmpty).join('\n'),
  };
}

// Complement only the IE field. Never replace the BrasilAPI company record.
Future<String> readCompanyStateRegistrations(http.Client client, String id) async {
  const unavailable = 'IE indisponível para consulta.';
  if (!validCompanyId(id)) return unavailable;
  id = cnpjDigits(id);
  try {
    final endpoint = Uri.https('publica.cnpj.ws', '/cnpj/$id');
    final raw = await _read(client, endpoint).timeout(const Duration(seconds: 8));
    final data = jsonDecode(raw) as Map<String, dynamic>;
    final establishment = data['estabelecimento'];
    if (establishment is! Map<String, dynamic> ||
        cnpjDigits(establishment['cnpj']?.toString() ?? '') != id) return unavailable;
    final registrations = establishment['inscricoes_estaduais'];
    if (registrations is! List) return unavailable;
    if (registrations.isEmpty) return 'Nenhuma IE retornada pela base.';
    final entries = <String>{};
    for (final registration in registrations.whereType<Map<String, dynamic>>()) {
      final number = registration['inscricao_estadual']?.toString().trim() ?? '';
      if (number.isEmpty) continue;
      final state = registration['estado'];
      final uf = state is Map ? state['sigla']?.toString().trim() ?? '' : '';
      final active = registration['ativo'];
      final status = active == true ? 'Ativa' : active == false ? 'Inativa'
          : 'Situação não informada';
      entries.add([uf, number, status].where((part) => part.isNotEmpty).join(' · '));
    }
    return entries.isEmpty ? unavailable : entries.join('\n');
  } on CardFailure catch (failure) {
    return failure.message == 'Limite atingido. Tente mais tarde.'
        ? 'Limite de consulta da IE atingido. Tente mais tarde.' : unavailable;
  } catch (_) {
    return unavailable;
  }
}

String formatCnae(String code, String description) {
  final formatted = RegExp(r'^\d{7}$').hasMatch(code)
      ? '${code.substring(0, 4)}-${code.substring(4, 5)}/${code.substring(5)}'
      : code;
  return [formatted, description].where((part) => part.isNotEmpty).join(' · ');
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
  const TechStory(this.title, this.publisher, this.url, this.cover,
      {this.publisherSite, this.articleUrl, this.coverFromBody = false});
  final String title, publisher;
  final Uri url;
  final Uri? cover, publisherSite, articleUrl;
  final bool coverFromBody;
}

Uri? _https(String? value) {
  final url = Uri.tryParse(value?.trim() ?? '');
  if (url == null || url.scheme != 'https' || url.host.isEmpty ||
      url.userInfo.isNotEmpty || url.port != 443) return null;
  return url;
}

Uri? _publicHttps(Uri? url) {
  if (url == null || _https(url.toString()) == null ||
      !RegExp(r'^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$')
          .hasMatch(url.host) ||
      const ['local', 'localhost', 'internal', 'lan', 'home', 'test', 'invalid', 'arpa', 'onion']
          .contains(url.host.split('.').last)) return null;
  return url;
}

Uri? _publicImage(Uri base, String? value) {
  if (value == null || value.trim().isEmpty) return null;
  try {
    return _publicHttps(base.resolve(value.trim()));
  } on FormatException {
    return null;
  }
}

bool _isGoogleNews(Uri url) => url.host == 'news.google.com';

bool _samePublisher(Uri url, Uri? site) {
  if (site == null) return false;
  final host = site.host.startsWith('www.') ? site.host.substring(4) : site.host;
  return url.host == host || url.host.endsWith('.$host');
}

List<TechStory> parseTechFeed(String xml, {int limit = 5,
    bool upgradeLegacyHttp = false}) {
  Uri? secureFeedLink(String? value) {
    final secure = _https(value);
    if (secure != null || !upgradeLegacyHttp) return secure;
    final legacy = Uri.tryParse(value?.trim() ?? '');
    // Official RSS may still publish legacy HTTP links. Try HTTPS only;
    // never send an HTTP request or change the host/article path.
    if (legacy == null || legacy.scheme != 'http' || legacy.port != 80 ||
        legacy.userInfo.isNotEmpty) return null;
    return _publicHttps(legacy.replace(scheme: 'https', port: 443));
  }
  if (limit < 1 || limit > 20) throw ArgumentError.value(limit);
  if (RegExp(r'<!DOCTYPE|<!ENTITY',caseSensitive:false).hasMatch(xml)) {
    throw const FormatException();
  }
  final stories = <TechStory>[];
  final seen = <Uri>{};
  for (final item in XmlDocument.parse(xml).findAllElements('item')) {
    final url = secureFeedLink(item.getElement('link')?.innerText);
    final title = item.getElement('title')?.innerText.trim() ?? '';
    if (url == null || title.isEmpty || !seen.add(url)) continue;
    final source = item.getElement('source');
    final publisher = source?.innerText.trim() ?? '';
    final publisherSite = _publicHttps(_https(source?.getAttribute('url')));
    Uri? cover;
    for (final child in item.descendants.whereType<XmlElement>()) {
      final type = child.getAttribute('type') ?? '';
      if (child.name.local == 'thumbnail' ||
          (child.name.local == 'content' && child.name.prefix == 'media' &&
              (type.startsWith('image/') || child.getAttribute('medium') == 'image')) ||
          (child.name.local == 'enclosure' && type.startsWith('image/'))) {
        cover = _publicHttps(secureFeedLink(child.getAttribute('url')));
        if (cover != null) break;
      }
    }
    final description = html.parseFragment(item.getElement('description')?.innerText ?? '');
    if (cover == null) {
      for (final image in description.querySelectorAll('img')) {
        cover = _publicHttps(secureFeedLink(image.attributes['src']));
        if (cover != null) break;
      }
    }
    // Some feeds expose the publisher's real article link in the description.
    Uri? articleUrl;
    for (final anchor in description.querySelectorAll('a')) {
      final link = _publicHttps(_https(anchor.attributes['href']));
      final label = anchor.text.trim();
      if (link != null && _samePublisher(link, publisherSite) &&
          (label == title || '$label - $publisher' == title) &&
          link.path.isNotEmpty && link.path != '/') {
        articleUrl = link;
        break;
      }
    }
    // Google News often appends the publisher already shown above the headline.
    final suffix = ' - $publisher';
    final headline = publisher.isNotEmpty && title.endsWith(suffix) &&
            title.length > suffix.length
        ? title.substring(0, title.length - suffix.length)
        : title;
    stories.add(TechStory(headline, publisher.isEmpty ? url.host : publisher, url, cover,
        publisherSite: publisherSite, articleUrl: articleUrl));
    if (stories.length == limit) break;
  }
  return stories;
}

Future<List<TechStory>> readTechFeed(http.Client client, Uri endpoint, {int limit = 5}) async =>
    parseTechFeed(await _read(client, endpoint).timeout(const Duration(seconds:12)), limit: limit);

// Shared URL policy for the verified-photo reader and its local cache.
bool isPublicNewsUrl(Uri? url) => _publicHttps(url) != null;

// Read public article metadata, not scripts, cookies, or Google redirect tokens.
Uri? parseArticleImage(String markup, Uri article) {
  final document = html.parse(markup);
  final metas = document.head?.querySelectorAll('meta') ?? [];
  for (final name in ['og:image:secure_url', 'og:image', 'twitter:image', 'twitter:image:src']) {
    for (final meta in metas) {
      if (meta.attributes['property']?.toLowerCase() == name ||
          meta.attributes['name']?.toLowerCase() == name) {
        final image = _publicImage(article, meta.attributes['content']);
        if (image != null) return image;
      }
    }
  }
  for (final element in document.querySelectorAll('article figure img, article img')) {
    final image = _publicImage(article, element.attributes['data-src']) ??
        _publicImage(article, element.attributes['src']);
    if (image != null) return image;
  }
  return null;
}

// Public publisher RSS feeds for exact Google News enrichment and approved
// reserve sources. Never guess article URLs or substitute another story's photo.
const _publisherFeeds = <String, String>{
  'revistapegn.globo.com': 'https://revistapegn.globo.com/rss/pegn',
  'g1.globo.com': 'https://g1.globo.com/rss/g1/',
  // The public www feed redirects Dart clients to the publisher's admin feed.
  'cnnbrasil.com.br': 'https://admin.cnnbrasil.com.br/feed/',
  'economia.uol.com.br': 'https://rss.uol.com.br/feed/economia.xml',
};

// Only the G1 national feed can use these verified, bounded alternatives.
// The Google News headline and original click URL remain unchanged.
const _g1SupplementalFeeds = [
  'https://g1.globo.com/rss/g1/tecnologia/',
  'https://g1.globo.com/rss/g1/sp/sorocaba-jundiai/',
];

// The reserve is deliberately limited to official, already approved RSS
// endpoints. Google News remains the primary source; reserve entries carry
// their own original article link, headline and photo, never a Google match.
class _OfficialReserveSource {
  const _OfficialReserveSource(this.name, this.feed, this.site,
      {this.requireTopicPath = false});
  final String name, feed, site;
  final bool requireTopicPath;
}

const _officialReserveSources = [
  _OfficialReserveSource('G1', 'https://g1.globo.com/rss/g1/tecnologia/',
      'https://g1.globo.com'),
  _OfficialReserveSource('UOL Economia', 'https://rss.uol.com.br/feed/economia.xml',
      'https://economia.uol.com.br'),
  _OfficialReserveSource('PEGN', 'https://revistapegn.globo.com/rss/pegn',
      'https://revistapegn.globo.com'),
  _OfficialReserveSource('CNN Brasil', 'https://admin.cnnbrasil.com.br/feed/',
      'https://cnnbrasil.com.br', requireTopicPath: true),
];

class OfficialNewsReserve {
  OfficialNewsReserve(List<TechStory> stories, Map<String, int> sourceCounts)
      : stories = List.unmodifiable(stories),
        sourceCounts = Map.unmodifiable(sourceCounts);
  final List<TechStory> stories;
  // -1 = source request or parse failed; 0 = no eligible headlines.
  final Map<String, int> sourceCounts;
}

Future<String> _readOfficialRss(http.Client client,
    _OfficialReserveSource source) async {
  var url = Uri.parse(source.feed);
  final origin = url.host;
  final site = Uri.parse(source.site);
  for (var hop = 0; hop <= 2; hop++) {
    if (!isPublicNewsUrl(url) ||
        (url.host != origin && !_samePublisher(url, site))) {
      throw const FormatException('Unapproved RSS redirect');
    }
    final response = await client.send(http.Request('GET', url)
      ..followRedirects = false
      ..headers['Accept'] = 'application/rss+xml,application/xml,text/xml,*/*;q=0.1');
    if (const [301, 302, 303, 307, 308].contains(response.statusCode)) {
      await response.stream.listen((_) {}).cancel();
      final next = response.headers['location'];
      if (next == null) throw const FormatException('RSS redirect without location');
      url = url.resolve(next);
      continue;
    }
    if (response.statusCode != 200 ||
        (response.contentLength ?? 0) > 2097152) {
      await response.stream.listen((_) {}).cancel();
      throw const FormatException('RSS unavailable');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(const Duration(seconds: 5))) {
      if (bytes.length + chunk.length > 2097152) throw const FormatException();
      bytes.add(chunk);
    }
    final raw = bytes.takeBytes();
    // Some Brazilian publisher feeds still declare an ISO-8859-1 encoding.
    final prefix = latin1.decode(raw.take(256).toList()).toLowerCase();
    final type = response.headers['content-type']?.toLowerCase() ?? '';
    if (RegExp(r'(iso-8859-1|latin-?1)').hasMatch('$type $prefix')) {
      return latin1.decode(raw);
    }
    return utf8.decode(raw);
  }
  throw const FormatException('Too many RSS redirects');
}

Future<List<TechStory>?> _readReserveSource(
    http.Client client, _OfficialReserveSource source) async {
  try {
    final xml = await _readOfficialRss(client, source)
        .timeout(const Duration(seconds: 12));
    final site = Uri.parse(source.site);
    return [
      for (final story in parseTechFeed(xml, limit: 20, upgradeLegacyHttp: true))
        if (isPublicNewsUrl(story.url) && _samePublisher(story.url, site) &&
            story.url.path.isNotEmpty && story.url.path != '/' &&
            (!source.requireTopicPath ||
              story.url.pathSegments.any((part) => const {
                'tecnologia', 'economia', 'business', 'ciencia', 'inovacao',
                'inteligencia-artificial', 'seguranca-da-informacao',
              }.contains(part.toLowerCase()))))
          TechStory(story.title, source.name, story.url, story.cover,
              publisherSite: site, articleUrl: story.url),
    ];
  } catch (_) {
    return null;
  }
}

// Independent failures must not block the other approved publishers.
// Interleave their headlines to avoid consuming the whole reserve on one site.
Future<OfficialNewsReserve> readOfficialNewsReserve(http.Client client) async {
  final results = await Future.wait(_officialReserveSources.map(
      (source) => _readReserveSource(client, source)));
  final counts = <String, int>{};
  for (var i = 0; i < results.length; i++) {
    counts[_officialReserveSources[i].name] = results[i]?.length ?? -1;
  }
  final stories = <TechStory>[];
  final seen = <Uri>{};
  for (var row = 0; row < 20 && stories.length < 20; row++) {
    for (final entries in results) {
      if (entries != null && row < entries.length &&
          stories.length < 20 && seen.add(entries[row].url)) {
        stories.add(entries[row]);
      }
    }
  }
  return OfficialNewsReserve(stories, counts);
}

Uri? _publisherFeed(TechStory story) {
  final site = story.publisherSite;
  if (site == null) return null;
  final host = site.host.startsWith('www.') ? site.host.substring(4) : site.host;
  final feed = _publisherFeeds[host];
  return feed == null ? null : Uri.parse(feed);
}

String _headlineKey(String text) => text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

// Inspect only the matching news item; look through the publisher's entire
// bounded feed, not just its first five headlines.
TechStory? matchPublisherStory(String xml, TechStory story) =>
    _matchPublisherStory(xml, story).story;

class _PublisherStoryMatch {
  const _PublisherStoryMatch(this.story, {this.ambiguous = false});
  final TechStory? story;
  final bool ambiguous;
}

_PublisherStoryMatch _matchPublisherStory(String xml, TechStory story) {
  if (story.publisherSite == null ||
      RegExp(r'<!DOCTYPE|<!ENTITY', caseSensitive: false).hasMatch(xml)) {
    return const _PublisherStoryMatch(null);
  }
  TechStory? match;
  final headline = _headlineKey(story.title);
  if (headline.isEmpty) return const _PublisherStoryMatch(null);
  for (final item in XmlDocument.parse(xml).findAllElements('item')) {
    if (_headlineKey(item.getElement('title')?.innerText ?? '') != headline) continue;
    final link = _publicHttps(_https(item.getElement('link')?.innerText));
    if (link == null || !_samePublisher(link, story.publisherSite) ||
        link.path.isEmpty || link.path == '/') continue;
    // Distinguish an absent headline from an ambiguous one so a secondary
    // feed cannot silently override an ambiguous primary result.
    if (match != null && match.articleUrl != link) {
      return const _PublisherStoryMatch(null, ambiguous: true);
    }

    Uri? image;
    var coverFromBody = false;
    for (final child in item.descendants.whereType<XmlElement>()) {
      final type = child.getAttribute('type') ?? '';
      final mediaImage = child.name.local == 'content' &&
          child.name.prefix == 'media' &&
          (type.startsWith('image/') || child.getAttribute('medium') == 'image');
      if (mediaImage || child.name.local == 'thumbnail' ||
          (child.name.local == 'enclosure' && type.startsWith('image/'))) {
        final candidate = _publicImage(link, child.getAttribute('url'));
        if (candidate != null && candidate != story.cover) {
          image = candidate;
          break;
        }
      }
    }
    if (image == null) {
      final fragments = [
        item.getElement('description')?.innerText ?? '',
        for (final child in item.childElements)
          if (child.name.local == 'encoded') child.innerText,
      ];
      for (final fragment in fragments) {
        final markup = html.parseFragment(fragment);
        for (final element in markup.querySelectorAll('img')) {
          final candidate = _publicImage(link, element.attributes['data-src']) ??
              _publicImage(link, element.attributes['src']);
          if (candidate != null && candidate != story.cover) {
            image = candidate;
            coverFromBody = true;
            break;
          }
        }
        if (image != null) break;
      }
    }
    match = TechStory(story.title, story.publisher, story.url,
        image ?? match?.cover, publisherSite: story.publisherSite, articleUrl: link,
        coverFromBody: image != null ? coverFromBody : (match?.coverFromBody ?? false));
  }
  return _PublisherStoryMatch(match);
}

// This publisher advertises the matching article directly on its public
// Agência de Comunicação listing rather than exposing a confirmed RSS feed.
final _blueStudioListing = Uri.https('bluestudio.estadao.com.br', '/agencia-de-comunicacao/');

bool _isBlueStudio(TechStory story) =>
    story.publisherSite?.host == _blueStudioListing.host;

TechStory? matchBlueStudioStory(String markup, TechStory story) {
  if (!_isBlueStudio(story)) return null;
  final title = _headlineKey(story.title).replaceFirst(
      RegExp(r'^agência de comunicação\s*[-–—]\s*'), '');
  if (title.isEmpty) return null;
  final page = html.parse(markup);
  TechStory? match;
  for (final anchor in page.querySelectorAll('a[href]')) {
    if (!anchor.querySelectorAll('h1,h2,h3,h4').any(
        (heading) => _headlineKey(heading.text) == title)) continue;
    final link = _publicImage(_blueStudioListing, anchor.attributes['href']);
    if (link == null || link.host != _blueStudioListing.host ||
        !link.path.startsWith(_blueStudioListing.path) ||
        link.path == _blueStudioListing.path) continue;
    if (match != null && match.articleUrl != link) return null;
    // Only use the image attached to the exact heading, not another card.
    Uri? image;
    for (final element in anchor.querySelectorAll('img')) {
      if (_headlineKey(element.attributes['alt'] ?? '') != title) continue;
      final candidate = _publicImage(link, element.attributes['data-src']) ??
          _publicImage(link, element.attributes['src']);
      if (candidate != null && candidate != story.cover) {
        image = candidate;
        break;
      }
    }
    match = TechStory(story.title, story.publisher, story.url,
        image ?? match?.cover, publisherSite: story.publisherSite, articleUrl: link);
  }
  return match;
}

Future<TechStory?> _readG1PublisherStory(
    http.Client client, TechStory story, Uri primary) async {
  Future<_PublisherStoryMatch> readFeed(Uri endpoint) async {
    try {
      final xml = await _read(client, endpoint).timeout(const Duration(seconds: 6));
      return _matchPublisherStory(xml, story);
    } catch (_) {
      return const _PublisherStoryMatch(null);
    }
  }

  final national = await readFeed(primary);
  if (national.ambiguous) return null;
  if (national.story != null) return national.story;

  // At most two parallel requests after a national miss. Together with
  // its six-second deadline, this keeps the existing resolution bounded.
  final alternatives = await Future.wait(_g1SupplementalFeeds.map(
      (feed) => readFeed(Uri.parse(feed))));
  TechStory? match;
  for (final result in alternatives) {
    if (result.ambiguous) return null;
    final candidate = result.story;
    if (candidate == null) continue;
    if (match != null && match.articleUrl != candidate.articleUrl) return null;
    // Prefer an explicit media image over an embedded body thumbnail for
    // the exact same article, without substituting a different headline.
    if (match == null ||
        (candidate.cover != null &&
            (match.cover == null || (match.coverFromBody && !candidate.coverFromBody)))) {
      match = candidate;
    }
  }
  return match;
}

Future<TechStory?> _readPublisherStory(http.Client client, TechStory story) async {
  final blueStudio = _isBlueStudio(story);
  final endpoint = blueStudio ? _blueStudioListing : _publisherFeed(story);
  if (endpoint == null) return null;
  if (endpoint.host == 'g1.globo.com' && endpoint.path == '/rss/g1/') {
    return _readG1PublisherStory(client, story, endpoint);
  }
  try {
    final markup = await _read(client, endpoint).timeout(const Duration(seconds: 12));
    return blueStudio ? matchBlueStudioStory(markup, story) : matchPublisherStory(markup, story);
  } catch (_) {
    return null;
  }
}

Future<List<Uri>> readStoryImages(http.Client client, TechStory story,
    {bool preferCover = true}) async {
  if (preferCover && story.cover != null) return [story.cover!];
  try {
    return await _resolveStoryImages(client, story).timeout(const Duration(seconds: 20));
  } catch (_) {
    // A failed image must never interrupt the feed or carousel.
    return const [];
  }
}

Future<Uri?> readStoryImage(http.Client client, TechStory story,
    {bool preferCover = true}) async {
  final images = await readStoryImages(client, story, preferCover: preferCover);
  return images.isEmpty ? null : images.first;
}

Future<List<Uri>> _resolveStoryImages(http.Client client, TechStory story) async {
  Future<Uri?> article(TechStory entry) async {
    try {
      final image = await _articleImage(client, entry).timeout(const Duration(seconds: 6));
      return image == story.cover ? null : image;
    } catch (_) {
      return null;
    }
  }

  // If already provided a direct article URL, try its public metadata first.
  final direct = story.articleUrl != null || !_isGoogleNews(story.url);
  if (direct) {
    final image = await article(story);
    if (image != null) return [image];
  }

  // Match the actual publisher's public RSS or verified Blue Studio listing.
  final matched = await _readPublisherStory(client, story);
  if (matched != null) {
    final cover = matched.cover;
    // Explicit RSS media and the exact listing image are already main images.
    if (cover != null && cover != story.cover && !matched.coverFromBody) return [cover];
    // Embedded body thumbnails are not necessarily the main photo. Prefer
    // the publisher's OG image and retain the matched body image as fallback.
    final image = matched.articleUrl != story.articleUrl ? await article(matched) : null;
    if (image != null || cover != null) {
      return [
        if (image != null) image,
        if (cover != null && cover != image && cover != story.cover) cover,
      ];
    }
  }
  if (direct) return const [];
  final image = await article(story);
  return image == null ? const [] : [image];
}

Future<Uri?> _articleImage(http.Client client, TechStory story) async {
  var url = _publicHttps(story.articleUrl ?? story.url);
  final site = story.publisherSite ?? (_isGoogleNews(story.url) ? null : story.url);
  for (var redirects = 0; redirects <= 4 && url != null; redirects++) {
    if (!_isGoogleNews(url) && !_samePublisher(url, site)) return null;
    final response = await client.send(http.Request('GET', url)..followRedirects = false);
    if (const [301, 302, 303, 307, 308].contains(response.statusCode)) {
      final location = response.headers['location'];
      await response.stream.listen((_) {}).cancel();
      url = _publicImage(url, location);
      continue;
    }
    // An unresolved Google page is not the original article and must not
    // supply a Google logo as the article image.
    final contentType = response.headers['content-type']?.toLowerCase() ?? '';
    if (response.statusCode != 200 || _isGoogleNews(url) ||
        !(contentType.contains('text/html') || contentType.contains('application/xhtml+xml'))) {
      await response.stream.listen((_) {}).cancel();
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > 2097152) return null;
      bytes.add(chunk);
    }
    return parseArticleImage(utf8.decode(bytes.takeBytes(), allowMalformed: true), url);
  }
  return null;
}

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
