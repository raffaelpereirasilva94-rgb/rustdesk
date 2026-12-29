import 'dart:async';
import 'dart:convert';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/mr_desk_icon_button.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/mr_client_panel.dart';
import 'package:flutter_hbb/desktop/widgets/mr_technician_chrome.dart';
import 'package:flutter_hbb/desktop/widgets/mrdesk_update_notice.dart';
import 'package:flutter_hbb/desktop/widgets/mr_news_data.dart'
    show personalTechnologyFeed, personalWeatherCity, personalWeatherEndpoint;
import 'package:flutter_hbb/desktop/widgets/mr_technician_news.dart';
import 'package:flutter_hbb/desktop/widgets/mr_desk_discovery.dart';
import 'package:flutter_hbb/desktop/widgets/mr_technician_windows.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

// Internal preview only: does not grant access or override native permissions.
const mrTechnicianPreview = bool.fromEnvironment('MR_TECHNICIAN_PREVIEW');
bool get useMrTechnicianLayout => isWindows && mrTechnicianPreview &&
    !useMrClientLayout && !bind.isIncomingOnly();

const _blue = Color(0xFF1688FF);
const _green = Color(0xFF19E53C);

class MrTechnicianPanel extends StatefulWidget {
  const MrTechnicianPanel({super.key, required this.systemError,
    required this.securityWarning, required this.status, required this.onSettings,
    this.technicianWindowId});
  final int? technicianWindowId;
  final String systemError;
  final Widget securityWarning, status;
  final VoidCallback? onSettings;
  @override
  State<MrTechnicianPanel> createState() => _MrTechnicianPanelState();
}

class _MrTechnicianPanelState extends State<MrTechnicianPanel> with WindowListener {
  MrDeskTechnicianPalette get _palette => MrDeskTechnicianPalette(
      Theme.of(context).brightness == Brightness.dark);
  Color get _bg => _palette.background;
  Color get _surface => _palette.surface;
  Color get _border => _palette.border;
  Color get _white => _palette.foreground;
  Color get _muted => _palette.muted;

  final _id = IDTextEditingController();
  final _idFocus = FocusNode();
  final _recentSearch = TextEditingController();
  final _recentScroll = ScrollController();
  List<MrDeskSession> _sessions = [];
  bool _readingSessions = false;
  bool _openingWindow = false;
  bool get _secondary => widget.technicianWindowId != null;
  bool get _onHome => _secondary || isInHomePage();
  Timer? _sessionTimer;
  late final _recent = gFFI.recentPeersModel;
  late final _favorites = gFFI.favoritePeersModel;
  late final _lan = gFFI.lanPeersModel;
  late final _tabs = gFFI.peerTabModel;
  late final Listenable _models = Listenable.merge([_recent, _favorites, _lan, _tabs]);
  // News is a local view, never a native PeerTabIndex.
  static const _news = -2;
  bool get _allowNews => !_secondary && !isOptionFixed(kOptionPeerTabIndex);
  int _selected = 0;
  bool _discoveryOpen = false, _discoverySelected = false;
  bool get _discoveryActive => _allowNews && _discoveryOpen && _discoverySelected;
  MrDeskDeviceView _deviceView = MrDeskDeviceView.largeIcons;
  Future<void> _viewSave = Future<void>.value();
  Set<String> _favoriteIds = {};
  Timer? _timer;
  bool _active = true, _querying = false, _updatingFavorites = false;
  DateTime _lastQuery = DateTime.fromMillisecondsSinceEpoch(0);

  bool _visible(int i) => _tabs.isVisibleEnabled[i];
  @override
  void initState() {
    super.initState();
    try {
      _deviceView = mrDeskDeviceViewFromOption(
          bind.getLocalFlutterOption(k: mrDeskDeviceViewOption));
    } catch (e) {
      debugPrint('MR device view preference: $e');
    }
    if (!_secondary) windowManager.addListener(this);
    final available = [0, 1, 2].where(_visible).toList();
    if (available.isNotEmpty) _selected = available.first;
    if (isOptionFixed(kOptionPeerTabIndex) && available.contains(_tabs.currentTab)) {
      _selected = _tabs.currentTab;
    }
    _tabs.setCurrentTab(_selected);
    if (_allowNews) _selected = _news;
    _favorites.addListener(_refreshFavorites);
    Get.put<IDTextEditingController>(_id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) { _reload(); _refreshSessions(); }
    });
    _timer = Timer.periodic(const Duration(seconds: 6), (_) => _poll());
    _sessionTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_active && _onHome) _refreshSessions();
    });
  }
  void _reload() {
    if (_secondary) {
      _refreshSessions();
      _refreshFavorites();
      return;
    }
    if (_visible(0)) bind.mainLoadRecentPeers();
    if (_visible(1)) bind.mainLoadFavPeers();
    if (_visible(2)) {
      bind.mainLoadLanPeers();
      bind.mainDiscover();
    }
    _refreshFavorites();
    _poll();
  }
  Future<void> _refreshFavorites() async {
    try {
      final ids = (await bind.mainGetFav()).toSet();
      if (mounted) setState(() => _favoriteIds = ids);
    } catch (e) {
      debugPrint('MR favorites: $e');
    }
  }
  Future<void> _poll() async {
    if (_secondary || !mounted || !_active || !_onHome || _querying) return;
    _querying = true;
    try {
      final publicServer = await bind.mainIsUsingPublicServer();
      if (!mounted || !_active || !_onHome) return;
      if (DateTime.now().difference(_lastQuery) < Duration(seconds: publicServer ? 20 : 6)) return;
      final ids = <String>{
        if (_visible(0)) ..._recent.peers.map((p) => p.id),
        if (_visible(1)) ..._favorites.peers.map((p) => p.id),
        if (_visible(2)) ..._lan.peers.map((p) => p.id),
      }..removeWhere((id) => id.isEmpty);
      if (ids.isNotEmpty) {
        await bind.queryOnlines(ids: ids.take(1000).toList());
        _lastQuery = DateTime.now();
      }
    } catch (e) {
      debugPrint('MR peer status: $e');
    } finally {
      _querying = false;
    }
  }
  @override
  void onWindowFocus() {
    _active = true;
    if (mounted && _onHome) { _reload(); _refreshSessions(); }
  }
  @override
  void onWindowBlur() { _active = false; }
  @override
  void onWindowRestore() { _active = true; _poll(); }
  @override
  void dispose() {
    _timer?.cancel();
    _sessionTimer?.cancel();
    _idFocus.dispose();
    _recentSearch.dispose();
    _recentScroll.dispose();
    if (!_secondary) windowManager.removeListener(this);
    _favorites.removeListener(_refreshFavorites);
    if (Get.isRegistered<IDTextEditingController>() &&
        identical(Get.find<IDTextEditingController>(), _id)) {
      Get.delete<IDTextEditingController>();
    }
    _id.dispose();
    super.dispose();
  }
  // Native remote windows remain the owners of the live sessions. The
  // dashboard only lists and activates them through existing window IPC.
  Future<void> _refreshSessions() async {
    if (!mounted || _readingSessions) return;
    _readingSessions = true;
    try {
      if (_secondary) {
        final raw = await DesktopMultiWindow.invokeMethod(
            kMainWindowId, mrDeskHomeSnapshotMethod, null)
            .timeout(const Duration(seconds: 5));
        if (!mounted || raw is! String) return;
        final snapshot = jsonDecode(raw) as Map<String, dynamic>;
        List<Peer> peers(String key) => (snapshot[key] as List)
            .map((item) {
              final data = Map<String, dynamic>.from(item as Map);
              return Peer.fromJson(data)..online = data['online'] == true;
            }).toList();
        final mode = MyTheme.currentThemeMode();
        final brightness = Theme.of(context).brightness;
        if ((mode == ThemeMode.dark) != (brightness == Brightness.dark)) {
          Get.changeThemeMode(mode);
        }
        setState(() {
          _recent.peers = peers('recent');
          _favorites.peers = peers('favorites');
          _lan.peers = peers('lan');
          _favoriteIds = _favorites.peers.map((p) => p.id).toSet();
          _sessions = (snapshot['sessions'] as List).map((item) =>
              MrDeskSession(item['windowId'] as int, item['peerId'] as String)).toList();
        });
        return;
      }
      final next = await readMrDeskRemoteSessions(homeId: kMainWindowId);
      if (mounted && !mrDeskSameSessions(_sessions, next)) {
        setState(() => _sessions = next);
      }
    } catch (e) {
      debugPrint('MR session snapshot: $e');
    } finally {
      _readingSessions = false;
    }
  }
  Future<void> _activateSession(MrDeskSession session) async {
    try {
      final ok = await DesktopMultiWindow.invokeMethod(
          session.windowId, kWindowEventActiveSession, session.peerId)
          .timeout(const Duration(seconds: 3));
      if (ok != true && mounted) {
        showToast('Sessão não está mais disponível.');
        _refreshSessions();
      }
    } catch (_) {
      if (mounted) {
        showToast('Sessão não está mais disponível.');
        _refreshSessions();
      }
    }
  }

  Future<void> _newWindow() async {
    if (_openingWindow || bind.isIncomingOnly()) return;
    setState(() => _openingWindow = true);
    try {
      final ok = _secondary
          ? await DesktopMultiWindow.invokeMethod(
              kMainWindowId, mrDeskHomeOpenMethod, null) == true
          : await openMrDeskHomeWindow();
      if (!ok && mounted) showToast('Não foi possível abrir uma nova janela.');
    } catch (e) {
      debugPrint('MR new window: $e');
      if (mounted) showToast('Não foi possível abrir uma nova janela.');
    } finally {
      if (mounted) setState(() => _openingWindow = false);
    }
  }

  void _connect() => _connectTo(_id.id);

  // The native remote window manager owns session creation and tabs.
  // In secondary homes connect() forwards to the sole main dispatcher.
  Future<void> _connectTo(String id) async {
    if (!mounted || bind.isIncomingOnly() || id.isEmpty) return;
    FocusScope.of(context).unfocus();
    try {
      await connect(context, id);
      if (mounted) _refreshSessions();
    } catch (e) {
      debugPrint('MR connection: $e');
      if (mounted) showToast('Não foi possível iniciar a conexão.');
    }
  }
  Future<void> _toggleFavorite(Peer peer) async {
    if (_updatingFavorites || !_visible(1)) return;
    _updatingFavorites = true;
    try {
      final ids = (await bind.mainGetFav()).toList();
      if (ids.contains(peer.id)) { ids.remove(peer.id); } else { ids.add(peer.id); }
      await bind.mainStoreFav(favs: ids);
      bind.mainLoadFavPeers();
      await _refreshFavorites();
    } catch (_) {
      if (mounted) showToast('Não foi possível atualizar o favorito.');
    } finally {
      _updatingFavorites = false;
    }
  }
  void _selectDeviceView(MrDeskDeviceView mode) {
    if (mode == _deviceView) return;
    setState(() => _deviceView = mode);
    // Serialize writes so rapid switching saves the last selected mode.
    _viewSave = _viewSave.then((_) async {
      await bind.setLocalFlutterOption(k: mrDeskDeviceViewOption, v: mode.name);
    }).catchError((Object e, StackTrace stack) {
      debugPrint('MR device view save: $e');
      if (mounted) showToast('Não foi possível salvar o modo de visualização.');
    });
  }

  void _select(int i) {
    if (i == _news) {
      if (_allowNews) setState(() => _selected = _news);
      return;
    }
    if (!_visible(i) || isOptionFixed(kOptionPeerTabIndex)) return;
    setState(() => _selected = i);
    _tabs.setCurrentTab(i);
    _reload();
  }

  void _openDiscovery() {
    if (!_allowNews) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _discoveryOpen = true;
      _discoverySelected = true;
    });
  }

  void _showHome() {
    if (_discoveryActive) setState(() => _discoverySelected = false);
    _idFocus.requestFocus();
  }

  void _closeDiscovery() {
    setState(() {
      _discoveryOpen = false;
      _discoverySelected = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        colorScheme: theme.colorScheme.copyWith(primary: _blue, surface: _surface),
        scaffoldBackgroundColor: _bg,
        inputDecorationTheme: theme.inputDecorationTheme.copyWith(filled: false),
      ),
      child: Material(
        color: _bg,
        child: Column(children: [
          _header(),
          // Keep the startup/daily monitor alive, but display status only
          // inside the Status MRDesk card, never above the device ID.
          if (!_secondary) const MrDeskUpdateNotice(showBanner: false),
          Expanded(child: IndexedStack(
            index: _discoveryActive ? 1 : 0,
            sizing: StackFit.expand,
            children: [
              ExcludeFocus(excluding: _discoveryActive,
                child: TickerMode(enabled: !_discoveryActive, child: AnimatedBuilder(
            animation: _models,
            builder: (context, _) {
              final available = [if (_allowNews) _news, ...[0, 1, 2].where(_visible)];
              final selected = available.contains(_selected) ? _selected :
                  (available.isEmpty ? -1 : available.first);
              return Column(children: [
                _localId(),
                widget.securityWarning,
                if (widget.systemError.isNotEmpty)
                  Padding(padding: const EdgeInsets.all(8),
                    child: Text(widget.systemError, style: const TextStyle(color: Colors.redAccent))),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: MrDeskDeviceNavigation(
                    tabs: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (_allowNews) _tab(_news, selected, Icons.newspaper_outlined, 'Notícias'),
                      if (_visible(0)) _tab(0, selected, Icons.desktop_windows_outlined, 'Sessões recentes'),
                      if (_visible(1)) _tab(1, selected, Icons.star_border_rounded, 'Favoritos'),
                      if (_visible(2)) _tab(2, selected, Icons.radar_rounded, 'Encontrados'),
                    ]),
                    viewSelector: MrDeskDeviceViewSelector(value: _deviceView,
                        onChanged: _selectDeviceView),
                  ),
                ),
                Divider(height: 1, color: _border, indent: 24, endIndent: 24),
                if (selected == 0) _recentSearchBar(),
                Expanded(child: selected == 0 ? _recentHistory() : SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (selected == _news) ...[
                      MrTechnicianNews(
                        feed: personalTechnologyFeed,
                        weatherEndpoint: personalWeatherEndpoint,
                        city: personalWeatherCity,
                        onOpenDiscovery: _openDiscovery,
                      ),
                      if (_visible(0)) ...[
                        const SizedBox(height: 22),
                        Row(children: [
                          Icon(Icons.desktop_windows_outlined, size: 18, color: _muted),
                          const SizedBox(width: 8),
                          const Expanded(child: Text('Sessões recentes')),
                          TextButton(
                            style: TextButton.styleFrom(textStyle: const TextStyle(fontSize: 12)),
                            onPressed: () => _select(0),
                            child: const Text('Mostrar tudo')),
                        ]),
                        Divider(height: 1, color: _border),
                        const SizedBox(height: 12),
                        _section(null, null, _recent.peers.take(5).toList(), PeerTabIndex.recent),
                      ],
                      if (_visible(2)) ...[
                        const SizedBox(height: 22),
                        Row(children: [
                          Icon(Icons.radar_rounded, size: 18, color: _muted),
                          const SizedBox(width: 8),
                          const Expanded(child: Text('Encontrados')),
                          TextButton(
                            style: TextButton.styleFrom(textStyle: const TextStyle(fontSize: 12)),
                            onPressed: () => _select(2),
                            child: const Text('Mostrar tudo')),
                        ]),
                        Divider(height: 1, color: _border),
                        const SizedBox(height: 12),
                        _section(null, null, _lan.peers, PeerTabIndex.lan, slateArtwork: true),
                      ],
                    ],
                    if (selected == 1) _section(null, null, _favorites.peers, PeerTabIndex.fav),
                    if (selected == 2) _section(null, null, _lan.peers, PeerTabIndex.lan),
                  ]),
                )),
              ]);
            },
          ))),
              if (_discoveryOpen && _allowNews)
                ExcludeFocus(excluding: !_discoveryActive,
                  child: TickerMode(enabled: _discoveryActive, child: const MrDeskDiscoveryPage())),
            ],
          )),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
            child: Align(alignment: Alignment.centerRight,
              child: Text('MR Automação Comercial',
                style: TextStyle(color: _white, fontSize: 12))),
          ),
        ]),
      ),
    );
  }
  Widget _header() {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      SizedBox(height: 36, child: Row(children: [
        _chromeButton('Configurações', Icons.menu_rounded, widget.onSettings),
        const SizedBox(width: 9),
        const MrDeskWordmark(),
        const SizedBox(width: 14),
        Container(width: 1, height: 23, color: _border),
        Expanded(child: MrDeskSessionHeader(
          sessions: _sessions,
          placeholder: _sessionTab('Nova sessão',
              selected: !_discoveryActive, onTap: _showHome),
          localTab: _discoveryOpen && _allowNews
              ? MrDeskDiscoveryTab(selected: _discoveryActive,
                  onSelect: _openDiscovery, onClose: _closeDiscovery)
              : null,
          labelFor: (session) => formatID(session.peerId),
          onActivate: _activateSession,
          newWindowEnabled: !bind.isIncomingOnly() && !_openingWindow,
          onOpen: _newWindow,
          dragArea: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) {
              if (_secondary) {
                WindowController.fromWindowId(widget.technicianWindowId!).startDragging();
              } else {
                windowManager.startDragging();
              }
            },
            child: const SizedBox.expand(),
          ),
        )),
        if (!_secondary && !kUseCompatibleUiMode) ...[
          _chromeButton('Minimizar', Icons.remove, () => windowManager.minimize()),
          Obx(() => _chromeButton(
            stateGlobal.isMaximized.value ? 'Restaurar' : 'Maximizar',
            stateGlobal.isMaximized.value ? Icons.filter_none : Icons.crop_square,
            () async {
              if (await windowManager.isMaximized()) {
                await windowManager.unmaximize();
              } else {
                await windowManager.maximize();
              }
            })),
          _chromeButton('Fechar', Icons.close, () => windowManager.close()),
        ],
      ])),
      Container(
        height: 42,
        padding: const EdgeInsets.fromLTRB(10, 2, 12, 4),
        decoration: BoxDecoration(border: Border(bottom: BorderSide(color: _border))),
        child: Row(children: [
          SizedBox(width: 24, height: 24, child: Center(child: widget.status)),
          const SizedBox(width: 10),
          Expanded(child: _discoveryActive
            ? Row(children: [
                Icon(Icons.explore_outlined, color: _muted, size: 20),
                const SizedBox(width: 8),
                Expanded(child: Text('Discovery MRDesk 1', maxLines: 1,
                  overflow: TextOverflow.ellipsis, style: TextStyle(color: _white, fontSize: 14))),
              ])
            : TextField(
            controller: _id,
            focusNode: _idFocus,
            autofocus: _secondary,
            inputFormatters: [IDTextInputFormatter()],
            autocorrect: false,
            enableSuggestions: false,
            style: TextStyle(color: _white, fontSize: 15),
            decoration: InputDecoration(
              hintText: 'Digite o ID ou endereço remoto',
              hintStyle: TextStyle(color: _white, fontSize: 14),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(4), borderSide: BorderSide(color: _border)),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(4), borderSide: const BorderSide(color: _blue)),
              suffixIconConstraints: const BoxConstraints.tightFor(width: 40, height: 32),
              suffixIcon: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _id,
                builder: (context, value, _) => _chromeButton(
                  'Conectar', Icons.arrow_forward, _id.id.isEmpty ? null : _connect),
              ),
            ),
            onSubmitted: (_) => _connect(),
          )),
        ]),
      ),
    ]);
  }
  Widget _chromeButton(String label, IconData icon, VoidCallback? action) {
    return MrDeskIconButton(
      tooltip: label, onPressed: action,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 34),
      icon: Icon(icon, size: 19, color: action == null ? _border : _white),
    );
  }
  Widget _sessionTab(String label, {required bool selected,
      required VoidCallback onTap}) {
    return InkWell(
      onTap: onTap,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        decoration: BoxDecoration(
          color: selected ? _palette.selected : Colors.transparent,
          border: Border(bottom: BorderSide(
            width: 2, color: selected ? _border : Colors.transparent))),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.desktop_windows_outlined, color: _white, size: 17),
          const SizedBox(width: 7),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 125),
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: _white, fontSize: 13))),
        ]),
      ),
    );
  }
  Widget _localId() {
    final controller = gFFI.serverModel.serverId;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final id = value.text;
        final ready = id.isNotEmpty && id != translate('Generating ...');
        return MrDeskLocalId(
          id: ready ? formatID(id) : 'Gerando...',
          onInfo: () => showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('ID de atendimento'),
              content: const Text('Identificação deste computador no servidor remoto. O acesso depende das permissões e da autorização configuradas.'),
              actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Fechar'))],
            ),
          ),
          onCopy: ready ? () async {
            await Clipboard.setData(ClipboardData(text: id));
            showToast('ID copiado');
          } : null,
        );
      },
    );
  }
  Widget _tab(int i, int selected, IconData icon, String title) {
    final active = i == selected;
    return InkWell(onTap: () => _select(i),
      child: Container(height: 43, padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(border: Border(bottom: BorderSide(width: 3, color: active ? _blue : Colors.transparent))),
        child: Row(children: [
          Icon(icon, size: 21, color: active ? _blue : _muted),
          const SizedBox(width: 9),
          Text(title, style: TextStyle(color: active ? _white : _muted, fontSize: 15, fontWeight: FontWeight.w600)),
        ])));
  }
  void _recentSearchChanged(String _) {
    if (_recentScroll.hasClients) _recentScroll.jumpTo(0);
    setState(() {});
  }

  Widget _recentSearchBar() => Padding(
    padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
    child: Align(alignment: Alignment.centerRight,
      child: SizedBox(width: 300, child: TextField(
        controller: _recentSearch,
        onChanged: _recentSearchChanged,
        style: TextStyle(color: _white, fontSize: 14),
        decoration: InputDecoration(
          hintText: 'Busca por nome, CNPJ ou ID',
          hintStyle: TextStyle(color: _muted, fontSize: 13),
          isDense: true,
          prefixIcon: Icon(Icons.search, color: _muted, size: 19),
          prefixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
          suffixIcon: _recentSearch.text.isEmpty ? null : IconButton(
            tooltip: 'Limpar busca',
            icon: Icon(Icons.close, color: _muted, size: 18),
            onPressed: () { _recentSearch.clear(); _recentSearchChanged(''); }),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(5), borderSide: BorderSide(color: _border)),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(5), borderSide: const BorderSide(color: _blue)),
        ),
      )),
    ),
  );

  Widget _recentHistory() {
    final devices = mrDeskRecentDevices<Peer>(_recent.peers,
        idOf: (peer) => peer.id, aliasOf: (peer) => peer.alias,
        query: _recentSearch.text);
    if (devices.isEmpty) {
      final message = _recent.restPeerIds.isNotEmpty ? 'Carregando sessões recentes…'
          : _recentSearch.text.trim().isEmpty ? 'Nenhum computador nesta lista.'
          : 'Nenhum computador encontrado para esta busca.';
      return Align(alignment: Alignment.topLeft,
        child: Padding(padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
          child: Text(message, style: TextStyle(color: _muted))));
    }
    return MrDeskRecentHistory(mode: _deviceView, itemCount: devices.length,
      controller: _recentScroll,
      itemBuilder: (context, index) {
        final peer = devices[index];
        return KeyedSubtree(key: ValueKey(peer.id),
          child: _device(peer, PeerTabIndex.recent));
      });
  }

  Widget _section(IconData? icon, String? title, List<Peer> peers, PeerTabIndex tab,
      {bool slateArtwork = false}) {
    final devices = peers.where((p) => p.id.isNotEmpty).take(1000).toList();
    // LAN entries do not include the saved alias. Reuse the already-loaded
    // visible peer history for the same ID without additional native reads.
    final knownAliases = tab == PeerTabIndex.lan ? <String, String>{
      if (_visible(1)) for (final peer in _favorites.peers) peer.id: peer.alias,
      if (_visible(0)) for (final peer in _recent.peers) peer.id: peer.alias,
    } : const <String, String>{};
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (title != null) MrDeskDeviceSectionHeading(title: title, icon: icon),
      if (devices.isEmpty)
        Padding(padding: const EdgeInsets.symmetric(vertical: 20),
          child: Text('Nenhum computador nesta lista.', style: TextStyle(color: _muted)))
      else MrDeskDeviceCollection(mode: _deviceView, children: [
        for (final peer in devices) _device(peer, tab, alias: knownAliases[peer.id], slateArtwork: slateArtwork),
      ]),
    ]);
  }
  Widget _device(Peer peer, PeerTabIndex tab, {String? alias, bool slateArtwork = false}) {
    final identity = mrDeskDeviceIdentity(peer.id,
        alias: alias ?? peer.alias, hostname: peer.hostname);
    final title = identity.title;
    final BasePeerCard menu = tab == PeerTabIndex.recent ? RecentPeerCard(peer: peer) :
        tab == PeerTabIndex.fav ? FavoritePeerCard(peer: peer) : DiscoveredPeerCard(peer: peer);
    final favorite = _favoriteIds.contains(peer.id);
    if (tab == PeerTabIndex.lan) {
      // LAN metadata comes from the existing discovery model. Profile image
      // is intentionally not supplied until an approved local source exists.
      final canConnect = !bind.isIncomingOnly();
      return MrDeskDiscoveredCard(
        mode: _deviceView, id: peer.id, username: peer.username,
        hostname: peer.hostname, platform: peer.platform, online: peer.online,
        favorite: favorite, tooltip: identity.tooltip, slateArtwork: slateArtwork,
        onTap: () { _id.id = peer.id; },
        onDoubleTap: canConnect ? () => connectInPeerTab(context, peer, tab) : null,
        onFavorite: _visible(1) ? () => _toggleFavorite(peer) : null,
        onConnect: canConnect ? () => connectInPeerTab(context, peer, tab) : null,
        onTransfer: canConnect ? () => connectInPeerTab(context, peer, tab,
            isFileTransfer: true) : null,
        onActions: (buttonContext) async {
          final box = buttonContext.findRenderObject() as RenderBox;
          final pos = box.localToGlobal(box.size.center(Offset.zero));
          await menu.showMrTechnicianMenu(buttonContext,
              RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx, pos.dy));
          if (mounted) _refreshFavorites();
        },
      );
    }
    if (_deviceView == MrDeskDeviceView.list) {
      return _deviceRow(peer, tab, title, identity.tooltip, menu, favorite);
    }
    return Tooltip(message: identity.tooltip,
      child: Material(color: _surface, borderRadius: BorderRadius.circular(8), clipBehavior: Clip.antiAlias,
        child: InkWell(
          onDoubleTap: () { if (!bind.isIncomingOnly()) connectInPeerTab(context, peer, tab); },
          onTap: () { _id.id = peer.id; },
          child: Container(decoration: BoxDecoration(border: Border.all(color: _border), borderRadius: BorderRadius.circular(8)),
            child: Column(children: [
              AspectRatio(aspectRatio: mrDeskDeviceArtworkRatio(_deviceView), child: Stack(fit: StackFit.expand, children: [
                // Decorative artwork, never a captured remote screen.
                CustomPaint(painter: MrDeskDeviceArtwork(mrDeskDeviceTone(peer.id))),
                Positioned(top: 9, left: 10, child: Tooltip(
                  message: peer.online ? 'Online' : 'Offline ou ainda não consultado',
                  child: Container(width: 12, height: 12, decoration: BoxDecoration(shape: BoxShape.circle,
                    color: peer.online ? _green : const Color(0xFF9CA3AF))))),
                if (_visible(1)) Positioned(top: 0, right: 1, child: MrDeskIconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                  tooltip: favorite ? 'Remover dos favoritos' : 'Adicionar aos favoritos',
                  onPressed: () => _toggleFavorite(peer),
                  icon: Icon(favorite ? Icons.star_rounded : Icons.star_border_rounded,
                    color: favorite ? const Color(0xFFFFC857) : const Color(0xFFF8FAFC), size: 23))),
              ])),
              SizedBox(height: 37, child: Row(children: [
                const SizedBox(width: 10),
                Icon(Icons.desktop_windows_outlined, color: _white, size: 19),
                const SizedBox(width: 9),
                Expanded(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: _white, fontSize: 13, fontWeight: FontWeight.w600))),
                Builder(builder: (buttonContext) => MrDeskIconButton(
                  padding: EdgeInsets.zero, constraints: const BoxConstraints.tightFor(width: 35, height: 34),
                  tooltip: 'Mais opções',
                  onPressed: () async {
                    final box = buttonContext.findRenderObject() as RenderBox;
                    final pos = box.localToGlobal(box.size.center(Offset.zero));
                    await menu.showMrTechnicianMenu(buttonContext, RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx, pos.dy));
                    if (mounted) _refreshFavorites();
                  },
                  icon: Icon(Icons.more_vert, color: _white, size: 20))),
              ])),
            ])),
        ),
      ));
  }
  Widget _deviceRow(Peer peer, PeerTabIndex tab, String title,
      String tooltip, BasePeerCard menu, bool favorite) {
    return Tooltip(message: tooltip,
      child: Material(color: _surface, borderRadius: BorderRadius.circular(5),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _id.id = peer.id,
          onDoubleTap: () { if (!bind.isIncomingOnly()) connectInPeerTab(context, peer, tab); },
          child: Container(height: 58,
            decoration: BoxDecoration(border: Border.all(color: _border),
              borderRadius: BorderRadius.circular(5)),
            child: Row(children: [
              SizedBox(width: 66, height: double.infinity,
                child: CustomPaint(painter: MrDeskDeviceArtwork(mrDeskDeviceTone(peer.id)),
                  child: const Center(child: Icon(Icons.desktop_windows_outlined,
                      color: Colors.white, size: 20)))),
              const SizedBox(width: 10),
              Tooltip(message: peer.online ? 'Online' : 'Offline ou ainda não consultado',
                child: Container(width: 11, height: 11,
                  decoration: BoxDecoration(shape: BoxShape.circle,
                    color: peer.online ? _green : const Color(0xFF9CA3AF)))),
              const SizedBox(width: 9),
              Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: _white, fontSize: 13, fontWeight: FontWeight.w600)),
                ])),
              if (_visible(1)) MrDeskIconButton(
                tooltip: favorite ? 'Remover dos favoritos' : 'Adicionar aos favoritos',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                onPressed: () => _toggleFavorite(peer),
                icon: Icon(favorite ? Icons.star_rounded : Icons.star_border_rounded,
                  color: favorite ? const Color(0xFFFFC857) : _muted, size: 19)),
              if (!bind.isIncomingOnly()) MrDeskIconButton(
                tooltip: 'Conectar',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                onPressed: () => connectInPeerTab(context, peer, tab),
                icon: Icon(Icons.arrow_forward, color: _white, size: 19)),
              if (!bind.isIncomingOnly()) MrDeskIconButton(
                tooltip: 'Transferir arquivos',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                onPressed: () => connectInPeerTab(context, peer, tab,
                    isFileTransfer: true),
                icon: Icon(Icons.file_open_outlined, color: _white, size: 19)),
              Builder(builder: (buttonContext) => MrDeskIconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 35, height: 34),
                tooltip: 'Mais opções',
                onPressed: () async {
                  final box = buttonContext.findRenderObject() as RenderBox;
                  final pos = box.localToGlobal(box.size.center(Offset.zero));
                  await menu.showMrTechnicianMenu(buttonContext,
                      RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx, pos.dy));
                  if (mounted) _refreshFavorites();
                },
                icon: Icon(Icons.more_vert, color: _white, size: 20))),
              const SizedBox(width: 4),
            ]),
          ),
        ),
      ),
    );
  }

}
