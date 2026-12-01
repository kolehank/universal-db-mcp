# 服务器部署指南（HTTP 模式）

> 适用版本：3.0.1+ ｜ 一键脚本：[server-setup.sh](./server-setup.sh)
> 场景：Linux 服务器（物理机/虚机/云主机），systemd 托管，注册表 + 审计齐全。
> Octop 专项场景见 [octop/octop-connectors.md](./octop/octop-connectors.md)；容器部署见 [../docs/deployment/docker.md](../docs/deployment/docker.md)。

---

## 1. 部署总览

```
[agent 平台/连接器] --HTTP--> [universal-db-mcp (127.0.0.1:3000)] --内网--> [数据库]
```

三个交付物：

| 交付物 | 来源 | 服务器路径 |
|---|---|---|
| 代码 + 编译产物 | 本地 `npm run build` 或服务器 `npm ci && npm run build` | `/opt/universal-db-mcp` |
| 注册表 + env | `server-setup.sh` 自动生成模板 | `/etc/universal-db-mcp/` |
| systemd 服务 + logrotate | `server-setup.sh` 自动安装 | `/etc/systemd/system/` + `/etc/logrotate.d/` |

---

## 2. 构建与同步（重要：区分本地 Mac 与服务器 Linux）

**`dist/` 跨平台通用**：`tsc` 输出纯 JS，Mac ARM 上编译的在 Linux x86 服务器上原样可用。

**`node_modules` 不一定**：纯 JS 包（mysql2/pg/dmdb/mssql/ioredis）与平台无关；含原生二进制的包（better-sqlite3、@napi-rs/snappy 等）按平台分发，**Mac 上装的拷到 Linux 会加载失败**。本项目的 MySQL/DM/PG 场景纯 JS 即可运行，但为避免隐患，按下面两种情况处理：

### 情况 A：服务器能访问 npm（推荐）

`node_modules` 不传，服务器上自己装：

```bash
# 1. 本地构建（或直接在服务器构建）
npm ci --ignore-scripts && npm run build

# 2. 同步代码与编译产物（排除 node_modules）
rsync -av \
  --exclude '.local-run' --exclude '.git' --exclude 'node_modules' \
  ./ server:/opt/universal-db-mcp/

# 3. 服务器上安装依赖（npm ci 严格按 lockfile，且会装服务器平台的正确二进制）
cd /opt/universal-db-mcp && npm ci --ignore-scripts
```

### 情况 B：内网/离线服务器（政企常见）

**不要**把 Mac 装的 node_modules 原样搬过去。用 Docker 在 Mac 上以 Linux 环境生成：

```bash
# 备份本地 node_modules，用 Linux 容器（Node 20，与服务器一致）重新安装
mv node_modules node_modules.mac
docker run --rm -v "$PWD":/app -w /app node:20 npm ci --ignore-scripts

# 整体同步（此时 node_modules 已是 Linux 版本）
rsync -av --exclude '.local-run' --exclude '.git' ./ server:/opt/universal-db-mcp/

# 恢复本地
rm -rf node_modules && mv node_modules.mac node_modules
```

要点：

- 离线包必须在**目标平台 + 同 Node 大版本**下生成（Node ≥ 20，建议 20 LTS）；
- `--ignore-scripts` 跳过原生编译：本项目不用 SQLite 类型时完全无影响，dmdb 的 snappy 是可选依赖且压缩默认关闭；
- `npm ci` 优于 `npm install`：版本严格锁定，不漂移。

---

## 3. 一键部署

```bash
# 服务器上以 root 执行
sudo bash /opt/universal-db-mcp/deploy/server-setup.sh
```

脚本自动完成：

1. 前置校验（dist 存在、Node ≥ 20）；
2. 创建 `dbmcp` 系统用户（低权限运行）与目录（`/etc/universal-db-mcp`、`/var/log/universal-db-mcp`）；
3. 生成注册表模板 `registry.json` 与 env 文件，**自动生成一把随机 API key 并打印**；
4. 安装 systemd 服务（`ExecReload` = SIGHUP 热加载）；
5. 安装 logrotate（审计日志日切，保留 200 份 ≈ 6 个月）；
6. 启动并 enable 服务。

### 装完后必须手动完成的三件事

```bash
# 1. 编辑注册表：数据库地址/库名/账号
vi /etc/universal-db-mcp/registry.json

# 2. 编辑 env：填数据库密码（MAIN_DB_PWD）；确认 API key
vi /etc/universal-db-mcp/env

# 3. 重启生效（env 变更必须重启；注册表变更用 reload）
systemctl restart universal-db-mcp
```

### 验证

```bash
curl -s http://127.0.0.1:3000/api/health          # {"success":true,...}
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "X-API-Key: <key>" http://127.0.0.1:3000/api/tables   # 200
journalctl -u universal-db-mcp -n 20 --no-pager   # 无配置校验报错
tail /var/log/universal-db-mcp/audit.ndjson       # 审计已落盘
```

---

## 4. 日常运维

| 动作 | 命令/方式 |
|---|---|
| 改注册表（源/key/白名单） | 编辑 `registry.json` → `systemctl reload universal-db-mcp`（SIGHUP，校验失败保留旧配置） |
| 改 env（端口/密码/key） | **必须** `systemctl restart`（SIGHUP 不重读进程环境） |
| 查审计 | `tail -f /var/log/universal-db-mcp/audit.ndjson` |
| 告警基线 | 审计中 `event=denied`、`permission_ignored` 出现即应告警 |
| 日志轮转 | logrotate 已配；`config_reload` 审计仅写审计文件不写 journald |

口令轮换注意：注册表里 `${ENV:VAR}` 引用的密码在 env 文件中更新后，`reload` 不生效（SIGHUP 不重读 env），需 `restart`。

---

## 5. 安全基线（对照 datasource-acl.md §5）

- [ ] `HTTP_HOST=127.0.0.1`；**3000 端口绝不对外开放**（安全组/防火墙 deny）
- [ ] 跨机访问走 nginx TLS 反代 + `allow <平台IP>; deny all;`（SSE 场景 `proxy_buffering off`，见 datasource-acl.md §5.4）
- [ ] `ALLOW_ADHOC_CONNECTIONS` **不要设置**（注册表模式下 adhoc 是迁移过渡通道，开着会导致客户端漏传头时静默错连；必须开时加 `ADHOC_TARGET_ALLOWLIST` 出站白名单）
- [ ] 客户端连接器统一带 `X-API-Key` + `X-DB-Source` 头；一个平台/连接器一把 key
- [ ] 数据库账号最小权限（`safe` 场景用只读账号），注册表 `maxPermission` 三重上限保持 `safe`
- [ ] 注册表与 env 权限 600、属主 dbmcp；注册表进 git 管理变更留痕
- [ ] 审计留存 ≥ 6 个月

---

## 6. 常见问题

| 现象 | 处理 |
|---|---|
| 服务器上 `npm ci` 报 node-gyp 错误 | 加 `--ignore-scripts`（原生模块编译失败不影响 MySQL/PG/DM） |
| 启动失败：注册表校验错误 | `journalctl -u universal-db-mcp` 看逐行错误；常见为 `${ENV:VAR}` 变量缺失、源名格式非法 |
| 401 | 请求未带 `X-API-Key`；key 放 Header 不放 URL |
| 404 `SOURCE_NOT_FOUND` | 源名拼错或该 key 的 `allowedSources` 未包含 |
| 连接到达梦报 `ECONNREFUSED 127.0.0.1:5236` | **参数没传到适配器**（dmdb 默认值 = localhost:5236）：检查连接器是否带 `X-DB-Source` 头、是否误开 adhoc、注册表内 host/port 是否正确 |
| 改了注册表没生效 | `reload` 后查审计 `config_reload` 与 journald「SIGHUP 配置重载成功」；改的是 env 则需 restart |
