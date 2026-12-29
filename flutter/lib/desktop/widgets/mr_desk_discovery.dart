import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/mr_desk_icon_button.dart';
import 'mr_desk_brand_icon.dart';
import 'mr_technician_chrome.dart';

// Existing utility cards retain their fixed width and spacing.
double mrDeskDiscoveryWidth(double available, double cardWidth) {
  final remaining = available - 4 * (cardWidth + 12);
  return remaining >= cardWidth ? remaining : cardWidth;
}

// Bundled, original liquid-paint artwork. No network or image cache on disk
// is needed, and the dark fallback remains readable even if decoding fails.
const mrDeskDiscoveryPaintAsset = 'assets/mrdesk_discovery_paint.webp';

Widget _discoveryBackground(Widget child) => Stack(
  fit: StackFit.expand,
  children: [
    const DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(
      begin: Alignment.topLeft, end: Alignment.bottomRight,
      colors: [Color(0xFF091528), Color(0xFF1B3455)],
    ))),
    Image.asset(mrDeskDiscoveryPaintAsset,
      fit: BoxFit.cover, alignment: Alignment.centerRight,
      excludeFromSemantics: true, filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => const SizedBox.shrink()),
    const DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(
      begin: Alignment.centerLeft, end: Alignment.centerRight,
      stops: [0, .58, 1],
      colors: [Color(0xCC091528), Color(0x66091528), Color(0x08091528)],
    ))),
    child,
  ],
);

class MrDeskDiscoveryCard extends StatelessWidget {
  const MrDeskDiscoveryCard({super.key, required this.onOpen});
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    const foreground = Color(0xFFF4F8FF);
    const muted = Color(0xFFD8E5FA);
    return _discoveryBackground(Padding(
      padding: const EdgeInsets.all(15),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Discovery', style: TextStyle(
          color: muted, fontSize: 14, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Text('MRDesk 1', maxLines: 2, overflow: TextOverflow.ellipsis,
          style: TextStyle(color: foreground, fontSize: 27,
            fontWeight: FontWeight.w700, height: 1.12)),
        const SizedBox(height: 8),
        Expanded(child: Text('Conheça os recursos do MRDesk.',
          maxLines: 3, overflow: TextOverflow.ellipsis,
          style: TextStyle(color: muted, fontSize: 13))),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: onOpen,
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFF315DB5),
            foregroundColor: Colors.white,
            minimumSize: const Size(128, 36),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          ),
          child: const Text('Saiba mais'),
        ),
      ]),
    ));
  }
}

class MrDeskDiscoveryTab extends StatelessWidget {
  const MrDeskDiscoveryTab({super.key, required this.selected,
    required this.onSelect, required this.onClose});
  final bool selected;
  final VoidCallback onSelect, onClose;

  @override
  Widget build(BuildContext context) {
    final p = MrDeskTechnicianPalette(Theme.of(context).brightness == Brightness.dark);
    return Material(
      color: selected ? p.selected : p.surface,
      child: Container(
        height: 36,
        decoration: BoxDecoration(border: Border(bottom: BorderSide(
          width: 2, color: selected ? const Color(0xFF1688FF) : Colors.transparent))),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          InkWell(onTap: onSelect, child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.explore_outlined, size: 17, color: p.foreground),
              const SizedBox(width: 7),
              Text('Discovery', style: TextStyle(color: p.foreground, fontSize: 13)),
            ]),
          )),
          MrDeskIconButton(tooltip: 'Fechar Discovery',
            constraints: const BoxConstraints.tightFor(width: 28, height: 28),
            padding: EdgeInsets.zero, onPressed: onClose,
            icon: Icon(Icons.close, size: 16, color: p.muted)),
          const SizedBox(width: 4),
        ]),
      ),
    );
  }
}

class MrDeskDiscoveryPage extends StatefulWidget {
  const MrDeskDiscoveryPage({super.key});
  @override
  State<MrDeskDiscoveryPage> createState() => _MrDeskDiscoveryPageState();
}

class _MrDeskDiscoveryPageState extends State<MrDeskDiscoveryPage> {
  bool _loginNotice = false;

  @override
  Widget build(BuildContext context) {
    final p = MrDeskTechnicianPalette(Theme.of(context).brightness == Brightness.dark);
    const artwork = MrDeskTechnicianPalette(true);
    return _discoveryBackground(SingleChildScrollView(
      key: const PageStorageKey('mrdesk-discovery-scroll'),
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 38),
      child: Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1060),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const MrDeskBrandIcon(size: 48),
            const SizedBox(width: 14),
            Expanded(child: Text('Discovery MRDesk 1', style: TextStyle(
              color: artwork.foreground, fontSize: 17, fontWeight: FontWeight.w600))),
          ]),
          const SizedBox(height: 16),
          Text('Bem-vindo ao MRDesk', style: TextStyle(
            fontSize: 38, height: 1.13, fontWeight: FontWeight.w700, color: artwork.foreground)),
          const SizedBox(height: 12),
          ConstrainedBox(constraints: const BoxConstraints(maxWidth: 640),
            child: Text('Acesso remoto e suporte técnico em um só lugar.',
              style: TextStyle(fontSize: 18, color: artwork.muted))),
          const SizedBox(height: 32),
          Text('Recursos do MRDesk', style: TextStyle(
            color: artwork.foreground, fontSize: 23, fontWeight: FontWeight.w600)),
          const SizedBox(height: 14),
          LayoutBuilder(builder: (context, bounds) {
            final columns = bounds.maxWidth >= 810 ? 3 : bounds.maxWidth >= 540 ? 2 : 1;
            final width = (bounds.maxWidth - 12 * (columns - 1)) / columns;
            return Wrap(spacing: 12, runSpacing: 12, children: [
              for (final feature in const [
                (Icons.desktop_windows_outlined, 'Acesso remoto',
                  'Conecte-se aos dispositivos autorizados e realize atendimentos.'),
                (Icons.star_border_rounded, 'Organização dos dispositivos',
                  'Acesse sessões recentes, favoritos e dispositivos encontrados.'),
                (Icons.verified_user_outlined, 'Atualizações verificadas',
                  'Consulte as atualizações do MRDesk pelo canal Stable.'),
              ])
                SizedBox(width: width, child: _DiscoverySurface(palette: p,
                  child: _DiscoveryFeature(icon: feature.$1, title: feature.$2,
                    description: feature.$3))),
            ]);
          }),
          const SizedBox(height: 18),
          _DiscoverySurface(palette: p, child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Conta MRDesk', style: TextStyle(
                color: p.foreground, fontSize: 20, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Text(_loginNotice
                  ? 'O servidor de autenticação do MRDesk ainda não foi configurado. '
                    'Nenhuma credencial é necessária nesta etapa.'
                  : 'O login de técnicos depende da configuração do serviço de contas.',
                style: TextStyle(color: p.muted)),
              const SizedBox(height: 14),
              FilledButton(onPressed: () => setState(() => _loginNotice = true),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF315DB5), foregroundColor: Colors.white),
                child: const Text('Log in')),
            ],
          )),
          const SizedBox(height: 22),
          Text('MR Automação Comercial · Baseado no RustDesk Open Source.',
            style: TextStyle(color: artwork.muted, fontSize: 12)),
        ]),
      )),
    ));
  }
}

class _DiscoverySurface extends StatelessWidget {
  const _DiscoverySurface({required this.palette, required this.child});
  final MrDeskTechnicianPalette palette;
  final Widget child;
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(20),
    decoration: BoxDecoration(
      color: palette.dark ? const Color(0xF018273C) : const Color(0xF5FFFFFF),
      border: Border.all(color: palette.border.withOpacity(.65)),
      borderRadius: BorderRadius.circular(10)),
    child: child,
  );
}

class _DiscoveryFeature extends StatelessWidget {
  const _DiscoveryFeature({required this.icon, required this.title,
    required this.description});
  final IconData icon;
  final String title, description;

  @override
  Widget build(BuildContext context) {
    final p = MrDeskTechnicianPalette(Theme.of(context).brightness == Brightness.dark);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(icon, color: p.dark ? const Color(0xFF94BAFF) : const Color(0xFF365CC8), size: 28),
      const SizedBox(height: 12),
      Text(title, style: TextStyle(color: p.foreground, fontWeight: FontWeight.w600,
        fontSize: 16)),
      const SizedBox(height: 6),
      Text(description, style: TextStyle(color: p.muted)),
    ]);
  }
}
