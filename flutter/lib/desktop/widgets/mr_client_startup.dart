import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const mrClientStartupChannel = MethodChannel('com.mrdesk.client/startup');

Future<bool> requestMrClientTrayStart() async {
  try {
    return await mrClientStartupChannel.invokeMethod<bool>('startInTray') ??
        false;
  } on PlatformException catch (e) {
    debugPrint('MRDesk client tray startup: ${e.code}');
    return false;
  } on MissingPluginException {
    return false;
  }
}

// null means this build has no MRDesk Client channel. Keep its normal
// close handling. A failed tray operation must leave the panel reachable.
Future<bool?> hideMrClientToTray() async {
  try {
    return await mrClientStartupChannel.invokeMethod<bool>('hideToTray') ??
        false;
  } on PlatformException catch (e) {
    debugPrint('MRDesk client tray close: ${e.code}');
    return false;
  } on MissingPluginException {
    return null;
  }
}

class MrClientStartupSetting extends StatefulWidget {
  const MrClientStartupSetting({Key? key}) : super(key: key);

  @override
  State<MrClientStartupSetting> createState() => _MrClientStartupSettingState();
}

class _MrClientStartupSettingState extends State<MrClientStartupSetting> {
  Map<String, dynamic>? _info;
  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final info = await mrClientStartupChannel
          .invokeMapMethod<String, dynamic>('status');
      if (mounted) setState(() => _info = info);
    } on MissingPluginException {
      // Visual previews and non-client runners do not expose this feature.
    } on PlatformException {
      if (mounted) setState(() => _info = {'status': 'unavailable'});
    }
  }

  Future<void> _change(bool enabled) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      if (enabled) {
        final accepted = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Iniciar com o Windows?'),
            content: Text(
              'Após entrar na sua conta do Windows, o MRDesk Cliente ficará '
              'na bandeja e poderá receber solicitações de suporte conforme '
              'as permissões atuais. Você pode sair ou desativar a opção '
              'a qualquer momento.\n\n'
              'Mantenha o executável portátil neste local:\n${_info?['path'] ?? ''}',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancelar'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Ativar'),
              ),
            ],
          ),
        );
        if (!mounted || accepted != true) return;
      }
      final info = await mrClientStartupChannel.invokeMapMethod<String, dynamic>(
        'setEnabled',
        enabled,
      );
      if (mounted) setState(() => _info = info);
    } on PlatformException {
      await _refresh();
      if (mounted) setState(() => _failed = true);
    } on MissingPluginException {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _info?['status'];
    if (status == null) return const SizedBox.shrink();
    final enabled = status == 'enabled' || status == 'stale';
    final canChange = enabled || status == 'disabled';
    String subtitle;
    switch (status) {
      case 'enabled':
        subtitle = 'Registrado para iniciar na bandeja após o login. '
            'O Windows pode desativar essa entrada.';
        break;
      case 'stale':
        subtitle = 'O executável mudou de local. Desative e ative novamente.';
        break;
      case 'disabled':
        subtitle = 'Iniciar na bandeja após entrar no Windows.';
        break;
      case 'conflict':
        subtitle = 'Existe uma entrada de inicialização diferente. '
            'Verifique os aplicativos de inicialização do Windows.';
        break;
      default:
        subtitle = 'Disponível ao abrir MRDesk-Cliente.exe de um disco local.';
    }
    return Card(
      margin: const EdgeInsets.fromLTRB(15, 8, 15, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            title: const Text('Iniciar com o Windows'),
            subtitle: Text(subtitle),
            value: enabled,
            onChanged: canChange && !_busy ? _change : null,
          ),
          if (_failed)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text('Não foi possível alterar a inicialização.'),
            ),
        ],
      ),
    );
  }
}
