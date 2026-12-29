import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import 'mr_news_data.dart';
import 'mr_news_cache.dart';
import 'mr_news_icons.dart';
import 'mr_desk_discovery.dart';
import 'mr_technician_chrome.dart';
import 'mrdesk_update_notice.dart';

Widget _icon(String name, Color color, [double size = 16]) =>
    SvgPicture.string(mrNewsIcons[name]!, width: size, height: size,
      colorFilter: ColorFilter.mode(color, BlendMode.srcIn));

class MrTechnicianNews extends StatefulWidget {
  // Only supply approved providers. No client-side secrets or inferred location.
  const MrTechnicianNews({super.key, this.feed, this.weatherEndpoint, this.city,
    required this.onOpenDiscovery});
  final Uri? feed, weatherEndpoint;
  final String? city;
  final VoidCallback onOpenDiscovery;
  @override
  State<MrTechnicianNews> createState() => _NewsState();
}

class _NewsState extends State<MrTechnicianNews> {
  final _input = TextEditingController();
  http.Client? _lookup;
  String? _error;
  bool _checking = false;
  NewsPhotoSnapshot? _news;
  NewsPhotoCache? _newsCache;
  Timer? _newsRetry;
  bool _newsLoading = true;
  int _newsGeneration = 0;
  final _newsClients = <http.Client>{};

  void _cancelNewsRequests() {
    for (final client in _newsClients) { client.close(); }
    _newsClients.clear();
  }

  @override
  void initState() {
    super.initState();
    unawaited(_startNews());
  }

  @override
  void didUpdateWidget(covariant MrTechnicianNews oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.feed != widget.feed) {
      _newsRetry?.cancel();
      _cancelNewsRequests();
      _news = null;
      _newsCache = null;
      _newsLoading = true;
      unawaited(_startNews());
    }
  }

  Future<void> _startNews() async {
    final generation = ++_newsGeneration;
    final feed = widget.feed;
    if (feed == null) return;
    final cache = await NewsPhotoCache.forFeed(feed);
    final saved = await cache?.read(DateTime.now().toUtc());
    if (!mounted || generation != _newsGeneration) return;
    _newsCache = cache;
    if (saved != null) setState(() => _news = saved);
    await _refreshNews(feed, generation);
  }

  Future<void> _refreshNews(Uri feed, int generation) async {
    NewsPhotoSnapshot? fresh;
    final clients = <http.Client>{};
    bool cancelled() => !mounted || generation != _newsGeneration;
    http.Client createClient() {
      if (cancelled()) throw StateError('News refresh cancelled');
      final client = http.Client();
      clients.add(client);
      _newsClients.add(client);
      return client;
    }
    try {
      fresh = await refreshNewsPhotos(feed,
          createClient: createClient, isCancelled: cancelled);
    } catch (_) {
      // Keep the last verified snapshot on temporary feed failures.
    } finally {
      _newsClients.removeAll(clients);
    }
    if (!mounted || generation != _newsGeneration) return;
    final now = DateTime.now().toUtc();
    final next = fresh;
    // A temporary partial refresh must not replace a fuller valid snapshot.
    final previousFresh = _news?.isFresh(now) == true;
    final accept = next != null && next.stories.isNotEmpty &&
        (!previousFresh || next.stories.length >= _news!.stories.length);
    setState(() {
      if (accept) {
        _news = next;
      } else if (!previousFresh) {
        _news = null;
      }
      _newsLoading = false;
    });
    if (next != null) {
      final cache = _newsCache;
      final displayed = _news?.stories.length ?? 0;
      if (accept) await cache?.write(next);
      if (mounted && generation == _newsGeneration) {
        await cache?.writeStatus(next, displayed: displayed);
      }
    }
    if (!mounted || generation != _newsGeneration) return;
    _newsRetry = Timer(
      Duration(seconds: (next?.stories.length ?? 0) >= newsPhotoCount ? 300 : 45),
      () => unawaited(_refreshNews(feed, generation)));
  }
  late final Future<NewsWeather>? _weather = widget.weatherEndpoint == null ||
      widget.city == null ? null :
      _load((client) => readWeather(client, widget.weatherEndpoint!, widget.city!));

  Future<T> _load<T>(Future<T> Function(http.Client) read) async {
    final client = http.Client();
    try {
      return await read(client);
    } finally {
      client.close();
    }
  }

  @override
  void dispose() {
    _newsGeneration++;
    _newsRetry?.cancel();
    _cancelNewsRequests();
    _lookup?.close();
    _input.dispose();
    super.dispose();
  }

  MrDeskTechnicianPalette get palette =>
      MrDeskTechnicianPalette(Theme.of(context).brightness == Brightness.dark);
  Color get accent => palette.dark ? const Color(0xff94baff) : const Color(0xff365cc8);

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, bounds) {
    final width = math.min(236.0, bounds.maxWidth);
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final height = 196.0 + math.max(0.0, scale - 1) * 146;
    final p = palette;
    return DefaultTextStyle.merge(style: TextStyle(color: p.foreground, fontSize: 14),
      child: Wrap(spacing: 12, runSpacing: 12, children: [
        for (final entry in [
          (_stories(), false), (_status(), true), (_forecast(), true), (_company(), true),
          (MrDeskDiscoveryCard(onOpen: widget.onOpenDiscovery), false),
        ])
          Container(
            width: entry.$1 is MrDeskDiscoveryCard
                ? mrDeskDiscoveryWidth(bounds.maxWidth, width) : width,
            height: height, clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(color: p.surface,
              gradient: entry.$2 ? _utilityGradient : null,
              border: Border.all(color: p.border.withOpacity(.55)),
              borderRadius: BorderRadius.circular(10)),
            child: entry.$1),
      ]));
  });

  Widget _title(String icon, String text) => Row(children: [
    _icon(icon, accent, 17), const SizedBox(width: 8),
    Expanded(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontWeight: FontWeight.w600))),
  ]);

  Widget _empty(String label, IconData icon) => Center(child: Column(
    mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, color: accent, size: 30), const SizedBox(height: 10),
      Text(label, textAlign: TextAlign.center, style: TextStyle(color: palette.muted)),
    ]));

  Widget _stories() {
    if (widget.feed == null) return _empty('Notícias indisponíveis', Icons.newspaper_outlined);
    final items = _news?.stories;
    if (items != null && items.isNotEmpty) return _Carousel(items: items);
    if (_newsLoading) return const Center(child: CircularProgressIndicator());
    return _empty('Notícias indisponíveis', Icons.newspaper_outlined);
  }

  Future<void> _updateDetails(MrDeskUpdateResult result) {
    final download = mrDeskDownloadFor(result, mrDeskDownloadStatus.value);
    return showMrDeskUpdateDetails(context, result,
      downloadVerified: download?.verified == true,
      downloadPending: download?.pending == true);
  }

  Future<void> _check() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final result = await checkMrDeskUpdate();
      if (mounted) await _updateDetails(result);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  LinearGradient get _utilityGradient => LinearGradient(
    begin: Alignment.bottomLeft, end: Alignment.topRight,
    colors: palette.dark ? const [Color(0xff14243c), Color(0xff192a44), Color(0xff21457b)]
        : const [Colors.white, Color(0xfff2f7ff), Color(0xffdae9ff)]);

  Widget _status() {
    final dark = palette.dark;
    return Stack(fit: StackFit.expand, children: [
        Positioned(top: -10, right: -13,
          child: Transform.rotate(angle: -.37, child: _icon('rotate', accent.withOpacity(.17), 86))),
        Padding(padding: const EdgeInsets.all(15), child: AnimatedBuilder(
          animation: Listenable.merge([mrDeskLastUpdate, mrDeskDownloadStatus]),
          builder: (context, _) {
            final result = mrDeskLastUpdate.value;
            final download = mrDeskDownloadFor(result, mrDeskDownloadStatus.value);
            final current = result?.status == 'current';
            final available = result?.status == 'available';
            final version = result?.current ?? '';
            final latest = result?.latest ?? '';
            final label = _checking ? 'Verificando…' : current ? 'Versão atualizada'
                : available ? 'Atualização disponível' : result == null
                ? 'Aguardando verificação' : 'Verificação indisponível';
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              _title('cloud-arrow-down','Status MRDesk'),
              Expanded(child: Row(children: [
                if (current && !_checking)
                  _icon('circle-check', dark ? const Color(0xff58dcb0) : const Color(0xff09805c), 24)
                else Icon(available ? Icons.system_update_alt : Icons.info_outline, color: accent),
                const SizedBox(width: 8),
                Expanded(child: Column(mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(label, maxLines: 2, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 4),
                    Text(available && latest.isNotEmpty
                        ? (version.isEmpty ? 'Versão $latest' : '$version → $latest')
                        : version.isEmpty ? 'Stable' : '$version · Stable',
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: palette.muted)),
                    if (available && download != null && download.label.isNotEmpty)
                      Text(download.label, maxLines: 2, overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: palette.muted)),
                  ])),
              ])),
              OutlinedButton(onPressed: _checking ? null :
                  available && result != null ? () => _updateDetails(result) : _check,
                style: OutlinedButton.styleFrom(foregroundColor: dark ?
                  const Color(0xffdceaff) : const Color(0xff184d9c),
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  backgroundColor: dark ? const Color(0xff244675) : const Color(0xffe6efff),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                  side: BorderSide(color: accent.withOpacity(.4))),
                child: FittedBox(fit: BoxFit.scaleDown, child: Row(children: [
                  _icon('rotate',accent,14), const SizedBox(width: 7),
                  Text(available ? 'Ver detalhes' : 'Verificar atualizações',
                    style: const TextStyle(fontSize: 13)),
                ]))),
            ]);
          })),
      ]);
  }

  Widget _forecast() => Padding(padding: const EdgeInsets.all(15), child: Column(children: [
    _title('location-dot', widget.city ?? 'Previsão do tempo'),
    Expanded(child: FutureBuilder<NewsWeather>(future: _weather, builder: (context, snap) {
      final w = snap.data;
      if (w == null) return Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        SvgPicture.string(mrNewsIcons['weather']!, width: 58),
        const SizedBox(height: 8),
        Text(snap.connectionState == ConnectionState.waiting ? 'Consultando…' :
          'Previsão indisponível', style: TextStyle(color: palette.muted)),
      ]));
      final code = w.code;
      final condition = code == 0 ? 'Céu limpo' : code <= 2 ? 'Sol entre nuvens'
          : code == 3 ? 'Nublado' : code <= 48 ? 'Nevoeiro' : code >= 95
          ? 'Trovoadas' : (code >= 71 && code <= 77 || code == 85 || code == 86)
          ? 'Neve' : 'Chuva';
      return Column(children: [
        Expanded(child: Row(children: [
          Expanded(child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${w.temperature}°C', style: const TextStyle(fontSize: 30)),
              Text(condition, style: TextStyle(fontSize: 12, color: palette.muted)),
            ])),
          SvgPicture.string(mrNewsIcons['weather']!, width: 62),
        ])),
        const Divider(),
        FittedBox(child: Row(children: [
          _icon('arrow-up',accent,11), Text(' ${w.high}°   '),
          _icon('arrow-down',accent,11), Text(' ${w.low}°      '),
          _icon('droplet',accent,12), Text(' Chuva ${w.rain}%'),
        ])),
        TextButton(onPressed: () => _open(context, Uri.https('open-meteo.com','/')),
          child: const Text('Open-Meteo', style: TextStyle(fontSize: 11))),
      ]);
    })),
  ]));

  Future<void> _consult() async {
    if (_lookup != null) return;
    final id = _input.text;
    if (!validCompanyId(id)) {
      setState(() => _error = 'Confira o CNPJ informado.');
      return;
    }
    final client = http.Client();
    setState(() { _lookup = client; _error = null; });
    try {
      final data = await consultCompany(client, id);
      if (!mounted) return;
      await showDialog<void>(context: context, builder: (ctx) => AlertDialog(
        title: const Text('Consulta de CNPJ'),
        scrollable: true, content: SizedBox(width: 400, child: SelectionArea(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final entry in data.entries) ...[
              Text(entry.key, style: Theme.of(ctx).textTheme.bodySmall),
              Text(entry.value.isEmpty ? 'Não informado' : entry.value),
              const SizedBox(height: 12),
            ],
            const Text('Fontes · BrasilAPI e CNPJ.ws (IE)'),
          ]))),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Fechar'))],
      ));
    } catch (e) {
      if (mounted) setState(() => _error = e is CardFailure ? e.message :
          e is TimeoutException ? 'Tempo de consulta esgotado.' : 'Falha ao consultar a BrasilAPI.');
    } finally {
      client.close();
      if (mounted) setState(() => _lookup = null);
    }
  }

  Widget _company() => Padding(padding: const EdgeInsets.all(15), child: Column(
    crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _title('building','Consultar CNPJ'),
      const Spacer(),
      Text('CNPJ da empresa', style: TextStyle(fontSize: 12, color: palette.muted)),
      const SizedBox(height: 5),
      TextField(controller: _input, readOnly: _lookup != null, autocorrect: false,
        enableSuggestions: false, style: TextStyle(fontSize: 15, color: palette.foreground),
        inputFormatters: [const _CompanyFormat()],
        decoration: const InputDecoration(hintText: '00.000.000/0000-00', isDense: true,
          border: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 9, vertical: 9)),
        onChanged: (_) { if (_error != null) setState(() => _error = null); },
        onSubmitted: (_) => _consult()),
      Expanded(child: Align(alignment: Alignment.centerLeft, child: Text(_error ?? '',
        style: TextStyle(fontSize: 11, color: palette.dark ? const Color(0xffffb4af) : const Color(0xffa02b2b))))),
      FilledButton(onPressed: _lookup == null ? _consult : null,
        style: FilledButton.styleFrom(backgroundColor: const Color(0xff315aba),
          foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6))),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          _icon('magnifying-glass',Colors.white,14), const SizedBox(width: 8),
          Text(_lookup == null ? 'Consultar' : 'Consultando…',style: const TextStyle(fontSize: 13)),
        ])),
    ]));

}

class _CompanyFormat extends TextInputFormatter {
  const _CompanyFormat();
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue value) {
    if (!value.composing.isCollapsed) return value;
    final id = cnpjDigits(value.text);
    if (!RegExp(r'^[A-Z0-9]{0,12}[0-9]{0,2}$').hasMatch(id)) return oldValue;
    final before = value.selection.isValid ?
        value.text.substring(0, value.selection.extentOffset) : value.text;
    return TextEditingValue(text: formatCompanyId(id),
      selection: TextSelection.collapsed(offset: formatCompanyId(before).length));
  }
}

Future<void> _open(BuildContext context, Uri url) async {
  try {
    if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
  } catch (_) {}
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Não foi possível abrir o link.')));
  }
}

class _Carousel extends StatefulWidget {
  const _Carousel({required this.items});
  final List<IllustratedStory> items;
  @override
  State<_Carousel> createState() => _CarouselState();
}

class _CarouselState extends State<_Carousel> {
  int _index = 0;
  Timer? _timer;
  bool _focused = false;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 8), (_) {
      if (widget.items.length > 1 && !_focused && TickerMode.of(context)) _advance(1);
    });
  }

  @override
  void didUpdateWidget(covariant _Carousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.items[_index].story.url;
    final current = widget.items.indexWhere((item) => item.story.url == previous);
    _index = current < 0 ? 0 : current;
  }

  void _advance(int step) => setState(() => _index = (_index + step) % widget.items.length);

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = MrDeskTechnicianPalette(Theme.of(context).brightness == Brightness.dark);
    final entry = widget.items[_index];
    final story = entry.story;
    Widget arrow(String name, String label, int step) => Semantics(
      label: label,
      child: IconButton(
        constraints: const BoxConstraints.tightFor(width: 32,height: 30),
        hoverColor: Colors.transparent,
        style: IconButton.styleFrom(hoverColor: Colors.transparent),
        padding: EdgeInsets.zero, icon: _icon(name,p.muted,12),
        onPressed: () => _advance(step)),
    );
    return Column(children: [
      Expanded(child: InkWell(onTap: () => _open(context, story.url),
        onFocusChange: (value) => _focused = value,
        child: AnimatedSwitcher(duration: Duration(milliseconds:
          MediaQuery.of(context).disableAnimations ? 0 : 420),
          child: Column(key: ValueKey(story.url), crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: Image.memory(entry.photo, fit: BoxFit.cover,
                gaplessPlayback: true)),
              Padding(padding: const EdgeInsets.fromLTRB(12,5,12,3), child: Row(children: [
                Flexible(child: Text(story.publisher, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: p.muted,fontSize: 11))),
                const SizedBox(width: 6), _icon('arrow-up-right-from-square',p.muted,10),
              ])),
              Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: Text(story.title,
                maxLines: 2, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: p.foreground,fontSize: 15,height: 1.2,fontWeight: FontWeight.w600))),
            ])))),
      if (widget.items.length > 1) Row(children: [
        const SizedBox(width: 12),
        for (var i=0; i<widget.items.length; i++)
          Container(width: i == _index ? 15 : 5, height: 5, margin: const EdgeInsets.only(right: 5),
            decoration: BoxDecoration(color: i == _index ? const Color(0xff7498ff) : p.border,
              borderRadius: BorderRadius.circular(5))),
        const Spacer(), arrow('chevron-left','Notícia anterior',-1),
        arrow('chevron-right','Próxima notícia',1),
      ]),
    ]);
  }
}
