import 'dart:convert';

import 'package:flutter/material.dart';

// The 256px PNG frame of the approved Windows icon, Git blob 36867b3cb738c2b13346d66f93141a4e1a026b66.
// Keep one shared image for client and desktop title bars.
final _mrDeskIcon = base64Decode(
  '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'
);

class MrDeskBrandIcon extends StatelessWidget {
  const MrDeskBrandIcon({super.key, required this.size});
  final double size;

  @override
  Widget build(BuildContext context) => Image.memory(
    _mrDeskIcon, width: size, height: size, fit: BoxFit.contain,
    semanticLabel: 'MRDesk', filterQuality: FilterQuality.medium,
  );
}
