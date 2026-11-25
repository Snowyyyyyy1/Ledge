# Ledge

把窗口收到屏幕边缘之外,只留一条指示条;悬停展开、离开收起、点击或快捷键唤回。

仓库按平台分目录:两端是**同一套交互规范的两个独立实现**,不共享代码,只共享行为契约。

```text
macOS/     Swift / AppKit 实现。project.yml 是工程的 source of truth。
Windows/   C++ / Win32 + WinUI 3 实现。两进程:LedgeNative.exe 管窗口,
           LedgeSettings.exe 只做设置界面。见 Windows/README.md。
.github/   CI 与发布流水线。**只有这一个目录必须留在仓库根**(GitHub 的硬要求);
           两条 workflow 的 run: 步骤都以 macOS/ 为工作目录。
```

## macOS

在售版本。ad-hoc 构建 + 自签证书重签,经 Sparkle 自动更新分发到公开镜像仓;
没有公证,首次打开要走系统设置的「仍要打开」。

```sh
cd macOS
./build.sh        # xcodegen generate + xcodebuild Debug
./run.sh          # 构建并启动开发版(bundle id 与正式版分开)
./stop.sh
```

## Windows

**发布范围：Windows x64；交互验收仍独立跟踪。** 已实现的功能清单、构建与打包步骤见
`Windows/README.md`;当前诚实的验证状态:

- `v0.1.22` 使用 Windows Release workflow 发布 x64 完整包；ARM64 仍保留为本地/VM
  构建目标，不混入公开安装器;
- 可移植 Core 的单测在 macOS 与 Windows 上都过;
- W-01..W-10 手动交互矩阵仍需在真实 Windows
  设备/VM 上逐项记录，构建、单测和发布成功不等同于人工 GUI 验收;
- Windows 发布包包含原生主程序、WinUI 3 设置程序、运行时依赖、NSIS 安装器和
  WinSparkle 更新元数据。

## 构建产物不入库

`build*/`、`Windows/Artifacts/`、`bin/`、`obj/`、`*.exe`、生成的 `Info.plist` 与
`Ledge.xcodeproj/` 全部在 `.gitignore` 里。一个 Windows 完整包 86 MB,一天能出十个;
要留哪一份就手动留在 `Windows/Artifacts/`(该目录本身不入库)。

## 源码与设计文档

公开仓库里的源码是每次发版时从开发仓库导出的快照。行为规范(SPEC)、开发计划、
macOS↔Windows 差异台账和实测记录只在开发仓库里,代码注释中引用它们的
`SPEC §n`、`PLAN §n`、`parity.md` 在公开仓库里找不到对应文件。

## 许可证

[GNU AGPL-3.0](LICENSE)。
