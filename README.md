# LogHUD · 用 GitHub Actions 编译

目标：编译出 `LogHUD.dylib`，注入到 55bot 原生包里，在 App 屏幕上悬浮显示 `Documents/55bot/bot.log` 的最后 12 行。

## 原理

- 只读 `Documents/55bot/bot.log`，每秒刷新一次
- 用 `UILabel` 显示在 key window 顶部
- **不做任何代码 hook**（hook 要改可执行页，会被代码签名杀掉，和 Frida 一样）
- 不需要 JIT，不需要越狱

## 步骤

1. 在 GitHub 新建一个 **public** 仓库（空仓库即可）
2. 把本目录下所有文件传上去，保持相对路径：
   ```
   LogHUD.m
   Makefile
   .github/workflows/build.yml
   ```
3. 仓库页面 → **Actions** → 左侧 `build-loghud` → **Run workflow**
4. 等 2~4 分钟，进入这次运行 → 底部 **Artifacts** → 下载 `LogHUD.zip`
5. 解压得到 `LogHUD.dylib`，发给我

## 然后我做什么

1. 把 `LogHUD.dylib` 放进 `Payload/OctopusIM.app/Frameworks/`
2. 给主程序 `OctopusIM` 加一条 `LC_LOAD_DYLIB`（排在 `Bot.dylib` 前面）
3. 重打包成 IPA
4. 你用全能签签名安装（签名工具必须把 `LogHUD.dylib` 一起签）

## 装完效果

- App 打开后约 2 秒，屏幕顶部出现半透明黑色框
- 每秒刷新，显示 `bot.log` 最后 12 行
- 找不到文件会显示 `[LogHUD] 找不到 bot.log` 和完整路径

## 失败怎么办

Actions 报错的话，把 **Build** 那一步的日志贴给我，我改。

常见问题：

- `THEOS` 没设上 → 我把 `export` 改成写进 `$GITHUB_ENV`（已经是）
- Xcode SDK 版本不对 → 把 `TARGET` 里的 `latest` 改成具体版本，例如 `16.1`
- 产物路径不对 → `Show output` 那步会打印所有 dylib 路径，按实际改 `path`
