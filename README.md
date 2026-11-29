# 📚 zlibx-MD3（中文说明）

> 应用名仍为 **zlibx**；本仓库是 zlibx 的独立 Material 3 / 液态玻璃版本。

**Android 专用（arm64）、Material 3 + 液态玻璃界面、无 AI、无微信读书的电子书阅读器。**

**第三方客户端 • 仅前端 • 所有书籍数据来自外部站点**

[下载](https://github.com/Isilsolme/zlibx-MD3/releases) • [反馈问题](../../issues) • **简体中文** | [English](README_EN.md) | [日本語](README_JA.md) | [한국어](README_KO.md)

> ⚠️ 本项目是独立的开源第三方客户端，与任何官方服务无关。本仓库只提供前端，所有书籍数据来自外部站点；请自行判断并承担使用风险。

## 🔗 三个项目的关系

```
shiyi-0x7f/olib-mobile     原始项目：含 AI 功能、微信读书、私有 API 插件
        │  minglaiyo 砍功能、重写 API 插件后 fork
        ▼
minglaiyo/zlibx            上游 slim fork：去 AI / 去 WeRead，重写
        │                  vendor/olib_api_plugin，加入 Anna's Archive / LibGen 源
        │  Isilsolme 在其基础上重做 UI 并独立发版
        ▼
Isilsolme/zlibx-MD3        本仓库 UI fork：Material 3 + 液态玻璃、平板自适应、
                           独立发版流水线与更新检查
```

- **olib-mobile（上上游）**：最初的项目，UI 与应用逻辑来源；含 AI 与微信读书。
- **zlibx（上游 minglaiyo/zlibx）**：olib 的瘦身 fork——去掉 AI/WeRead，按调用面重写 `vendor/olib_api_plugin`，加入 Anna's Archive / LibGen 搜索与下载解析。
- **zlibx-MD3（本仓库）**：上游基础上的 UI fork。应用名仍为 zlibx，包名 `com.open_library.app`，独立签名、独立版本号、独立发版。两个仓库是各自维护的独立分支。

### 与上游的同步方式

- 上游曾合并本 UI 分支后又整段回退（`rollback-*` / `upstream/revert-*`）：**不合并、不挑回退提交**，也不直接 `git merge upstream/main`。
- 只按需移植：逐提交比对语义、手工重放小修与功能；UI 冲突一律以本仓库为准。
- 策略见 [`docs/upstream-porting.md`](docs/upstream-porting.md)，上游变化分析见 `docs/` 与各版本 Release 说明。

## ✨ 本仓库相对于上游的差异

- **液态玻璃导航栏**：可拖动玻璃透镜，跟手/回弹/触觉，可选折射与标签模式；平板（≥600dp）改为左侧不透明 `AppNavRail`。
- **Material 3 UI**：填充式卡片与胶囊、主题/语言右侧弹层、独立「导航」设置分区。
- **自适应网格与平板布局**：600 / 1240 断点，手机 3 列、平板 4–8 列，可强制 2/3 列。
- **自有发版与更新检查**：更新指向本仓库 Release；tag 推送触发 CI 完成 analyze+test → 签名构建 → 校验证书 → 创建 Release。

## 🧭 功能

| 功能 | 说明 |
|---|---|
| 📚 多源搜索 | Z-Library、Anna's Archive、LibGen；标题/作者/ISBN、语言/格式/排序筛选；作者/出版社字段限定搜索 |
| 🏠 首页信息流 | 推荐 + 热门/最新/出版年分页；自适应网格；下拉刷新；冷启动缓存直出 |
| 🌊 液态玻璃导航 | 透镜拖动、回弹、触觉、可选折射、标签模式；平板改左侧导航 |
| 🕘 浏览历史 | 打开过详情的书，按时间倒序、去重、上限 200 条、可清空 |
| 📥 下载 | 进度/完成分栏、断点续传、`.part` 元数据、来源感知解析、失败退避重试、删除清理残留、下载历史自愈与真实路径 |
| 🔐 多账号 | 凭据存 Android Keystore 加密存储，账号级缓存隔离；登出只移除当前账号；支持粘贴 Cookie 登录 |
| 🌐 多线路 | 内置 + 社区镜像、测速、首次发送凭据前的信任确认、自定义线路 |
| 🌍 5 种语言 | English、简体中文、繁體中文、日本語、한국어 |
| 🚫 无 AI / 无广告 / 无 WeRead | 无订阅、无隐藏收费、无 AI 与微信读书集成 |

## 🛠 1.7.x 已跟进的上游能力

- 挑战墙：DiamWall 的 SHA-1 工作量证明在 Dart isolate 内直接求解（不再为每次撞墙起 WebView），失败仍回退原求解器。
- 下载：取链接流式探测；断点续传按服务端证明的偏移；416 视为已完成；30s 停滞守卫 + 2/4/8s 退避重试；魔数与 HTML/格式校验；下载历史按书本条存储。
- 会话：只有服务端明确拒绝才清凭据；登出只清当前账号；solve 后清理 WebView 中的会话 Cookie。
- 其他：作者/出版社字段搜索、翻页去重、书单失效单调戳、书单第 2 页起「加载更多」、错误文案友好化、窄屏卡片两行标题。

## 🏗 架构要点

- **状态**：手写 Riverpod（`Notifier` / `FutureProvider`），大屏只订阅自己绘制的字段。
- **存储**：Hive 存设置/缓存，`flutter_secure_storage` 存凭据；下载历史按书本条存储。
- **网络**：统一 `createDio` 工厂；单流可续传下载；镜像信任检查；DiamWall Dio 拦截器。
- **渲染**：`ProgressiveBlur` 片元着色器做头部渐变模糊；自绘液态玻璃导航与 Material 3 主题。

## 🚀 构建与发版

```bash
flutter pub get
flutter run
flutter build apk --release --target-platform android-arm64   # 仅 arm64-v8a
flutter analyze && flutter test
```

- 要求 Flutter 3.44+ / Dart 3.10+、JDK 21、`compileSdk 37`、`minSdk 29`；国内网络加 `--android-project-arg=useCnMirror=true`。
- 发版：改 `pubspec.yaml` 版本（build 递增）→ push `main` → `git tag vX.Y.Z && git push origin vX.Y.Z` → CI 自动构建并创建 Release；详情见 [`docs/releasing.md`](docs/releasing.md)。

## ⚠️ 已知限制

- 液态玻璃仅 Android 13+ 且非低内存/省电设备；门控只在启动时判定。
- 个人主页目前只显示前 10 个书单（书单分页尚未移植）。
- 详情页网格与 Hero 使用 API 原始封面 URL；列表/趋势图按展示宽度取图。
- 不跟随上游的 Rust 解析器、LAN Web 服务等方向，两仓库独立演进。

## 📄 许可证

AGPL-3.0；仓库保留原始 MIT 文本（见 `LICENSE`）。上游来源：olib-mobile by shiyi-0x7f，zlibx by minglaiyo。
