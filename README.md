# Xray REALITY / Shadowrocket 兼容性修复

用于标准 **3x-ui + Xray** 部署：将指定端口上唯一启用的 `VLESS + TCP/RAW + REALITY` 入站的：

```json
"minClientVer": "0.0.0"
```

同步写入 3x-ui SQLite 数据库和 Xray 生成配置，解决部分 iOS Shadowrocket 客户端在 Xray 26.3.27+ / 26.7.11 服务端上无法建立 VLESS+REALITY 连接的问题。

> 脚本默认处理端口 `443`，必须先执行 Dry Run。正式执行会备份配置，并短暂重启 `x-ui.service`。

## 安全特性

- 仅接受唯一匹配的、已启用的 VLESS + TCP/RAW + REALITY 入站；
- 修改前执行 SQLite 完整性检查；
- 使用 SQLite Online Backup API 创建一致性备份；
- 只修改 `minClientVer`，并同步数据库与生成配置；
- 修改后执行 Xray 配置检查、服务状态及监听端口检查；
- 失败时自动回滚数据库和生成配置；
- 已修复且同步的主机会幂等退出，不重复修改或重启；
- 不包含 UUID、REALITY 密钥、服务器地址、密码或 GitHub Token。

## 环境要求

默认路径和服务：

- 数据库：`/etc/x-ui/x-ui.db`
- Xray 配置：`/usr/local/x-ui/bin/config.json`
- Xray：`/usr/local/x-ui/bin/xray-linux-amd64`
- systemd 服务：`x-ui.service`
- 依赖：`bash`、`python3`、`systemctl`、`ss`
- 以 `root` 执行

## 下载、校验并执行 Dry Run

完整复制下面代码块到目标 VPS：

```bash
curl -fsSL \
  https://raw.githubusercontent.com/newarthur/xray-reality-shadowrocket-fix/main/fix-xray-reality-minclient.sh \
  -o /tmp/fix-xray-reality-minclient.sh \
&& echo '1b2b52cac9536a82dd403ae2eb398f054bb101cf57263253715bd52a9693e807  /tmp/fix-xray-reality-minclient.sh' \
  | sha256sum -c - \
&& install -m 700 /tmp/fix-xray-reality-minclient.sh /root/fix-xray-reality-minclient.sh \
&& rm -f /tmp/fix-xray-reality-minclient.sh \
&& bash /root/fix-xray-reality-minclient.sh --dry-run 443
```

如果 REALITY 不是 `443` 端口，把最后的 `443` 换成实际端口。

Dry Run 不会修改配置。如果出现 `ERROR`，不要继续正式执行。

## 正式修复

确认 Dry Run 找到正确且唯一的入站后执行：

```bash
bash /root/fix-xray-reality-minclient.sh 443
```

正式执行会短暂中断该 VPS 上的代理服务。成功时输出包含：

```text
RESULT: SUCCESS
backup_dir=/root/x-ui-reality-minclient-backup-YYYYMMDD-HHMMSS
service_state=active
listener_port=443
```

随后在 Shadowrocket 中刷新订阅或重新导入节点并测试。

## 手工回滚

脚本验证失败时会自动回滚。如果成功后仍需手工恢复，请使用脚本输出的 `backup_dir`：

```bash
BACKUP=/root/x-ui-reality-minclient-backup-YYYYMMDD-HHMMSS
systemctl stop x-ui.service
cp -a "$BACKUP/x-ui.db" /etc/x-ui/x-ui.db
cp -a "$BACKUP/xray-config.json" /usr/local/x-ui/bin/config.json
systemctl start x-ui.service
systemctl is-active x-ui.service
ss -lntp 'sport = :443'
```

## 非标准路径

可使用环境变量覆盖默认路径：

```bash
XUI_DB=/path/to/x-ui.db \
XRAY_CONFIG=/path/to/config.json \
XRAY_BIN=/path/to/xray \
XUI_SERVICE=x-ui.service \
BACKUP_ROOT=/root \
bash /root/fix-xray-reality-minclient.sh --dry-run 443
```

## SHA-256

```text
1b2b52cac9536a82dd403ae2eb398f054bb101cf57263253715bd52a9693e807  fix-xray-reality-minclient.sh
```
