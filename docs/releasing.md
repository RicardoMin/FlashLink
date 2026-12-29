# 发布 FlashLink 稳定版

Windows 和 Android 都从 GitHub 最新稳定 Release 的 `flashlink-update.json` 读取更新。清单分别记录两端的版本、构建号、给用户看的更新说明，以及对应安装包的下载地址、字节数和 SHA-256。安装包链接固定到各自的版本标签，因此只发布一端时，另一端仍能从原来的 Release 下载。[GitHub Releases 附件地址](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases)

## v1.4.0 发布速查

标题用 `FlashLink v1.4.0`。合并发布 PR 后，在 GitHub 选择对应的合并提交作为 `v1.4.0` 标签目标。将 [GitHub 更新说明](../release/notes/v1.4.0/github.md) 的 Markdown 源文粘贴到发布正文中。

| 文件 | 在哪里取 |
| --- | --- |
| `FlashLink-Windows-x64.exe`、`FlashLink-Windows-x64.zip`、`FlashLink-Android-arm64.apk` | 本次 PR 的 [install/](../install/) 中的正式包。下方准备工具会校验并复制这三个文件。 |
| `flashlink-update.json` | 用下方准备工具生成，位于本地 `dist/releases/v1.4.0/`，与上述安装包一一对应。 |
| `FlashLink-Server-linux-x64.tar.gz` | 打开该 PR 的 [Self-hosted server](https://github.com/RicardoMin/FlashLink/actions/workflows/self-hosted-server.yml) 运行记录，从 Artifacts 下载 `FlashLink-Server-linux-x64`，解开外层 ZIP 后取出。 |

将自建服务包放入同一准备目录，上传该目录中的 **5 个文件**。不要重命名、重新压缩或混用其他构建的附件。如果更换了客户端包或更新弹窗说明，须重新生成并校验签名清单。GitHub 自动提供的源码归档无需手动上传。

## 准备安装包

两端的产品版本都来自 `release/versions.json`。v1.4.0 的 Windows EXE 文件版本为 `1.4.0.331`，Android APK 的 `versionName` 为 `1.4.0`，`versionCode` 为 `332`。Rust crate 和 Flutter AAR 的版本供构建工具使用。

## 核对官方信令

在仓库根目录执行以下只读检查。工具按客户端的 HTTPS 地址、证书和指纹访问 `/v2/capabilities`，核对协议、配对、直连、中继及多声道音频所需的能力。生成签名清单前会自动再检查一次。

```powershell
python tools/wan-probe/server/check_signal.py release/wan-service.json
```

若缺少能力，先将与发布源码匹配的 `wan-coordinator` 部署到官方服务器，保留原证书、密钥、端口和可回退的程序副本。重启信令后从外网复查，再单独验证 STUN 的 UDP 响应和两台设备的实际配对、串流与重连。

## 构建和说明

1. 在 [versions.json](../release/versions.json) 中提高本次更新平台的版本和构建号。选择比上一次稳定版更高的版本，建立对应的 `vX.Y.Z` 标签。比如 Android 单独发布 `0.4.1` 时，Windows 可继续保留 `0.4.0`。两端同时更新时，两端都使用新标签对应的版本。
2. 按[构建说明](usage.md#从源码构建)生成本次更新的安装包并放入 `install/`。Windows 需要同时生成单文件 EXE 和便携 ZIP，Android 使用长期发布密钥签 APK。把配置、源码和对应的正式安装包一起合入准备发布的提交。
3. 为每个更新的平台准备一份 UTF-8 纯文本说明，最多 4096 字节。这段文字将直接显示在该平台的更新弹窗中。v1.4.0 的两份说明分别为 [Windows](../release/notes/v1.4.0/windows.txt) 和 [Android](../release/notes/v1.4.0/android.txt)。

## 在本地生成签名清单

准备工具需要 Python 和 OpenSSL。发布 Windows 包时在 Windows 上运行，发布 Android 包时沿用构建 APK 的 JDK 和 SDK 环境变量。APK 继续使用 Android 发布密钥，更新清单使用单独的 RSA-3072 私钥，以 SHA-256 和 PKCS#1 v1.5 签名。私钥由维护者备份，客户端内置对应的[公钥](../release/update-key.der)。

```powershell
$env:FLASHLINK_UPDATE_SIGNING_KEY = "$env:LOCALAPPDATA\FlashLink-Signing\update-private.pem"
python release/prepare.py --tag v1.4.0 --windows-notes release/notes/v1.4.0/windows.txt --android-notes release/notes/v1.4.0/android.txt
```

运行前确认 `install/` 包含由本次源码生成的正式安装包。调试包和临时签名包仅用于验证。`--first` 只用于还没有任何稳定清单的首次发布，v1.4.0 不使用它。

工具会下载并验签上一份清单，继承本次未发布的平台条目。若查询或验证失败，先检查网络和上一份 Release 的附件后重试。发布 Windows 时会核对 PE 版本、ZIP 内主程序及 EXE 内嵌引擎摘要。发布 Android 时会核对包名、正式签名、版本号及 arm64 架构，并通过 SDK Build Tools 36.0.0 的 `dexdump` 检查优化后 APK 的 JNI 方法。签名后的清单还会用客户端内置的公钥回验。所有检查通过后，本次应上传的文件会放进新的 `dist/releases/<标签>/` 目录。

Android 验收请安装优化构建，实际进入一次局域网和跨网会话，验证主机发现、确认授权和桌面选择。调试包未开启 R8，无法覆盖优化后才出现的 JNI 错误。

## 为最新稳定版单独更新一个平台

首次发布稳定版用上面的常规流程。若原标签必须保留且 GitHub 允许修改附件，仅递增 Windows 构建号，重建两个 Windows 包并更新弹窗说明。下面是 v1.4.0 从 Windows 330 更新到 331 时的命令，沿用上文的签名环境变量。

```powershell
python release/prepare.py --tag v1.4.0 --reissue-windows --windows-notes release/notes/v1.4.0/windows.txt --output dist/releases/v1.4.0-win331
```

单独更新 Android 时，递增 Android 构建号，使用原证书重新打包，更新 Android 弹窗说明。v1.4.0 从 Android 329 更新到 332 时使用以下命令，保留 Windows 331。

```powershell
python release/prepare.py --tag v1.4.0 --reissue-android --android-notes release/notes/v1.4.0/android.txt --output dist/releases/v1.4.0-android332
```

每次只选择一个平台。工具会核对最新稳定标签、旧清单签名、版本和构建号，并原样继承另一端的条目。保留旧附件以备回退。先替换对应的 EXE 与 ZIP 或 APK，最后替换签名清单。如旧清单仍在缓存中，客户端下载会因哈希不匹配而失败，可稍后重新检查更新。发布后从公开链接重新下载，核对签名和文件摘要。保留原标签时，修复源码见对应的补丁提交。

## 发布草稿

如果本次提供 Linux 自建服务器包，从发布源码对应的 [Self-hosted server 工作流](../.github/workflows/self-hosted-server.yml) 下载通过安装测试的产物。解开 Actions 外层 ZIP，把里面的 `FlashLink-Server-linux-x64.tar.gz` 原样放入 `dist/releases/<标签>/`，与两端安装包一起上传。Windows 和 Android 的应用内更新清单只覆盖客户端附件。

在仓库的 **Releases → Draft a new release** 中选择本次标签和正式包对应的源码提交，填写更新摘要，上传准备目录中的全部文件。确认草稿中包含 `flashlink-update.json` 和本次变更平台的安装包。将其设为最新稳定版，再点击 **Publish release**。保留旧标签和附件，已有清单可能仍在引用它们。

也可以使用已登录的 GitHub CLI。下例从对应的源码提交创建草稿，本次 Release 的介绍已随源码准备好。

```powershell
$tag = "v1.4.0"
$commit = git rev-parse HEAD
$assets = (Get-ChildItem -File "dist/releases/$tag").FullName
gh release create $tag --repo RicardoMin/FlashLink --target $commit --draft --title "FlashLink $tag" --notes-file "release/notes/$tag/github.md" @assets
```

审核草稿时核对标签指向的提交、附件名称和大小。如果准备草稿期间已有其他正式版发布，先以新发布的清单为基础重新准备。确认后即可发布草稿。

```powershell
gh release edit $tag --repo RicardoMin/FlashLink --draft=false --latest
```

发布后，从带更新功能的旧版手动检查。分别用 Windows 单文件版、便携版和 Android 验证新版号、说明及更新后保留的配置。早于首个内置更新功能的版本，需要先手动安装一次。[GitHub CLI 创建 Release](https://cli.github.com/manual/gh_release_create) · [修改及发布草稿](https://cli.github.com/manual/gh_release_edit)
