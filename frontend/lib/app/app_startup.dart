import 'package:flutter/material.dart';
import 'package:synctv_app/core/localization/app_locale_controller.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/core/theme/app_theme_mode_controller.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/theme/app_theme.dart';
import 'package:synctv_app/theme/violet_mark.dart';

class AppStartup extends StatefulWidget {
  const AppStartup({
    super.key,
    required this.initialize,
    required this.child,
    this.onReady,
  });

  final Future<void> Function() initialize;
  final Widget child;
  final VoidCallback? onReady;

  @override
  State<AppStartup> createState() => _AppStartupState();
}

class _AppStartupState extends State<AppStartup> {
  bool _loading = false;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    if (!mounted || _loading || _ready) return;
    setState(() => _loading = true);
    try {
      await widget.initialize();
      if (!mounted) return;
      setState(() => _ready = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onReady?.call();
      });
    } catch (error, stackTrace) {
      debugPrint('Application initialization failed: $error\n$stackTrace');
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) return widget.child;
    return ListenableBuilder(
      listenable: Listenable.merge([
        appLocaleController,
        appThemeModeController,
      ]),
      builder: (_, _) => MaterialApp(
        onGenerateTitle: (context) => context.l10n.appTitle,
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        themeMode: appThemeModeController.themeMode,
        themeAnimationDuration: Duration.zero,
        locale: appLocaleController.locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        builder: (context, _) => _buildStatus(context),
      ),
    );
  }

  Widget _buildStatus(BuildContext context) => AppScaffold(
    body: SafeArea(
      child: Center(
        child: AppSingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const _StartupWordmark(),
                const SizedBox(height: 24),
                if (_loading)
                  const SizedBox(
                    width: 160,
                    child: AppLinearProgress(minHeight: 3),
                  )
                else ...[
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      context.l10n.startupFailed,
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(height: 16),
                  AppActionButton(
                    label: context.l10n.retry,
                    icon: Icons.refresh_rounded,
                    onPressed: _initialize,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Keep the HTML loader's proportions while preferences and services load.
class _StartupWordmark extends StatelessWidget {
  const _StartupWordmark();

  @override
  Widget build(BuildContext context) {
    final size = (MediaQuery.sizeOf(context).width * 0.08).clamp(32.0, 48.0);
    return Semantics(
      label: context.l10n.appTitle,
      header: true,
      excludeSemantics: true,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            VioletMark(width: size * 0.84),
            SizedBox(width: size * 0.02),
            Text(
              'IOLET',
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                fontSize: size,
                height: 1,
                letterSpacing: -size * 0.03,
                fontWeight: FontWeight.w900,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
