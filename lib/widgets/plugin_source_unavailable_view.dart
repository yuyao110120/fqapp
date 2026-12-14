import 'package:material_ui/material_ui.dart';

import '../pages/plugin_manager_page.dart';
import '../services/plugin_manager.dart';
import '../widgets/book_source_switcher.dart';
import '../widgets/home/home_shelf.dart';

/// Explicit guidance screen shown whenever strict source separation is active
/// and no healthy book source is available (e.g. the default official plugin is
/// disabled, uninstalled, or corrupted). Never silently falls back to direct
/// Fanqie content endpoints.
class PluginSourceUnavailableView extends StatefulWidget {
  const PluginSourceUnavailableView({
    super.key,
    this.featureLabel = '内容浏览',
    this.onRecovered,
    this.reserveBottomDockClearance = false,
  });

  final String featureLabel;
  final void Function(InstalledPlugin plugin)? onRecovered;

  /// Reserve clearance for the floating bottom navigation dock when hosted
  /// directly inside root shell tabs ([HomePage], [PluginDramaTabPage]).
  final bool reserveBottomDockClearance;

  @override
  State<PluginSourceUnavailableView> createState() =>
      _PluginSourceUnavailableViewState();
}

class _PluginSourceUnavailableViewState
    extends State<PluginSourceUnavailableView> {
  bool _restoring = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (!PluginManager.instance.isInitialized) {
      PluginManager.instance.init();
    }
  }

  Future<void> _recoverDefault() async {
    setState(() {
      _restoring = true;
      _error = null;
    });
    try {
      final recovered = await PluginManager.instance
          .recoverDefaultOfficialPlugin();
      if (recovered != null && mounted) {
        widget.onRecovered?.call(recovered);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _restoring = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: PluginManager.instance,
      builder: (context, _) {
        if (!PluginManager.instance.isInitialized &&
            PluginManager.instance.plugins.isEmpty) {
          return const Center(child: CircularProgressIndicator());
        }
        final cs = Theme.of(context).colorScheme;
        final status = PluginManager.instance.defaultOfficialPluginStatus;

        final (
          IconData icon,
          String title,
          String desc,
          String actionLabel,
        ) = switch (status) {
          DefaultPluginStatus.disabled => (
            Icons.pause_circle_outline,
            '默认官方书源插件已禁用',
            '应用本体已完全与内容接口分离，不会静默回落直连。「${widget.featureLabel}」当前不可用，请重新启用官方书源插件，或切换至 Legado / 第三方插件书源。',
            '一键启用官方书源插件',
          ),
          DefaultPluginStatus.corrupted => (
            Icons.broken_image_outlined,
            '默认官方书源插件已损坏',
            '检测到默认官方插件文件缺失或校验异常，已阻止直连回落。点击下方按钮即可从应用内置包重新恢复默认官方插件（书架、历史与进度不受影响）。',
            '修复并恢复默认官方插件',
          ),
          DefaultPluginStatus.missing => (
            Icons.extension_off_outlined,
            '默认官方书源插件未安装',
            '应用本体已不再直连番茄内容接口。「${widget.featureLabel}」需要已启用的书源插件或 Legado 书源，可一键恢复内置默认官方插件。',
            '一键恢复默认官方插件',
          ),
          DefaultPluginStatus.ready => (
            Icons.swap_horiz,
            '当前未选中可用书源',
            '请选择官方全媒体书源插件、其他第三方插件或 Legado 书源继续浏览「${widget.featureLabel}」。',
            '使用默认官方书源插件',
          ),
        };

        return LayoutBuilder(
          builder: (context, constraints) {
            final bottomInset = widget.reserveBottomDockClearance
                ? homeBottomClearance(context)
                : MediaQuery.paddingOf(context).bottom + 24;
            final usableHeight = (constraints.maxHeight - bottomInset).clamp(
              0.0,
              double.infinity,
            );
            final compact = usableHeight < 340;
            final primaryButton = FilledButton.icon(
              onPressed: _restoring ? null : _recoverDefault,
              icon: _restoring
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.restore),
              label: Text(actionLabel),
            );
            final switchButton = OutlinedButton.icon(
              onPressed: () => showBookSourceSwitcherSheet(context),
              icon: const Icon(Icons.swap_horiz, size: 18),
              label: const Text('切换其他书源'),
            );
            final manageButton = OutlinedButton.icon(
              onPressed: () {
                Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => const PluginManagerPage(),
                  ),
                );
              },
              icon: const Icon(Icons.tune, size: 18),
              label: const Text('插件管理'),
            );

            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                24,
                compact ? 10 : 24,
                24,
                bottomInset,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: double.infinity,
                  minHeight: usableHeight > 40
                      ? usableHeight - (compact ? 10 : 24)
                      : 0,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: compact ? 580 : 380),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, size: compact ? 36 : 54, color: cs.primary),
                        SizedBox(height: compact ? 8 : 14),
                        Text(
                          title,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                          textAlign: TextAlign.center,
                        ),
                        SizedBox(height: compact ? 6 : 8),
                        Text(
                          desc,
                          style:
                              (compact
                                      ? Theme.of(context).textTheme.bodySmall
                                      : Theme.of(context).textTheme.bodyMedium)
                                  ?.copyWith(
                                    color: cs.onSurfaceVariant,
                                    height: compact ? 1.35 : 1.45,
                                  ),
                          textAlign: TextAlign.center,
                        ),
                        if (_error != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            '恢复失败：$_error',
                            style: TextStyle(color: cs.error, fontSize: 12),
                            textAlign: TextAlign.center,
                          ),
                        ],
                        SizedBox(height: compact ? 12 : 20),
                        if (compact)
                          Wrap(
                            spacing: 10,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [
                              primaryButton,
                              switchButton,
                              manageButton,
                            ],
                          )
                        else ...[
                          primaryButton,
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 10,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [switchButton, manageButton],
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}
