import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/mr_desk_icon_button.dart';
import 'package:flutter_hbb/desktop/widgets/mr_desk_brand_icon.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

// This compile-time flag is for internal visual validation only. It does
// not grant or enforce incoming-only permissions; the native profile does.
const mrClientPreview = bool.fromEnvironment('MR_CLIENT_PREVIEW');
bool get useMrClientLayout =>
    isWindows && (bind.isIncomingOnly() ||
        (mrClientPreview && !bind.isOutgoingOnly()));

// Compact Windows client window; logical pixels follow display scaling.
const mrClientWindowSize = Size(290, 500);
const _background = Color(0xFF11161F);
const _card = Color(0xFF181E28);
const _border = Color(0xFF485366);
const _blue = Color(0xFF1688FF);
const _white = Color(0xFFF8FAFC);

void _quitClient() {
  // Match the existing incoming-only Quit action and portable-service cleanup.
  bind.mainOnMainWindowClose();
  SystemNavigator.pop();
  exit(0);
}

class MrClientHeader extends StatelessWidget {
  const MrClientHeader({Key? key, required this.onSettings}) : super(key: key);
  final VoidCallback? onSettings;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 38,
      decoration: const BoxDecoration(
        color: _background,
        border: Border(bottom: BorderSide(color: _border)),
      ),
      child: Row(
        children: [
          MrDeskIconButton(
            tooltip: 'Configurações',
            padding: EdgeInsets.zero,
            icon: const Icon(Icons.menu_rounded, color: _white, size: 24),
            onPressed: onSettings,
          ),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) => windowManager.startDragging(),
              child: const SizedBox.expand(),
            ),
          ),
          MrDeskIconButton(
            tooltip: 'Minimizar',
            padding: EdgeInsets.zero,
            onPressed: () => windowManager.minimize(),
            icon: const Icon(Icons.remove, color: _white, size: 20),
          ),
          MrDeskIconButton(
            tooltip: 'Fechar',
            padding: EdgeInsets.zero,
            onPressed: _quitClient,
            icon: const Icon(Icons.close, color: _white, size: 22),
          ),
        ],
      ),
    );
  }
}

class MrClientPanel extends StatelessWidget {
  const MrClientPanel({
    Key? key,
    required this.stopped,
    required this.systemError,
    required this.securityWarning,
    required this.status,
  }) : super(key: key);

  final RxBool stopped;
  final String systemError;
  final Widget securityWarning;
  final Widget status;

  @override
  Widget build(BuildContext context) {
    final model = gFFI.serverModel;
    return Theme(
      data: ThemeData(brightness: Brightness.dark, fontFamily: 'Inter').copyWith(
        colorScheme: const ColorScheme.dark(primary: _blue, surface: _card),
        scaffoldBackgroundColor: _background,
      ),
      child: Material(
        color: _background,
        child: Column(
          children: [
            Expanded(
              child: LayoutBuilder(builder: (context, constraints) {
                final h = constraints.maxHeight;
                return SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 17),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(height: h * .035),
                      const _Brand(),
                      SizedBox(height: h * .075),
                      securityWarning,
                      if (systemError.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Text(systemError,
                              style: const TextStyle(color: Color(0xFFF87171))),
                        ),
                      AnimatedBuilder(
                        animation: model,
                        builder: (context, _) => Obx(() {
                          final id = model.serverId.text;
                          final idReady = id.isNotEmpty &&
                              id != translate('Generating ...');
                          final showPassword = !stopped.value &&
                              model.approveMode != 'click' &&
                              model.verificationMethod != kUsePermanentPassword;
                          final password = model.serverPasswd.text;
                          return Column(
                            children: [
                              _CredentialCard(
                                label: 'Seu ID',
                                value: idReady ? id : 'Gerando...',
                                action: 'Copiar',
                                icon: Icons.copy_outlined,
                                onTap: idReady ? () async {
                                  await Clipboard.setData(
                                      ClipboardData(text: model.serverId.text));
                                  showToast(translate('Copied'));
                                } : null,
                              ),
                              const SizedBox(height: 13),
                              _CredentialCard(
                                label: 'Senha de uso único',
                                value: showPassword
                                    ? (password == translate('Generating ...')
                                        ? 'Gerando...' : password)
                                    : '—',
                                action: 'Gerar nova',
                                icon: Icons.refresh_rounded,
                                onTap: showPassword
                                    ? () { bind.mainUpdateTemporaryPassword(); }
                                    : null,
                              ),
                            ],
                          );
                        }),
                      ),
                      SizedBox(height: h * .09),
                      Center(
                        child: SizedBox(
                          width: 160,
                          height: 42,
                          child: OutlinedButton(
                            onPressed: _quitClient,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: _white,
                              side: const BorderSide(
                                  color: Color(0xFFBCCBF9), width: 1.4),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10)),
                            ),
                            child: const Text('Sair',
                                style: TextStyle(
                                    fontSize: 17, fontWeight: FontWeight.w700)),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                  ),
                );
              }),
            ),
            Container(
              constraints: const BoxConstraints(minHeight: 45),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: _border)),
              ),
              child: Row(
                children: [
                  Expanded(child: status),
                  const SizedBox(width: 8),
                  const Text('v0.2.0-dev',
                      style: TextStyle(color: _white, fontSize: 12)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Brand extends StatelessWidget {
  const _Brand();
  @override
  Widget build(BuildContext context) {
    return Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const MrDeskBrandIcon(size: 76),
            const SizedBox(width: 12),
            Container(width: 1.4, height: 47, color: _blue),
            const SizedBox(width: 12),
            const Text('MRDesk',
                style: TextStyle(color: _white, fontSize: 24,
                    fontWeight: FontWeight.w700, letterSpacing: -.4)),
          ],
        ),
      ),
    );
  }
}

class _CredentialCard extends StatelessWidget {
  const _CredentialCard({
    required this.label,
    required this.value,
    required this.action,
    required this.icon,
    required this.onTap,
  });
  final String label, value, action;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 91,
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _border, width: 1.2),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      child: Row(
        children: [
          Container(
            width: 4, height: 57,
            decoration: BoxDecoration(
                color: _blue, borderRadius: BorderRadius.circular(3)),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(label, style: const TextStyle(
                      color: _white, fontSize: 15, fontWeight: FontWeight.w600)),
                ),
                const SizedBox(height: 6),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(value,
                          maxLines: 1,
                          softWrap: false,
                          style: const TextStyle(
                              color: _white, fontSize: 32,
                              fontWeight: FontWeight.w700)),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Container(width: 1, height: 48, color: _border),
          SizedBox(
            width: 72,
            child: Tooltip(
              message: action,
              child: InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: onTap,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, size: 26,
                        color: onTap == null ? _border : _blue),
                    const SizedBox(height: 5),
                    Text(action, style: TextStyle(fontSize: 12,
                        color: onTap == null ? _border : _white)),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
