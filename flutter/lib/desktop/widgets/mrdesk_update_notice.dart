import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const _technicianLayout = bool.fromEnvironment('MR_TECHNICIAN_PREVIEW');

class MrDeskUpdateResult {
  const MrDeskUpdateResult(this.status, this.current, this.latest);
  final String status, current, latest;

  factory MrDeskUpdateResult.fromJson(String raw) {
    final value = jsonDecode(raw) as Map<String, dynamic>;
    return MrDeskUpdateResult(
        value['status'] as String, value['current'] as String? ?? '',
        value['latest'] as String? ?? '');
  }

  String get message {
    switch (status) {
      case 'available':
        return 'MRDesk $latest disponível. A instalação integrada ainda não foi habilitada.';
      case 'current':
        return 'Você está utilizando a versão mais recente do MRDesk.';
      case 'no_release':
        return 'Nenhuma atualização oficial foi publicada.';
      case 'unconfigured':
        return 'Canal de atualizações ainda não configurado.';
      case 'unsupported':
        return 'Atualizações disponíveis somente para o Técnico instalado.';
      default:
        return 'Não foi possível verificar as atualizações com segurança.';
    }
  }
}

Future<MrDeskUpdateResult>? _pendingCheck;

Future<MrDeskUpdateResult> checkMrDeskUpdate() {
  final existing = _pendingCheck;
  if (existing != null) return existing;
  final future = () async {
    try {
      return MrDeskUpdateResult.fromJson(
          await bind.mainGetCommon(key: 'mrdesk-update-check'));
    } catch (_) {
      return const MrDeskUpdateResult('error', '', '');
    }
  }();
  _pendingCheck = future;
  future.whenComplete(() => _pendingCheck = null);
  return future;
}

class MrDeskUpdateCheckButton extends StatefulWidget {
  const MrDeskUpdateCheckButton({super.key});
  @override
  State<MrDeskUpdateCheckButton> createState() => _MrDeskUpdateCheckButtonState();
}

class _MrDeskUpdateCheckButtonState extends State<MrDeskUpdateCheckButton> {
  bool _checking = false;

  Future<void> _check() async {
    setState(() => _checking = true);
    final result = await checkMrDeskUpdate();
    if (!mounted) return;
    setState(() => _checking = false);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Atualizações do MRDesk'),
        content: Text(result.message),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(),
              child: const Text('Fechar')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!isWindows || !_technicianLayout || !bind.mainIsInstalled()) {
      return const SizedBox.shrink();
    }
    return OutlinedButton.icon(
      onPressed: _checking ? null : _check,
      icon: _checking
          ? const SizedBox(width: 16, height: 16,
              child: CircularProgressIndicator(strokeWidth: 2))
          : const Icon(Icons.system_update_alt, size: 18),
      label: Text(_checking ? 'Verificando...' : 'Verificar atualizações'),
    );
  }
}

/// Only the primary Technician home window checks at startup and daily.
class MrDeskUpdateNotice extends StatefulWidget {
  const MrDeskUpdateNotice({super.key});
  @override
  State<MrDeskUpdateNotice> createState() => _MrDeskUpdateNoticeState();
}

class _MrDeskUpdateNoticeState extends State<MrDeskUpdateNotice> {
  Timer? _first, _periodic;
  MrDeskUpdateResult? _available;

  @override
  void initState() {
    super.initState();
    _first = Timer(const Duration(seconds: 30), _check);
    _periodic = Timer.periodic(const Duration(hours: 24), (_) => _check());
  }

  Future<void> _check() async {
    if (!isWindows || !_technicianLayout || !bind.mainIsInstalled()) return;
    final result = await checkMrDeskUpdate();
    if (!mounted) return;
    setState(() => _available = result.status == 'available' ? result : null);
  }

  @override
  void dispose() {
    _first?.cancel();
    _periodic?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final update = _available;
    if (update == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
      child: Row(children: [
        const Icon(Icons.system_update_alt, size: 18, color: Color(0xFF5B7FE5)),
        const SizedBox(width: 8),
        Expanded(child: Text('Atualização disponível: MRDesk ' + update.latest)),
        TextButton(
          onPressed: () => showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('Atualização disponível'),
              content: Text(update.message),
              actions: [TextButton(onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Fechar'))],
            ),
          ),
          child: const Text('Detalhes'),
        ),
        IconButton(tooltip: 'Mais tarde', icon: const Icon(Icons.close, size: 18),
            onPressed: () => setState(() => _available = null)),
      ]),
    );
  }
}
