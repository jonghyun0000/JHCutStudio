# 在 Mac 上开始使用 JH CUT Studio

**[下载 Mac 入门 ZIP](https://github.com/jonghyun0000/JHCutStudio/releases/download/mac-starter-0.8.0-build14/JHCutStudio-Mac-Starter.zip)** · [发行说明与 SHA-256](https://github.com/jonghyun0000/JHCutStudio/releases/tag/mac-starter-0.8.0-build14) · [English](../README.md) · [한국어](../README.ko.md)

此软件包包含编辑器源代码、素材和一个六秒的示例项目。已在 Apple 芯片 Mac 上验证。首次运行需要带 macOS 26 或更高版本 SDK 的 Apple 命令行工具或 Xcode。经 Apple 公证的安装包仍在准备中。

1. 将 ZIP 下载到“下载”文件夹，双击解压。首次安装开发工具时，在“终端”运行 `xcode-select --install`，等待安装完成。如果已安装的 SDK 版本太低，请更新命令行工具或 Xcode。
2. 在终端粘贴以下命令并按回车，等待编译完成。

```bash
bash "$HOME/Downloads/JHCutStudio-Mac-Starter/Start.sh"
```

3. 编辑器会打开 **Six Words** 示例。按空格键预览，按 **⌘E** 导出 MP4 并选一个新文件名。可以在 **App Language / 앱 언어** 菜单选择 **简体中文**。部分高级工具仍显示英文或韩文。此示例不需要语音模型。

下次直接从解压文件夹打开 `Build/JH CUT Studio.app`。可编辑的示例副本在 `My Projects` 下。如果解压到了其他位置，在终端输入 `bash `，将 `Start.sh` 拖入终端窗口，然后按回车。
