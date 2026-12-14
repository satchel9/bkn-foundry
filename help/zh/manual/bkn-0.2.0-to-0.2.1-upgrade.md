# BKN Foundry 0.2.0 → 0.2.1 升级 Runbook（测试环境）

> 适用：`master1` 的 `openbkn` namespace，当前 0.2.0（2026-12-13 已完成
> 0.1.5 → 0.2.0）；MariaDB / Redis / Kafka / OpenSearch 全部外置；复用
> `nginx-hw-public` ingress。
>
> **本次范围决定**
>
> - **跳过 beta `bkn-project`**：0.2.1 manifest 里有 17 个 release，本地副本
>   删掉 `bkn-project` 后按 16 个安装。它在 0.2.2 会被移除，跳过可避免 5Gi
>   PVC、外部 MariaDB 账号和 bkn-project 服务/表清理；bkn-agent 的 0.2.1
>   迁移仍会 seed 五个 `bkn-project-*` Agent，0.2.2 前按发布说明决定是否删除。
> - **Object Metrics V1 历史迁移**：先 dry-run 审报告，确认无冲突后 apply；
>   旧指标表不删除。
> - 测试环境仍**不备份 MariaDB / OpenSearch**；schema 迁移和 Object Metrics
>   写入不可回退。生产环境必须恢复备份流程。

---

## 0. 当前现场（2026-12-13，0.2.0 升级完成后）

| 项 | 值 |
| --- | --- |
| Kubernetes | v1.23.14（低于官方最低 1.24，已知风险） |
| Helm | 3.12.3 |
| 当前版本 | 0.2.0，16 个 release |
| 镜像仓库 | `swr.cn-east-3.myhuaweicloud.com/openbkn-ai` |
| MariaDB / OpenSearch / Kafka / Redis | 外置：`10.67.51.9:3306` / `10.67.51.9:9200` / `10.67.51.8:9092` / `10.67.51.9:6379` |
| StorageClass | 无默认 SC；已有 `bkn-safe-postgres-data`、`bkn-sample-studio-state-pv` |
| Kafka topics | `openbkn.evidence.v1`、`openbkn.audit.v1` 均为 `LogAppendTime` |
| `bkn-trace-evidence-kafka` Secret | 已存在，username/password 与 `my-config.yaml` 一致 |
| 外部 DB 授权 | `openbkn` 已对 `openbkn` / `safe` / `deploy` / `bkn_trace` / `bkn_audit` 有权限 |
| 自定义入口 | `hw-public-openbkn.changhong.com-443` 与 `-443-studio` 已含 0.2.0 路径 |
| bkn-sample-studio PVC | `bkn-sample-studio-state` 已 Bound |
| master1 Python | 3.6.8（安装器仍需本文 3.5 的本地补丁） |

---

## 1. 0.2.1 相对 0.2.0 的变更

| 变更 | 影响 |
| --- | --- |
| manifest 17 个 release，新增 beta `bkn-project` | 本次跳过 release；安装 16 个。注意 `core-data-migrator` 仍会执行 bkn-project 的 schema 迁移，在 `openbkn` 库建 `t_bkn_project_*` 表，属预期 |
| Object Metrics V1 | 新增 schema `t_object_metric_definition`；旧对象指标需手工 dry-run → apply |
| Chart 声明 `/api/bkn-backend/v2`、`/api/ontology-query/v2` | 自定义 host ingress 要补这两条；0.2.1 社区镜像未注册 v2 object-metric 路由，实际返回后端 Gin 404（不是 nginx 404），保留路径无害 |
| bkn-agent public ingress | 0.2.1 Chart 实际只声明 5 条路径（`metric-design/executions`、`executions`、`me/agents`、`networks`、`admin/agents`）；Chart 默认 `class-443`，本环境关闭 Chart ingress，改由自定义 host ingress 暴露 |
| `publicIngress.className` / `publicIngress.enabled` | 0.2.1 新配置键；本环境 `enabled: false`，`className: nginx-hw-public` 仅作对照 |
| `observability.admissionBudget` | 新增 Collector 指标端点和四项阈值；旧配置要显式补 |
| Trace 控制协议换代 | server / publisher / Collector / Chart 必须同代一起升级；无旧客户端兼容层 |
| System Audit consumer/publisher | 完整安装启用；继续使用 `bkn_audit` 和 `bkn-trace-evidence-kafka` |
| Trace 滚动更新 | Trace 用 `RollingUpdate`（maxUnavailable 0 / maxSurge 1）；Vega 仍是 `Recreate`，需要维护窗口 |

---

## 2. 预检（窗口前完成）

```bash
scp help/zh/manual/upgrade-0.2.1-preflight.sh master1:/root/
ssh master1 'OPENBKN_TRACE_KAFKA_ADMIN_IMAGE=<带 kafka-topics.sh 的镜像> \
  bash /root/upgrade-0.2.1-preflight.sh 2>&1 | tee /tmp/bkn-0.2.1-preflight.txt'
```

脚本只读：不建 Secret、不改 topic、不写数据库、不打印口令。重点看：

- 当前 16 个 release 全部 `deployed` 0.2.0，无 CrashLoop / Pending；
- 0.2.1 deploy 目录、manifest、16 个 chart 和 `object_metrics_v1` 工具存在；
- 本地 `openbkn-no-bkn-project.yaml` 是 16 个 release，且不含 `bkn-project`；
- `my-config-0.2.1.yaml` 已含 `publicIngress.enabled: false`、`publicIngress.className: nginx-hw-public` 和四项 admission 阈值；
- 0.2.1 安装器脚本已打 Python 3.6 补丁（无 `capture_output=True` / `text=True`）；
- Kafka Secret、两个 topic 的 `LogAppendTime`；
- `bkn_trace` / `bkn_audit` 库存在，`openbkn` 有授权；`bkn-trace-core-mariadb` Secret 存在且 `dsn` 指向 `bkn_trace`；
- `bkn-sample-studio-state` PVC Bound；
- 磁盘空间和 Python 3.6 补丁备份。

任何 FAIL 先处理，不要进入维护窗口。

> **2026-12-13 22:10 预检结果**：`FAIL=0 WARN=8`。8 个 WARN 分别是
> K8s 1.23、API ingress 缺 2 条 v2 路径、agent ingress 缺 5 条 bkn-agent
> 路径；后 7 条都安排在 §4.6 装后补，不是阻塞项。注意 v2 路径在 0.2.1
> 社区镜像下是空路由，验收按“请求到达后端”判断，不按 401/403 判断。
> `bkn-trace-core-mariadb` DSN、`safe`/`deploy` 库及两张管控表、Kafka
> Secret 用户名、两个 PVC 均已通过。

---

## 3. 准备（不停机）

### 3.1 工作目录与留档

```bash
export W=/var/lib/docker/bkn-upgrade-0.2.1
mkdir -p "$W"/{reports,backup}
chmod 700 "$W"

cp -a /opt/bkn-foundry/my-config.yaml "$W/backup/my-config-before-0.2.1.yaml"

helm -n openbkn list -o json > "$W/backup/helm-list-before.json"
for r in $(helm -n openbkn list -q -n openbkn); do
  helm -n openbkn history "$r" -o json > "$W/backup/helm-history-$r.json"
  helm -n openbkn get values "$r" -a -o yaml > "$W/backup/helm-values-$r.yaml"
done

kubectl -n openbkn get ingress -o yaml > "$W/backup/ingress-before.yaml"
kubectl -n openbkn get secret -o yaml > "$W/backup/secrets-before.yaml"
chmod 600 "$W/backup/secrets-before.yaml"
kubectl get pv -o yaml > "$W/backup/pv-before.yaml"
kubectl -n openbkn get pvc -o yaml > "$W/backup/pvc-before.yaml"
```

### 3.2 准备 openbkn-deploy v0.2.1

官方 `openbkn-ai/deploy` 的 `v0.2.1` tag。本地已打包为
`openbkn-deploy-v0.2.1.tar.gz`（解压后目录名就是 `deploy-0.2.1/`）：

```bash
# 在你自己的机器上执行；master1 用你的 SSH 别名/地址替换
scp openbkn-deploy-v0.2.1.tar.gz master1:/tmp/

# master1 上执行
cd /opt/bkn-foundry
tar -xzf /tmp/openbkn-deploy-v0.2.1.tar.gz
DEPLOY_021=/opt/bkn-foundry/deploy-0.2.1
CHARTS_021=/opt/bkn-charts-0.2.1

test -d "$DEPLOY_021"
ls "$DEPLOY_021/release-manifests/0.2.1/openbkn.yaml"
ls -d "$DEPLOY_021/scripts/upgrades/0.2.1/object_metrics_v1"
mkdir -p "$CHARTS_021"
```

包完整性（可选）：

```bash
sha256sum /tmp/openbkn-deploy-v0.2.1.tar.gz
# 3db9ca52821ab71da9bcbc66e3f331ccbad10561df6a15aa6da07a8ea6a8cb6e
```

> 不要用 0.2.0 的 `deploy-0.2.0` 目录改文件来伪装 0.2.1；安装器、manifest、
> chart 版本和 Object Metrics 脚本必须来自同一份 v0.2.1 包。

### 3.3 生成本地 manifest（跳过 bkn-project）

```bash
cd "$DEPLOY_021"
cp release-manifests/0.2.1/openbkn.yaml \
   release-manifests/0.2.1/openbkn-no-bkn-project.yaml

# 先确认 bkn-project 是 manifest 的最后一项，避免 sed 误删后续内容
tail -n 5 release-manifests/0.2.1/openbkn.yaml

# bkn-project 是最后一项；删除它及其子块
sed -i '/^  bkn-project:$/,$d' \
  release-manifests/0.2.1/openbkn-no-bkn-project.yaml

# 期望 16；且没有 bkn-project
awk '
  /^releases:/ {inrel=1; next}
  inrel && /^[^[:space:]]/ {inrel=0}
  inrel && /^  [a-z][a-z0-9-]*:$/ {n++}
  END {print n+0}
' release-manifests/0.2.1/openbkn-no-bkn-project.yaml
grep -n 'bkn-project' \
  release-manifests/0.2.1/openbkn-no-bkn-project.yaml || echo "bkn-project skipped"
```

> 不要修改原始的 `openbkn.yaml`。安装、下载和预检都显式使用
> `openbkn-no-bkn-project.yaml`，保留原始 manifest 供对照。

### 3.4 0.2.1 配置

复制一份专用配置，避免覆盖 0.2.0 的现场：

```bash
cp -a /opt/bkn-foundry/my-config.yaml /opt/bkn-foundry/my-config-0.2.1.yaml
chmod 600 /opt/bkn-foundry/my-config-0.2.1.yaml
```

在文件末尾追加（如果已有同名块则合并，不要重复 key）：

```yaml
publicIngress:
  # 关闭 Chart 自带的 hostless ingress；改由 §4.6 的 host-bound ingress 暴露
  # bkn-agent 的 5 条路径。保留 className 作为对照，避免以后误开成 class-443。
  enabled: false
  className: nginx-hw-public

observability:
  admissionBudget:
    profile: default
    collectorMetricsEndpoint: http://otelcol-contrib:8888/metrics
    opensearchCapacityThreshold: "0.90"
    opensearchHeapThreshold: "0.90"
    collectorQueueThreshold: "0.90"
    storagePoolThreshold: "0.90"
```

说明：

- `publicIngress.enabled=false`：0.2.1 的 bkn-agent Chart 默认会生成一个没有
  `host` 的 ingress。本集群的 `openbkn.changhong.com` 已有 host-bound server
  block，hostless 规则不会兜底该域名；同时它会在 `nginx-hw-public` 的其他
  host 上暴露这些路径。因此关闭 Chart ingress，统一由 §4.6 的自定义 host
  ingress 接管。
- `publicIngress.className` 仅作对照；如果以后重新启用 Chart ingress，必须是
  `nginx-hw-public`，不能落到 Chart 默认的 `class-443`。
- 四项阈值必须是 `(0, 1]` 内的有限数值；留空会让依赖 admission budget 的
  配置读取/启用请求不可用。
- `collectorMetricsEndpoint` 指向内置 `otelcol-contrib` 的指标端口；本环境沿用
  Chart 默认地址。

检查：

```bash
grep -n -A8 '^publicIngress:' /opt/bkn-foundry/my-config-0.2.1.yaml
grep -n -A10 '^observability:' /opt/bkn-foundry/my-config-0.2.1.yaml
```

### 3.5 安装器补丁（Python 3.6 / Helm 3.12 / gateway label）

0.2.1 安装器仍可能使用 Python 3.7+ 的
`subprocess.run(capture_output=True, text=True)`。先备份再打补丁：

```bash
cd "$DEPLOY_021"
tar czf /tmp/deploy-0.2.1-scripts-before-py36-patch.tar.gz scripts

find scripts -name '*.py' -type f -print0 | xargs -0 sed -i \
  -e 's/capture_output=True/stdout=subprocess.PIPE, stderr=subprocess.PIPE/g' \
  -e 's/, text=True/, universal_newlines=True/g'

# 期望无输出
grep -rn 'capture_output=True\|, text=True' scripts --include='*.py' || true

# 主机侧实际会调用的脚本必须能被 Python 3.6 解析；不要编译 upgrades/ 下
# 在容器里跑的脚本。
python3 -m py_compile \
  scripts/lib/audit_consumer.py \
  scripts/lib/audit_helm_render.py \
  scripts/lib/install_status.py \
  scripts/lib/helm_json.py \
  scripts/openbkn_workloads.py
```

`python3 -m py_compile` 在 `scripts/upgrades/0.2.1/object_metrics_v1/` 等目录
报错可以忽略：Object Metrics 在 `bkn-migrate:0.1.5`（Python 3.9）容器里运行。

**Helm 3.12.3 补丁**：0.2.1 安装器的 sandbox 预检使用
`helm install ... --dry-run=client --hide-secret`，这两个参数分别需要 Helm
3.13+ / 3.15+。本环境保留 Helm 3.12.3，先把两处改成 `helm upgrade --install
... --dry-run`：

```bash
cp scripts/services/openbkn.sh /tmp/openbkn.sh.before-helm312-patch
grep -n 'dry-run=client\|hide-secret' scripts/services/openbkn.sh
# 手工把两处：
#   helm install "${helm_args[@]:2}" --dry-run=client --hide-secret -o json
# 改成：
#   helm upgrade --install "${helm_args[@]:2}" --dry-run -o json
# 改完确认无输出：
grep -n 'dry-run=client\|hide-secret' scripts/services/openbkn.sh \
  || echo "OK: Helm 3.12 patch applied"
```

**gateway label 补丁**：sandbox 发现 ingress controller 时默认查
`app.kubernetes.io/name=ingress-nginx`，本集群 controller 的 label 是
`app.kubernetes.io/name=ingress-nginx-hw-public`。把查询改成可由环境变量覆盖：

```bash
cp scripts/services/openbkn.sh /tmp/openbkn.sh.before-gateway-label-patch
# 把：
#   -l app.kubernetes.io/name=ingress-nginx,app.kubernetes.io/component=controller
# 改成：
#   -l "${SANDBOX_GATEWAY_LABEL_SELECTOR:-app.kubernetes.io/name=ingress-nginx,app.kubernetes.io/component=controller}"
```

安装时 export：

```bash
export SANDBOX_GATEWAY_LABEL_SELECTOR='app.kubernetes.io/name=ingress-nginx-hw-public,app.kubernetes.io/component=controller'
```

### 3.6 下载 16 个 chart

使用自定义 manifest（已去掉 bkn-project）下载；不要拉 `bkn-project`：

```bash
cd "$DEPLOY_021"

bash ./deploy.sh \
  --config=/opt/bkn-foundry/my-config-0.2.1.yaml \
  openbkn download \
  --version=0.2.1 \
  --version_file="$DEPLOY_021/release-manifests/0.2.1/openbkn-no-bkn-project.yaml" \
  --charts_dir="$CHARTS_021"
```

如果 `--version` 与 `--version_file` 冲突，只保留 `--version_file`；manifest 已钉住
各 chart 版本。下载后确认 `$CHARTS_021` 里是 16 个 `.tgz`，且没有
`bkn-project-*.tgz`：

```bash
ls "$CHARTS_021"/*.tgz | wc -l    # 期望 16
ls "$CHARTS_021"/bkn-project-*.tgz 2>/dev/null \
  && echo "UNEXPECTED: bkn-project chart downloaded" \
  || echo "OK: no bkn-project chart"
```

### 3.7 静态 PV：bkn-sample-studio 内置 MariaDB 需要 5Gi

`bkn-project` 已跳过，但 0.2.1 的 `bkn-sample-studio` Chart 新增了一个**内置
MariaDB**（`bkn-sample-database` StatefulSet），PVC `data-bkn-sample-database-0`
请求 5Gi、`storageClass: ""`。本集群没有默认 StorageClass，必须提前创建
5Gi 静态 PV，否则 Helm `--wait` 会卡在 Pending，release 进入 `pending-upgrade`。

在 node5 上准备目录：

```bash
mkdir -p /var/lib/docker/bkn-sample-database
chmod 777 /var/lib/docker/bkn-sample-database
```

创建 PV（示例节点是 node5；按实际节点改 `values` 和 `path`）：

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: bkn-sample-database-pv
spec:
  accessModes: [ReadWriteOnce]
  capacity:
    storage: 5Gi
  local:
    path: /var/lib/docker/bkn-sample-database
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: [node5]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  volumeMode: Filesystem
```

```bash
kubectl apply -f /root/bkn-sample-database-pv.yaml
kubectl get pv bkn-sample-database-pv
```

升级前确认 0.2.0 的两个 PVC/PV 仍 `Bound`：

```bash
kubectl -n openbkn get pvc bkn-safe-postgres-data bkn-sample-studio-state
kubectl get pv bkn-safe-postgres-pv bkn-sample-studio-state-pv
```

### 3.8 Kafka 检查（沿用 0.2.0）

两个 topic 和 Secret 已经存在；升级前再确认一次：

```bash
kubectl -n openbkn get secret bkn-trace-evidence-kafka
# 用附录 A 的方法 describe：
# Configs 必须是 message.timestamp.type=LogAppendTime
```

需要重新生成 `client.properties` 时，用
`help/zh/manual/bkn-0.1.5-to-0.2.0-upgrade.md` 附录 A 的脚本；不要打印口令。

---

## 4. 维护窗口执行

### 4.1 停任务

- 停 Vega 构建/发现/语义理解任务；
- 停 Agent 会话；
- 禁用定时行动/调度。

### 4.2 安装 0.2.1（跳过 bkn-project）

建议在 `tmux` / `screen` 里执行，避免 SSH 断线中断 Helm：

```bash
tmux new -s bkn-021   # 已有会话则 tmux attach -t bkn-021

cd /opt/bkn-foundry/deploy-0.2.1
# 让 tee 不吞掉 deploy.sh 的失败码；管道退出码取 deploy.sh。
set -o pipefail

export KAFKA_ADMIN_IMAGE='swr.cn-east-3.myhuaweicloud.com/openbkn-ai/bitnami/kafka:3.9.0-debian-12-r10'
export SANDBOX_GATEWAY_LABEL_SELECTOR='app.kubernetes.io/name=ingress-nginx-hw-public,app.kubernetes.io/component=controller'

OPENBKN_SKIP_PLATFORM_BOOTSTRAP=true \
OPENBKN_SKIP_DATA_SERVICES_BUNDLE=true \
OPENBKN_TRACE_KAFKA_ADMIN_IMAGE="$KAFKA_ADMIN_IMAGE" \
OPENBKN_TRACE_KAFKA_SECRET=bkn-trace-evidence-kafka \
OPENBKN_TRACE_KAFKA_SASL_MECHANISM=PLAIN \
OPENBKN_TRACE_TOPIC_PARTITIONS=1 \
OPENBKN_TRACE_TOPIC_REPLICATION_FACTOR=1 \
  bash ./deploy.sh \
    --config=/opt/bkn-foundry/my-config-0.2.1.yaml \
    openbkn install \
    --version=0.2.1 \
    --version_file=/opt/bkn-foundry/deploy-0.2.1/release-manifests/0.2.1/openbkn-no-bkn-project.yaml \
    --charts_dir=/opt/bkn-charts-0.2.1 \
    --access_address=https://openbkn.changhong.com \
    2>&1 | tee "/var/lib/docker/bkn-upgrade-0.2.1/upgrade-$(date +%Y%m%d-%H%M%S).log"
```

注意：

- 本地 chart 路径是 `--wait --timeout=600s`；迁移超时先看 Job 日志，不要盲目重跑。
- 安装器先跑 Kafka Admin Job 和 `core-data-migrator`，再进入 release 循环。
- `agent-observability` 的 Trace 控制协议换代要求 server、publisher、Collector、
  Chart 同代；不要只升级其中一个 release。
- 如果 `agent-observability` 报 `Access denied ... bkn_audit`，按 0.2.0 runbook
  §3.10 检查授权后删除 CrashLoop Pod，再重跑安装。
- `SANDBOX_GATEWAY_LABEL_SELECTOR` 是本地补丁引入的覆盖变量；不设置会报
  “Expected one HTTP ingress controller Service”。
- 如果 `bkn-sample-studio` 卡在 `pending-upgrade`，先看
  `kubectl -n openbkn get pvc data-bkn-sample-database-0` 是否 Pending；
  确认 §3.7 的 5Gi PV 已 Bound。恢复：
  `helm -n openbkn rollback bkn-sample-studio 1 --wait --timeout=300s`，
  然后重跑安装。

### 4.3 硬闸：0.2.1 schema 迁移完成

```bash
kubectl -n openbkn get job core-data-migrator-job -o wide
kubectl -n openbkn logs job/core-data-migrator-job --tail=200
```

预期 `Completed`，无迁移错误。确认 `openbkn.t_object_metric_definition` 已创建：

```bash
read -rsp 'MariaDB 口令（openbkn）: ' DB_PW; echo; export DB_PW
docker run --rm --network host bkn-migrate:0.1.5 \
  mysql -h 10.67.51.9 -P 3306 -u openbkn -p"$DB_PW" openbkn \
  -e "SHOW TABLES LIKE 't_object_metric_definition';"
unset DB_PW
```

没有这张表就不要执行 Object Metrics 迁移。

> **社区镜像限制**：0.2.1 社区版 `bkn-backend` 不注册 object-metric 路由
> （`RegisterObjectMetricRoutes` 只在付费镜像组装时调用），v1/v2 都返回
> Gin `404 page not found`。迁移仍会写入 `t_object_metric_definition`，供
> 付费镜像/后续版本使用；社区版 Studio 的对象指标页面不可用（API 404），
> §5.2 的对象指标 UI 冒烟可跳过。

### 4.4 Object Metrics V1（dry-run → apply）

先用 `bkn-migrate:0.1.5`（Python 3.9 + pymysql）跑 dry-run。报告名带时间戳：

```bash
export W=/var/lib/docker/bkn-upgrade-0.2.1
REPORT="object-metrics-dryrun-$(date +%Y%m%d-%H%M%S).json"

read -rsp 'MariaDB 口令（openbkn）: ' DB_PW; echo; export DB_PW

docker run --rm --network host \
  -v /opt/bkn-foundry/deploy-0.2.1/scripts/upgrades/0.2.1/object_metrics_v1:/app:ro \
  -v "$W/reports":/reports \
  -w /app \
  -e HOME=/reports \
  -e PYTHONDONTWRITEBYTECODE=1 \
  -e BKN_DB_HOST=10.67.51.9 -e BKN_DB_PORT=3306 -e BKN_DB_USER=openbkn \
  -e BKN_DB_NAME=openbkn -e BKN_DB_PASSWORD="$DB_PW" \
  bkn-migrate:0.1.5 \
  python3 migrate_object_metrics.py --report "/reports/$REPORT"

unset DB_PW
echo "报告：$W/reports/$REPORT"
```

审报告：

- 所有旧指标应有明确迁移状态；
- `manual_review` 必须是可解释的少数项（单位/时间策略/ID 冲突）；
- 不允许出现脚本自身错误或连接失败；
- 旧指标表不会被删除或修改。

没有阻塞项后 apply：

```bash
read -rsp 'MariaDB 口令（openbkn）: ' DB_PW; echo; export DB_PW

docker run --rm --network host \
  -v /opt/bkn-foundry/deploy-0.2.1/scripts/upgrades/0.2.1/object_metrics_v1:/app:ro \
  -v "$W/reports":/reports \
  -w /app \
  -e HOME=/reports \
  -e PYTHONDONTWRITEBYTECODE=1 \
  -e BKN_DB_HOST=10.67.51.9 -e BKN_DB_PORT=3306 -e BKN_DB_USER=openbkn \
  -e BKN_DB_NAME=openbkn -e BKN_DB_PASSWORD="$DB_PW" \
  bkn-migrate:0.1.5 \
  python3 migrate_object_metrics.py --report "/reports/object-metrics-apply-$(date +%Y%m%d-%H%M%S).json" --apply

unset DB_PW
```

> apply 使用单事务；失败会回滚本批。`already_exists` 表示目标链已存在；
> 部分存在/ID 冲突会停在 `manual_review`，不要强行重复 apply。

### 4.5 硬闸：release 全部到 0.2.1

```bash
helm -n openbkn list
kubectl -n openbkn get pods -o wide
```

预期 16 个 release 全部 `deployed`、0.2.1；没有 `bkn-project`；所有 Pod
`Running`/`Completed`。任何 Pending/CrashLoop 先处理，不要进入入口补丁。

### 4.6 补齐自定义 Ingress

0.2.1 需要补齐：

| 路径 | 后端 | 说明 |
| --- | --- | --- |
| `/api/bkn-backend/v2` | `bkn-backend-svc:13014` | Chart 声明；社区镜像返回后端 404 |
| `/api/ontology-query/v2` | `ontology-query-svc:13018` | Chart 声明；社区镜像返回后端 404 |
| `/api/bkn-agent/v1/metric-design/executions` | `bkn-agent:30800` | 0.2.1 实际路径 |
| `/api/bkn-agent/v1/executions` | `bkn-agent:30800` | 0.2.1 实际路径 |
| `/api/bkn-agent/v1/me/agents` | `bkn-agent:30800` | 0.2.1 实际路径 |
| `/api/bkn-agent/v1/networks` | `bkn-agent:30800` | 0.2.1 实际路径 |
| `/api/bkn-agent/v1/admin/agents` | `bkn-agent:30800` | 0.2.1 实际路径；`adminAgentsEnabled=true` |

> **只加 0.2.1 实际存在的 5 条 bkn-agent 路径。** `business-knowledge/executions`
> 和 `whatif` 是 0.3.0 才加入的，0.2.1 Chart 没有声明，提前加只会得到 404。
> 以实际 Chart 的 `templates/public-ingress.yaml` 为准；后端服务名/端口以
> `kubectl -n openbkn get svc bkn-agent` 为准。
>
> 本 runbook 在 §3.4 设置了 `publicIngress.enabled=false`，所以安装后
> **不应**出现 Chart 生成的 `bkn-agent-metric-design` hostless ingress；
> bkn-agent 的路径只由下面这份 host-bound ingress 暴露。
>
> `me/agents`、`networks` 是前缀路径，裸前缀本身 404；实际子路径（如
> `/me/agents/studio_smart_qa/setting`、`/networks/network-1/agents/...`）
> 应返回 401/403。`metric-design/executions`、`executions` 用 POST 验收。

> 0.2.1 社区镜像未注册 v2 object-metric 路由；这两条路径按 Chart 声明保留，
> HTTP 验收时后端返回 Gin `404 page not found`（`Content-Type: text/plain`）
> 是预期，不是 nginx 404。`/api/bkn-backend/v1/health` 应 200。

**v2 路径**追加到现有的 `hw-public-openbkn.changhong.com-443`：

```yaml
          - path: /api/bkn-backend/v2
            pathType: ImplementationSpecific
            backend: { service: { name: bkn-backend-svc, port: { number: 13014 } } }

          - path: /api/ontology-query/v2
            pathType: ImplementationSpecific
            backend: { service: { name: ontology-query-svc, port: { number: 13018 } } }
```

**bkn-agent 路径单独放一份 ingress**，带上 Chart 的 SSE 注解。不要塞进 API
ingress：`proxy-buffering: off` 是 location 级注解，会影响那份 ingress 的
所有 API 路径。

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: hw-public-openbkn.changhong.com-443-agent
  namespace: openbkn
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "false"
    nginx.ingress.kubernetes.io/proxy-buffering: "off"
    nginx.ingress.kubernetes.io/proxy-read-timeout: "180"
    nginx.ingress.kubernetes.io/proxy-body-size: "2048m"
spec:
  ingressClassName: nginx-hw-public
  tls:
    - hosts:
        - openbkn.changhong.com
      secretName: changhong.com
  rules:
    - host: openbkn.changhong.com
      http:
        paths:
          - path: /api/bkn-agent/v1/metric-design/executions
            pathType: Prefix
            backend: { service: { name: bkn-agent, port: { number: 30800 } } }
          - path: /api/bkn-agent/v1/executions
            pathType: Prefix
            backend: { service: { name: bkn-agent, port: { number: 30800 } } }
          - path: /api/bkn-agent/v1/me/agents
            pathType: Prefix
            backend: { service: { name: bkn-agent, port: { number: 30800 } } }
          - path: /api/bkn-agent/v1/networks
            pathType: Prefix
            backend: { service: { name: bkn-agent, port: { number: 30800 } } }
          - path: /api/bkn-agent/v1/admin/agents
            pathType: Prefix
            backend: { service: { name: bkn-agent, port: { number: 30800 } } }
```

把这份 ingress 追加到 `/root/openbkn-entry-tls.yaml`，然后 apply：

```bash
kubectl apply -f /root/openbkn-entry-tls.yaml

# 确认 Chart 的 hostless ingress 没有生成（publicIngress.enabled=false 生效）
if kubectl -n openbkn get ingress bkn-agent-metric-design >/dev/null 2>&1; then
  echo "WARN: Chart hostless ingress 仍存在，检查 my-config-0.2.1.yaml 的 publicIngress.enabled"
else
  echo "OK: Chart hostless ingress 未生成"
fi

# 逐条确认 0.2.1 路径已落到 host-bound ingress
paths_of() {
  kubectl -n openbkn get ingress "$1" \
    -o jsonpath='{range .spec.rules[*].http.paths[*]}{.path}{"\n"}{end}' 2>/dev/null
}
for p in /api/bkn-backend/v2 /api/ontology-query/v2; do
  paths_of hw-public-openbkn.changhong.com-443 | grep -qx "$p" \
    && echo "OK $p" || echo "MISSING $p"
done
for p in \
  /api/bkn-agent/v1/metric-design/executions \
  /api/bkn-agent/v1/executions \
  /api/bkn-agent/v1/me/agents \
  /api/bkn-agent/v1/networks \
  /api/bkn-agent/v1/admin/agents; do
  paths_of hw-public-openbkn.changhong.com-443-agent | grep -qx "$p" \
    && echo "OK $p" || echo "MISSING $p"
done
```

live/manual diff（把三份自定义 ingress 合并对比；live 里还会出现 install-status
等其它 ingress 的路径，只关注我们三份里缺的）：

```bash
kubectl -n openbkn get ingress -o jsonpath='{range .items[*]}{range .spec.rules[*].http.paths[*]}{.path}{" -> "}{.backend.service.name}{":"}{.backend.service.port.number}{"\n"}{end}{end}' | sort -u > /tmp/live-021.txt
kubectl -n openbkn get ingress \
  hw-public-openbkn.changhong.com-443 \
  hw-public-openbkn.changhong.com-443-studio \
  hw-public-openbkn.changhong.com-443-agent \
  -o jsonpath='{range .items[*]}{range .spec.rules[*].http.paths[*]}{.path}{" -> "}{.backend.service.name}{":"}{.backend.service.port.number}{"\n"}{end}{end}' | sort -u > /tmp/mine-021.txt
diff /tmp/live-021.txt /tmp/mine-021.txt
```

只出现在 live 的路径 = 自定义 ingress 还缺；补进文件后再 apply。

### 4.7 装后检查

```bash
kubectl -n openbkn get pods -o wide
kubectl -n openbkn get deploy bkn-backend bkn-agent ontology-query agent-observability
kubectl -n openbkn get job core-data-migrator-job

# 16 个 release、没有 bkn-project、没有 Chart hostless ingress
helm -n openbkn list
helm -n openbkn status bkn-project >/dev/null 2>&1 \
  && echo "UNEXPECTED: bkn-project release exists" \
  || echo "OK: no bkn-project release"
kubectl -n openbkn get ingress bkn-agent-metric-design >/dev/null 2>&1 \
  && echo "UNEXPECTED: chart hostless ingress exists" \
  || echo "OK: chart hostless ingress absent"

for d in mf-model-manager mf-model-api; do
  kubectl -n openbkn get deploy "$d" -o jsonpath='{.spec.template.spec.hostAliases}{"\n"}'
done

kubectl -n openbkn get secret s3fs-passwd sandbox-secrets
kubectl -n openbkn get networkpolicy sandbox-executor-egress-site

# bkn-sample-studio 的 baseURL 必须是本环境实际的 controller Service
kubectl -n openbkn get deploy bkn-sample-studio \
  -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' \
  | grep BKN_BASE_URL
```

如果 `BKN_BASE_URL` 仍是 Chart 默认的
`http://ingress-nginx-controller.ingress-nginx.svc.cluster.local`，用
`--reuse-values` 只覆盖 `baseURL`：

```bash
helm -n openbkn upgrade bkn-sample-studio /opt/bkn-charts-0.2.1/bkn-sample-studio-0.2.1.tgz \
  --reuse-values \
  --set-string baseURL=http://ingress-nginx-hw-public-controller.ingress-nginx.svc:80 \
  --wait --timeout=300s
```

`mf-*` 的 hostAliases 如果还在，不需要 patch；不在则按 0.2.0 runbook §5.2 回填。

---

## 5. 验收

### 5.1 Kafka / Evidence / Audit

- 两个 topic 仍为 `LogAppendTime`；
- `agent-observability` 日志无 Kafka/Evidence/Audit 错误；
- 做一次真实操作（修改知识网络描述、提交权限申请或执行一次 Agent 调用），
  在 Studio 的 Trace/审计页面能看到新记录；
- System Audit 查询能看到事件，不返回 `audit_consumer_not_configured`。

0.1.5 遗留的 `record integrity ... failed-call target context` 固定积压仍会出现，
按 0.2.0 runbook §5.3 的过滤命令忽略，不要删除重试行。

### 5.2 入口与功能

- `/api/bkn-backend/v1/health` 返回 200；`/api/bkn-backend/v2`、
  `/api/ontology-query/v2` 的请求已到达后端（社区镜像返回 Gin
  `404 page not found`，`Content-Type: text/plain`；不是 nginx HTML 404）；
- Studio 登录、知识网络、Cypher、Agent 问答/图探索正常；
- bkn-agent 路径按前缀验收：
  `POST /api/bkn-agent/v1/metric-design/executions`、
  `POST /api/bkn-agent/v1/executions` 返回 401/403；
  `GET /api/bkn-agent/v1/me/agents/studio_smart_qa/setting`、
  `GET /api/bkn-agent/v1/networks/network-1/agents/studio_smart_qa/setting`
  返回 401/403；`/api/bkn-agent/v1/admin/agents` 返回 401/403；
  裸前缀 `/me/agents`、`/networks` 404 是正常的；
  `/api/bkn-agent/v1/chat` 应保持 404（未暴露）；
- 模型工厂测试连接、文件上传、sandbox/Function 执行；
- 样例服务刷新正常；
- `install-status` 页面仍为 200；
- 对象指标 UI：社区镜像不可用（API 404）；如使用付费镜像再测。

### 5.3 CLI

```bash
npm i -g @openbkn/bkn-sdk@0.2.1
openbkn --version
```

---

## 6. 回退（没有数据库备份，能力有限）

- schema 迁移、Object Metrics apply 一旦执行，不能用 `helm rollback` 还原数据。
- Helm 回退只恢复 Kubernetes 资源；Trace 控制协议要求 server/publisher/
  Collector/Chart 成组回退，不能只回退一个 release。
- `bkn-project` release 本次未安装；migrator 建的 `t_bkn_project_*` 表会保留，
  不影响 0.2.0 运行，0.2.2 后可按发布说明清理。
- 回退前记录目标/当前镜像 digest、迁移版本和 Object Metrics 报告；不要删除
  `deploy.t_schema_migration_task` 或迁移记录。

---

## 7. 风险清单

1. **K8s 1.23.14**：低于官方最低 1.24；Chart 渲染预检必做。
2. **bkn-project 跳过**：manifest 删除必须只发生在本地副本；不要动原始
   lockfile。`core-data-migrator` 的 0.2.1 服务清单仍包含 bkn-project，会在
   `openbkn` 库建 `t_bkn_project_*` 表；这是预期副作用，不要为了“干净”去改
   migrator 的 `--service` 列表。bkn-agent 仍会 seed `bkn-project-*` Agent，
   0.2.2 前按发布说明处理。
3. **Object Metrics 迁移**：必须先完成 0.2.1 schema；`manual_review` 不得强行
   apply。0.2.1 社区镜像不注册 object-metric 路由，迁移数据只对付费镜像/
   后续版本有用；不要用 v1/v2 的 404 判断迁移失败。
4. **bkn-agent public ingress**：0.2.1 Chart 只有 5 条路径；本 runbook 关闭
   Chart 的 hostless ingress（`publicIngress.enabled=false`），由自定义
   host-bound `-443-agent` ingress 接管。不要按 main/0.3.0 的 7 条路径加
   `business-knowledge/executions`、`whatif`。
5. **v2 路径**：Chart 声明 v2，但 0.2.1 社区镜像没有注册 v2 路由；漏加
   不是当前社区版的主要风险，保留路径即可。验收看请求是否到达后端，不要
   把 Gin 404 当成 nginx 404。
6. **Trace 协议换代**：server、publisher、Collector、Chart 必须同代升级；
   维护窗口内不要只升级单个服务。
7. **admission budget 阈值**：留空会让 Trace/Evidence 的预算读取不可用；
   四项都填 `(0, 1]`。
8. **外部 DB 授权**：`bkn_audit` / `bkn_trace` 仍需有效；缺权限会让
   agent-observability CrashLoop。
9. **Python 3.6**：0.2.1 安装器仍需本文 3.5 的本地补丁。
10. **没有数据库备份**：本次按测试环境要求不备份；生产必须先备份。
11. **自定义 ingress 不在 Helm 里**：`/root/openbkn-entry-tls.yaml` 由人工维护，
    Helm 升级不会更新它；每次升级后都要按 §4.6 做路径检查和 live diff。
12. **`bkn-trace-core-mariadb` Secret**：外置 MariaDB 必须有该 Secret，且 `dsn`
    的库名是固定的 `bkn_trace`；缺失或指错库会让安装在 release 循环前失败。
13. **bkn-sample-studio 内置 MariaDB**：0.2.1 Chart 新增 5Gi PVC
    `data-bkn-sample-database-0`，无默认 StorageClass 时必须预建静态 PV；
    否则 Helm 会 `pending-upgrade`。升级后用 `--reuse-values` 把 `baseURL`
    改成本环境实际的 `ingress-nginx-hw-public-controller.ingress-nginx.svc:80`。

---

## 8. 本次执行记录（2026-12-14）

- 安装最终完成：16 个 release 全部 0.2.1；`bkn-sample-studio` 最终 revision 4
  `deployed`（首次安装因 sample DB PVC Pending 卡在 `pending-upgrade`，
  回滚后创建 PV 再装成功）；`core-data-migrator-job` Completed；所有 Pod
  Running/Completed；三个 PVC Bound。
- Helm 3.12.3：sandbox 预检的 `--dry-run=client` / `--hide-secret` 不兼容，
  按 §3.5 本地补丁改成 `helm upgrade --install ... --dry-run`。
- sandbox gateway：controller Service label 是
  `app.kubernetes.io/name=ingress-nginx-hw-public`，按 §3.5 的
  `SANDBOX_GATEWAY_LABEL_SELECTOR` 覆盖后发现
  `BKN_BASE_URL=http://ingress-nginx-hw-public-controller.ingress-nginx.svc:80`。
- `bkn-sample-studio`：0.2.1 内置 MariaDB 需要 5Gi 静态 PV；首次安装卡在
  `pending-upgrade`，回滚后创建 `bkn-sample-database-pv`（node5）再装成功。
  安装后把 `baseURL` 从
  `http://ingress-nginx-controller.ingress-nginx.svc.cluster.local` 改为
  `http://ingress-nginx-hw-public-controller.ingress-nginx.svc:80`。
- Object Metrics：dry-run 28 条，10 条 migrate、18 条 manual_review
  （15 条非恒定条件、3 条未知条件字段）；apply 后
  `t_object_metric_definition` 10 条 published。社区镜像不暴露 object-metric
  API，v1/v2 均为 Gin 404。
- Ingress：API ingress 补 2 条 v2 路径；新增 `-443-agent` 5 条 bkn-agent
  前缀路径；Chart hostless ingress 未生成。`/api/bkn-backend/v1/health` 200；
  bkn-agent 子路径 401；`/chat` 404；`/studio` 301 到 `/studio/`；
  `install-status` 200。
- UI：Studio 可访问；样例刷新、模型工厂、sandbox/Function、审计记录
  均已确认通过。

---

## 附录 A：Object Metrics 脚本位置

```bash
ls /opt/bkn-foundry/deploy-0.2.1/scripts/upgrades/0.2.1/object_metrics_v1/
# migrate_object_metrics.py  README.zh.md  test_migrate_object_metrics.py
```

脚本用 `BKN_DB_*` 直连外部 MariaDB 时不需要 Helm/kubectl；本 runbook 的容器命令
已经显式传入 `BKN_DB_*`。

---

## 附录 B：本地 manifest 跳过 bkn-project

```bash
cd /opt/bkn-foundry/deploy-0.2.1
cp release-manifests/0.2.1/openbkn.yaml release-manifests/0.2.1/openbkn-no-bkn-project.yaml
sed -i '/^  bkn-project:$/,$d' release-manifests/0.2.1/openbkn-no-bkn-project.yaml

awk '
  /^releases:/ {inrel=1; next}
  inrel && /^[^[:space:]]/ {inrel=0}
  inrel && /^  [a-z][a-z0-9-]*:$/ {n++}
  END {print n+0}
' release-manifests/0.2.1/openbkn-no-bkn-project.yaml
# 期望 16
grep -n 'bkn-project' release-manifests/0.2.1/openbkn-no-bkn-project.yaml || echo "skipped"
```

安装、下载和预检都显式使用这份副本；原始 `openbkn.yaml` 保持不动。
