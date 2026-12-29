import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/mr_desk_icon_button.dart';
import 'package:flutter_hbb/desktop/widgets/mr_desk_brand_icon.dart';

const mrDeskRemoteTabsMethod = 'mrdesk_remote_tabs_v1';

// A saved alias labels the card, while the native remote ID remains the
// actual connection target. Hostnames never replace an unnamed card's ID.
({String title, String tooltip}) mrDeskDeviceIdentity(String id,
    {String alias = '', String hostname = ''}) {
  final formattedId = formatID(id);
  final savedName = alias.trim();
  final name = savedName.isNotEmpty ? savedName : hostname;
  return (
    title: savedName.isNotEmpty ? savedName : formattedId,
    tooltip: name.isEmpty || name == formattedId
        ? formattedId : '$name • $formattedId',
  );
}

// Local history search: literal name/ID, or a numeric ID/CNPJ with or
// without separators. Preserve leading zeros and never query an external API.
bool mrDeskRecentMatches(String id, String alias, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return true;
  if (id.toLowerCase().contains(needle) || alias.toLowerCase().contains(needle)) {
    return true;
  }
  if (!RegExp(r'^[0-9.\s/\-]+$').hasMatch(needle)) return false;
  final digits = needle.replaceAll(RegExp(r'[^0-9]'), '');
  if (digits.isEmpty) return false;
  bool numericMatch(String value) =>
      RegExp(r'[0-9][0-9.\s/\-]*').allMatches(value).any((part) =>
          part.group(0)!.replaceAll(RegExp(r'[^0-9]'), '').contains(digits));
  return numericMatch(id) || numericMatch(alias);
}

// Keep the native recency order and one card per device, with no display cap.
List<T> mrDeskRecentDevices<T>(Iterable<T> peers, {
    required String Function(T) idOf, required String Function(T) aliasOf,
    required String query}) {
  final seen = <String>{};
  return peers.where((peer) {
    final id = idOf(peer);
    return id.isNotEmpty && seen.add(id) &&
        mrDeskRecentMatches(id, aliasOf(peer), query);
  }).toList();
}

class MrDeskSession {
  const MrDeskSession(this.windowId, this.peerId);
  final int windowId;
  final String peerId;
}

bool mrDeskSameSessions(List<MrDeskSession> a, List<MrDeskSession> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i].windowId != b[i].windowId || a[i].peerId != b[i].peerId) return false;
  }
  return true;
}

// Session ownership belongs to the home window that initiated the connection.
// Native remote windows may contain several peers or move a peer between tabs;
// the destination ID is stable across those UI operations. Unknown native
// sessions belong to the primary home (zero), never to every home.
class MrDeskSessionOwners {
  final _owners = <String, int>{};
  final _pendingUntil = <String, DateTime>{};

  void assign(String peerId, int homeId, DateTime now) {
    _owners[peerId] = homeId;
    _pendingUntil[peerId] = now.add(const Duration(seconds: 30));
  }

  int ownerOf(String peerId) => _owners[peerId] ?? 0;

  void forget(String peerId) {
    _owners.remove(peerId);
    _pendingUntil.remove(peerId);
  }

  void releaseHome(int homeId) {
    // Closing a home must not close its native remote connections.
    final ids = _owners.entries.where((e) => e.value == homeId)
        .map((e) => e.key).toList();
    for (final id in ids) { forget(id); }
  }

  void reconcile(List<MrDeskSession> sessions, DateTime now,
      {required bool complete}) {
    final live = sessions.map((s) => s.peerId).toSet();
    for (final id in live) { _pendingUntil.remove(id); }
    if (!complete) return;
    for (final id in _owners.keys.toList()) {
      if (live.contains(id)) continue;
      final until = _pendingUntil[id];
      if (until == null || !now.isBefore(until)) forget(id);
    }
  }

  List<MrDeskSession> forHome(List<MrDeskSession> sessions, int homeId) =>
      sessions.where((s) => ownerOf(s.peerId) == homeId).toList();
}

// A new home window has no remote ID or credentials in its launch payload.
const mrDeskHomeWindowKey = 'mrdesk_home_window_v1';
const mrDeskHomeOpenMethod = 'mrdesk_home_open_v1';
const mrDeskHomeCloseMethod = 'mrdesk_home_close_v1';
const mrDeskHomeSnapshotMethod = 'mrdesk_home_snapshot_v1';
const mrDeskHomeSettingsMethod = 'mrdesk_home_settings_v1';

Map<String, dynamic> mrDeskHomeWindowArguments() => {mrDeskHomeWindowKey: true};
String mrDeskHomeEventChannel(int windowId) => 'mrdesk-home-$windowId';

class MrDeskNewSessionButton extends StatelessWidget {
  const MrDeskNewSessionButton({
    super.key,
    required this.enabled,
    required this.onOpen,
  });

  final bool enabled;
  final Future<void> Function() onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = MrDeskTechnicianPalette(
        Theme.of(context).brightness == Brightness.dark);
    return MrDeskIconButton(
      tooltip: 'Nova sessão',
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 34),
      icon: Icon(Icons.add_to_queue_outlined, size: 19,
          color: enabled ? palette.foreground : palette.border),
      onPressed: enabled ? onOpen : null,
    );
  }
}

// Tabs are visually separated from the new-window action. Keep them in
// their own scrolling area so they cannot overlap window controls.
class MrDeskSessionTabs extends StatelessWidget {
  const MrDeskSessionTabs({super.key, required this.sessions,
      required this.onActivate, required this.labelFor,
      this.leading = const []});
  final List<MrDeskSession> sessions;
  final List<Widget> leading;
  final ValueChanged<MrDeskSession> onActivate;
  final String Function(MrDeskSession) labelFor;

  @override
  Widget build(BuildContext context) {
    final palette = MrDeskTechnicianPalette(
        Theme.of(context).brightness == Brightness.dark);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        ...leading,
        for (final session in sessions)
          Padding(
            key: ValueKey((session.windowId, session.peerId)),
            padding: const EdgeInsets.only(left: 8),
            child: Tooltip(
              message: labelFor(session),
              child: Material(
                color: palette.surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(5),
                  side: BorderSide(color: palette.border),
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(5),
                  onTap: () => onActivate(session),
                  child: SizedBox(
                    height: 28,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.desktop_windows_outlined,
                            color: palette.muted, size: 16),
                        const SizedBox(width: 7),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 142),
                          child: Text(labelFor(session), maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: palette.foreground, fontSize: 13)),
                        ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}

// The placeholder occupies the session slot only while this home has no
// native sessions. Keep the new-window action outside the scrolling tabs.
class MrDeskSessionHeader extends StatelessWidget {
  const MrDeskSessionHeader({super.key, required this.sessions,
    required this.placeholder, required this.labelFor, required this.onActivate,
    required this.newWindowEnabled, required this.onOpen, required this.dragArea,
    this.localTab});

  final List<MrDeskSession> sessions;
  final Widget placeholder, dragArea;
  final Widget? localTab;
  final String Function(MrDeskSession) labelFor;
  final ValueChanged<MrDeskSession> onActivate;
  final bool newWindowEnabled;
  final Future<void> Function() onOpen;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, constraints) {
    final showNewWindow = constraints.maxWidth >= 44;
    final available = (constraints.maxWidth - (showNewWindow ? 44 : 0) - 16)
        .clamp(0.0, constraints.maxWidth).toDouble();
    return Row(children: [
      if (localTab != null)
        ConstrainedBox(constraints: BoxConstraints(maxWidth: available),
          child: MrDeskSessionTabs(sessions: sessions,
            leading: [placeholder, localTab!],
            labelFor: labelFor, onActivate: onActivate))
      else if (sessions.isEmpty)
        SizedBox(width: math.min(132.0, available),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal, child: placeholder)),
      if (localTab == null && sessions.isNotEmpty)
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: available),
          child: MrDeskSessionTabs(sessions: sessions,
            labelFor: labelFor, onActivate: onActivate)),
      if (showNewWindow) ...[
        const SizedBox(width: 4),
        MrDeskNewSessionButton(enabled: newWindowEnabled, onOpen: onOpen),
        const SizedBox(width: 4),
      ],
      Expanded(child: dragArea),
    ]);
  });
}

class MrDeskDeviceSectionHeading extends StatelessWidget {
  const MrDeskDeviceSectionHeading({super.key, this.title, this.icon});
  final String? title;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    if (title == null) return const SizedBox.shrink();
    final palette = MrDeskTechnicianPalette(
        Theme.of(context).brightness == Brightness.dark);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        if (icon != null) ...[
          Icon(icon, color: palette.muted, size: 20),
          const SizedBox(width: 9),
        ],
        Text(title!, style: TextStyle(color: palette.foreground,
            fontSize: 16, fontWeight: FontWeight.w700)),
      ]),
      const SizedBox(height: 13),
    ]);
  }
}

// All device sections use the same width and aspect ratio. A short list
// never grows its cards to fill the unused columns.
double mrDeskCardWidth(double available) {
  if (available <= 0) return 0;
  final columns = ((available + 12) / 230).floor().clamp(1, 4).toInt();
  return math.min(320.0, (available - (columns - 1) * 12) / columns);
}

enum MrDeskDeviceView { largeIcons, smallIcons, list }

const mrDeskDeviceViewOption = 'mrdesk-device-view-v1';

MrDeskDeviceView mrDeskDeviceViewFromOption(String value) {
  for (final mode in MrDeskDeviceView.values) {
    if (mode.name == value) return mode;
  }
  return MrDeskDeviceView.largeIcons;
}

class MrDeskDeviceViewSelector extends StatelessWidget {
  const MrDeskDeviceViewSelector({super.key, required this.value,
    required this.onChanged});
  final MrDeskDeviceView value;
  final ValueChanged<MrDeskDeviceView> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = MrDeskTechnicianPalette(
        Theme.of(context).brightness == Brightness.dark);
    const labels = ['Ícones grandes', 'Ícones pequenos', 'Lista'];
    const icons = [Icons.grid_view_rounded, Icons.apps_rounded, Icons.view_list_outlined];
    return Row(mainAxisSize: MainAxisSize.min, children: [
      for (final mode in MrDeskDeviceView.values)
        Padding(
          padding: const EdgeInsets.only(left: 3),
          child: Semantics(
            selected: value == mode,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: value == mode ? palette.selected : Colors.transparent,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: value == mode
                    ? const Color(0xFF5B7FE5) : Colors.transparent),
              ),
              // Material 3 IconButton uses ButtonStyle instead of its legacy
              // constraints. Bound the outer render box in both Material modes.
              child: SizedBox(
                width: 32, height: 32,
                child: MrDeskIconButton(
                  tooltip: labels[mode.index],
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(32, 32),
                    maximumSize: const Size(32, 32),
                    padding: EdgeInsets.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                  ),
                  onPressed: () => onChanged(mode),
                  icon: Icon(icons[mode.index], size: 19,
                    color: value == mode ? const Color(0xFF5B7FE5) : palette.muted),
                ),
              ),
            ),
          ),
        ),
    ]);
  }
}

// Large and compact cards retain the same device identity and actions.
// Lists stretch to the available width, independent of the number of peers.
double mrDeskViewCardWidth(double available, MrDeskDeviceView mode) {
  if (available <= 0) return 0;
  if (mode == MrDeskDeviceView.list) return available;
  final large = mode == MrDeskDeviceView.largeIcons;
  final columns = ((available + 12) / (large ? 222 : 190))
      .floor().clamp(1, large ? 6 : 8).toInt();
  return math.min(large ? 280.0 : 240.0,
      (available - (columns - 1) * 12) / columns);
}

double mrDeskDeviceArtworkRatio(MrDeskDeviceView mode) =>
    mode == MrDeskDeviceView.largeIcons ? 1.75 : 4.5;

// Keep the palette order and hash stable: a device retains its artwork across
// restarts, aliases, status changes and navigation between device sections.
enum MrDeskDeviceTone {
  electricBlue(Color(0xFF03102B), Color(0xFF1045A0)),
  deepViolet(Color(0xFF170D30), Color(0xFF402480)),
  petroleumBlue(Color(0xFF042330), Color(0xFF006474)),
  emerald(Color(0xFF04221D), Color(0xFF05654F)),
  slateBlue(Color(0xFF101D2D), Color(0xFF2C5074)),
  amber(Color(0xFF2B160E), Color(0xFF8B440D));

  const MrDeskDeviceTone(this.start, this.end);
  final Color start, end;
}

MrDeskDeviceTone mrDeskDeviceTone(String id, {bool slateOnly = false}) {
  if (slateOnly) return MrDeskDeviceTone.slateBlue;
  // Bounded arithmetic rather than hashCode (not a persistence contract).
  final hash = id.codeUnits.fold<int>(0, (value, unit) =>
      (value * 31 + unit) % 2147483647);
  return MrDeskDeviceTone.values[hash % MrDeskDeviceTone.values.length];
}

class MrDeskDeviceArtwork extends CustomPainter {
  const MrDeskDeviceArtwork(this.tone, {this.behindText = false});
  final MrDeskDeviceTone tone;
  final bool behindText;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final start = tone.start, end = tone.end;
    final w = size.width, h = size.height;
    Paint gradient(double a, double b) => Paint()..shader = LinearGradient(
      begin: Alignment.topLeft, end: Alignment.bottomRight,
      colors: [Color.lerp(start, end, a)!, Color.lerp(start, end, b)!],
    ).createShader(rect);
    canvas.drawRect(rect, gradient(0, .50));

    final upper = Path()..moveTo(0, h * .81)
      ..cubicTo(w * .36, h * .37, w * .65, h * .79, w, h * .27)
      ..lineTo(w, h)..lineTo(0, h)..close();
    canvas.drawPath(upper, gradient(.16, .79));

    final lower = Path()..moveTo(0, h)
      ..cubicTo(w * .34, h * .63, w * .68, h * .91, w, h * .49)
      ..lineTo(w, h)..close();
    canvas.drawPath(lower, gradient(.26, 1));

    // Metadata cards place their text directly over the artwork.
    if (behindText) {
      canvas.drawRect(rect, Paint()..color = const Color(0x26000000));
    }
  }

  @override
  bool shouldRepaint(covariant MrDeskDeviceArtwork oldDelegate) =>
      oldDelegate.tone != tone || oldDelegate.behindText != behindText;
}

class MrDeskDeviceCollection extends StatelessWidget {
  const MrDeskDeviceCollection({super.key, required this.mode,
    required this.children});
  final MrDeskDeviceView mode;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (mode == MrDeskDeviceView.list) {
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i != 0) const SizedBox(height: 4),
            children[i],
          ],
        ]);
      }
      final width = mrDeskViewCardWidth(constraints.maxWidth, mode);
      return Wrap(spacing: 12, runSpacing: 12, children: [
        for (final child in children) SizedBox(width: width, child: child),
      ]);
    },
  );
}

// Recent history is allowed to grow without a card limit. Build only the
// visible rows while retaining the approved large/compact/list dimensions.
class MrDeskRecentHistory extends StatelessWidget {
  const MrDeskRecentHistory({super.key, required this.mode,
    required this.itemCount, required this.itemBuilder, this.controller});
  final MrDeskDeviceView mode;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, bounds) {
    final available = math.max(0.0, bounds.maxWidth - 48);
    final width = mrDeskViewCardWidth(available, mode);
    final list = mode == MrDeskDeviceView.list;
    final gap = list ? 4.0 : 12.0;
    final columns = list ? 1 : math.max(1, ((available + 12) / (width + 12)).floor());
    final rows = (itemCount + columns - 1) ~/ columns;
    return ListView.builder(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
      itemCount: rows,
      itemBuilder: (context, row) {
        final start = row * columns;
        final end = math.min(start + columns, itemCount);
        return Padding(
          padding: EdgeInsets.only(bottom: row == rows - 1 ? 0 : gap),
          child: list ? itemBuilder(context, start) : Row(children: [
            for (var i = start; i < end; i++) ...[
              if (i != start) const SizedBox(width: 12),
              SizedBox(width: width, child: itemBuilder(context, i)),
            ],
          ]),
        );
      },
    );
  });
}


/// Only the discovered-device surface uses this identity and profile layout.
/// Its optional image provider accepts a future approved profile image without
/// adding network requests, account lookups or changing native connection data.
class MrDeskDiscoveredCard extends StatelessWidget {
  const MrDeskDiscoveredCard({super.key, required this.mode,
    required this.id, required this.username, required this.hostname,
    required this.platform, required this.online, required this.favorite,
    required this.tooltip, required this.onTap, required this.onActions,
    this.avatarImage, this.onDoubleTap, this.onFavorite, this.onConnect, this.onTransfer,
    this.slateArtwork = false});

  final MrDeskDeviceView mode;
  final String id, username, hostname, platform, tooltip;
  final bool online, favorite;
  final bool slateArtwork;
  final ImageProvider<Object>? avatarImage;
  final VoidCallback onTap;
  final VoidCallback? onDoubleTap, onFavorite, onConnect, onTransfer;
  final ValueChanged<BuildContext> onActions;

  // Unknown systems must not be presented as Windows.
  static String? platformAsset(String platform) => switch (platform.trim().toLowerCase()) {
    'windows' => 'assets/win.svg',
    'linux' => 'assets/linux.svg',
    'mac os' || 'macos' => 'assets/mac.svg',
    'android' => 'assets/android.svg',
    _ => null,
  };

  Widget _avatar(MrDeskTechnicianPalette p, double size) {
    final accent = p.dark ? const Color(0xFF9BBEFF) : const Color(0xFF315DAD);
    Widget placeholder() => Icon(Icons.person_rounded, size: size * .65, color: accent);
    return Tooltip(
      message: online ? 'Online' : 'Offline ou ainda não consultado',
      child: SizedBox.square(dimension: size, child: Stack(
        fit: StackFit.expand, clipBehavior: Clip.none, children: [
          DecoratedBox(decoration: BoxDecoration(
            color: p.dark ? const Color(0xFF25416A) : const Color(0xFFE0EBFC),
            shape: BoxShape.circle),
            child: ClipOval(child: avatarImage == null
                ? Center(child: placeholder())
                : Image(image: avatarImage!, fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Center(child: placeholder())))),
          Positioned(left: 0, top: 0, child: Container(
            key: const ValueKey('mrdesk-discovered-online-dot'),
            width: 13, height: 13,
            decoration: BoxDecoration(shape: BoxShape.circle,
              color: online ? const Color(0xFF19C76D) : const Color(0xFF8794A6),
              border: Border.all(color: p.surface, width: 2)))),
        ],
      )),
    );
  }

  Widget _identity(MrDeskTechnicianPalette p) => Column(
    mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(username.trim().isEmpty ? 'Usuário desconhecido' : username.trim(),
        maxLines: 1, overflow: TextOverflow.ellipsis,
        style: TextStyle(color: p.foreground, fontSize: 13.5, fontWeight: FontWeight.w600)),
      const SizedBox(height: 3),
      Text(hostname.trim().isEmpty ? 'Máquina desconhecida' : hostname.trim(),
        maxLines: 1, overflow: TextOverflow.ellipsis,
        style: TextStyle(color: p.muted, fontSize: 11.5)),
    ],
  );

  Widget _platform(MrDeskTechnicianPalette p) {
    final asset = platformAsset(platform);
    return Row(children: [
      if (asset != null) SvgPicture.asset(asset, width: 17, height: 17,
        colorFilter: ColorFilter.mode(p.foreground, BlendMode.srcIn))
      else Icon(Icons.devices_other_outlined, size: 17, color: p.foreground),
      const SizedBox(width: 8),
      Expanded(child: Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(platform.trim().isEmpty ? 'Sistema desconhecido' : platform.trim(),
            maxLines: 1, overflow: TextOverflow.ellipsis,
            style: TextStyle(color: p.muted, fontSize: 11.5)),
          const SizedBox(height: 2),
          Text(formatID(id), maxLines: 1, overflow: TextOverflow.ellipsis,
            style: TextStyle(color: p.foreground, fontSize: 13, fontWeight: FontWeight.w600)),
        ])),
    ]);
  }

  Widget _button(String label, IconData icon, Color color, VoidCallback onPressed) =>
      MrDeskIconButton(tooltip: label, padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 32, height: 32),
        style: IconButton.styleFrom(
          minimumSize: const Size(32, 32), maximumSize: const Size(32, 32),
          padding: EdgeInsets.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard),
        icon: Icon(icon, color: color, size: 19), onPressed: onPressed);

  Widget _favorite(MrDeskTechnicianPalette p) =>
      _button(favorite ? 'Remover dos favoritos' : 'Adicionar aos favoritos',
        favorite ? Icons.star_rounded : Icons.star_border_rounded,
        favorite ? const Color(0xFFFFC857) : p.muted, onFavorite!);

  Widget _actions(MrDeskTechnicianPalette p) => Builder(
    builder: (buttonContext) => _button('Mais opções', Icons.more_vert,
      p.foreground, () => onActions(buttonContext)));

  List<Widget> _quickActions(MrDeskTechnicianPalette p) => [
    if (onConnect != null) _button('Conectar', Icons.arrow_forward, p.foreground, onConnect!),
    if (onTransfer != null) _button('Transferir arquivos', Icons.file_open_outlined,
      p.foreground, onTransfer!),
  ];

  @override
  Widget build(BuildContext context) {
    final themePalette = MrDeskTechnicianPalette(Theme.of(context).brightness == Brightness.dark);
    const p = MrDeskTechnicianPalette(true);
    final list = mode == MrDeskDeviceView.list;
    final compact = mode != MrDeskDeviceView.largeIcons;
    return Tooltip(message: tooltip, child: Material(
      color: themePalette.surface, borderRadius: BorderRadius.circular(8), clipBehavior: Clip.antiAlias,
      child: InkWell(onTap: onTap, onDoubleTap: onDoubleTap, child: LayoutBuilder(
        builder: (context, bounds) {
          final wideList = list && bounds.maxWidth >= 480;
          final avatarSize = compact || bounds.maxWidth < 200 ? 36.0 : 44.0;
          return CustomPaint(
            painter: MrDeskDeviceArtwork(
              mrDeskDeviceTone(id, slateOnly: slateArtwork), behindText: true),
            child: Container(
              // Minimum heights (not fixed heights) also allow larger text.
              constraints: BoxConstraints(minHeight: wideList ? 68 : compact ? 112 : 164),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                border: Border.all(color: themePalette.border), borderRadius: BorderRadius.circular(8)),
              child: wideList ? Row(children: [
                _avatar(themePalette, avatarSize), const SizedBox(width: 9),
                Expanded(child: _identity(p)), const SizedBox(width: 12),
                SizedBox(width: 140, child: _platform(p)),
                if (onFavorite != null) _favorite(p), ..._quickActions(p), _actions(p),
              ]) : Column(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    _avatar(themePalette, avatarSize), const SizedBox(width: 8),
                    Expanded(child: _identity(p)),
                    if (onFavorite != null) _favorite(p),
                  ]),
                  const SizedBox(height: 12),
                  Row(children: [
                    Expanded(child: _platform(p)),
                    if (list) ..._quickActions(p),
                    _actions(p),
                  ]),
                ]),
            ),
          );
        },
      )),
    ));
  }
}

enum MrDeskServerState { ready, connecting, disconnected, unavailable }

MrDeskServerState mrDeskServerState(int? status, {required bool stopped}) {
  if (stopped) return MrDeskServerState.disconnected;
  switch (status) {
    case 1: return MrDeskServerState.ready;
    case 0: return MrDeskServerState.connecting;
    case -1: return MrDeskServerState.disconnected;
    default: return MrDeskServerState.unavailable;
  }
}

class MrDeskWordmark extends StatelessWidget {
  const MrDeskWordmark({super.key});
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final style = TextStyle(
      fontFamily: 'Inter',
      fontSize: 16,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.3,
      color: dark ? const Color(0xFFFCFCFC) : const Color(0xFF172033),
    );
    return Semantics(
      label: 'MRDesk',
      child: ExcludeSemantics(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('MR', style: style, maxLines: 1, softWrap: false),
            const SizedBox(width: 4),
            const MrDeskBrandIcon(size: 24),
            const SizedBox(width: 4),
            Text('Desk', style: style, maxLines: 1, softWrap: false),
          ],
        ),
      ),
    );
  }
}

// Keep the existing dark identity and provide a matching readable light palette.
class MrDeskTechnicianPalette {
  const MrDeskTechnicianPalette(this.dark);
  final bool dark;
  Color get background => dark ? const Color(0xFF0E1421) : const Color(0xFFF6F8FC);
  Color get surface => dark ? const Color(0xFF192334) : Colors.white;
  Color get border => dark ? const Color(0xFF53657A) : const Color(0xFFB8C4D6);
  Color get foreground => dark ? const Color(0xFFF8FAFC) : const Color(0xFF172033);
  Color get muted => dark ? const Color(0xFFB5C9E0) : const Color(0xFF52647B);
  Color get selected => dark ? const Color(0xFF111A28) : const Color(0xFFE5EBFA);
}

// Keep navigation at the same leading edge as the device sections.
// The device identity above remains independently centered.
// Narrow windows retain access to every control without horizontal overflow.
class MrDeskDeviceNavigation extends StatelessWidget {
  const MrDeskDeviceNavigation({super.key, required this.tabs,
    required this.viewSelector});
  final Widget tabs;
  final Widget viewSelector;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final leadingTabs = Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal, child: tabs,
        ),
      );
      if (constraints.maxWidth < 550) {
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          leadingTabs,
          Align(alignment: Alignment.centerRight, child: viewSelector),
        ]);
      }
      return Row(children: [
        Expanded(child: leadingTabs),
        const SizedBox(width: 8),
        viewSelector,
      ]);
    },
  );
}

class MrDeskLocalId extends StatelessWidget {
  const MrDeskLocalId({super.key, required this.id, required this.onInfo, this.onCopy});
  final String id;
  final VoidCallback onInfo;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final palette = MrDeskTechnicianPalette(
        Theme.of(context).brightness == Brightness.dark);
    return Container(
      height: 96,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(key: const ValueKey('mrdesk-local-id-content'),
          mainAxisSize: MainAxisSize.min, children: [
          Text('Seu Dispositivo',
            style: TextStyle(color: palette.foreground, fontSize: 16)),
          const SizedBox(width: 20),
          Text(id, style: const TextStyle(color: Color(0xFF5B7FE5),
              fontSize: 46, fontWeight: FontWeight.w600)),
          const SizedBox(width: 20),
          SizedBox(width: 40, height: 40, child:
            MrDeskIconButton(tooltip: 'Informações do ID', onPressed: onInfo,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 40, height: 40),
              style: IconButton.styleFrom(
                minimumSize: const Size(40, 40),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: Icon(Icons.info_outline, color: palette.foreground, size: 22))),
          SizedBox(width: 40, height: 40, child:
            MrDeskIconButton(tooltip: 'Copiar ID', onPressed: onCopy,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 40, height: 40),
              style: IconButton.styleFrom(
                minimumSize: const Size(40, 40),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: Icon(Icons.copy_outlined, color: palette.foreground, size: 22))),
        ]),
      ),
    );
  }
}

class MrDeskServerIndicator extends StatelessWidget {
  const MrDeskServerIndicator({super.key, required this.status, required this.publicServer});
  final MrDeskServerState status;
  final bool publicServer;

  @override
  Widget build(BuildContext context) {
    final Color color;
    final String label;
    switch (status) {
      case MrDeskServerState.ready:
        color = const Color(0xFF00C853);
        label = publicServer ? 'Servidor público pronto' : 'Servidor pronto';
        break;
      case MrDeskServerState.connecting:
        color = const Color(0xFFFFC857);
        label = 'Conectando ao servidor';
        break;
      case MrDeskServerState.disconnected:
        color = const Color(0xFFEF4444);
        label = 'Servidor desconectado';
        break;
      case MrDeskServerState.unavailable:
        color = const Color(0xFF9CA3AF);
        label = 'Status indisponível';
        break;
    }
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        child: Container(
          width: 18, height: 18,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          child: status == MrDeskServerState.ready
              ? const Icon(Icons.check, color: Colors.white, size: 13)
              : null,
        ),
      ),
    );
  }
}
