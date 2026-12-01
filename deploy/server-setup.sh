#!/usr/bin/env bash
# ============================================================
# universal-db-mcp 服务器一键部署脚本（Linux, HTTP 模式）
# 详细说明见同目录 DEPLOYMENT.md
# 用法：
#   1. 构建并同步代码到服务器（注意 node_modules 平台问题，见 DEPLOYMENT.md §2）
#      - 服务器可上网：rsync 排除 node_modules，服务器上 npm ci --ignore-scripts
#      - 内网离线：用 Linux 容器（node:20）装好 node_modules 再整体同步
#   2. 在服务器上以 root 执行本脚本
#   3. 脚本最后会打印生成的 API key，记得改 env 里的数据库账号密码
# ============================================================
set -euo pipefail

APP_DIR=${APP_DIR:-/opt/universal-db-mcp}          # 代码目录（须含 dist/ 与 node_modules/）
CONF_DIR=/etc/universal-db-mcp
LOG_DIR=/var/log/universal-db-mcp
RUN_USER=dbmcp

echo "==> 1. 检查前置条件"
[ -f "$APP_DIR/dist/index.js" ] || { echo "错误: $APP_DIR/dist/index.js 不存在，先在本地 npm ci && npm run build 再同步过去"; exit 1; }
command -v node >/dev/null || { echo "错误: 未安装 Node.js (>=20)。安装: curl -fsSL https://deb.nodesource.com/setup_20.x | bash - && apt install -y nodejs"; exit 1; }
NODE_MAJOR=$(node -p 'process.versions.node.split(".")[0]')
[ "$NODE_MAJOR" -ge 20 ] || { echo "错误: Node 版本过低（$NODE_MAJOR），需要 >= 20"; exit 1; }

echo "==> 2. 创建运行用户与目录"
id -u "$RUN_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$RUN_USER"
mkdir -p "$CONF_DIR" "$LOG_DIR"
chown "$RUN_USER:$RUN_USER" "$LOG_DIR"

echo "==> 3. 安装注册表与 env（若已存在则跳过，不会覆盖）"
if [ ! -f "$CONF_DIR/registry.json" ]; then
cat > "$CONF_DIR/registry.json" <<'EOF'
{
  "$schemaVersion": 1,
  "allowAdhocConnections": false,
  "adhocTargetAllowlist": [],
  "apiKeys": [
    {
      "key": "${ENV:KEY_APP_MAIN}",
      "name": "app/main",
      "allowedSources": ["main-mysql"],
      "maxPermission": "safe"
    }
  ],
  "sources": [
    {
      "name": "main-mysql",
      "description": "业务 MySQL 只读",
      "type": "mysql",
      "host": "127.0.0.1",
      "port": 3306,
      "user": "root",
      "password": "${ENV:MAIN_DB_PWD}",
      "database": "mydb",
      "maxPermission": "safe"
    }
  ]
}
EOF
else
  echo "    $CONF_DIR/registry.json 已存在，跳过"
fi

if [ ! -f "$CONF_DIR/env" ]; then
  MAIN_KEY=$(openssl rand -hex 32)
cat > "$CONF_DIR/env" <<EOF
MODE=http
HTTP_PORT=3000
HTTP_HOST=127.0.0.1
DATASOURCE_CONFIG=$CONF_DIR/registry.json
AUDIT_LOG_PATH=$LOG_DIR/audit.ndjson
TRUST_AUDIT_USER_HEADER=false
RATE_LIMIT_MAX=200
RATE_LIMIT_WINDOW=1m
SESSION_TIMEOUT=3600000
KEY_APP_MAIN=$MAIN_KEY
MAIN_DB_PWD=<在这里填数据库密码>
EOF
  echo "    已生成 API key: $MAIN_KEY"
else
  echo "    $CONF_DIR/env 已存在，跳过"
fi
chmod 600 "$CONF_DIR/env" "$CONF_DIR/registry.json"
chown "$RUN_USER:$RUN_USER" "$CONF_DIR/env" "$CONF_DIR/registry.json"

echo "==> 4. 安装 systemd 服务"
cat > /etc/systemd/system/universal-db-mcp.service <<EOF
[Unit]
Description=Universal DB MCP (HTTP)
After=network-online.target

[Service]
Type=simple
User=$RUN_USER
Group=$RUN_USER
WorkingDirectory=$APP_DIR
EnvironmentFile=$CONF_DIR/env
ExecStart=$(command -v node) $APP_DIR/dist/index.js
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=$LOG_DIR

[Install]
WantedBy=multi-user.target
EOF

echo "==> 5. 安装审计日志轮转（保留 200 天）"
cat > /etc/logrotate.d/universal-db-mcp <<EOF
$LOG_DIR/audit.ndjson {
    daily
    rotate 200
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF

echo "==> 6. 启动服务"
systemctl daemon-reload
systemctl enable --now universal-db-mcp
sleep 2
systemctl --no-pager status universal-db-mcp | head -8 || true

echo
echo "============================================================"
echo " 部署完成。接下来手动确认 3 件事："
echo " 1. 编辑 $CONF_DIR/registry.json —— 数据库地址/库名/账号"
echo " 2. 编辑 $CONF_DIR/env —— 填 MAIN_DB_PWD"
echo " 3. systemctl restart universal-db-mcp"
echo
echo " 验证:  curl -s http://127.0.0.1:3000/api/health"
echo " 审计:  tail $LOG_DIR/audit.ndjson"
echo " 改配置热加载(不重启): systemctl reload universal-db-mcp"
echo
echo " 防火墙（重要，3000 端口绝不对外开放）:"
echo "   ufw default deny incoming  &&  ufw enable"
echo "   # 只放你 agent 平台所在机器的 IP 访问 443（走 nginx TLS）"
echo "============================================================"
