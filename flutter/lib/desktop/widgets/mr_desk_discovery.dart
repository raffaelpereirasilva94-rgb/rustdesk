import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'mr_desk_brand_icon.dart';

// Existing utility cards retain their fixed width and spacing. Discovery
// consumes only the remaining width when it fits on the same row.
double mrDeskDiscoveryWidth(double available, double cardWidth) {
  final remaining = available - 4 * (cardWidth + 12);
  return remaining >= cardWidth ? remaining : cardWidth;
}

class MrDeskDiscoveryCard extends StatelessWidget {
  const MrDeskDiscoveryCard({super.key});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final foreground = dark ? const Color(0xFFF4F8FF) : const Color(0xFF17335B);
    final muted = dark ? const Color(0xFFB8CDF0) : const Color(0xFF45628B);
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft, end: Alignment.bottomRight,
          colors: dark
              ? const [Color(0xFF142238), Color(0xFF1D3E71)]
              : const [Color(0xFFF3F7FF), Color(0xFFDCE9FD)],
        ),
      ),
      child: LayoutBuilder(builder: (context, bounds) {
        final markSize = math.min(126.0, bounds.maxWidth * .44);
        return Stack(fit: StackFit.expand, children: [
          Positioned(
            right: 12, top: 12,
            child: IgnorePointer(child: ExcludeSemantics(
              child: Opacity(opacity: dark ? .22 : .15,
                child: MrDeskBrandIcon(size: markSize)),
            )),
          ),
          Padding(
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
                onPressed: () => showMrDeskDiscovery(context),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF315DB5),
                  foregroundColor: Colors.white,
                  minimumSize: const Size(128, 36),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                ),
                child: const Text('Saiba mais'),
              ),
            ]),
          ),
        ]);
      }),
    );
  }
}

Future<void> showMrDeskDiscovery(BuildContext context) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    scrollable: true,
    title: const Row(children: [
      MrDeskBrandIcon(size: 36),
      SizedBox(width: 12),
      Expanded(child: Text('Discovery MRDesk 1')),
    ]),
    content: const SizedBox(
      width: 520,
      child: Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Conecte-se. Gerencie. Preste suporte.',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
          SizedBox(height: 10),
          Text('MRDesk é a solução de acesso remoto da MR Automação Comercial, '
            'baseada no RustDesk Open Source.'),
          SizedBox(height: 20),
          _DiscoveryFeature(icon: Icons.desktop_windows_outlined,
            title: 'Acesso remoto',
            description: 'Conecte-se a dispositivos autorizados e realize atendimentos.'),
          SizedBox(height: 14),
          _DiscoveryFeature(icon: Icons.star_border_rounded,
            title: 'Organização dos dispositivos',
            description: 'Acesse sessões recentes, favoritos e dispositivos encontrados.'),
          SizedBox(height: 14),
          _DiscoveryFeature(icon: Icons.verified_user_outlined,
            title: 'Atualizações verificadas',
            description: 'Consulte as atualizações do MRDesk pelo canal Stable.'),
          SizedBox(height: 20),
          Divider(),
          SizedBox(height: 8),
          Text('Conta MRDesk', style: TextStyle(fontWeight: FontWeight.w600)),
          SizedBox(height: 6),
          Text('O login de técnicos ainda depende da configuração '
            'do serviço de contas do MRDesk.'),
        ]),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(),
        child: const Text('Fechar')),
      FilledButton(onPressed: () => _showAccountUnavailable(context),
        child: const Text('Log in')),
    ],
  ),
);

Future<void> _showAccountUnavailable(BuildContext context) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: const Text('Login MRDesk indisponível'),
    content: const Text('O servidor de autenticação do MRDesk ainda não foi configurado. '
      'Nenhuma credencial é necessária nesta etapa.'),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(),
        child: const Text('Entendi')),
    ],
  ),
);

class _DiscoveryFeature extends StatelessWidget {
  const _DiscoveryFeature({required this.icon, required this.title,
    required this.description});
  final IconData icon;
  final String title, description;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(icon, color: colors.primary, size: 24),
      const SizedBox(width: 12),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 3),
          Text(description),
        ],
      )),
    ]);
  }
}
