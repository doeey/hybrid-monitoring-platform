# InfluxDB 1.x 初始化：建库、建保留策略、自检
set -euo pipefail

DB="${1:-monitor_db}"
INFLUX="influx"

echo "[1/4] 创建数据库 $DB"
$INFLUX -execute "CREATE DATABASE \"$DB\"" 2>/dev/null || echo "  (已存在，跳过)"

echo "[2/4] 创建 30 天保留策略 rp_30d"
$INFLUX -execute "CREATE RETENTION POLICY \"rp_30d\" ON \"$DB\" DURATION 30d REPLICATION 1 DEFAULT" \
  2>/dev/null || echo "  (已存在，跳过)"

echo "[3/4] 当前库列表"
$INFLUX -execute 'SHOW DATABASES'

echo "[4/4] 保留策略"
$INFLUX -execute "SHOW RETENTION POLICIES ON \"$DB\""

cat <<'TIP'

下一步验证采集是否写入：
  influx -database monitor_db -execute 'SHOW MEASUREMENTS'
  influx -database monitor_db -execute 'SHOW TAG VALUES FROM cpu WITH KEY = "host"'
  influx -database monitor_db -execute 'SELECT last(usage_idle) FROM cpu'
TIP
