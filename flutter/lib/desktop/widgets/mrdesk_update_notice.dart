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
        return 'MRDesk $latest disponível. O download pode ser validado; a instalação integrada ainda não foi habilitada.';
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
          TextButton(
            onPressed: () => showMrDeskSessionStatus(context),
            child: const Text('Verificar atendimentos'),
          ),
          if (result.status == 'available')
            TextButton(onPressed: () {
              Navigator.of(context).pop();
              if (mounted) showMrDeskDownload(this.context, result.latest);
            }, child: const Text('Baixar e validar')),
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
              actions: [
                TextButton(onPressed: () {
                  Navigator.of(context).pop();
                  if (mounted) showMrDeskDownload(this.context, update.latest);
                }, child: const Text('Baixar e validar')),
                TextButton(onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Fechar')),
              ],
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


Future<void> showMrDeskDownload(BuildContext context, String version) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _MrDeskDownloadDialog(version: version),
    );

class _MrDeskDownloadDialog extends StatefulWidget {
  const _MrDeskDownloadDialog({required this.version});
  final String version;

  @override
  State<_MrDeskDownloadDialog> createState() => _MrDeskDownloadDialogState();
}

class _MrDeskDownloadDialogState extends State<_MrDeskDownloadDialog> {
  Timer? _timer;
  String? _id;
  String _phase = 'preparing';
  int _received = 0, _total = 0;
  bool _polling = false, _cancelling = false;

  bool get _finished => const ['verified', 'cancelled', 'error', 'busy'].contains(_phase);

  Map<String, dynamic> _command(String key) =>
      jsonDecode(bind.mainGetCommonSync(key: key)) as Map<String, dynamic>;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        final result = _command('mrdesk-update-download-start:' + widget.version);
        _id = result['id'] as String?;
        _apply(result);
        if (_id != null && !_finished) {
          _timer = Timer.periodic(const Duration(milliseconds: 350), (_) => _poll());
        }
      } catch (_) {
        if (mounted) setState(() => _phase = 'error');
      }
    });
  }

  void _apply(Map<String, dynamic> result) {
    if (!mounted) return;
    setState(() {
      _phase = result['status'] as String? ?? 'error';
      _received = result['received'] as int? ?? 0;
      _total = result['total'] as int? ?? 0;
    });
    if (_finished) _timer?.cancel();
  }

  void _poll() {
    if (!mounted || _polling || _id == null) return;
    _polling = true;
    try {
      _apply(_command('mrdesk-update-download-status:' + _id!));
    } catch (_) {
      _cancelNative();
      if (mounted) setState(() => _phase = 'error');
      _timer?.cancel();
    } finally {
      _polling = false;
    }
  }

  void _cancelNative() {
    if (_id != null && !_finished) {
      try { _command('mrdesk-update-download-cancel:' + _id!); } catch (_) {}
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _cancelNative();
    super.dispose();
  }

  String get _message {
    if (_cancelling && !_finished) return 'Cancelando...';
    switch (_phase) {
      case 'downloading': return 'Baixando instalador...';
      case 'verifying': return 'Validando integridade SHA-256...';
      case 'authenticode': return 'Validando assinatura Authenticode e identidade do assinante...';
      case 'verified': return 'Ed25519, SHA-256 e Authenticode aprovados. O arquivo temporário foi descartado. Nenhum instalador foi executado.';
      case 'cancelled': return 'Download cancelado.';
      case 'busy': return 'Já existe um download em andamento.';
      case 'error': return 'Não foi possível baixar e validar a atualização.';
      default: return 'Verificando assinatura e preparando download...';
    }
  }

  @override
  Widget build(BuildContext context) {
    final progress = _total > 0 ? (_received / _total).clamp(0.0, 1.0).toDouble() : null;
    return PopScope(
      canPop: _finished,
      child: AlertDialog(
        title: Text('MRDesk ' + widget.version),
        content: SizedBox(
          width: 340,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_message),
              if (!_finished) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(value: _phase == 'downloading' ? progress : null),
                if (_phase == 'downloading' && progress != null)
                  Padding(padding: const EdgeInsets.only(top: 8),
                    child: Text((progress * 100).toStringAsFixed(0) + '%')),
              ],
            ]),
        ),
        actions: [
          if (_phase == 'verified')
            TextButton(onPressed: () => showMrDeskSessionStatus(context),
                child: const Text('Verificar atendimentos')),
          if (_finished)
            TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Fechar'))
          else
            TextButton(onPressed: _cancelling || _id == null ? null : () {
              setState(() => _cancelling = true);
              _cancelNative();
            }, child: const Text('Cancelar')),
        ],
      ),
    );
  }
}


// Diagnostic only. Even an idle observation is not permission to install.
Future<String> _mrDeskSessionSnapshot() async {
  try {
    final raw = await bind.mainGetCommon(key: 'mrdesk-update-session-snapshot')
        .timeout(const Duration(seconds: 10));
    final value = jsonDecode(raw) as Map<String, dynamic>;
    switch (value['status']) {
      case 'active':
        return 'Há atendimentos ou conexões em andamento. A atualização permanece bloqueada.';
      case 'idle_observed':
        final inventory = value['inventory'];
        if (inventory is! Map) {
          return 'Não foi possível verificar as instâncias do MRDesk. A instalação permanece bloqueada.';
        }
        switch (inventory['status']) {
          case 'other_instance':
            return 'Outra instância do MRDesk ou RustDesk foi detectada. A instalação permanece bloqueada.';
          case 'unconfirmed':
            return 'Há processos do MRDesk cuja participação na proteção ainda não foi confirmada. A instalação permanece bloqueada.';
          case 'unknown':
            return 'Não foi possível confirmar todas as instâncias do MRDesk. A instalação permanece bloqueada.';
          case 'observed_participants':
            break;
          default:
            return 'Não foi possível verificar as instâncias do MRDesk. A instalação permanece bloqueada.';
        }
        if (value['gate'] == 'busy') {
          return 'Há uma reserva ou conexão protegida em outro processo. A instalação permanece bloqueada.';
        }
        if (value['gate'] == 'unknown') {
          return 'Não foi possível verificar a reserva entre processos. A instalação permanece bloqueada.';
        }
        if (value['gate'] == 'exclusive_probe_ok') {
          return 'Teste de reserva exclusiva concluído e liberado. A instalação permanece desabilitada.';
        }
        return 'Nenhum atendimento detectado nesta consulta. A instalação permanece desabilitada até a proteção entre processos ser homologada.';
      default:
        return 'Não foi possível confirmar o estado dos atendimentos. A atualização permanece bloqueada.';
    }
  } catch (_) {
    return 'Não foi possível confirmar o estado dos atendimentos. A atualização permanece bloqueada.';
  }
}

Future<void> showMrDeskSessionStatus(BuildContext context) {
  final observation = _mrDeskSessionSnapshot();
  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Atendimentos em andamento'),
      content: SizedBox(
        width: 340,
        child: FutureBuilder<String>(
          future: observation,
          builder: (context, snapshot) {
            if (!snapshot.hasData) {
              return const Column(mainAxisSize: MainAxisSize.min, children: [
                LinearProgressIndicator(),
                SizedBox(height: 12),
                Text('Consultando atendimentos...'),
              ]);
            }
            return Text(snapshot.data!);
          },
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.of(context).pop(),
          child: const Text('Fechar'))],
    ),
  );
}
