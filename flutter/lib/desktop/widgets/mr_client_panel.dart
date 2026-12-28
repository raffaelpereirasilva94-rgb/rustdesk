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
const mrClientWindowSize = Size(320, 440);
const mrClientPanelBackground = Color(0xFF081426);
const _header = Color(0xFF0B1528);
const _card = Color(0xFF142238);
const _border = Color(0xFF24354D);
const _frame = Color(0xFF526D97);
const _blue = Color(0xFF0755F5);
const _accent = Color(0xFF4BAEFF);
const _white = Color(0xFFF2F5FA);
const _secondary = Color(0xFFAAB8CF);
const _corner = Radius.circular(12);
const _wordmark = TextStyle(
  fontFamily: 'Inter',
  fontSize: 29,
  height: 1,
  fontWeight: FontWeight.w600,
  color: _white,
);

void quitMrClient() {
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
      height: 40,
      decoration: const BoxDecoration(
        color: _header,
        borderRadius: BorderRadius.vertical(top: _corner),
        border: Border.fromBorderSide(BorderSide(color: _frame)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 7),
      child: Row(
        children: [
          MrDeskIconButton(
            tooltip: 'Configurações',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 36, height: 36),
            color: _white,
            disabledColor: _secondary,
            icon: const Icon(Icons.menu_rounded, size: 22),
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
            constraints: const BoxConstraints.tightFor(width: 36, height: 36),
            color: _white,
            onPressed: () => windowManager.minimize(),
            icon: const Icon(Icons.remove, size: 20),
          ),
          MrDeskIconButton(
            tooltip: 'Fechar e manter o MRDesk ativo na bandeja',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 36, height: 36),
            color: _white,
            onPressed: () => windowManager.close(),
            icon: const Icon(Icons.close, size: 21),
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
        colorScheme: const ColorScheme.dark(primary: _accent, surface: _card),
        scaffoldBackgroundColor: mrClientPanelBackground,
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.vertical(bottom: _corner),
        child: Material(
          color: mrClientPanelBackground,
          child: Container(
            foregroundDecoration: const BoxDecoration(
              borderRadius: BorderRadius.vertical(bottom: _corner),
              border: Border.fromBorderSide(BorderSide(color: _frame)),
            ),
            child: Column(
              children: [
                Expanded(
                  child: LayoutBuilder(builder: (context, constraints) {
                    // The normal panel fits without scrolling. Keep the
                    // existing security/error content reachable if it expands.
                    return ScrollConfiguration(
                      behavior: ScrollConfiguration.of(context)
                          .copyWith(scrollbars: false),
                      child: SingleChildScrollView(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                              minHeight: constraints.maxHeight),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const _Brand(),
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 17),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    securityWarning,
                                    if (systemError.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(bottom: 10),
                                        child: Text(systemError,
                                            style: const TextStyle(
                                                color: Color(0xFFF87171))),
                                      ),
                                    AnimatedBuilder(
                                      animation: model,
                                      builder: (context, _) => Obx(() {
                                        final id = model.serverId.text;
                                        final idReady = id.isNotEmpty &&
                                            id != translate('Generating ...');
                                        final showPassword = !stopped.value &&
                                            model.approveMode != 'click' &&
                                            model.verificationMethod !=
                                                kUsePermanentPassword;
                                        final password = model.serverPasswd.text;
                                        return Column(
                                          children: [
                                            _CredentialCard(
                                              label: 'Seu ID',
                                              value: idReady ? id : 'Gerando...',
                                              action: 'Copiar ID',
                                              actionIcon: Icons.copy_outlined,
                                              onTap: idReady ? () async {
                                                await Clipboard.setData(ClipboardData(
                                                    text: model.serverId.text));
                                                showToast(translate('Copied'));
                                              } : null,
                                            ),
                                            const SizedBox(height: 10),
                                            _CredentialCard(
                                              label: 'Senha de uso único',
                                              value: showPassword && password.isNotEmpty
                                                  ? (password == translate('Generating ...')
                                                      ? 'Gerando...' : password)
                                                  : '—',
                                              action: 'Gerar nova senha',
                                              actionIcon: Icons.refresh_rounded,
                                              onTap: showPassword
                                                  ? () { bind.mainUpdateTemporaryPassword(); }
                                                  : null,
                                            ),
                                          ],
                                        );
                                      }),
                                    ),
                                    const SizedBox(height: 19),
                                    const Center(child: _ExitButton()),
                                    const SizedBox(height: 9),
                                    const Text(
                                      'Desenvolvido por M R AUTOMACAO DE PIABETA LTDA',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: _secondary,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w400,
                                        height: 1.25,
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }),
                ),
                Container(
                  constraints: const BoxConstraints(minHeight: 35),
                  padding: const EdgeInsets.symmetric(horizontal: 17, vertical: 7),
                  decoration: const BoxDecoration(
                    color: _header,
                    border: Border(top: BorderSide(color: _border)),
                  ),
                  child: status,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Brand extends StatelessWidget {
  const _Brand();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 118,
      width: double.infinity,
      child: Stack(
        alignment: Alignment.topCenter,
        children: [
          const Positioned.fill(child: CustomPaint(painter: _BlueWavePainter())),
          const Positioned(
            left: 17,
            right: 17,
            top: 14,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('MR', style: _wordmark),
                  SizedBox(width: 8),
                  ExcludeSemantics(child: MrDeskBrandIcon(size: 54)),
                  SizedBox(width: 8),
                  Text('Desk', style: _wordmark),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BlueWavePainter extends CustomPainter {
  const _BlueWavePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final wave = Path()
      ..moveTo(0, h * .76)
      ..cubicTo(w * .20, h * .46, w * .31, h * .91, w * .52, h * .90)
      ..cubicTo(w * .70, h * .90, w * .83, h * .59, w, h * .59);
    final shader = const LinearGradient(
      colors: [
        Color(0x001755EF),
        Color(0xFF0755F5),
        Color(0xFF56D9FF),
        Color(0xFF0755F5),
        Color(0x001755EF),
      ],
    ).createShader(Rect.fromLTWH(0, 0, w, h));
    canvas.drawPath(wave, Paint()
      ..shader = shader
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7));
    canvas.drawPath(wave, Paint()
      ..shader = shader
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2);
  }

  @override
  bool shouldRepaint(covariant _BlueWavePainter oldDelegate) => false;
}

class _CredentialCard extends StatelessWidget {
  const _CredentialCard({
    required this.label,
    required this.value,
    required this.action,
    required this.actionIcon,
    required this.onTap,
  });
  final String label, value, action;
  final IconData actionIcon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 65,
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _border),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  flex: 2,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(label, style: const TextStyle(
                        color: _secondary, fontSize: 12,
                        fontWeight: FontWeight.w400)),
                  ),
                ),
                const SizedBox(height: 2),
                Expanded(
                  flex: 3,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(value,
                        maxLines: 1,
                        softWrap: false,
                        style: const TextStyle(
                            color: _white, fontSize: 20,
                            fontWeight: FontWeight.w500)),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 9),
          DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xFF1B2B43),
              borderRadius: BorderRadius.circular(9),
            ),
            child: MrDeskIconButton(
              tooltip: action,
              constraints: const BoxConstraints.tightFor(width: 36, height: 36),
              padding: EdgeInsets.zero,
              color: _accent,
              disabledColor: _secondary,
              hoverColor: const Color(0xFF293F60),
              icon: Icon(actionIcon, size: 23),
              onPressed: onTap,
            ),
          ),
        ],
      ),
    );
  }
}

class _ExitButton extends StatelessWidget {
  const _ExitButton();

  @override
  Widget build(BuildContext context) {
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
    return SizedBox(
      width: 190,
      height: 40,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF147BF9), _blue],
          ),
          border: Border.all(color: const Color(0xFF3898F6)),
          borderRadius: BorderRadius.circular(12),
        ),
        child: TextButton(
          onPressed: quitMrClient,
          style: TextButton.styleFrom(
            foregroundColor: _white,
            padding: EdgeInsets.zero,
            shape: shape,
          ).copyWith(
            overlayColor: MaterialStateProperty.resolveWith((states) {
              if (states.contains(MaterialState.pressed)) {
                return const Color(0x33000000);
              }
              if (states.contains(MaterialState.focused)) {
                return const Color(0x40FFFFFF);
              }
              if (states.contains(MaterialState.hovered)) {
                return const Color(0x20FFFFFF);
              }
              return Colors.transparent;
            }),
          ),
          child: const Text('Sair',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        ),
      ),
    );
  }
}
