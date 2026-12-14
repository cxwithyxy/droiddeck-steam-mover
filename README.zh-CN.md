# Steam 库迁移（DroidDeck）

在 Android 上的 DroidDeck 里，把游戏从一个 Steam 库搬到另一个库 —— 绕开 Steam 自带的「移动安装
文件夹」，那个在 Proton 前缀含 CamelCase `DriverStore` 路径的游戏上必挂（上游 bug
[ValveSoftware/Proton#10270](https://github.com/ValveSoftware/Proton/issues/10270)，修复
[PR#10276](https://github.com/ValveSoftware/Proton/pull/10276) 至今未合并）。

## 它搬什么

按这个顺序，三样东西：

1. **游戏本体** `steamapps/common/<目录>`
2. **Proton 前缀** `steamapps/compatdata/<appid>` —— 存档在这里，别只搬本体
3. **appmanifest** `steamapps/appmanifest_<appid>.acf` —— 最后一步

`.acf` **不需要改**：里面只有 `appid` / `Universe` / `name` / `StateFlags` / `installdir`，没有绝对路径。
游戏属于哪个库，取决于它的 acf 落在哪个库的 `steamapps/`。进 Steam 点一次「验证游戏文件完整性」，
`StateFlags` 它自己会校正。

## 安装

DroidDeck 前端 → **添加应用**：

- **GitHub**：填仓库名，DroidDeck 会取最新的 aarch64 AppImage 安装
- **文件**：自己下 `.AppImage`，直接选文件导入

## 使用

1. **完全退出 Steam**（桌面模式下关掉客户端）。Steam 在跑时程序会拒绝执行——这是故意的。
2. 桌面模式里启动 **Steam 库迁移**
3. 「迁移游戏到另一个库」→ 选当前库 → 勾游戏 → 选目标库 → 确认
4. 进 Steam：右键游戏 → 属性 → 已安装文件 → **验证游戏文件完整性**
5. 能正常进游戏后，回来点「清理源副本」释放空间

源副本默认保留，任何时候都能退回去。

## 命令行

同一个 AppImage，加 `--cli`：

```bash
AppRun --cli libs                  # 库列表（含序号）
AppRun --cli list                  # 游戏列表
AppRun --cli move 367520 --to 1 --dry-run
AppRun --cli move 367520 --to 1
AppRun --cli status                # 迁移记录
AppRun --cli cleanup 367520        # 删源副本
AppRun --cli rollback 367520       # 回滚
```

会话里脚本的实际路径：`/opt/appimages/user/<id>/app/usr/share/dd-move/dd-move.sh`。

## 安全机制

- 迁之前检查 Steam 是否在跑，在跑就直接拒绝
- 复制完**校验**文件数、软链数、总字节，不一致就删掉副本、什么都不动
- 两个库同分区时，前缀用 `mv`（原子 rename，秒完、零拷贝）；跨分区才走「拷到临时目录 → 校验 → rename → 删源」
- **acf 最后移**，中途失败不会让 Steam 以为游戏装了一半
- 每个游戏在 `~/.local/state/dd-move/journals/` 留迁移记录，`rollback` 精确反向撤销

## 自己打包

```bash
./build.sh                     # aarch64
./build.sh --arch x86_64       # 设备上走 FEX
PROXY=socks5h://127.0.0.1:1080 ./build.sh
bash test/smoke.sh             # 用假库跑全流程，不碰真实 Steam
```

## 许可

MIT。与 Valve、DroidDeck 官方无关。
