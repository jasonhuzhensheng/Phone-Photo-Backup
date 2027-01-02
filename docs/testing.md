# 测试说明

> 规则见 `~/.claude/snippets/APP-RULES.md`「测试版和正式版分开」。测试版和正式版只同步代码，不同步内容。

| | 测试 | 正式 |
|---|---|---|
| 程序 | `app-test.sh make photobackup` 打的「AI照片备份测试」 | 「AI照片备份」 |
| 数据目录 | `~/Library/Application Support/AIAppTest/photobackup/home` | `用户在 App 里选的备份位置；设置在偏好域 `io.github.jasonhuzhensheng.PhonePhotoBackup`` |
| 端口 / 账号 | 不登账号；不要连正式版端口 47823 | 正式的端口和账号 |
| 内容 | `test-data/make.py` 单独生成的假数据，`app-test.sh data photobackup` 放进测试版 | 真实数据，测试不读不写 |
| 窗口 | 只在 UGREEN 虚拟屏 | 主屏 |

## 样例数据

- 重新生成：`app-test.sh clean photobackup`，再 `app-test.sh data photobackup`（脚本在 `~/.claude/snippets/`；固定随机种子，可重复运行）
- 测试家目录里的 `测试备份位置/`：三个备份文件夹（150 个、30 个超长名字、空的），清单 `.phone-photo-backup.json`（schema 1）加小张纯色 PNG；少数文件缺失、视频是打不开的假文件；另有一个清单损坏的文件夹
- `测试来源文件夹/` 40 张新图片，用来走一遍扫描和备份
- 备份位置、来源文件夹等设置写进测试版偏好域 `….PhonePhotoBackup.test`

## 验收办法

一条命令验一遍：`scripts/check.sh`（约 1 分钟；只跑测试用 `--tests`）。它在 mini 上编译和跑测试、在 UGREEN 上走完测试版自检，只报没过的，截图拼成 `build/check/sheet.png`。退出码 75 / 76 表示有人在用电脑，界面那步没做。自检新增截图时，同时加进脚本的 `SHOTS`。

断线和锁屏的长跑（`LongRunTests`）用的是模拟手机，只测备份引擎；真手机的断开重连（`DeviceBrowser.swift`）仍要插手机验。

要单独查某一步时手动做：

1. `app-test.sh data photobackup`
2. `app-test.sh cli photobackup --mcp`：调 `find_backed_up_photos`，**一定带 `backup_location`**（指向测试家目录的 `测试备份位置`），能查到 TEST_xxxx
3. 看界面时在 UGREEN 上开测试版（不要插手机）：扫描测试来源文件夹并备份到测试备份位置

## 测试版里测不到的

- 测试版的接口（2026 年底起）用自己的设置、端口和包名，不会碰正式版（`PhotoBackupMCP.defaults`、`port`、`runningID`）。测试备份前先把测试版的 `destinationPath` 指到测试目录里。
- 续传实测做法：测试目录里放几千个 1 MB 随机文件，经 `--mcp` 的 `start_backup` 开始，中途 `kill -9` 测试版再重开；拔盘用磁盘映像挂载、强制弹出、再挂上；手动停止用 `stop_backup`，重开后不应自动续。
- 手机直连（插着的真手机测试版也会看到，测试时不要插）
- 导入系统「照片」（不要在测试版里点，照片图库是真的）
- 一键去重：自检用内置样例（截图 `4e-duplicates.png`，勾选规则写在 `0-phone-events.txt`），不读真图库；真实图库的扫描、比对和删除只能由用户在正式版里点。
