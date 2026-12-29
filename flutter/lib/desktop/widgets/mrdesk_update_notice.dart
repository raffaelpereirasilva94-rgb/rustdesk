import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/native/win32.dart'
    if (dart.library.html) 'package:flutter_hbb/web/win32.dart';

const _technicianLayout = bool.fromEnvironment('MR_TECHNICIAN_PREVIEW');

// The native download guard independently requires an ordinary user token.
bool mrDeskAllowsPreDownload(bool? elevated) => elevated == false;

bool _canPreDownload() =>
    isWindows && mrDeskAllowsPreDownload(currentWindowsProcessElevated_());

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
        return 'Uma nova versão do MRDesk está disponível.';
      case 'current':
        return 'Você está utilizando a versão mais recente do MRDesk.';
      case 'no_release':
        return 'Nenhuma atualização está disponível neste canal.';
      case 'unconfigured':
        return 'Canal de atualizações ainda não configurado.';
      case 'unsupported':
        return 'Atualizações disponíveis somente para o Técnico instalado.';
      default:
        return 'Não foi possível verificar as atualizações com segurança.';
    }
  }
}

// Share the native result with the dashboard, without adding a poller.
final mrDeskLastUpdate = ValueNotifier<MrDeskUpdateResult?>(null);

// Informational download state shared by the existing monitor and status card.
// It is not an authorization to install; the native Worker/Session Gate rules
// still apply and the existing confirmation dialog remains mandatory.
class MrDeskDownloadStatus {
  const MrDeskDownloadStatus(this.version, this.phase);
  final String version, phase;

  bool get verified => phase == 'verified';
  bool get pending => const ['preparing', 'downloading', 'paused',
    'paused_network', 'verifying', 'authenticode'].contains(phase);

  String get label => switch (phase) {
    'preparing' => 'Preparando download',
    'downloading' => 'Baixando em segundo plano',
    'paused' => 'Aguardando atendimentos',
    'paused_network' => 'Aguardando rede sem restrições',
    'verifying' || 'authenticode' => 'Validando atualização',
    'verified' => 'Download validado',
    'cancelled' => 'Download cancelado',
    'busy' => 'Download em andamento',
    'error' => 'Falha no download',
    _ => '',
  };
}

final mrDeskDownloadStatus = ValueNotifier<MrDeskDownloadStatus?>(null);

MrDeskDownloadStatus? mrDeskDownloadFor(
    MrDeskUpdateResult? result, MrDeskDownloadStatus? download) =>
    result?.status == 'available' && result?.latest == download?.version
        ? download : null;

void _publishDownloadStatus(String? version, String phase) {
  final old = mrDeskDownloadStatus.value;
  if (version == null || phase.isEmpty) {
    if (old != null) mrDeskDownloadStatus.value = null;
  } else if (old?.version != version || old?.phase != phase) {
    mrDeskDownloadStatus.value = MrDeskDownloadStatus(version, phase);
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
  future.then((result) {
    _pendingCheck = null;
    mrDeskLastUpdate.value = result;
  });
  return future;
}

// Readiness is informational: the existing Worker probe does not obtain
// an exclusive installation lease. Do not enable installation from it.
class _WorkerReadiness {
  const _WorkerReadiness(this.message, {this.canRequest = false});
  final String message;
  final bool canRequest;
}

Future<_WorkerReadiness> _workerReadiness() async {
  try {
    final raw = await bind.mainGetCommon(key: 'mrdesk-update-ui-status')
        .timeout(const Duration(seconds: 20));
    final value = jsonDecode(raw) as Map<String, dynamic>;
    switch (value['worker']) {
      case 'worker_verified':
        return _WorkerReadiness('Worker assinado verificado.',
            canRequest: value['handoff'] == 'available');
      case 'outside_lab':
        return const _WorkerReadiness('Instalação restrita ao ambiente de homologação.');
      case 'worker_unavailable':
        return const _WorkerReadiness('Worker ausente ou assinatura não confirmada.');
      case 'unconfigured':
        return const _WorkerReadiness('Canal de instalação ainda não configurado.');
      case 'unsupported':
        return const _WorkerReadiness('Disponível somente para o Técnico instalado.');
      default:
        return const _WorkerReadiness('Não foi possível verificar o Worker.');
    }
  } catch (_) {
    return const _WorkerReadiness('Não foi possível verificar o Worker.');
  }
}

bool _requestingUpdate = false;

Future<void> _confirmUpdateHandoff(BuildContext context, String version) async {
  if (_requestingUpdate) return;
  _requestingUpdate = true;
  try {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Atualizar agora?'),
        content: Text('MRDesk $version\n\n'
            'Finalize os atendimentos antes de continuar. '
            'Autorize a atualização no Windows. O atualizador encerrará '
            'as janelas e a bandeja automaticamente, se for seguro.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Continuar')),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final status = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _UpdateHandoffDialog(version: version),
    );
    if (!context.mounted || status == 'handoff_started') return;
    final message = switch (status) {
      'cancelled' => 'Autorização cancelada.',
      'blocked' => 'Não foi possível confirmar que todos os atendimentos foram encerrados.',
      'busy' => 'Já existe uma solicitação em andamento.',
      'download_pending' => 'Aguarde a conclusão do download e da validação antes de atualizar.',
      'unavailable' => 'Atualização indisponível neste ambiente.',
      _ => 'Não foi possível confirmar a solicitação. Verifique o atualizador antes de tentar novamente.',
    };
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Atualização do MRDesk'),
        content: Text(message),
        actions: [TextButton(onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Fechar'))],
      ),
    );
  } finally {
    _requestingUpdate = false;
  }
}

class _UpdateHandoffDialog extends StatefulWidget {
  const _UpdateHandoffDialog({required this.version});
  final String version;
  @override
  State<_UpdateHandoffDialog> createState() => _UpdateHandoffDialogState();
}

class _UpdateHandoffDialogState extends State<_UpdateHandoffDialog> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      String status = 'error';
      try {
        final raw = await bind.mainGetCommon(key: 'mrdesk-update-ui-start:' + widget.version);
        final value = jsonDecode(raw) as Map<String, dynamic>;
        status = value['status'] as String? ?? 'error';
      } catch (_) {}
      if (mounted) Navigator.of(context).pop(status);
    });
  }
  @override
  Widget build(BuildContext context) => const PopScope(
    canPop: false,
    child: AlertDialog(
      title: Text('Preparando atualização'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        LinearProgressIndicator(),
        SizedBox(height: 16),
        Text('Verificando atendimentos e autorização do Windows...'),
      ]),
    ),
  );
}

Future<void> showMrDeskUpdateDetails(BuildContext context,
    MrDeskUpdateResult result, {bool downloadVerified = false, bool downloadPending = false}) {
  final readiness = result.status == 'available' ? _workerReadiness() : null;
  final canPreDownload = _canPreDownload();
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Atualizações do MRDesk'),
      content: SizedBox(
        width: 350,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (result.current.isNotEmpty)
                _UpdateVersionRow(label: 'Versão instalada', version: result.current),
              if (result.status == 'available' && result.latest.isNotEmpty)
                _UpdateVersionRow(label: 'Versão disponível', version: result.latest),
              if (result.current.isNotEmpty || result.status == 'available')
                const SizedBox(height: 12),
              Text(result.message),
              if (downloadVerified) ...[
                const SizedBox(height: 12),
                const Row(children: [
                  Icon(Icons.check_circle_outline, color: Color(0xFF5B7FE5), size: 20),
                  SizedBox(width: 8),
                  Expanded(child: Text('Download validado. Nenhum MSI executado.')),
                ]),
              ],
              if (readiness != null) ...[
                const SizedBox(height: 14),
                const Divider(),
                const SizedBox(height: 6),
                Text('Instalação', style: Theme.of(dialogContext).textTheme.titleSmall),
                const SizedBox(height: 8),
                FutureBuilder<_WorkerReadiness>(
                  future: readiness,
                  builder: (_, snapshot) => snapshot.hasData
                      ? Text(snapshot.data!.message)
                      : const LinearProgressIndicator(),
                ),
                const SizedBox(height: 8),
                FutureBuilder<_WorkerReadiness>(
                  future: readiness,
                  builder: (_, snapshot) => Text(snapshot.data?.canRequest == true
                      ? 'Disponível para homologação.'
                      : 'Instalação indisponível neste ambiente.'),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => showMrDeskSessionStatus(dialogContext),
          child: const Text('Verificar atendimentos'),
        ),
        TextButton(onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Fechar')),
        if (readiness != null)
          FutureBuilder<_WorkerReadiness>(
            future: readiness,
            builder: (_, snapshot) => FilledButton(
              onPressed: snapshot.data?.canRequest == true && !downloadPending
                  ? () => _confirmUpdateHandoff(dialogContext, result.latest) : null,
              child: const Text('Atualizar agora'),
            ),
          ),
        if (canPreDownload && result.status == 'available' && !downloadVerified)
          OutlinedButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              if (context.mounted) {
                showMrDeskDownload(context, result.latest, current: result.current);
              }
            },
            child: Text(downloadPending ? 'Acompanhar download' : 'Baixar e validar'),
          ),
      ],
    ),
  );
}

class _UpdateVersionRow extends StatelessWidget {
  const _UpdateVersionRow({required this.label, required this.version});
  final String label, version;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(children: [
      Expanded(child: Text(label)),
      Text(version, style: Theme.of(context).textTheme.titleSmall),
    ]),
  );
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
    await showMrDeskUpdateDetails(context, result);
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
  const MrDeskUpdateNotice({super.key, this.showBanner = true});
  final bool showBanner;
  @override
  State<MrDeskUpdateNotice> createState() => _MrDeskUpdateNoticeState();
}

class _MrDeskUpdateNoticeState extends State<MrDeskUpdateNotice> {
  Timer? _first, _periodic, _downloadPoll, _retry;
  MrDeskUpdateResult? _available;
  String? _jobId;
  String _downloadPhase = '';
  bool _checking = false, _pollingDownload = false;

  @override
  void initState() {
    super.initState();
    _first = Timer(const Duration(seconds: 30), _check);
    _periodic = Timer.periodic(const Duration(hours: 24), (_) => _check());
  }

  void _scheduleRetry() {
    _retry?.cancel();
    _retry = Timer(const Duration(minutes: 5), _check);
  }

  Future<void> _check() async {
    if (!isWindows || !_technicianLayout || !bind.mainIsInstalled() || _checking) return;
    _checking = true;
    try {
      final result = await checkMrDeskUpdate();
      if (!mounted) return;
      if (result.status == 'error') {
        _scheduleRetry();
        return;
      }
      if (result.status != 'available') {
        _downloadPoll?.cancel();
        setState(() { _available = null; _jobId = null; _downloadPhase = ''; });
        _publishDownloadStatus(null, '');
        return;
      }
      if (_available?.latest == result.latest && _jobId != null &&
          const ['preparing', 'downloading', 'paused', 'paused_network',
            'verifying', 'authenticode', 'verified'].contains(_downloadPhase)) return;
      _downloadPoll?.cancel();
      if (!_canPreDownload()) {
        setState(() { _available = result; _jobId = null; _downloadPhase = ''; });
        _publishDownloadStatus(null, '');
        return;
      }
      setState(() { _available = result; _jobId = null; _downloadPhase = 'preparing'; });
      _publishDownloadStatus(result.latest, _downloadPhase);
      final raw = await bind.mainGetCommon(key: 'mrdesk-update-download-auto:' + result.latest);
      if (!mounted) return;
      final job = jsonDecode(raw) as Map<String, dynamic>;
      setState(() => _jobId = job['id'] as String?);
      _applyDownload(job);
      if (_jobId != null && !const ['verified', 'cancelled', 'error', 'busy'].contains(_downloadPhase)) {
        _downloadPoll = Timer.periodic(const Duration(seconds: 1), (_) => _pollDownload());
      }
    } catch (_) {
      if (mounted) {
        setState(() => _downloadPhase = 'error');
        _publishDownloadStatus(_available?.latest, _downloadPhase);
        _scheduleRetry();
      }
    } finally {
      _checking = false;
    }
  }

  void _applyDownload(Map<String, dynamic> job) {
    if (!mounted) return;
    final phase = job['status'] as String? ?? 'error';
    setState(() => _downloadPhase = phase);
    _publishDownloadStatus(_available?.latest, phase);
    if (const ['verified', 'cancelled', 'error', 'busy'].contains(phase)) {
      _downloadPoll?.cancel();
      if (phase == 'error' || phase == 'busy') _scheduleRetry();
    }
  }

  Future<void> _pollDownload() async {
    final id = _jobId;
    if (!mounted || _pollingDownload || id == null) return;
    _pollingDownload = true;
    try {
      final raw = await bind.mainGetCommon(key: 'mrdesk-update-download-status:' + id);
      if (mounted && id == _jobId) _applyDownload(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      if (mounted && id == _jobId) _applyDownload({'status': 'error'});
    } finally {
      _pollingDownload = false;
    }
  }

  String _noticeText(String version) {
    switch (_downloadPhase) {
      case 'verified': return 'Atualização pronta: MRDesk ' + version;
      case 'paused': return 'Atualização disponível • aguardando atendimentos';
      case 'paused_network': return 'Atualização disponível • aguardando rede sem restrições';
      case 'downloading': return 'Baixando atualização do MRDesk em segundo plano';
      case 'verifying':
      case 'authenticode': return 'Validando atualização do MRDesk';
      default: return 'Atualização disponível: MRDesk ' + version;
    }
  }

  @override
  void dispose() {
    _first?.cancel();
    _periodic?.cancel();
    _downloadPoll?.cancel();
    _retry?.cancel();
    // Native background job outlives this notice. No automatic cancellation
    // on dismissal or navigation.
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final update = _available;
    if (!widget.showBanner || update == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
      child: Row(children: [
        const Icon(Icons.system_update_alt, size: 18, color: Color(0xFF5B7FE5)),
        const SizedBox(width: 8),
        Expanded(child: Text(_noticeText(update.latest))),
        TextButton(
          onPressed: () => showMrDeskUpdateDetails(context, update,
              downloadVerified: _downloadPhase == 'verified',
              downloadPending: const ['preparing', 'downloading', 'paused',
                'paused_network', 'verifying', 'authenticode'].contains(_downloadPhase)),
          child: const Text('Detalhes'),
        ),
        IconButton(tooltip: 'Mais tarde', icon: const Icon(Icons.close, size: 18),
            onPressed: () => setState(() => _available = null)),
      ]),
    );
  }
}


Future<void> showMrDeskDownload(BuildContext context, String version,
    {String current = ''}) {
  if (!_canPreDownload()) {
    return showMrDeskUpdateDetails(context,
        MrDeskUpdateResult('available', current, version));
  }
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _MrDeskDownloadDialog(version: version, current: current),
  );
}

class _MrDeskDownloadDialog extends StatefulWidget {
  const _MrDeskDownloadDialog({required this.version, required this.current});
  final String version, current;

  @override
  State<_MrDeskDownloadDialog> createState() => _MrDeskDownloadDialogState();
}

class _MrDeskDownloadDialogState extends State<_MrDeskDownloadDialog> {
  Timer? _timer;
  String? _id;
  String _phase = 'preparing';
  int _received = 0, _total = 0;
  bool _polling = false, _cancelling = false, _automaticJob = false;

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
      _automaticJob = result['automatic'] as bool? ?? _automaticJob;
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
      if (!_automaticJob) _cancelNative();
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
    if (!_automaticJob) _cancelNative();
    super.dispose();
  }

  String get _message {
    if (_cancelling && !_finished) return 'Cancelando...';
    switch (_phase) {
      case 'downloading': return 'Baixando instalador...';
      case 'paused': return 'Download pausado. Aguardando disponibilidade para preservar os atendimentos.';
      case 'paused_network': return 'Download automático pausado. Aguardando uma rede sem restrições.';
      case 'verifying': return 'Validando integridade SHA-256...';
      case 'authenticode': return 'Validando assinatura Authenticode e identidade do assinante...';
      case 'verified': return 'Ed25519, SHA-256 e Authenticode aprovados. Nenhum instalador foi executado.';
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
      canPop: _finished || _automaticJob,
      child: AlertDialog(
        title: Text('MRDesk ' + widget.version),
        content: SizedBox(
          width: 340,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_message),
              if (!_finished) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(value: const ['downloading', 'paused', 'paused_network'].contains(_phase) ? progress : null),
                if (const ['downloading', 'paused', 'paused_network'].contains(_phase) && progress != null)
                  Padding(padding: const EdgeInsets.only(top: 8),
                    child: Text((progress * 100).toStringAsFixed(0) + '%')),
              ],
            ]),
        ),
        actions: [
          if (_phase == 'verified')
            TextButton(onPressed: () => showMrDeskUpdateDetails(context,
                MrDeskUpdateResult('available', widget.current, widget.version),
                downloadVerified: true),
                child: const Text('Detalhes da instalação')),
          if (_finished || _automaticJob)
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
