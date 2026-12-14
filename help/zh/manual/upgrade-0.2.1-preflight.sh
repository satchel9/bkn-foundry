#!/usr/bin/env bash
# BKN Foundry 0.2.0 -> 0.2.1 升级 · 只读预检
#
# 全部是读操作：ls / cat / kubectl get / helm list / SELECT / kafka describe。
# 不创建 Secret、不修改 topic、不写数据库、不打印口令。
#
# 用法（master1 上）：
#   scp help/zh/manual/upgrade-0.2.1-preflight.sh master1:/root/
#   ssh master1 'OPENBKN_TRACE_KAFKA_ADMIN_IMAGE=<带 kafka-topics.sh 的镜像> \
#     bash /root/upgrade-0.2.1-preflight.sh 2>&1 | tee /tmp/bkn-0.2.1-preflight.txt'
#   也接受 KAFKA_ADMIN_IMAGE；两者等价。sudo 场景用 sudo env ... 或 sudo -E。
#
# 数据库检查会提示输入 MariaDB 口令（不回显）；也可预先 export BKN_DB_PASSWORD。
# 非交互执行且未提供 BKN_DB_PASSWORD 时，跳过数据库检查。

set -u

CFG="${CFG:-/opt/bkn-foundry/my-config-0.2.1.yaml}"
[[ -f "$CFG" ]] || CFG=/opt/bkn-foundry/my-config.yaml
DEPLOY_021="${DEPLOY_021:-/opt/bkn-foundry/deploy-0.2.1}"
CHARTS_021="${CHARTS_021:-/opt/bkn-charts-0.2.1}"
MANIFEST="$DEPLOY_021/release-manifests/0.2.1/openbkn.yaml"
CUSTOM_MANIFEST="$DEPLOY_021/release-manifests/0.2.1/openbkn-no-bkn-project.yaml"
OBJECT_METRICS_DIR="$DEPLOY_021/scripts/upgrades/0.2.1/object_metrics_v1"
NS="openbkn"
KAFKA_ADMIN_IMAGE="${KAFKA_ADMIN_IMAGE:-${OPENBKN_TRACE_KAFKA_ADMIN_IMAGE:-}}"
FAIL=0
WARN=0

hr()   { printf '\n========== %s ==========\n' "$1"; }
pass() { printf '  [ OK ] %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; WARN=$((WARN + 1)); }
fail() { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }
have() { if command -v "$1" >/dev/null 2>&1; then echo "  $1 -> $(command -v "$1")"; else echo "  $1 -> MISSING"; fi; }

strip_quotes() {
  sed -e "s/^[[:space:]]*//" -e "s/[[:space:]]*$//" \
      -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//'
}

# Count release keys under the top-level releases: block.
count_manifest_releases() {
  awk '
    /^releases:/ {inrel=1; next}
    inrel && /^[^[:space:]]/ {inrel=0}
    inrel && /^  [a-z][a-z0-9-]*:$/ {n++}
    END {print n+0}
  ' "$1"
}

# Read a scalar under a two-level YAML path, e.g. observability admissionBudget key.
cfg_nested_value() {
  local section="$1" subsection="$2" key="$3"
  awk -v section="$section" -v subsection="$subsection" -v key="$key" '
    $0 ~ "^"section":" {insec=1; next}
    insec && /^[^[:space:]]/ {insec=0}
    insec && $0 ~ "^  "subsection":" {insub=1; next}
    insub && /^  [^[:space:]]/ {insub=0}
    insub && $1==key":" {
      sub(/^[^:]*:[[:space:]]*/, "")
      gsub(/["\047]/, "")
      print
      exit
    }
  ' "$CFG"
}

# Read a scalar under a one-level YAML path, e.g. publicIngress className.
cfg_value() {
  local section="$1" key="$2"
  awk -v section="$section" -v key="$key" '
    $0 ~ "^"section":" {insec=1; next}
    insec && /^[^[:space:]]/ {insec=0}
    insec && $1==key":" {
      sub(/^[^:]*:[[:space:]]*/, "")
      gsub(/["\047]/, "")
      print
      exit
    }
  ' "$CFG"
}

# ---------------------------------------------------------------- 1 主机/工具
hr "1. 主机 / 工具链"
date
hostname -f 2>/dev/null || hostname
uname -r
echo "cpu cores: $(nproc)"
free -h | head -2
df -h / /var/lib/docker /opt 2>/dev/null

for t in kubectl helm docker curl awk sed grep python3; do have "$t"; done
echo "-- 版本 --"
kubectl version --short 2>&1 | head -4
helm version --short 2>/dev/null
docker --version 2>/dev/null
python3 --version 2>/dev/null

echo "-- bkn-migrate:0.1.5（Object Metrics / kn_proxy_outbox 运行环境）--"
if docker image inspect bkn-migrate:0.1.5 >/dev/null 2>&1; then
  pass "bkn-migrate:0.1.5 存在"
else
  fail "bkn-migrate:0.1.5 不存在；按 0.1.5 runbook 附录 B 重建"
fi

image_registry="$(awk '/^image:/{f=1} f&&/^  registry:/{print $2; exit}' "$CFG" 2>/dev/null | strip_quotes)"
KAFKA_ADMIN_IMAGE="${KAFKA_ADMIN_IMAGE:-}"
if [[ -z "$KAFKA_ADMIN_IMAGE" && -n "$image_registry" ]]; then
  KAFKA_ADMIN_IMAGE="${image_registry%/}/bitnami/kafka:3.9.0-debian-12-r10"
fi
echo "-- Kafka Admin 镜像 --"
echo "  resolved image: ${KAFKA_ADMIN_IMAGE:-<none>}"
if [[ -z "$KAFKA_ADMIN_IMAGE" ]]; then
  warn "未设置 KAFKA_ADMIN_IMAGE，且配置里没有 image.registry"
elif docker image inspect "$KAFKA_ADMIN_IMAGE" >/dev/null 2>&1; then
  pass "Kafka Admin 镜像本机存在"
else
  warn "本机没有该 Kafka Admin 镜像；确认可调度节点能拉取"
fi

# ---------------------------------------------------------------- 2 配置
hr "2. 0.2.1 配置"
if [[ -f "$CFG" ]]; then
  pass "配置文件存在: $CFG"
  ls -l "$CFG"
else
  fail "缺少 $CFG"
fi

echo "-- 配置内容（口令已脱敏）--"
if [[ -f "$CFG" ]]; then
  awk '
    {
      line = $0
      if (match(line, /^[[:space:]]*[A-Za-z0-9_.-]*([Pp]assword|[Ss]ecret|[Tt]oken|[Aa]dmin_key|[Aa]ccess_key)[A-Za-z0-9_.-]*[[:space:]]*:/)) {
        rest = substr(line, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", rest)
        tmp = rest
        gsub(/["\047]/, "", tmp)
        sub(/[[:space:]]+$/, "", tmp)
        if (tmp != "") {
          sub(/:[[:space:]]*.*/, ": <REDACTED>", line)
        }
      }
      print line
    }
  ' "$CFG"
fi

public_ingress_class="$(cfg_value publicIngress className)"
if [[ "$public_ingress_class" == "nginx-hw-public" ]]; then
  pass "publicIngress.className = nginx-hw-public"
elif [[ -n "$public_ingress_class" ]]; then
  warn "publicIngress.className = ${public_ingress_class}，本集群应为 nginx-hw-public"
else
  fail "缺少 publicIngress.className；bkn-agent Chart 默认 class-443"
fi

public_ingress_enabled="$(cfg_value publicIngress enabled)"
echo "  publicIngress.enabled = ${public_ingress_enabled:-<unset>}"
if [[ "$public_ingress_enabled" == "false" ]]; then
  pass "publicIngress.enabled = false（Chart hostless ingress 关闭，由自定义 host ingress 接管）"
elif [[ -z "$public_ingress_enabled" ]]; then
  warn "未设置 publicIngress.enabled；Chart 默认 true，会生成 hostless ingress（本 runbook 计划关闭）"
else
  warn "publicIngress.enabled = ${public_ingress_enabled}；本 runbook 计划 false，避免 hostless ingress"
fi

collector_endpoint="$(cfg_nested_value observability admissionBudget collectorMetricsEndpoint)"
echo "  observability.admissionBudget.collectorMetricsEndpoint = ${collector_endpoint:-<empty>}"
if [[ -n "$collector_endpoint" ]]; then
  pass "admission budget 指标端点已配置"
else
  warn "collectorMetricsEndpoint 为空；Trace admission 预算不可用（0.2.1 建议配置）"
fi

for key in opensearchCapacityThreshold opensearchHeapThreshold collectorQueueThreshold storagePoolThreshold; do
  v="$(cfg_nested_value observability admissionBudget "$key")"
  if [[ -n "$v" ]]; then
    pass "observability.admissionBudget.$key = $v"
  else
    warn "observability.admissionBudget.$key 为空；依赖预算的配置/启用请求不可用"
  fi
done

# ---------------------------------------------------------------- 3 部署根 / manifest
hr "3. openbkn-deploy v0.2.1"
if [[ -d "$DEPLOY_021" ]]; then
  pass "$DEPLOY_021 存在"
  git -C "$DEPLOY_021" describe --tags --always 2>/dev/null || true
else
  fail "$DEPLOY_021 不存在（按 runbook 3.2 准备 v0.2.1）"
fi

if [[ -f "$MANIFEST" ]]; then
  pass "0.2.1 release manifest 存在"
else
  fail "缺少 $MANIFEST"
fi

if [[ -f "$CUSTOM_MANIFEST" ]]; then
  n="$(count_manifest_releases "$CUSTOM_MANIFEST")"
  echo "  custom manifest releases: $n"
  [[ "$n" == "16" ]] && pass "自定义 manifest 是 16 个 release" \
    || fail "自定义 manifest release 数为 $n，期望 16"
  if grep -q '^  bkn-project:$' "$CUSTOM_MANIFEST"; then
    fail "自定义 manifest 仍含 bkn-project"
  else
    pass "自定义 manifest 已跳过 bkn-project"
  fi
else
  warn "缺少 $CUSTOM_MANIFEST（按 runbook 3.3 生成）"
fi

if [[ -x "$OBJECT_METRICS_DIR/migrate_object_metrics.py" || -f "$OBJECT_METRICS_DIR/migrate_object_metrics.py" ]]; then
  pass "Object Metrics 迁移脚本存在"
else
  fail "缺少 $OBJECT_METRICS_DIR/migrate_object_metrics.py"
fi

echo "-- Python 3.6 补丁 --"
if [[ -d "$DEPLOY_021/scripts" ]]; then
  hits="$(grep -rn 'capture_output=True\|, text=True' "$DEPLOY_021/scripts" --include='*.py' 2>/dev/null | wc -l)"
  if [[ "$hits" == "0" ]]; then
    pass "未发现 capture_output=True / text=True"
  else
    warn "仍有 $hits 处 Python 3.7+ 参数；按 runbook 3.5 打补丁"
  fi
else
  warn "$DEPLOY_021/scripts 不存在"
fi

echo "-- charts --"
if [[ -d "$CHARTS_021" ]]; then
  n="$(find "$CHARTS_021" -maxdepth 1 -name '*.tgz' | wc -l)"
  echo "  $CHARTS_021/*.tgz: $n"
  if [[ "$n" -ge 16 ]]; then
    pass "charts 数量 >= 16"
  else
    warn "charts 数量为 $n，期望 16（不要包含 bkn-project）"
  fi
  if find "$CHARTS_021" -maxdepth 1 -name 'bkn-project-*.tgz' | grep -q .; then
    fail "charts 目录包含 bkn-project；用自定义 manifest 重新下载"
  else
    pass "charts 目录不含 bkn-project"
  fi
else
  warn "$CHARTS_021 不存在（按 runbook 3.2 下载）"
fi

# ---------------------------------------------------------------- 4 集群
hr "4. K8s 集群"
echo "-- context --"; kubectl config current-context 2>&1
echo "-- 版本 --";     kubectl version --short 2>&1
echo "-- nodes --";    kubectl get nodes -o wide 2>&1

server_minor="$(kubectl version --short 2>/dev/null \
  | awk '/Server Version/{print $3}' \
  | sed -E 's/^v?[0-9]+\.([0-9]+).*/\1/')"
if [[ -n "$server_minor" && "$server_minor" -lt 24 ]]; then
  warn "K8s server 1.${server_minor} 低于官方最低 1.24；渲染预检必做"
fi

echo "-- openbkn 工作负载 --"
kubectl -n "$NS" get deploy,sts,po -o wide 2>&1
echo "-- pods 非 Running/Completed --"
kubectl -n "$NS" get pods --no-headers 2>/dev/null \
  | awk '$3 != "Running" && $3 != "Completed" {print}' || true
echo "-- PVC --"; kubectl -n "$NS" get pvc 2>&1
echo "-- Ingress class --"
kubectl -n "$NS" get ingress -o custom-columns='NAME:.metadata.name,CLASS:.spec.ingressClassName' 2>&1
echo "-- class-443 的 Ingress --"
kubectl -n "$NS" get ingress -o jsonpath='{range .items[?(@.spec.ingressClassName=="class-443")]}{.metadata.name}{"\n"}{end}' 2>&1

echo "-- 静态 PVC --"
for pvc in bkn-safe-postgres-data bkn-sample-studio-state; do
  if kubectl -n "$NS" get pvc "$pvc" 2>/dev/null | grep -q Bound; then
    pass "$pvc Bound"
  else
    warn "$pvc 不是 Bound；确认对应的静态 PV 已预绑定"
  fi
done

echo "-- 0.2.1 bkn-sample-studio 内置 MariaDB PV --"
if kubectl get pv -o jsonpath='{range .items[*]}{.spec.capacity.storage}{"|"}{.spec.storageClassName}{"|"}{.status.phase}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' '$1 == "5Gi" && $2 == "" && $3 == "Available" {found=1} END {exit !found}'; then
  pass "存在可用的 5Gi 静态 PV"
else
  warn "未发现可用的 5Gi 静态 PV；0.2.1 bkn-sample-studio 的 data-bkn-sample-database-0 会 Pending"
fi

echo "-- 0.2.1 ingress 后端 --"
for spec in bkn-backend-svc:13014 ontology-query-svc:13018 bkn-agent:30800; do
  svc="${spec%:*}"; port="${spec#*:}"
  if kubectl -n "$NS" get svc "$svc" \
      -o jsonpath='{range .spec.ports[*]}{.port}{"\n"}{end}' 2>/dev/null \
      | grep -qx "$port"; then
    pass "svc/$svc 监听 $port"
  else
    warn "svc/$svc 未确认 $port（装后以 live Service 为准）"
  fi
done

echo "-- 自定义 ingress 已有 0.2.1 路径？ --"
ingress_has_path() {
  kubectl -n "$NS" get ingress "$1" \
    -o jsonpath='{range .spec.rules[*].http.paths[*]}{.path}{"\n"}{end}' 2>/dev/null \
    | grep -qx "$2"
}
for p in /api/bkn-backend/v2 /api/ontology-query/v2; do
  if ingress_has_path hw-public-openbkn.changhong.com-443 "$p"; then
    pass "API ingress 已含 $p"
  else
    warn "API ingress 缺 $p（装后按 runbook 4.6 补）"
  fi
done
for p in \
  /api/bkn-agent/v1/metric-design/executions \
  /api/bkn-agent/v1/executions \
  /api/bkn-agent/v1/me/agents \
  /api/bkn-agent/v1/networks \
  /api/bkn-agent/v1/admin/agents; do
  if ingress_has_path hw-public-openbkn.changhong.com-443-agent "$p"; then
    pass "agent ingress 已含 $p"
  else
    warn "agent ingress 缺 $p（装后按 runbook 4.6 补）"
  fi
done
if kubectl -n "$NS" get ingress bkn-agent-metric-design >/dev/null 2>&1; then
  warn "存在 Chart 生成的 bkn-agent-metric-design hostless ingress；确认 publicIngress.enabled=false"
else
  pass "没有 Chart 生成的 bkn-agent hostless ingress"
fi

# ---------------------------------------------------------------- 5 Helm
hr "5. Helm 当前状态"
helm -n "$NS" list 2>&1
if helm -n "$NS" list -o json >/tmp/bkn-021-helm-list.json 2>/dev/null; then
  python3 - <<'PY'
import json
try:
    items = json.load(open('/tmp/bkn-021-helm-list.json'))
except Exception as exc:
    print('  [WARN] 无法解析 helm list JSON:', exc)
    raise SystemExit(0)
print('  release count:', len(items))
for r in items:
    name = r.get('name', '')
    status = r.get('status', '')
    chart = r.get('chart', '')
    if status != 'deployed' or not str(chart).endswith('-0.2.0'):
        print('  unexpected:', name, status, chart)
PY
else
  warn "helm list -o json 失败"
fi

if helm -n "$NS" status bkn-project >/dev/null 2>&1; then
  warn "集群已存在 bkn-project release；本 runbook 计划跳过它，先确认来源"
else
  pass "集群没有 bkn-project release"
fi

# ---------------------------------------------------------------- 6 外部依赖
hr "6. 外部依赖"
echo "-- Kafka Secret --"
if kubectl -n "$NS" get secret bkn-trace-evidence-kafka >/dev/null 2>&1; then
  u="$(kubectl -n "$NS" get secret bkn-trace-evidence-kafka -o jsonpath='{.data.username}' 2>/dev/null)"
  p="$(kubectl -n "$NS" get secret bkn-trace-evidence-kafka -o jsonpath='{.data.password}' 2>/dev/null)"
  if [[ -n "$u" && -n "$p" ]]; then
    pass "bkn-trace-evidence-kafka 同时有 username/password"
    cfg_mq_user="$(cfg_nested_value depServices mq username)"
    secret_mq_user="$(printf '%s' "$u" | base64 -d 2>/dev/null || true)"
    if [[ -n "$cfg_mq_user" && -n "$secret_mq_user" ]]; then
      if [[ "$cfg_mq_user" == "$secret_mq_user" ]]; then
        pass "Kafka Secret username 与 depServices.mq.username 一致"
      else
        warn "Kafka Secret username 与 depServices.mq.username 不一致；确认 Trace producer/consumer 用哪套凭据"
      fi
    fi
  else
    fail "bkn-trace-evidence-kafka 缺 username 或 password"
  fi
else
  fail "缺少 bkn-trace-evidence-kafka Secret"
fi

echo "-- Kafka topics --"
KAFKA_CFG=""
for c in /var/lib/docker/bkn-upgrade-0.2.0/backup/kafka-client.properties \
         /var/lib/docker/bkn-upgrade-0.2.1/backup/kafka-client.properties; do
  [[ -f "$c" ]] && KAFKA_CFG="$c" && break
done
if [[ -n "$KAFKA_CFG" && -n "$KAFKA_ADMIN_IMAGE" ]]; then
  for t in openbkn.evidence.v1 openbkn.audit.v1; do
    echo "  ===== $t"
    out="$(docker run --rm --network host --security-opt seccomp=unconfined \
      -e KAFKA_HEAP_OPTS='-Xms64m -Xmx256m' \
      -v "$KAFKA_CFG":/tmp/client.properties:ro \
      "$KAFKA_ADMIN_IMAGE" \
      kafka-topics.sh --bootstrap-server 10.67.51.8:9092 \
        --command-config /tmp/client.properties --describe --topic "$t" 2>&1)"
    if grep -q 'message.timestamp.type=LogAppendTime' <<<"$out"; then
      pass "$t: LogAppendTime"
    else
      fail "$t: 未确认 LogAppendTime（或 topic/权限不可用）"
      printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
    fi
  done
else
  warn "缺少 kafka-client.properties 或 Kafka Admin 镜像，跳过 topic describe"
fi

echo "-- BKN Trace core DSN Secret --"
if kubectl -n "$NS" get secret bkn-trace-core-mariadb >/dev/null 2>&1; then
  dsn_b64="$(kubectl -n "$NS" get secret bkn-trace-core-mariadb -o jsonpath='{.data.dsn}' 2>/dev/null)"
  if [[ -n "$dsn_b64" ]]; then
    # 只解析库名，不打印 DSN/口令。
    dsn_db="$(printf '%s' "$dsn_b64" | base64 -d 2>/dev/null | sed 's#.*/##; s#?.*##')"
    if [[ "$dsn_db" == "bkn_trace" ]]; then
      pass "bkn-trace-core-mariadb.dsn 指向 bkn_trace"
    else
      # 不打印 dsn_db：口令里若含 / 或 ?，解析结果可能夹带口令片段。
      fail "bkn-trace-core-mariadb.dsn 目标库不是 bkn_trace（不打印 DSN）"
    fi
  else
    fail "bkn-trace-core-mariadb 缺 dsn key"
  fi
else
  fail "缺少 bkn-trace-core-mariadb Secret（外置 RDS 必需）"
fi

echo "-- MariaDB --"
DB_PW="${BKN_DB_PASSWORD:-}"
if [[ -z "$DB_PW" && -t 0 ]]; then
  read -rsp 'MariaDB 口令（openbkn，直接回车跳过）: ' DB_PW; echo
fi
if [[ -n "$DB_PW" ]] && docker image inspect bkn-migrate:0.1.5 >/dev/null 2>&1; then
  dbs="$(docker run --rm --network host -e MYSQL_PWD="$DB_PW" bkn-migrate:0.1.5 \
    mysql -h 10.67.51.9 -P 3306 -u openbkn -N -B \
    -e "SHOW DATABASES LIKE 'bkn_%';" 2>/dev/null || true)"
  for db in bkn_trace bkn_audit; do
    if printf '%s\n' "$dbs" | grep -qx "$db"; then
      pass "数据库存在: $db"
    else
      fail "数据库不可见或不存在: $db"
    fi
  done
  fmt="$(docker run --rm --network host -e MYSQL_PWD="$DB_PW" bkn-migrate:0.1.5 \
    mysql -h 10.67.51.9 -P 3306 -u openbkn -N -B \
    -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='openbkn' AND table_name='t_object_metric_definition';" 2>/dev/null || true)"
  case "$fmt" in
    0) echo "  t_object_metric_definition 尚未创建（升级前正常；schema 迁移后应为 1）" ;;
    1) pass "t_object_metric_definition 已存在（schema 迁移完成）" ;;
    *) warn "t_object_metric_definition 查询结果异常: ${fmt:-<query failed>}" ;;
  esac
  grants="$(docker run --rm --network host -e MYSQL_PWD="$DB_PW" bkn-migrate:0.1.5 \
    mysql -h 10.67.51.9 -P 3306 -u openbkn -N -B \
    -e "SHOW GRANTS FOR CURRENT_USER();" 2>/dev/null || true)"
  for db in safe bkn_trace bkn_audit deploy; do
    if printf '%s\n' "$grants" | grep -q "\`$db\`\.\*"; then
      pass "openbkn 已有 $db.* 授权"
    else
      fail "openbkn 缺少 $db.* 授权"
    fi
  done

  # data-migrator 的 databases 清单还包含 safe；external 模式不会自动创建。
  safe_db="$(docker run --rm --network host -e MYSQL_PWD="$DB_PW" bkn-migrate:0.1.5 \
    mysql -h 10.67.51.9 -P 3306 -u openbkn -N -B \
    -e "SHOW DATABASES LIKE 'safe';" 2>/dev/null || true)"
  if printf '%s\n' "$safe_db" | grep -qx safe; then
    pass "数据库存在: safe"
  else
    fail "数据库不可见或不存在: safe（data-migrator 必需）"
  fi

  # external 模式下 data-migrator 只校验 deploy 库和两张管控表，不会自动创建。
  deploy_db="$(docker run --rm --network host -e MYSQL_PWD="$DB_PW" bkn-migrate:0.1.5 \
    mysql -h 10.67.51.9 -P 3306 -u openbkn -N -B \
    -e "SHOW DATABASES LIKE 'deploy';" 2>/dev/null || true)"
  if printf '%s\n' "$deploy_db" | grep -qx deploy; then
    pass "数据库存在: deploy"
  else
    fail "数据库不可见或不存在: deploy（external 模式必需）"
  fi
  deploy_tables="$(docker run --rm --network host -e MYSQL_PWD="$DB_PW" bkn-migrate:0.1.5 \
    mysql -h 10.67.51.9 -P 3306 -u openbkn -N -B \
    -e "SHOW TABLES FROM deploy LIKE 't_schema_migration%';" 2>/dev/null || true)"
  for t in t_schema_migration_task t_schema_migration_history; do
    if printf '%s\n' "$deploy_tables" | grep -qx "$t"; then
      pass "deploy.$t 存在"
    else
      fail "deploy.$t 不存在（external 模式 data-migrator 会拒绝启动）"
    fi
  done
else
  warn "未提供 MariaDB 口令或 bkn-migrate 镜像缺失，跳过数据库检查"
fi
unset DB_PW

# ---------------------------------------------------------------- 7 汇总
hr "7. 汇总"
echo "FAIL=$FAIL  WARN=$WARN"
if [[ "$FAIL" -gt 0 ]]; then
  echo "存在 FAIL，先修复再进入维护窗口。"
  exit 1
fi
echo "没有 FAIL；WARN 项按 runbook 逐条确认。"
