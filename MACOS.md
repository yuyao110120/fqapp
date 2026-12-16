# macOS 构建与使用

支持 macOS 12 及以上，Intel x64 和 Apple Silicon arm64。

## GitHub Actions

`master` 包含 macOS 工程和构建工作流。
选择 `macOS x64 and arm64` 工作流，点 Run workflow，`build_ref` 默认填 `master`；
工作流会从该分支取完整工程：先在 Apple Silicon runner 上构建单份通用包并验证 arm64，
产物为 `fqapp-macos-universal.zip`（附 SHA-256 校验文件），随后在 Intel runner 上下载该通用包复核完整性并完成 x86_64 原生核心与首帧启动烟测。

每次构建都会按架构嵌入 `prebuilt/core/` 中对应架构的核心成品；检查所有 Mach-O 文件
的架构、动态库路径、图标及媒体解密入口，验证代码签名，并启动打包后的应用检查首帧。不会引用构建机器的
Homebrew 动态库。macOS 播放库由固定版本的 media_kit macOS 插件提供。

## 本机编译

需要完整 Xcode 26.2（或更新版本）、Xcode Command Line Tools、Flutter 3.50.0、
CocoaPods。`connectivity_plus 7.3.1` 引用了 macOS 26 SDK 的 API，
即使运行时有 `#available` 检查，旧 SDK 仍无法编译。CI 的两个架构都明确选择
`/Applications/Xcode_26.2.app`；本机也应通过 `DEVELOPER_DIR` 或 `xcode-select`
选择含 macOS 26 SDK 的 Xcode。最低运行系统仍是 macOS 12。先运行 `sudo xcodebuild -license accept`（若 Xcode 提示），
并确认 `xcode-select -p` 指向完整 Xcode。

```bash
bash scripts/build_macos.sh x64
# 或
bash scripts/build_macos.sh arm64
# 同时支持两种架构的单一应用
bash scripts/build_macos.sh universal
```

产物在 `dist/`。脚本先编译通用应用，再为单架构产物裁剪所有原生二进制，
保留应用所需的框架与 Rust 核心。重复打包前需移走或删除同名的 `dist/*.app`。
直接 `flutter run -d macos` 也会通过 Xcode 构建阶段按架构嵌入对应架构的预编译核心，不需要 Rust 工具链或私仓权限。

当前产物使用本机 ad-hoc 签名，未使用 Developer ID，也未做 Apple 公证。
下载后 macOS 可能要求在系统设置中明确允许打开；正式公开分发应另行配置
Developer ID 签名和 notarization，不要关闭系统安全检查。

## 桌面能力

支持桌面窗口、阅读器、media_kit 播放、文件导入导出、备份和 TTS。
番茄登录使用系统 WebKit 窗口，仅读取官方域名登录 Cookie；TXT 导入支持
UTF-8、带 BOM 的 UTF-16 和 GB18030。
Windows SMTC 不在 macOS 初始化；macOS 锁屏媒体按键集成本次未实现。
发布包保留 App Sandbox、网络与用户选择文件权限。CI 的 ad-hoc 包不声明 `keychain-access-groups`：跨应用共享钥匙串需要签名团队及相应的授权描述文件。

Linux 环境只能验证 Dart 逻辑和构建配置；实际 Xcode 编译、双架构运行、
Keychain 持久化、文件授权及媒体播放仍需 macOS CI/真机验证。

## 本分支（fork/macos）的差异

上游的 macOS 支持让应用能编译、能播放，但根壳仍是移动版式：底部 dock、
`bottomInset: 72`、页面里「桌面版式 = Windows」的判断。本分支只改这一层，
让 macOS 成为一等桌面端：

- 新增 `isDesktopShell`（`isWindowsDesktop || isMacOSDesktop`），页面与壳层里
  以「是否桌面」区分版式的地方改用它：NavigationRail 侧栏、桌面设置页、
  宽屏详情/阅读器/榜单/短剧布局、`defaultBottomInset: 0`。
- 平台能力判定保持上游语义：老板键只有 Win32 `RegisterHotKey` 与 Linux X11
  `XGrabKey` 实现，macOS 不初始化；系统 TTS、SMTC 等继续按平台分支。
- ad-hoc 签名拿不到 `keychain-access-groups`，`flutter_secure_storage` 在
  macOS 会以 -34018 失败；`MacOSKeyStore` 先试 Keychain、失败回落到容器的
  0600 文件，避免设备密钥每次启动都重新生成。
- `test/macos_desktop_shell_test.dart` 固定这些约定：macOS 进入桌面外壳、
  Android/iOS 不进入。

- 悬浮导航（tab=1 时侧栏缩成 68×360 圆角卡片）只属于 Windows 红果 orbit；
  macOS 的侧栏在所有 tab 都是一样的通高 NavigationRail。
- 开源 WASM 插件宿主 `fq_plugin_host`（`native/plugin_host`，wasmi）由
  `scripts/build_macos.sh` 用 `node scripts/build_plugin_host.cjs --macos`
  编译为 universal dylib，放进 `Contents/Frameworks/libfq_plugin_host.dylib`，
  在架构校验、ad-hoc 签名、打包之前完成；Dart 侧按应用包内绝对路径加载。
  上游 CI 原先在 zip 打完之后才 stage 它，产物里没有这个 dylib，短剧频道和
  「一键恢复默认官方插件」会报「WASM 插件宿主库（fq_plugin_host）未加载」。
- macOS 的亮屏投票走上游 runner 的 `fqapp/macos` / `setKeepAwake`（IOKit
  电源断言），不再落到 Windows 的 `kernel32.dll` 分支。
- 插件书源的首页/短剧等频道补回分页：`PluginManager.homePage` 返回
  `nextOffset/nextCursor`，`PluginSourceHomeBody` 首屏不足一页时自动续页
  （官方短剧插件每次只回 6 条且 hasMore 在 limit=20 时误报 false，实际两页
  共 12 条），触底/点「加载更多」继续取直到空页；补了桌面可点的刷新按钮，
  并放开鼠标拖动以触发 RefreshIndicator。

构建仍走上游脚本：`bash scripts/build_macos.sh universal`（Xcode 26+、SDK 26，
预编译核心在 `prebuilt/core/`；需要 Node、Cargo 与两个 apple-darwin rust target，
脚本会按需 `rustup target add`）。