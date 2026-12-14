import 'package:material_ui/material_ui.dart';

import '../pages/legado_book_pages.dart';
import '../pages/legado_source_manager_page.dart';
import '../pages/plugin_manager_page.dart';
import '../services/legado_source_store.dart';
import '../services/plugin_manager.dart';

/// Compact first-class book source switcher chip for the home top bar.
///
/// Under strict book-source separation, the default source is the built-in
/// official full-media WASM plugin (`org.fqapp.novel_official`), side-by-side
/// with third-party WASM plugins and Legado JSON book sources.
class BookSourceSwitcherChip extends StatelessWidget {
  const BookSourceSwitcherChip({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        PluginManager.instance,
        LegadoSourceStore.instance,
      ]),
      builder: (context, _) {
        final separated = PluginManager.instance.sourceSeparationEnabled;
        final activeLegado = LegadoSourceStore.instance.activeSource;
        final activePlugin = separated
            ? PluginManager.instance.effectiveActivePlugin
            : PluginManager.instance.activePlugin;
        final cs = Theme.of(context).colorScheme;

        final isLegado = activeLegado != null;
        final isPlugin = !isLegado && activePlugin != null;
        final isUnavailable = separated && !isLegado && !isPlugin;

        final label = isLegado
            ? activeLegado.bookSourceName
            : (isPlugin
                  ? activePlugin.name
                  : (isUnavailable ? '书源未就绪' : '默认书源'));

        final bgColor = isUnavailable
            ? cs.errorContainer
            : (isLegado
                  ? cs.secondaryContainer
                  : (isPlugin
                        ? cs.primaryContainer
                        : cs.surfaceContainerHighest.withValues(alpha: 0.72)));
        final fgColor = isUnavailable
            ? cs.onErrorContainer
            : (isLegado
                  ? cs.onSecondaryContainer
                  : (isPlugin ? cs.onPrimaryContainer : cs.onSurfaceVariant));

        return Material(
          color: bgColor,
          borderRadius: BorderRadius.circular(16),
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () => showBookSourceSwitcherSheet(context),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 230, minHeight: 36),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isUnavailable
                        ? Icons.warning_amber_rounded
                        : (isLegado
                              ? Icons.code
                              : (isPlugin
                                    ? (activePlugin.isOfficial
                                          ? Icons.verified_outlined
                                          : Icons.extension_outlined)
                                    : Icons.menu_book_outlined)),
                    size: 14,
                    color: fgColor,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: fgColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (isPlugin || isLegado) ...[
                    const SizedBox(width: 8),
                    Text(
                      '切换',
                      style: Theme.of(
                        context,
                      ).textTheme.labelMedium?.copyWith(color: fgColor),
                    ),
                  ],
                  Icon(Icons.keyboard_arrow_down, size: 15, color: fgColor),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Modal bottom sheet allowing first-class switching between WASM Plugin Book
/// Sources (defaulting to the official full-media plugin) and Legado JSON
/// Book Sources side-by-side.
Future<void> showBookSourceSwitcherSheet(BuildContext context) async {
  await Future.wait([
    PluginManager.instance.init(),
    LegadoSourceStore.instance.init(),
  ]);
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheetCtx) {
      return ListenableBuilder(
        listenable: Listenable.merge([
          PluginManager.instance,
          LegadoSourceStore.instance,
        ]),
        builder: (ctx, _) {
          final separated = PluginManager.instance.sourceSeparationEnabled;
          final activeLegado = LegadoSourceStore.instance.activeSource;
          final activePlugin = separated
              ? PluginManager.instance.effectiveActivePlugin
              : PluginManager.instance.activePlugin;
          final defaultStatus =
              PluginManager.instance.defaultOfficialPluginStatus;
          final enabledPlugins = PluginManager.instance.plugins
              .where(
                (p) =>
                    p.enabled &&
                    !p.isRevoked &&
                    !PluginManager.instance.isPluginCorrupted(p),
              )
              .toList(growable: false);
          final enabledLegado = LegadoSourceStore.instance.enabledSources;
          final cs = Theme.of(ctx).colorScheme;
          final heading = Theme.of(ctx).textTheme.labelLarge?.copyWith(
            color: cs.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          );
          final current = Text(
            '当前',
            style: Theme.of(
              ctx,
            ).textTheme.labelLarge?.copyWith(color: cs.primary),
          );

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.78,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '切换书源',
                        style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Wrap(
                        spacing: 4,
                        children: [
                          TextButton.icon(
                            onPressed: () {
                              Navigator.pop(sheetCtx);
                              Navigator.push(
                                context,
                                MaterialPageRoute<void>(
                                  builder: (_) =>
                                      const LegadoSourceManagerPage(),
                                ),
                              );
                            },
                            icon: const Icon(Icons.code, size: 17),
                            label: const Text('社区书源管理'),
                          ),
                          TextButton.icon(
                            onPressed: () {
                              Navigator.pop(sheetCtx);
                              Navigator.push(
                                context,
                                MaterialPageRoute<void>(
                                  builder: (_) => const PluginManagerPage(),
                                ),
                              );
                            },
                            icon: const Icon(Icons.tune, size: 17),
                            label: const Text('插件管理'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (!separated)
                        ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          tileColor:
                              activePlugin == null && activeLegado == null
                              ? cs.primaryContainer.withValues(alpha: 0.45)
                              : null,
                          leading: const Icon(Icons.menu_book_outlined),
                          title: const Text('内置默认（番茄）'),
                          subtitle: const Text('首页 / 搜索 / 分类 / 榜单 / 详情 / 评论'),
                          trailing: activePlugin == null && activeLegado == null
                              ? current
                              : null,
                          onTap: () async {
                            await PluginManager.instance.setActiveSource(null);
                            await LegadoSourceStore.instance.setActiveSource(
                              null,
                            );
                            if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                          },
                        )
                      else if (defaultStatus != DefaultPluginStatus.ready)
                        ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          tileColor: cs.errorContainer.withValues(alpha: 0.45),
                          leading: Icon(
                            Icons.warning_amber_rounded,
                            color: cs.error,
                          ),
                          title: Text(
                            defaultStatus == DefaultPluginStatus.disabled
                                ? '官方全媒体书源（已禁用）'
                                : (defaultStatus ==
                                          DefaultPluginStatus.corrupted
                                      ? '官方全媒体书源（已损坏）'
                                      : '官方全媒体书源（未安装）'),
                          ),
                          subtitle: const Text('点击一键启用或恢复默认官方插件'),
                          trailing: FilledButton.tonal(
                            onPressed: () async {
                              await LegadoSourceStore.instance.setActiveSource(
                                null,
                              );
                              await PluginManager.instance
                                  .recoverDefaultOfficialPlugin();
                              if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                            },
                            child: Text(
                              defaultStatus == DefaultPluginStatus.disabled
                                  ? '启用'
                                  : '恢复默认',
                            ),
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
                        child: Text('插件书源（WASM）', style: heading),
                      ),
                      if (enabledPlugins.isNotEmpty)
                        for (final plugin in enabledPlugins)
                          ListTile(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            tileColor:
                                activeLegado == null &&
                                    activePlugin?.id == plugin.id
                                ? cs.primaryContainer.withValues(alpha: 0.45)
                                : null,
                            leading: Icon(
                              plugin.isOfficial
                                  ? Icons.verified_outlined
                                  : Icons.extension_outlined,
                            ),
                            title: Text(plugin.name),
                            subtitle: Text(
                              '${plugin.id == PluginManager.defaultOfficialPluginId ? '默认官方' : (plugin.isOfficial ? '官方签名' : '第三方')} · v${plugin.version}\n'
                              '${plugin.capabilityLabels.isEmpty ? '未声明能力' : plugin.capabilityLabels.join('、')}',
                            ),
                            trailing:
                                activeLegado == null &&
                                    activePlugin?.id == plugin.id
                                ? current
                                : null,
                            onTap: () async {
                              await LegadoSourceStore.instance.setActiveSource(
                                null,
                              );
                              await PluginManager.instance.setActiveSource(
                                plugin.id,
                              );
                              if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                            },
                          )
                      else
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          child: Text(
                            '暂无已启用的 WASM 书源插件，可前往「插件管理」恢复默认官方插件或手动导入 ZIP。',
                            style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
                        child: Text('社区书源（Legado JSON）', style: heading),
                      ),
                      if (enabledLegado.isEmpty)
                        ListTile(
                          dense: true,
                          leading: const Icon(Icons.add_circle_outline),
                          title: const Text('导入社区书源'),
                          subtitle: const Text('支持文件 / 剪贴板 / URL / 二维码图片'),
                          onTap: () {
                            Navigator.pop(sheetCtx);
                            Navigator.push(
                              context,
                              MaterialPageRoute<void>(
                                builder: (_) => const LegadoSourceManagerPage(),
                              ),
                            );
                          },
                        )
                      else ...[
                        for (final src in enabledLegado)
                          ListTile(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            tileColor:
                                activeLegado?.bookSourceUrl == src.bookSourceUrl
                                ? cs.secondaryContainer.withValues(alpha: 0.5)
                                : null,
                            leading: const Icon(Icons.code),
                            title: Text(src.bookSourceName),
                            subtitle: Text(
                              [
                                'Legado',
                                if (src.supportsSearch) '搜索',
                                if (src.supportsExplore) '发现',
                                if (src.bookSourceGroup.isNotEmpty)
                                  src.bookSourceGroup,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing:
                                activeLegado?.bookSourceUrl == src.bookSourceUrl
                                ? current
                                : null,
                            onTap: () async {
                              await PluginManager.instance.setActiveSource(
                                null,
                              );
                              await LegadoSourceStore.instance.setActiveSource(
                                src.bookSourceUrl,
                              );
                              if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                            },
                          ),
                        Align(
                          alignment: Alignment.centerRight,
                          child: TextButton.icon(
                            onPressed: () {
                              Navigator.pop(sheetCtx);
                              Navigator.push(
                                context,
                                MaterialPageRoute<void>(
                                  builder: (_) => const LegadoSearchPage(),
                                ),
                              );
                            },
                            icon: const Icon(Icons.manage_search, size: 18),
                            label: const Text('Legado 全源聚合搜索'),
                          ),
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
