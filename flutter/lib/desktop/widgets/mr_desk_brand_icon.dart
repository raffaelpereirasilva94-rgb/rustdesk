import 'package:flutter/material.dart';

// Same packaged PNG used by the existing native tray loader on Windows.
// Its bytes are verified against the approved icon by the preview pipeline.
class MrDeskBrandIcon extends StatelessWidget {
  const MrDeskBrandIcon({super.key, required this.size});
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/icon.png', width: size, height: size, fit: BoxFit.contain,
    semanticLabel: 'MRDesk', filterQuality: FilterQuality.medium,
  );
}
