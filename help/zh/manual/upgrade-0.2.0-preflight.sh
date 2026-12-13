#!/usr/bin/env bash
# BKN Foundry 0.1.5 -> 0.2.0 升级 · 只读预检
#
# 全部是读操作：ls / cat / kubectl get / SELECT / kafka describe。
# 不创建 Secret、不创建/修改 topic、不改任何集群对象、不打印口令。
#
# 用法（master1 上）：
#   scp help/zh/manual/upgrade-0.2.0-preflight.sh master1:/root/
#   ssh master1 'OPENBKN_TRACE_KAFKA_ADMIN_IMAGE=<带 kafka-topics.sh 的镜像> \
#     bash /root/upgrade-0.2.0-preflight.sh 2>&1 | tee /tmp/bkn-0.2.0-preflight.txt'
#   也接受 KAFKA_ADMIN_IMAGE；两者等价。sudo 场景用 sudo env ... 或 sudo -E。
#
# 数据库检查会提示输入 MariaDB 口令（不回显）；也可预先 export BKN_DB_PASSWORD。
# 非交互执行且未提供 BKN_DB_PASSWORD 时，跳过数据库检查。

set -u

CFG="/opt/bkn-foundry/my-config.yaml"
DEPLOY_020="/opt/bkn-foundry/deploy-0.2.0"
CHARTS_DIR="/opt/bkn-charts"
NS="openbkn"
KAFKA_ADMIN_IMAGE="${KAFKA_ADMIN_IMAGE:-${OPENBKN_TRACE_KAFKA_ADMIN_IMAGE:-}}"
FAIL=0
WARN=0

hr()   { printf '\n========== %s ==========\n' "$1"; }
pass() { printf '  [ OK ] %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; WARN=$((WARN + 1)); }
fail() { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }
have() { if command -v "$1" >/dev/null 2>&1; then echo "  $1 -> $(command -v "$1")"; else echo "  $1 -> MISSING"; fi; }

# 读取 my-config.yaml 的二级 section（如 mq / rds / redis）
cfg_section() {
  [[ -f "$CFG" ]] || return 0
  sed -n "/^  $1:/,/^  [a-z]/p" "$CFG"
}

# 去掉值两端的单/双引号
strip_quotes() {
  sed -e "s/^[[:space:]]*//" -e "s/[[:space:]]*$//" \
      -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//'
}

mq_section="$(cfg_section mq)"
rds_section="$(cfg_section rds)"
redis_section="$(cfg_section redis)"

mq_user="$(printf '%s\n' "$mq_section" | awk '/^      username:/{print $2; exit}' | strip_quotes)"
mq_password="$(printf '%s\n' "$mq_section" | awk '/^      password:/{sub(/^[^:]*:[[:space:]]*/, ""); print; exit}' | strip_quotes)"
mq_mechanism="$(printf '%s\n' "$mq_section" | awk '/^      mechanism:/{print $2; exit}' | strip_quotes)"
mq_host="$(printf '%s\n' "$mq_section" | awk '/^    mqHost:/{print $2; exit}' | strip_quotes)"
mq_port="$(printf '%s\n' "$mq_section" | awk '/^    mqPort:/{print $2; exit}')"
rds_host="$(printf '%s\n' "$rds_section" | awk '/^    host:/{print $2; exit}' | strip_quotes)"
rds_port="$(printf '%s\n' "$rds_section" | awk '/^    port:/{print $2; exit}')"
rds_user="$(printf '%s\n' "$rds_section" | awk '/^    user:/{print $2; exit}' | strip_quotes)"
rds_db="$(printf '%s\n' "$rds_section" | awk '/^    database:/{print $2; exit}' | strip_quotes)"
redis_user="$(printf '%s\n' "$redis_section" | awk '/^      username:/{print $2; exit}' | strip_quotes)"

# 0.2.0 安装器的 Kafka Admin Job 默认镜像：image.registry + bitnami/kafka:3.9.0-debian-12-r10
image_registry="$(awk '/^image:/{f=1} f&&/^  registry:/{print $2; exit}' "$CFG" 2>/dev/null | strip_quotes)"
KAFKA_ADMIN_IMAGE="${KAFKA_ADMIN_IMAGE:-}"
if [[ -z "$KAFKA_ADMIN_IMAGE" && -n "$image_registry" ]]; then
  KAFKA_ADMIN_IMAGE="${image_registry%/}/bitnami/kafka:3.9.0-debian-12-r10"
fi

# ---------------------------------------------------------------- 1 主机
hr "1. 主机"
date
hostname -f 2>/dev/null || hostname
uname -r
echo "cpu cores: $(nproc)"
free -h | head -2
echo "-- 磁盘 --"
df -h / /var/lib/docker /opt 2>/dev/null

# ---------------------------------------------------------------- 2 工具链
hr "2. 工具链"
for t in kubectl helm docker git curl awk sed grep; do have "$t"; done
echo "-- 版本 --"
kubectl version --short 2>&1 | head -4
helm version --short 2>/dev/null
docker --version 2>/dev/null
python3 --version 2>/dev/null
echo "-- bkn-migrate:0.1.5（kn_proxy_outbox 运行环境）--"
if docker image inspect bkn-migrate:0.1.5 >/dev/null 2>&1; then
  pass "bkn-migrate:0.1.5 存在"
else
  warn "bkn-migrate:0.1.5 不存在；按 0.1.5 runbook P1.3 重建"
fi
echo "-- Kafka Admin 镜像 --"
echo "  resolved image: ${KAFKA_ADMIN_IMAGE:-<none>}"
if [[ -z "$KAFKA_ADMIN_IMAGE" ]]; then
  warn "未设置 KAFKA_ADMIN_IMAGE，且配置里没有 image.registry；无法推断安装器默认镜像"
elif docker image inspect "$KAFKA_ADMIN_IMAGE" >/dev/null 2>&1; then
  pass "Kafka Admin 镜像本机存在: $KAFKA_ADMIN_IMAGE"
else
  warn "本机没有 $KAFKA_ADMIN_IMAGE；确认可调度节点能拉取（安装器 Job 会用它）"
fi

# ---------------------------------------------------------------- 3 部署根
hr "3. 部署根 /opt/bkn-foundry"
ls -la /opt/bkn-foundry 2>/dev/null
echo "-- 配置文件 --"
if [[ -f "$CFG" ]]; then
  ls -l "$CFG"
  pass "配置文件存在"
else
  fail "缺少 $CFG"
fi
echo "-- 配置内容（口令已脱敏）--"
if [[ -f "$CFG" ]]; then
  awk '
    {
      line = $0
      if (match(line, /^[[:space:]]*[A-Za-z0-9_.-]*([Pp]assword|[Ss]ecret|[Tt]oken)[A-Za-z0-9_.-]*[[:space:]]*:/)) {
        rest = substr(line, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", rest)
        tmp = rest
        gsub(/["\047]/, "", tmp)          # 去掉引号后再判断是否为空
        sub(/[[:space:]]+$/, "", tmp)
        if (tmp != "") {
          sub(/:[[:space:]]*.*/, ": <REDACTED>", line)
        }
      }
      print line
    }
  ' "$CFG"
fi
echo "-- MQ 凭据存在性（不打印值）--"
[[ -n "$mq_user" ]] && pass "mq.username = ${mq_user}" || warn "mq.username 未解析到"
[[ -n "$mq_password" ]] && pass "mq.password 非空" || warn "mq.password 为空或未解析到"
echo "  mq.mechanism = ${mq_mechanism:-<empty>}"
echo "  mq.host:port = ${mq_host:-<empty>}:${mq_port:-<empty>}"
echo "-- RDS / Redis --"
echo "  rds.host:port = ${rds_host:-<empty>}:${rds_port:-<empty>}"
echo "  rds.user/db   = ${rds_user:-<empty>} / ${rds_db:-<empty>}"
echo "  redis.user    = ${redis_user:-<empty>}"

echo "-- openbkn-deploy v0.2.0 --"
if [[ -d "$DEPLOY_020" ]]; then
  pass "$DEPLOY_020 存在"
  git -C "$DEPLOY_020" describe --tags --always 2>/dev/null
else
  fail "$DEPLOY_020 不存在（按 runbook 3.2 clone openbkn-deploy v0.2.0）"
fi
if [[ -f "$DEPLOY_020/release-manifests/0.2.0/openbkn.yaml" ]]; then
  pass "0.2.0 release manifest 存在"
else
  fail "缺少 $DEPLOY_020/release-manifests/0.2.0/openbkn.yaml"
fi
if [[ -d "$DEPLOY_020/scripts/upgrades/0.2.0/kn_proxy_outbox" ]]; then
  pass "kn_proxy_outbox 工具存在"
else
  fail "缺少 $DEPLOY_020/scripts/upgrades/0.2.0/kn_proxy_outbox"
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

echo "-- openbkn 工作负载 --"; kubectl -n "$NS" get deploy,sts,po -o wide 2>&1
echo "-- pods 非 Running --"
kubectl -n "$NS" get pods --field-selector=status.phase!=Running 2>&1
echo "-- PVC --"; kubectl -n "$NS" get pvc 2>&1
echo "-- Ingress --"
kubectl -n "$NS" get ingress -o custom-columns='NAME:.metadata.name,CLASS:.spec.ingressClassName' 2>&1
echo "-- class-443 的 Ingress（应为空）--"
kubectl -n "$NS" get ingress -o jsonpath='{range .items[?(@.spec.ingressClassName=="class-443")]}{.metadata.name}{"\n"}{end}' 2>&1
echo "-- 自定义入口是否已有 permission-requests --"
if kubectl -n "$NS" get ingress hw-public-openbkn.changhong.com-443 \
    -o jsonpath='{.spec.rules[*].http.paths[*].path}' 2>/dev/null | grep -q '/api/safe/v1/permission-requests'; then
  pass "自定义 Ingress 已含 permission-requests"
else
  warn "自定义 Ingress 缺 /api/safe/v1/permission-requests（装后按 runbook 5.1 补）"
fi

# ---------------------------------------------------------------- 5 Helm
hr "5. Helm"
helm -n "$NS" list 2>&1
echo "-- release 历史（看 revision / 是否有 0.2.x）--"
for r in $(helm -n "$NS" list -q 2>/dev/null); do
  echo "===== $r"
  helm -n "$NS" history "$r" --max 6 2>&1
done

# ---------------------------------------------------------------- 6 手工补丁与 Secret
hr "6. 手工补丁 / Secret"
echo "-- hostAliases（升级后会丢）--"
for d in mf-model-manager mf-model-api; do
  printf '  %-20s ' "$d"
  kubectl -n "$NS" get deploy "$d" \
    -o jsonpath='{.spec.template.spec.hostAliases}' 2>/dev/null; echo
done
echo "-- sandbox 手工对象 --"
kubectl -n "$NS" get secret s3fs-passwd sandbox-secrets 2>&1
kubectl -n "$NS" get networkpolicy sandbox-executor-egress-site 2>&1
echo "-- Trace/Evidence Secret --"
kubectl -n "$NS" get secret | grep -E 'trace|evidence|audit' 2>/dev/null || echo "  (无匹配)"

echo "-- bkn-trace-evidence-kafka --"
if kubectl -n "$NS" get secret bkn-trace-evidence-kafka >/dev/null 2>&1; then
  u="$(kubectl -n "$NS" get secret bkn-trace-evidence-kafka -o jsonpath='{.data.username}' 2>/dev/null)"
  p="$(kubectl -n "$NS" get secret bkn-trace-evidence-kafka -o jsonpath='{.data.password}' 2>/dev/null)"
  if [[ -n "$u" && -n "$p" ]]; then
    pass "bkn-trace-evidence-kafka 存在且有 username/password"
  else
    fail "bkn-trace-evidence-kafka 存在但缺 username 或 password"
  fi
else
  fail "缺少 bkn-trace-evidence-kafka；按 runbook 3.4 创建（密码用 mq.auth.password）"
fi
if kubectl -n resource get secret kafka-sasl >/dev/null 2>&1; then
  echo "  resource/kafka-sasl 存在（安装器也可从中复制凭据）"
else
  echo "  resource/kafka-sasl 不存在（外置 Kafka 的预期情况）"
fi

# ---------------------------------------------------------------- 7 0.2.0 chart
hr "7. 0.2.0 chart"
if [[ -f "$DEPLOY_020/release-manifests/0.2.0/openbkn.yaml" ]]; then
  pairs="$(awk '
    /^releases:/ {r=1; next}
    r && /^  [A-Za-z0-9_-]+:/ {rel=$1; sub(":","",rel); chart=""; next}
    r && /^    chart:/ {chart=$2; if (rel!="" && chart!="") print rel, chart}
  ' "$DEPLOY_020/release-manifests/0.2.0/openbkn.yaml")"
  total=0; missing=0
  while read -r rel chart; do
    [[ -z "$rel" ]] && continue
    total=$((total + 1))
    tgz="$CHARTS_DIR/${chart}-0.2.0.tgz"
    if [[ -f "$tgz" ]]; then
      echo "  [ OK ] $rel -> $(basename "$tgz")"
    else
      echo "  [FAIL] $rel -> 缺 $(basename "$tgz")"
      missing=$((missing + 1)); FAIL=$((FAIL + 1))
    fi
  done <<< "$pairs"
  echo "  合计 $total 个 release，缺 $missing 个 chart"
else
  warn "无 manifest，跳过 chart 检查"
fi

# ---------------------------------------------------------------- 8 Kafka topic
hr "8. Kafka topic"
bootstrap="${mq_host}:${mq_port}"
echo "  bootstrap = $bootstrap"
if [[ -z "$KAFKA_ADMIN_IMAGE" ]]; then
  warn "没有可用的 Kafka Admin 镜像，跳过 topic 检查"
elif ! docker image inspect "$KAFKA_ADMIN_IMAGE" >/dev/null 2>&1; then
  warn "本机没有 $KAFKA_ADMIN_IMAGE，跳过 topic 检查"
elif [[ -z "$mq_user" ]]; then
  warn "mq.username 未解析到，跳过 topic 检查"
elif [[ -z "$mq_password" ]]; then
  warn "mq.password 未解析到，跳过 topic 检查"
else
  kafka_props="$(mktemp)"
  chmod 600 "$kafka_props"
  trap 'rm -f "$kafka_props"' EXIT
  # 用 printf 逐行写，避免 heredoc 展开把口令里的 $ / \ / ` 吃掉
  {
    printf '%s\n' 'security.protocol=SASL_PLAINTEXT'
    printf 'sasl.mechanism=%s\n' "${mq_mechanism:-PLAIN}"
    printf 'sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="%s" password="%s";\n' \
      "$mq_user" "$mq_password"
  } > "$kafka_props"

  for topic in openbkn.evidence.v1 openbkn.audit.v1; do
    echo "----- $topic"
    if docker run --rm --network host -v "$kafka_props":/tmp/client.properties:ro \
        "$KAFKA_ADMIN_IMAGE" \
        kafka-topics.sh --bootstrap-server "$bootstrap" \
          --command-config /tmp/client.properties --describe --topic "$topic" \
          >/tmp/kafka-describe.out 2>&1; then
      cfg_out="$(docker run --rm --network host -v "$kafka_props":/tmp/client.properties:ro \
          "$KAFKA_ADMIN_IMAGE" \
          kafka-configs.sh --bootstrap-server "$bootstrap" \
            --command-config /tmp/client.properties \
            --describe --entity-type topics --entity-name "$topic" 2>&1)"
      if grep -q 'message.timestamp.type=LogAppendTime' <<<"$cfg_out"; then
        pass "$topic 存在且 LogAppendTime"
      elif grep -qiE 'authorization|authentication|exception' <<<"$cfg_out"; then
        fail "$topic 无权 DescribeConfigs；检查 $mq_user 的 ACL"
        grep -iE 'authorization|authentication|exception' <<<"$cfg_out" | head -5
      else
        fail "$topic 的 topic 级配置里没有 message.timestamp.type=LogAppendTime；若依赖 broker 默认值，以安装器的有效配置检查为准"
        grep -iE 'message.timestamp.type|config' <<<"$cfg_out" | head -5
      fi
    else
      if grep -qiE 'does not exist|unknown topic|UnknownTopicOrPartition' /tmp/kafka-describe.out; then
        warn "$topic 不存在（安装器可尝试创建；需 CreateTopics 权限）"
      elif grep -qiE 'authorization|authentication|SaslAuthentication|TopicAuthorization' /tmp/kafka-describe.out; then
        fail "$topic describe 被拒绝（认证/授权失败）；检查 username/password 与 ACL"
      else
        warn "$topic 不存在或无权 describe（安装器可尝试创建；需 CreateTopics 权限）"
      fi
      grep -iE 'error|exception|authoriz|does not exist|unknown topic' /tmp/kafka-describe.out | head -8
    fi
  done
  rm -f "$kafka_props"
  trap - EXIT
fi

# ---------------------------------------------------------------- 9 数据库（只读）
hr "9. 数据库（只读）"
DB_PW="${BKN_DB_PASSWORD:-}"
if [[ -z "$DB_PW" ]]; then
  if [[ -t 0 ]]; then
    read -rsp 'MariaDB 口令（openbkn，回车跳过）: ' DB_PW; echo
  fi
fi
if [[ -z "$DB_PW" || -z "$rds_host" ]]; then
  warn "跳过数据库检查（未提供口令或未解析到 rds.host）"
else
  if command -v mariadb >/dev/null 2>&1; then
    mysql_bin="mariadb"
    db_exec() { MYSQL_PWD="$DB_PW" "$mysql_bin" -h "$rds_host" -P "${rds_port:-3306}" -u "${rds_user:-openbkn}" --batch --raw -e "$1" 2>&1; }
  elif command -v mysql >/dev/null 2>&1; then
    mysql_bin="mysql"
    db_exec() { MYSQL_PWD="$DB_PW" "$mysql_bin" -h "$rds_host" -P "${rds_port:-3306}" -u "${rds_user:-openbkn}" --batch --raw -e "$1" 2>&1; }
  elif docker image inspect bkn-migrate:0.1.5 >/dev/null 2>&1; then
    db_exec() { docker run --rm --network host -e MYSQL_PWD="$DB_PW" bkn-migrate:0.1.5 \
      mariadb -h "$rds_host" -P "${rds_port:-3306}" -u "${rds_user:-openbkn}" --batch --raw -e "$1" 2>&1; }
  else
    db_exec() { echo "no mysql client"; }
  fi

  echo "-- 迁移账本（每服务最新版本；task 表没有 f_version/f_status）--"
  db_exec "SELECT f_service_name, f_installed_version, f_target_version, f_script_file_name FROM deploy.t_schema_migration_task ORDER BY f_service_name;" | head -40

  echo "-- 最近迁移历史（history 表才有 f_version/f_status）--"
  db_exec "SELECT f_service_name, f_version, f_status, f_script_file_name, f_create_time FROM deploy.t_schema_migration_history ORDER BY f_id DESC LIMIT 50;" | head -60

  echo "-- 旧 Evidence outbox 存量（本次不迁移，仅留档）--"
  db_exec "SELECT COUNT(*) AS bkn_backend_trace_outbox FROM openbkn.bkn_backend_trace_outbox;" | head -5
  db_exec "SELECT COUNT(*) AS ontology_query_trace_outbox FROM openbkn.ontology_query_trace_outbox;" | head -5

  echo "-- 运行中的 Vega 任务（应为 0）--"
  db_exec "SELECT 'build' AS kind, COUNT(*) AS n FROM openbkn.t_build_task WHERE f_status IN ('running','stopping') UNION ALL SELECT 'discover', COUNT(*) FROM openbkn.t_discover_task WHERE f_status IN ('running','stopping') UNION ALL SELECT 'semantic', COUNT(*) FROM openbkn.t_semantic_understanding_task WHERE f_status IN ('running','stopping');" | head -10

  unset MYSQL_PWD DB_PW
  echo "(口令已从环境清除)"
fi

# ---------------------------------------------------------------- 10 汇总
hr "10. 汇总"
echo "FAIL=$FAIL WARN=$WARN"
if [[ "$FAIL" -gt 0 ]]; then
  echo "存在 FAIL：先按上面的提示补齐，再进维护窗口。"
  exit 2
fi
if [[ "$WARN" -gt 0 ]]; then
  echo "没有 FAIL，但有 WARN：确认每一条都能接受后再进窗口。"
  exit 1
fi
echo "全部通过。"
exit 0
