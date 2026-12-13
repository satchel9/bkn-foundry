# BKN Foundry 0.1.5 → 0.2.0 升级 Runbook（测试环境）

> 适用：`master1` 的 `openbkn` namespace，升级前 0.1.5（2026-12-13 已升至
> 0.2.0）；MariaDB / Redis / Kafka / OpenSearch 全部外置；复用
> `nginx-hw-public` ingress。目标：先升到 0.2.0，验证稳定后再按单独方案升 0.2.1。
>
> **测试环境例外（不要照搬到生产）**
>
> - 按需求，本次**不备份 MariaDB 和 OpenSearch**。数据库 DDL、
>   `kn_proxy_outbox` 初始化和任何数据转换都不可回退。
> - 本次**跳过历史数据转换**（`historical_trace_data`）。该工具假定集群内有
>   `resource/mariadb-*` Pod，并通过 `kubectl exec` 读 SQL；本部署 MariaDB 外置，
>   工具无法直接运行。测试环境数据不重要，接受「0.1.5 的历史日志 / Trace /
>   Evidence 在 0.2.0 不可见，新数据正常」。
> - 本次**跳过 `evidence_outbox_to_kafka`**。旧 outbox 里的 Evidence 不会桥接到
>   Kafka；测试环境可接受。
> - 生产环境必须恢复 MariaDB 备份、OpenSearch 快照和历史数据转换流程。

---

## 0. 当前现场与执行结果（2026-12-13）

| 项 | 值 |
| --- | --- |
| Kubernetes | v1.23.14（低于官方最低 1.24，已知风险） |
| Helm | 3.12.3（满足 ≥ 3.10） |
| 升级前版本 | 0.1.5，15 个 release（2026-12-13 已升至 0.2.0） |
| 镜像仓库 | `swr.cn-east-3.myhuaweicloud.com/openbkn-ai` |
| MariaDB / OpenSearch / Kafka / Redis | 外置：`10.67.51.9:3306` / `10.67.51.9:9200` / `10.67.51.8:9092` / `10.67.51.9:6379` |
| StorageClass | 无默认 SC；手工静态 PV：`bkn-safe-postgres-data`、`bkn-sample-studio-state-pv` |
| `bkn-trace-evidence-kafka` Secret | 升级前已创建（username/password 与 `my-config.yaml` 一致） |
| Kafka Admin 镜像 | 安装器默认按 `image.registry` 拼出 `bitnami/kafka:3.9.0-debian-12-r10`；建议显式设置 `OPENBKN_TRACE_KAFKA_ADMIN_IMAGE` 并预拉 |
| Kafka topics | `openbkn.evidence.v1`、`openbkn.audit.v1` 已创建，均确认 `message.timestamp.type=LogAppendTime`（2026-12-13） |
| OpenSearch snapshot repository | 空（本次不备份，跳过） |
| master1 Python | 3.6.8（不能跑需要 3.10+ 的工具；本 runbook 用容器） |
| `/var/lib/docker` 可用空间 | 177G，充足 |
| 现有 0.2.0 升级工具 | `/opt/bkn-foundry/deploy/scripts/upgrades/0.2.0/` 只有 `archive_operation_audit`，**缺 `kn_proxy_outbox`**；从 openbkn-deploy v0.2.0 取 |

> **2026-12-13 执行结果**：16 个 release 全部 `deployed`、0.2.0；
> `core-data-migrator-job` `Completed`；`kn_proxy_outbox` apply 完成
> （8 个 mapping，`verify` 三项全 0）；`install-status` 页面与自定义 ingress
> 已补齐。执行中新增的外部依赖/兼容处理见 3.10、3.11、4.5、5.0、5.1、5.3。

---

## 1. 0.2.0 相对 0.1.5 的部署变更

| 变更 | 影响 |
| --- | --- |
| 16 个 release（新增 `bkn-sample-studio`） | 需要额外镜像；`openbkn-samples` namespace 由 Chart 管理 |
| 数据库 schema 迁移 | `core-data-migrator` 的 pre-upgrade hook 执行 |
| `kn_proxy_outbox`（必需，停机） | 停 `bkn-backend`，初始化 published/planned snapshot；不做会影响知识网络发布/同步 |
| Evidence / Audit 改用 Kafka | 需要 `openbkn.evidence.v1`、`openbkn.audit.v1` 两个 topic 和 `bkn-trace-evidence-kafka` Secret |
| agent-observability Core 改 MariaDB | 安装器准备 `bkn-trace-core-mariadb`，并启用 projection |
| 行级权限 / 权限申请 | 新增 ingress 路径 `/api/safe/v1/permission-requests`，自定义 host ingress 要补 |
| sandbox REST gateway 配置 | 安装器自动发现入口；外置 MinIO 的两个手工 Secret 继续保留 |
| 历史数据转换 | **本 runbook 跳过**（外置 MariaDB 不兼容工具 + 测试数据不重要） |

---

## 2. P0 勘察（窗口前完成）

> 一键只读预检：`help/zh/manual/upgrade-0.2.0-preflight.sh`。它只做
> `kubectl get` / `helm history` / Kafka `--describe` / 只读 SQL，不创建
> Secret 或 topic、不改任何对象、不打印口令。用法见脚本头注释。
>
> 2026-12-13 在本集群的基线：初始 FAIL=4（`deploy-0.2.0`、0.2.0 manifest、
> `kn_proxy_outbox`、`bkn-trace-evidence-kafka` 缺失，都是第 3 节要补的准备工作）。
> 补齐后 16:15 预检 `FAIL=0`，剩余 WARN 是 K8s 1.23 和 `permission-requests`
> ingress（装后补）。Kafka 两个 topic 已于当天创建并确认 `LogAppendTime`；
> 一次性 Job 实测 `kafka-topics.sh --version` 输出 `3.9.0`，安装器路径不受
> clone3 影响。宿主机 `docker run` 需要 `--security-opt seccomp=unconfined`
> （见 2.1）。DB 基线为 0.1.5 schema，outbox 存量 11,440 / 421，Vega 运行中任务 0。

### 2.1 Kafka（本跳最大的外部依赖）

> **Kafka Admin 镜像不是 broker。** 0.2.0 安装器会起一个一次性 Kubernetes
> Job，用镜像里的 `kafka-topics.sh` / `kafka-configs.sh` 连接你的外置 Kafka，
> 创建或校验 topic。外置 Kafka 没有可复用的内置 broker 镜像；安装器默认把
> `image.registry` + `bitnami/kafka:3.9.0-debian-12-r10` 拼成镜像地址。
> 推荐显式设置 `OPENBKN_TRACE_KAFKA_ADMIN_IMAGE` 指向已预拉的同一镜像，
> 避免窗口内从意外 registry 拉取。

> **本机已知问题：宿主机 Docker 的 seccomp 拦截 `clone3`。** 2026-12-13 预检时
> `kafka-topics.sh` 启动后立刻退出，日志为：
>
> ```
> Failed to start thread "GC Thread#0" - pthread_create failed (EPERM) ...
> # Cannot create worker GC thread. Out of system resources.
> ```
>
> 这不是密码/ACL/内存问题：Docker 20.10.8 的默认 seccomp profile 没有放行
> `clone3`，默认返回 EPERM；Bitnami 镜像基于 Debian 12（glibc 2.34+），
> `pthread_create` 走 `clone3`，拿到 EPERM 后不会回退到 `clone`，JVM 因此无法
> 创建 GC 线程。Docker 20.10.10 起把 `clone3` 改为返回 ENOSYS，glibc 才会回退；
> 也可以在运行 CLI 时加 `--security-opt seccomp=unconfined` 绕过。
>
> 另一个连带问题：Kafka CLI 以镜像内的非 root 用户（uid 1001）运行。挂载的
> `client.properties` 若是 root 所有且 600，会报
> `java.nio.file.AccessDeniedException`。预检脚本已改用 700 的私有目录 + 644
> 的文件；手工命令也要 `chmod 644`（父目录 700 仍能挡住本机其他用户）。
>
> **是否影响安装器，要看 Pod 的实际 seccomp**：安装器的 Kafka Admin Job 是
> Kubernetes Pod，模板没有设置 `seccompProfile`；dockershim 理论上会传
> `seccomp=unconfined`，但集群若使用 cri-dockerd 或运行时行为不同，仍可能套用
> Docker 默认 profile。预检第 4 节会打印 kubelet 运行时、各节点
> `seccompDefault` 和样例 Pod 的 `SecurityOpt`；样例只作启发式（老 Pod 可能
> 显示 `null`，不代表新建 Pod 的行为），以一次性 Job 的实测结果为准。
>
> 预检脚本已加 `--security-opt seccomp=unconfined`、小堆和
> `kafka-topics.sh --version` 冒烟；手工命令见附录 A。单独验证 JVM：
>
> ```bash
> docker run --rm --security-opt seccomp=unconfined \
>   -e KAFKA_HEAP_OPTS='-Xms32m -Xmx96m' <KAFKA_ADMIN_IMAGE> \
>   kafka-topics.sh --version
> ```

如需确认安装器路径，用一次性 Job 实测（会创建并删除 `openbkn` 里的 Job，
需窗口前执行）：

```bash
KAFKA_ADMIN_IMAGE='<与 OPENBKN_TRACE_KAFKA_ADMIN_IMAGE 相同的镜像>'
JOB="kafka-admin-smoke-$(date +%s)"
kubectl -n openbkn create job "$JOB" \
  --image="$KAFKA_ADMIN_IMAGE" -- kafka-topics.sh --version
kubectl -n openbkn wait --for=condition=complete "job/$JOB" --timeout=120s || true
kubectl -n openbkn logs "job/$JOB"
kubectl -n openbkn delete job "$JOB"
```

- 日志打印 `3.9.0`：安装器 Job 正常，按原计划升级。
- 日志出现 `pthread_create failed (EPERM)`：安装器 Job 会失败。二选一：
  1. 在 `deploy-0.2.0` 的两个 Job 模板里给 Pod 加
     `securityContext.seccompProfile.type: Unconfined`
     （`scripts/lib/trace_kafka_topic_job.py`、`scripts/lib/audit_kafka_topic_job.py`），
     升级前留 diff；
  2. 换一个 glibc < 2.34 的 Kafka Admin 镜像（例如 Debian 11 的
     `bitnami/kafka`），确认其 `kafka-topics.sh` 能连 3.9 broker。

> **2026-12-13 本集群验证结果：** 一次性 Job 输出 `3.9.0`，确认安装器路径
> （Kubernetes Pod）不受 clone3 影响。宿主机上的 `docker run` 预检/手工命令
> 仍然要加 `--security-opt seccomp=unconfined`，两者不要混淆。

```bash
# Secret 是否存在；不存在则第 3.4 步创建
kubectl -n openbkn get secret bkn-trace-evidence-kafka -o yaml 2>/dev/null \
  || echo '缺少 Secret'

# 两个 topic 是否存在、时间戳类型是否为 LogAppendTime
# 用带 kafka-topics.sh 的镜像，按附录 A 执行 describe
# 若 topic 不存在：确认 depServices.mq.auth.username（本环境为 kafka）有
#   CreateTopics 权限，或由 Kafka 管理员预建
# 若已存在但 message.timestamp.type=CreateTime：
#   测试环境可 --alter 改为 LogAppendTime（只影响新消息）
```

检查项：

- `openbkn.evidence.v1`、`openbkn.audit.v1` 存在或可创建。
- `message.timestamp.type=LogAppendTime`；已有 CreateTime topic 安装器会直接停止。
- `depServices.mq.auth.username`（本环境为 `kafka`）的 SASL PLAIN 凭据可用；
  有 DescribeConfigs / AlterConfigs（或让管理员预建）。
- 准备一个带 `kafka-topics.sh` 的镜像，预拉到可调度节点，作为
  `OPENBKN_TRACE_KAFKA_ADMIN_IMAGE`。安装器的 Kafka Admin Job 会用它检查/创建 topic。

### 2.2 其它

```bash
# 节点与容量
kubectl get nodes -o wide

# 当前 release 与 revision（回退依据）
helm -n openbkn list
for r in $(helm -n openbkn list -q -n openbkn); do
  echo "== $r"; helm -n openbkn history "$r" --max 5
done

# 记录旧 Evidence outbox 存量（本次不迁移，仅留档）
# SELECT COUNT(*) FROM openbkn.bkn_backend_trace_outbox;
# SELECT COUNT(*) FROM openbkn.ontology_query_trace_outbox;

# 当前 Trace / 审计相关 Secret
kubectl -n openbkn get secret | grep -E 'trace|evidence|audit' || true
```

- 确认没有正在跑的 Vega 构建/发现/语义理解任务；有就等结束或停掉。
- 确认没有正在执行的 Agent 会话。
- 记录所有节点镜像拉取能力；至少预拉 0.2.0 的 15 个服务镜像、
  `bkn-sample-studio`（tag 以 chart 渲染为准，不是 0.2.0）和 Kafka Admin 镜像。

---

## 3. 准备（不停机）

### 3.1 工作目录与现场留档

```bash
export W=/var/lib/docker/bkn-upgrade-0.2.0
mkdir -p "$W"/{reports,backup}
chmod 700 "$W"

# 配置、Helm 记录、Ingress、Secret、PV/PVC、手工补丁（不含数据库/OpenSearch 备份）
cp -a /opt/bkn-foundry/my-config.yaml "$W/backup/my-config.yaml"
tar czf "$W/backup/deploy-before-0.2.0-$(date +%Y%m%d).tar.gz" -C /opt/bkn-foundry deploy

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
kubectl -n openbkn get deploy mf-model-manager mf-model-api -o yaml \
  > "$W/backup/mf-hostaliases-before.yaml"
kubectl -n openbkn get networkpolicy sandbox-executor-egress-site -o yaml \
  > "$W/backup/sandbox-netpol-before.yaml"
```

`helm get values -a` 必须留：0.2.0 安装器对每个 release 用 `-f my-config.yaml`，
不在配置里的手工 Helm 值会被覆盖（尤其是 `mf-model-manager` / `mf-model-api`
的 `hostAliases`）。

### 3.2 准备 openbkn-deploy v0.2.0

不要原地改 `/opt/bkn-foundry/deploy`，单独放一份：

```bash
cd /opt/bkn-foundry
git clone --depth 1 --branch v0.2.0 \
  https://github.com/openbkn-ai/openbkn-deploy.git deploy-0.2.0

cd deploy-0.2.0
git describe --tags                    # 期望 v0.2.0
ls release-manifests/0.2.0/openbkn.yaml
ls scripts/upgrades/0.2.0/             # 期望有 kn_proxy_outbox 和 historical_trace_data
```

若 master1 没有 `git`（预检输出 `git -> MISSING`），改用 tarball：

```bash
cd /opt/bkn-foundry
curl -fL -o /tmp/openbkn-deploy-v0.2.0.tar.gz \
  https://github.com/openbkn-ai/openbkn-deploy/archive/refs/tags/v0.2.0.tar.gz
tar xzf /tmp/openbkn-deploy-v0.2.0.tar.gz -C /opt/bkn-foundry
mv /opt/bkn-foundry/openbkn-deploy-0.2.0 /opt/bkn-foundry/deploy-0.2.0

ls /opt/bkn-foundry/deploy-0.2.0/release-manifests/0.2.0/openbkn.yaml
ls /opt/bkn-foundry/deploy-0.2.0/scripts/upgrades/0.2.0/
```

### 3.3 确认 `kn_proxy_outbox` 工具可用

```bash
ls -la /opt/bkn-foundry/deploy-0.2.0/scripts/upgrades/0.2.0/kn_proxy_outbox/
# 期望：README.zh.md  migrate.py  kn_proxy_outbox.py  service_control.sh
```

现有 `/opt/bkn-foundry/deploy/scripts/upgrades/0.2.0/` 只有
`archive_operation_audit`，**不要**用旧目录跑 `kn_proxy_outbox`；用新 checkout 的。

### 3.4 创建 Kafka 凭据 Secret

> **这不是“新的 Kafka 密码”。** 0.1.5 的 Kafka 凭据已经写在
> `my-config.yaml` → `depServices.mq.auth`（用户名 + 密码；本环境用户名是
> `kafka`），安装器把它注入用 Kafka 的服务。0.1.5 的 Trace/Evidence 走 HTTP
> ingest token，所以当时没有 `bkn-trace-evidence-kafka` 这个 Secret。
>
> 0.2.0 把 Trace/Evidence/Audit 改成 Kafka 后，安装器要求 `openbkn` namespace
> 里有一个含 `username` / `password` 的 Secret（默认名
> `bkn-trace-evidence-kafka`）。外置 Kafka 没有内置的 `resource/kafka-sasl` 源
> Secret 可复制，所以必须手工创建，用户名/密码填 `depServices.mq.auth` 里的
> 现有值（本环境用户名为 `kafka`）。
>
> 不打印密码地确认配置里有这个值：
>
> ```bash
> awk '
>   /^depServices:/ {d=1}
>   d && /^  mq:/ {m=1}
>   m && /^    auth:/ {a=1}
>   a && /^      username:/ {print "mq.username =", $2}
>   a && /^      password:/ {p=$2; gsub(/["\x27]/,"",p); print "mq.password set:", (p!="")}
>   a && /^  [a-z]/ && $1!="mq:" {exit}
> ' /opt/bkn-foundry/my-config.yaml
> ```
>
> 预期输出 `mq.username = kafka`（以你的配置为准）和 `mq.password set: 1`。

```bash
MQ_USER='kafka'   # 以 my-config.yaml 的 depServices.mq.auth.username 为准
read -rsp "Kafka 口令（$MQ_USER）: " KAFKA_PW; echo

kubectl -n openbkn create secret generic bkn-trace-evidence-kafka \
  --from-literal=username="$MQ_USER" \
  --from-literal=password="$KAFKA_PW"

kubectl -n openbkn get secret bkn-trace-evidence-kafka \
  -o jsonpath='{.data.username}' | base64 -d; echo
unset KAFKA_PW
```

若 Secret 已存在，确认同时有 `username` 和 `password` 两个 key。预检会把
Secret 里的值与 `my-config.yaml` 的 `depServices.mq.auth` 逐项比对（不打印口令）；
不一致会在预检里直接 FAIL，安装器的 Kafka Admin Job 也会认证失败。

### 3.5 预建 / 修正 Kafka topic

按附录 A 的 `client.properties` 和命令，对两个 topic 执行。文件放在
`$W/backup`（目录已是 700）；创建后 `chmod 644`，否则容器内的非 root 用户
（uid 1001）会报 `java.nio.file.AccessDeniedException`。

```bash
# 不存在则创建（把 <KAFKA_ADMIN_IMAGE> 换成已预拉的镜像）
# 已存在则 describe，确认 message.timestamp.type=LogAppendTime
# 已存在但为 CreateTime：
#   kafka-configs.sh ... --alter --entity-type topics \
#     --entity-name <topic> --add-config message.timestamp.type=LogAppendTime
```

建议参数：`--partitions 1 --replication-factor 1`（测试环境；多 broker 可按实际调）。
安装器也接受 `OPENBKN_TRACE_TOPIC_PARTITIONS` / `OPENBKN_TRACE_TOPIC_REPLICATION_FACTOR`。

### 3.6 配置检查

`/opt/bkn-foundry/my-config.yaml` 保持现有内容即可；本跳没有新增必填键。继续遵守：

- 顶层不写 `mode:`。
- 不写行尾注释。
- `depServices.rds / mq / redis` 凭据显式写全；`opensearch` 的 http 端点保留。
- `ingress.ingressClass` / `ingress.className` / `depServices.class-443.ingressClass`
  已按 `nginx-hw-public` 配置。
- `publicIngress.className` 是 0.2.1 才需要的键，本跳不用加。

### 3.7 预拉 16 个 chart 和镜像

```bash
mkdir -p /opt/bkn-charts
cd /opt/bkn-foundry/deploy-0.2.0

bash ./deploy.sh --config=/opt/bkn-foundry/my-config.yaml \
  openbkn download --version=0.2.0 --charts_dir=/opt/bkn-charts

ls -1 /opt/bkn-charts/*-0.2.0.tgz | wc -l   # 期望 16
```

`core-data-migrator` 必须在列表里——它执行 schema 迁移。已有的 0.1.5 tgz 保留，
用于回退和排查。

镜像清单（在每个可能调度 0.2.0 Pod 的节点上预拉；至少抽一个确认能拉取）：

```bash
for t in /opt/bkn-charts/*-0.2.0.tgz; do
  helm template test "$t" -n openbkn -f /opt/bkn-foundry/my-config.yaml 2>/dev/null
done | grep -oE 'image: [^ ]+' | awk '{print $2}' | tr -d '"' | sort -u
```

Kafka Admin 镜像已在 master1 验证存在且可执行；其他节点至少确认 SWR 可达。

镜像至少包括：

```text
core-data-migrator:0.2.0  bkn-safe:0.2.0  mf-model-manager:0.2.0
mf-model-api:0.2.0  agent-observability:0.2.0  vega-backend:0.2.0
bkn-backend:0.2.0  ontology-query:0.2.0  agent-operator-integration:0.2.0
oss-gateway-backend:0.2.0  sandbox-control-plane:0.2.0  agent-retrieval:0.2.0
bkn-agent:0.2.0  otelcol-contrib:0.2.0  bkn-studio:0.2.0
```

`bkn-sample-studio` 的镜像 tag **不是** 0.2.0：0.2.0 发布清单把它固定在一个
带时间戳的构建上（README 记的是 `0.1.0-main.<日期>.sha…`）。以 chart 渲染结果为准：

```bash
helm template bkn-sample-studio /opt/bkn-charts/bkn-sample-studio-0.2.0.tgz \
  -n openbkn -f /opt/bkn-foundry/my-config.yaml | grep 'image:'
```

### 3.8 渲染预检

```bash
for t in /opt/bkn-charts/*-0.2.0.tgz; do
  name=$(basename "$t" .tgz)
  helm template test "$t" -n openbkn -f /opt/bkn-foundry/my-config.yaml \
    > "/tmp/render-$name.yaml" 2>"/tmp/render-$name.err" \
    || echo "RENDER FAIL: $name"
done

grep -h 'ingressClassName:' /tmp/render-*.yaml | sort | uniq -c
```

- 所有 `ingressClassName` 应为 `nginx-hw-public`；出现 `class-443` 的，记下 chart，
  装完后 patch 或补配置。
- 重点看 `bkn-sample-studio` 是否渲染出 PVC/Ingress，以及
  `agent-observability` 的 NetworkPolicy 是否允许
  `bkn-backend`、`ontology-query`、`agent-operator-integration`、`bkn-agent`、
  `otelcol-contrib` 访问。

### 3.9 为 `bkn-sample-studio` 准备静态 PV

`bkn-sample-studio` 会创建 `openbkn/bkn-sample-studio-state`（1Gi、
ReadWriteOnce、没有 `storageClassName`）。本集群没有默认 StorageClass，必须先
准备一个 classless 静态 PV，否则 PVC 会一直 Pending。

在 node5 上建目录（与 `bkn-safe-postgres-pv` 同一节点；也可换节点并同步改
nodeAffinity）：

```bash
mkdir -p /var/lib/docker/bkn-sample-studio
chmod 755 /var/lib/docker/bkn-sample-studio
```

在 master1 上创建 PV：

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: bkn-sample-studio-state-pv
spec:
  accessModes:
  - ReadWriteOnce
  capacity:
    storage: 1Gi
  local:
    path: /var/lib/docker/bkn-sample-studio
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values:
          - node5
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  volumeMode: Filesystem
  claimRef:
    apiVersion: v1
    kind: PersistentVolumeClaim
    name: bkn-sample-studio-state
    namespace: openbkn
EOF

kubectl get pv bkn-sample-studio-state-pv   # 期望 Available（预绑定）
```

安装后确认：

```bash
kubectl -n openbkn get pvc bkn-sample-studio-state
kubectl -n openbkn get pods | grep sample-studio
```

PVC 应为 `Bound`，Pod 应调度到 node5。

> `bkn-sample-studio` 的 PVC 带 `helm.sh/resource-policy: keep`，卸载 release
> 不会删除 PVC/PV；回退时如需彻底清理，手工删除 PV/PVC 和 node5 的目录。

### 3.10 外部 MariaDB 建库与授权（`bkn_trace` / `bkn_audit`）

`agent-observability` 0.2.0 启动时会执行自己的迁移，不只需要主库
`openbkn`，还需要：

| 库 | 用途 |
| --- | --- |
| `bkn_trace` | Trace Core / Evidence / Record Integrity |
| `bkn_audit` | System Audit 迁移（0.2.0 新增） |

安装器只校验 `bkn-trace-core-mariadb` 的 DSN 指向 `bkn_trace`，**不会创建
数据库或授权**。缺 `bkn_audit` 权限时，`agent-observability` 会
CrashLoopBackOff，日志为：

```text
apply BKN Trace migration 031: Error 1044 (42000):
Access denied for user 'openbkn'@'%' to database 'bkn_audit'
```

升级前用 MariaDB 管理员执行：

```sql
CREATE DATABASE IF NOT EXISTS bkn_trace
  CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;
CREATE DATABASE IF NOT EXISTS bkn_audit
  CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;

GRANT ALL PRIVILEGES ON bkn_trace.* TO 'openbkn'@'%';
GRANT ALL PRIVILEGES ON bkn_audit.* TO 'openbkn'@'%';
FLUSH PRIVILEGES;

SHOW DATABASES LIKE 'bkn_%';
SHOW GRANTS FOR 'openbkn'@'%';
```

确认 `openbkn`、`deploy` 的授权也还在。若安装过程中已经出现该错误：

```bash
kubectl -n openbkn get pods | grep agent-observability
kubectl -n openbkn delete pod <agent-observability-crashloop-pod>
```

Pod 重新启动并完成迁移后，重新执行 4.2 的安装命令；Helm 允许从 `failed`
状态继续 upgrade。

### 3.11 master1 Python 3.6 补丁（安装器兼容）

安装器部分 Python 工具使用了 Python 3.7+ 的
`subprocess.run(capture_output=True, text=True)`。master1 是 Python 3.6.8，
4.2 会在 release 循环开始前失败：

```text
TypeError: __init__() got an unexpected keyword argument 'capture_output'
```

不需要升级系统 Python（CentOS 7 的 SCL 源已 EOL，且升级会影响宿主机工具）。
只对 `/opt/bkn-foundry/deploy-0.2.0/scripts` 做本地兼容补丁，先备份：

```bash
cd /opt/bkn-foundry/deploy-0.2.0
tar czf /tmp/deploy-0.2.0-scripts-before-py36-patch.tar.gz scripts

find scripts -name '*.py' -type f -print0 | xargs -0 sed -i \
  -e 's/capture_output=True/stdout=subprocess.PIPE, stderr=subprocess.PIPE/g' \
  -e 's/, text=True/, universal_newlines=True/g'
```

涉及安装路径的主要文件包括
`scripts/lib/audit_helm_render.py`、`audit_consumer.py`、
`audit_kafka_topic_job.py`、`trace_kafka_topic_job.py`。

`python3 -m py_compile` 在以下目录报错可以忽略，它们不在宿主 Python 3.6
路径上执行：

- `scripts/upgrades/0.2.0/kn_proxy_outbox/`：在 `bkn-migrate:0.1.5`
  （Python 3.9）容器里运行；
- `scripts/upgrades/0.2.0/historical_trace_data/`：本次跳过；
- `scripts/upgrades/0.1.5/`：0.1.5 已执行完，不再运行。

补丁只改本地部署目录，不进入 openbkn-deploy 仓库；升级结束后如需保持
可追溯，保留 `/tmp/deploy-0.2.0-scripts-before-py36-patch.tar.gz`。

---

## 4. 维护窗口执行

### 4.1 停任务

- 停掉正在跑的 Vega 构建/发现/语义理解任务。
- 停掉正在执行的 Agent 会话。
- 如有定时行动/调度，先禁用。

### 4.2 部署 0.2.0

在 `tmux` / `screen` 里执行并保留日志：

```bash
cd /opt/bkn-foundry/deploy-0.2.0

export KAFKA_ADMIN_IMAGE='<带 kafka-topics.sh 的镜像>'

OPENBKN_SKIP_PLATFORM_BOOTSTRAP=true \
OPENBKN_SKIP_DATA_SERVICES_BUNDLE=true \
OPENBKN_TRACE_KAFKA_ADMIN_IMAGE="$KAFKA_ADMIN_IMAGE" \
OPENBKN_TRACE_KAFKA_SECRET=bkn-trace-evidence-kafka \
OPENBKN_TRACE_KAFKA_SASL_MECHANISM=PLAIN \
OPENBKN_TRACE_TOPIC_PARTITIONS=1 \
OPENBKN_TRACE_TOPIC_REPLICATION_FACTOR=1 \
  bash ./deploy.sh \
    --config=/opt/bkn-foundry/my-config.yaml \
    openbkn install \
    --version=0.2.0 \
    --charts_dir=/opt/bkn-charts \
    --access_address=https://openbkn.changhong.com \
    2>&1 | tee "$W/upgrade-$(date +%Y%m%d-%H%M%S).log"
```

> `KAFKA_ADMIN_IMAGE` 不设置时，安装器会按 `image.registry` 使用默认的
> `bitnami/kafka:3.9.0-debian-12-r10`。建议显式设置并预拉，避免维护窗口内从
> 意外 registry 拉取。

注意：

- `sudo` 场景要 `sudo env OPENBKN_...` 或 `sudo -E`，否则 `OPENBKN_SKIP_*` 会丢。
- 本地 chart 路径是 `--wait --timeout=600s`；迁移超过 10 分钟时 Helm 可能先报超时，
  但 Job 还在跑。先看 Job 日志，不要盲目重跑。
- 安装器会先跑 Kafka Admin Job 检查 topic，再进入 release 循环。Kafka 失败会在
  服务升级前停住。
- 首次在 Python 3.6 的 master1 上执行前，先按 3.11 打补丁；否则 release 循环前会
  报 `capture_output`。
- 如果 `agent-observability` 升级后 CrashLoop 且日志是
  `Access denied ... bkn_audit`，按 3.10 建库/授权后删除 Pod，再重跑本命令。

### 4.3 硬闸：schema 迁移完成

```bash
kubectl -n openbkn get job core-data-migrator-job -o wide
kubectl -n openbkn logs job/core-data-migrator-job --tail=200
```

预期 `Completed`，日志无迁移错误。没有完成就不要继续 `kn_proxy_outbox`。

### 4.4 硬闸：release 全部到 0.2.0

```bash
helm -n openbkn list
kubectl -n openbkn get pods -o wide
```

预期 16 个 release 全部 `deployed`；`bkn-sample-studio` 出现在 `openbkn`
或 `openbkn-samples` namespace。任何 Pending / CrashLoop 先处理，不要进入下一步。

### 4.5 `kn_proxy_outbox`（停机迁移）

先 dry-run（不停服），审报告。报告文件名带时间戳，避免重跑时
`migrate.py` 因“报告已存在”拒绝执行：

```bash
export W=/var/lib/docker/bkn-upgrade-0.2.0
export KUBECTL_BIN="$(readlink -f "$(command -v kubectl)")"
KUBECONFIG_PATH="${KUBECONFIG:-/root/.kube/config}"
[[ -f "$KUBECONFIG_PATH" ]] || KUBECONFIG_PATH=/etc/kubernetes/admin.conf
KUBECONFIG_DIR="$(dirname "$KUBECONFIG_PATH")"
REPORT_NAME="kn-proxy-dryrun-$(date +%Y%m%d-%H%M%S).json"

read -rsp 'MariaDB 口令（openbkn）: ' DB_PW; echo; export DB_PW

docker run --rm --network host \
  -v "$KUBECONFIG_DIR:$KUBECONFIG_DIR:ro" \
  -e KUBECONFIG="$KUBECONFIG_PATH" \
  -v "$KUBECTL_BIN:/usr/local/bin/kubectl:ro" \
  -v /opt/bkn-foundry/deploy-0.2.0/scripts/upgrades/0.2.0/kn_proxy_outbox:/app:ro \
  -v "$W/reports":/reports \
  -w /app \
  -e HOME=/reports \
  -e PYTHONDONTWRITEBYTECODE=1 \
  -e BKN_DB_HOST=10.67.51.9 -e BKN_DB_PORT=3306 -e BKN_DB_USER=openbkn \
  -e BKN_DB_NAME=openbkn -e BKN_DB_PASSWORD="$DB_PW" \
  bkn-migrate:0.1.5 \
  python3 migrate.py dry-run --report "/reports/$REPORT_NAME"

unset DB_PW
```

报告内容只有计数：

```json
{
  "command": "dry-run",
  "precheck": {
    "active_lock_count": 0,
    "mapping_count": 8,
    "non_ready_count": 0
  }
}
```

`non_ready_count` 和 `active_lock_count` 必须为 0；非 0 时工具会直接
`migration refused: ...`，不要继续 apply。

确认后执行 apply（会停 `bkn-backend`，完成后自动恢复副本数）。注意把宿主
目录挂到容器 `/tmp`：`service_control.sh` 在
`/tmp/openbkn-kn-proxy-outbox-workload.tsv` 记录停服前的副本数；`--rm`
容器退出后该文件会丢，失败重跑会把 0 当作原始副本数，导致 `bkn-backend`
一直停在 0。

```bash
mkdir -p "$W/kn-proxy-state"
chmod 700 "$W/kn-proxy-state"

read -rsp 'MariaDB 口令（openbkn）: ' DB_PW; echo; export DB_PW

docker run --rm --network host \
  -v "$KUBECONFIG_DIR:$KUBECONFIG_DIR:ro" \
  -e KUBECONFIG="$KUBECONFIG_PATH" \
  -v "$KUBECTL_BIN:/usr/local/bin/kubectl:ro" \
  -v /opt/bkn-foundry/deploy-0.2.0/scripts/upgrades/0.2.0/kn_proxy_outbox:/app:ro \
  -v "$W/reports":/reports \
  -v "$W/kn-proxy-state":/tmp \
  -w /app \
  -e HOME=/reports \
  -e PYTHONDONTWRITEBYTECODE=1 \
  -e BKN_DB_HOST=10.67.51.9 -e BKN_DB_PORT=3306 -e BKN_DB_USER=openbkn \
  -e BKN_DB_NAME=openbkn -e BKN_DB_PASSWORD="$DB_PW" \
  bkn-migrate:0.1.5 \
  python3 migrate.py apply

unset DB_PW
```

说明：

- apply 是幂等的；失败后重跑会从记录的停服状态继续（依赖上面的 `/tmp` 挂载）。
- `initialize.generation_rows_updated=0` / `planned_rows_inserted=0` 不一定
  是异常：如果数据本来一致，UPDATE/INSERT IGNORE 不会改变行数；以
  `verify.outbox_count`、`generation_mismatch_count`、
  `snapshot_mismatch_count` 全为 0 为准。
- 报告写到容器内 `$HOME/.openbkn-ai/migrations/0.2.0/kn_proxy_outbox/`，
  `HOME=/reports`，所以落在 `$W/reports/.openbkn-ai/...`。
- 成功后检查 `kubectl -n openbkn get deploy bkn-backend` 副本数已恢复；
  若停在 0，先看 apply 输出，必要时手动
  `kubectl -n openbkn scale deploy bkn-backend --replicas=1`。
- 如果 kubeconfig 不在 `/root/.kube/config`，上面的 `KUBECONFIG_PATH`
  会自动回退到 `/etc/kubernetes/admin.conf`；如果两者都不在，先修正路径。

### 4.6 本次跳过的两项

| 项 | 原因 | 后果 |
| --- | --- | --- |
| `historical_trace_data` | 工具要求 `resource/mariadb-*` Pod 并用 `kubectl exec` 读 SQL；本部署 MariaDB 外置；测试数据不重要 | 0.1.5 的历史日志/Trace/Evidence/业务溯源在 0.2.0 不可见；新数据正常 |
| `evidence_outbox_to_kafka` | 同上，测试环境不保留旧 Evidence outbox | 旧 outbox 事件不桥接；新 Evidence 走 Kafka |

`archive_operation_audit` 仅用于导出/校验旧 `t_operation_audit` 快照，本跳也可跳过。

### 4.7 恢复业务前的快速检查

```bash
kubectl -n openbkn get pods -o wide
kubectl -n openbkn get deploy bkn-backend
kubectl -n openbkn get job core-data-migrator-job
```

`bkn-backend` 恢复、Pod 全部 Running 后，再恢复定时任务和业务流量。

---

## 5. 装后补丁与验收

### 5.0 入口证书轮换（如已过期）

`openbkn.changhong.com` 使用 `openbkn/changhong.com` TLS Secret（通常从
`rdm/changhong.com` 复制）。Ingress 只引用 Secret，换证书不需要改 Ingress。

确认 `rdm` 里已是新证书后：

```bash
kubectl -n rdm get secret changhong.com -o jsonpath='{.data.tls\.crt}' | base64 -d > /tmp/changhong.crt
kubectl -n rdm get secret changhong.com -o jsonpath='{.data.tls\.key}' | base64 -d > /tmp/changhong.key
chmod 600 /tmp/changhong.key

kubectl -n openbkn create secret tls changhong.com \
  --cert=/tmp/changhong.crt --key=/tmp/changhong.key \
  --dry-run=client -o yaml | kubectl -n openbkn apply -f -

rm -f /tmp/changhong.crt /tmp/changhong.key
```

验证：

```bash
kubectl -n openbkn get secret changhong.com -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -subject -issuer -dates
openssl s_client -connect openbkn.changhong.com:443 \
  -servername openbkn.changhong.com </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

`design` / `eadp` 也用同一张 `*.changhong.com` 证书，轮换时同步各自
namespace 的副本；不要重启 `nginx-hw-public` 控制器，它是 matrix 平台
的全集群入口。

### 5.1 补齐自定义 Ingress 路径

0.2.0 新增/变更的入口路径：

| 路径 | 后端 | 说明 |
| --- | --- | --- |
| `/api/safe/v1/permission-requests` | `bkn-safe:3000` | 权限申请，**只注册了 POST**；GET 404 正常 |
| `/api/studio` | `bkn-sample-studio:8080` | 样例服务前缀；根路径 404 是后端行为 |
| `/install-status` | `install-status:80` | 运维页 HTML |
| `/install-status.json` | `install-status:80` | 需管理员 Token |
| `/install-status.pods.json` | `install-status:80` | 需管理员 Token |
| `/install-status.workloads.json` | `install-status:80` | 需管理员 Token |
| `/install-status.events.json` | `install-status:80` | 需管理员 Token |
| `/install-status/logs` | `install-status:80` | 需管理员 Token |

`bkn-sample-studio`、`install-status`、`agent-observability` 的 chart ingress
都是**无 host** 的；本次实测 `bkn-sample-studio`、`agent-observability` 的
class 已是 `nginx-hw-public`，`install-status` 则使用不存在的 `class-443`。
因此域名入口必须在自定义 ingress 里声明这些路径，不能依赖这些 hostless
ingress。

在 `/root/openbkn-entry-tls.yaml` 的
`hw-public-openbkn.changhong.com-443` 的 `http.paths` 中补齐：

```yaml
          - path: /api/safe/v1/permission-requests
            pathType: ImplementationSpecific
            backend: { service: { name: bkn-safe, port: { number: 3000 } } }

          - path: /api/studio
            pathType: ImplementationSpecific
            backend: { service: { name: bkn-sample-studio, port: { number: 8080 } } }

          - path: /install-status
            pathType: Exact
            backend: { service: { name: install-status, port: { number: 80 } } }

          - path: /install-status.json
            pathType: Exact
            backend: { service: { name: install-status, port: { number: 80 } } }

          - path: /install-status.pods.json
            pathType: Exact
            backend: { service: { name: install-status, port: { number: 80 } } }

          - path: /install-status.workloads.json
            pathType: Exact
            backend: { service: { name: install-status, port: { number: 80 } } }

          - path: /install-status.events.json
            pathType: Exact
            backend: { service: { name: install-status, port: { number: 80 } } }

          - path: /install-status/logs
            pathType: Exact
            backend: { service: { name: install-status, port: { number: 80 } } }
```

> **重要**：`kubectl apply -f` 会删除 live ingress 里有、但这个文件里没有的
> 路径。0.2.0 首次升级时，文件里只补了新路径，apply 把原来 live 的 4 条
> `/install-status*` 基础路径删掉了，导致页面 404。补完先在文件里确认：

```bash
grep -n '/install-status' /root/openbkn-entry-tls.yaml
```

> 预期 6 条：`/install-status`、`.json`、`.pods.json`、`.workloads.json`、
> `.events.json`、`/logs`。

编辑后：

```bash
kubectl apply -f /root/openbkn-entry-tls.yaml
```

验证：

```bash
for p in /install-status /install-status.json /install-status.pods.json \
         /install-status.workloads.json /install-status.events.json /install-status/logs; do
  curl -sk -o /dev/null -w "$p -> %{http_code}\n" "https://openbkn.changhong.com$p"
done

curl -sk -X POST -o /dev/null -w 'POST permission-requests -> %{http_code}\n' \
  https://openbkn.changhong.com/api/safe/v1/permission-requests
```

预期：`/install-status` 为 200，其余 install-status JSON/日志为 401；
`POST permission-requests` 为 401/400。`GET permission-requests` 返回 404
是正常的，因为 `bkn-safe` 只注册了 POST。

再用 live/manual diff 确认没有漏路径。注意 `/studio` 和 `/` 在
`hw-public-openbkn.changhong.com-443-studio` 那份里，不要在 API ingress 里重复：

```bash
kubectl -n openbkn get ingress -o jsonpath='{range .items[*]}{range .spec.rules[*].http.paths[*]}{.path}{" -> "}{.backend.service.name}{":"}{.backend.service.port.number}{"\n"}{end}{end}' | sort -u > /tmp/live.txt
kubectl -n openbkn get ingress hw-public-openbkn.changhong.com-443 hw-public-openbkn.changhong.com-443-studio -o jsonpath='{range .items[*]}{range .spec.rules[*].http.paths[*]}{.path}{" -> "}{.backend.service.name}{":"}{.backend.service.port.number}{"\n"}{end}{end}' | sort -u > /tmp/mine.txt
diff /tmp/live.txt /tmp/mine.txt
```

`install-status` 的 `class-443` ingress 保持原样即可：集群只有
`nginx-hw-public` 这个 IngressClass，`class-443` 没有控制器接管。

### 5.2 回填被 Helm 覆盖的手工补丁

先检查是否还在；如果在，跳过 patch：

```bash
for d in mf-model-manager mf-model-api; do
  kubectl -n openbkn get deploy "$d" \
    -o jsonpath='{.spec.template.spec.hostAliases}{"\n"}'
done
```

不在时再回填：

```bash
for d in mf-model-manager mf-model-api; do
  kubectl -n openbkn patch deploy "$d" --type=merge -p \
    '{"spec":{"template":{"spec":{"hostAliases":[{"ip":"202.98.157.177","hostnames":["ucs.changhong.com"]}]}}}}'
done
kubectl -n openbkn rollout status deploy/mf-model-manager --timeout=180s
kubectl -n openbkn rollout status deploy/mf-model-api --timeout=180s
```

确认非 Helm 对象还在：

```bash
kubectl -n openbkn get secret s3fs-passwd sandbox-secrets
kubectl -n openbkn get networkpolicy sandbox-executor-egress-site
kubectl -n openbkn get ingress | grep hw-public-openbkn
```

> **2026-12-13 实测**：两个 `mf-*` 的 `hostAliases` 升级后仍在
> （`202.98.157.177 -> ucs.changhong.com`），无需 patch；两个 Secret、
> NetworkPolicy 和两份 ingress 也都保留。

### 5.3 Kafka / Evidence / Audit

```bash
# 用附录 A 的命令再次 describe 两个 topic
# 期望 message.timestamp.type=LogAppendTime

kubectl -n openbkn get pods | grep -E 'agent-observability|bkn-safe|bkn-backend|ontology-query'
kubectl -n openbkn logs deploy/agent-observability --tail=200 | \
  grep -iE 'kafka|evidence|audit|error' || true
```

验证一次真实操作产生 Audit/Evidence，并在 Studio 的 Trace/审计页面能看到新记录；
只返回空 200 不算通过。

> `agent-observability` 日志里会周期性出现
> `record integrity materialization batch incomplete ... failed-call target context unavailable`。
> 这是 0.1.5 历史失败回执缺少目标上下文、0.2.0 不补造事实导致的**固定积压**；
> 同一批 `int_` 哈希会循环出现，不是新的 Kafka/Evidence/Audit 故障。不要删除
> `bkn_trace_record_integrity_retries` 里的行。过滤已知噪音：
>
> ```bash
> kubectl -n openbkn logs deploy/agent-observability --since=10m --tail=500 \
>   | grep -iE 'kafka|evidence|audit|error' \
>   | grep -vE 'record integrity|failed-call target context|i18n runtime fallback' || true
> ```

> **2026-12-13 实测**：修改知识网络描述后，Studio 审计页面出现新记录，
> 上述过滤命令无输出；两个 Kafka topic 均为 `LogAppendTime`。

### 5.4 功能冒烟

- 登录 → Studio 首页 → 权限申请页面（新路径）。
- 知识网络列表/详情、Cypher 查询。
- Agent 问答 / 图探索。
- 模型工厂“测试连接”（hostAliases）。
- 技能/文件上传（OSS 默认存储）。
- 如使用 sandbox / Function：执行一次，确认 REST gateway 正常。
- 样例服务：如需使用，确认 `bkn-sample-studio` 能扫描/安装样例。

> **2026-12-13 实测**：以上冒烟全部通过。`/api/studio` 的根路径本身返回 404，
> 是 `bkn-sample-studio` 后端没有根路由；UI 走 `/api/studio/...` 子路径正常。

### 5.5 CLI 版本

平台是 0.2.0，CLI 的 `latest` 已是 0.2.2，避免版本检查不匹配：

```bash
npm i -g @openbkn/bkn-sdk@0.2.0
openbkn --version
```

如需重跑 `onboard.sh`，加上 `ONBOARD_SKIP_OPENBKN_INSTALL=true` 防止它把 CLI
升到 latest。

---

## 6. 回退（没有数据库备份，能力有限）

- 本 runbook 按测试环境要求**没有数据库/OpenSearch 备份**。schema 迁移和
  `kn_proxy_outbox` 一旦执行，不能用 `helm rollback` 还原数据。
- 升级在 `core-data-migrator-job` 之前失败：可以按 release 反序
  `helm rollback` 回 0.1.5，风险相对小。
- 升级在 schema 迁移之后失败：
  - 优先 forward-fix（修配置/凭据后重跑 `openbkn install --version=0.2.0`）。
  - 若必须回到 0.1.5，只能重建测试环境（重装 0.1.5 + 重新 onboard），
    或从环境外部的备份恢复；本次没有本地备份。
- `kn_proxy_outbox` 中途失败：保持停服状态，修复后重跑 `migrate.py apply`，
  它会从记录的状态继续并恢复 `bkn-backend`。
- 保留 `/opt/bkn-charts` 里的 0.1.5 chart 和节点上的 0.1.5 镜像，至少保留到
  0.2.0 稳定运行一段时间。

---

## 7. 风险清单

1. **K8s 1.23.14 低于官方最低 1.24**：0.2.0 chart 可能使用新 API；第 3.8 步渲染
   必做，有条件再加 `kubectl apply --dry-run=server` 验证渲染结果。
2. **Kafka 权限 / Admin 镜像**：外置 Kafka 必须允许创建/描述 topic，或预建；
   `OPENBKN_TRACE_KAFKA_ADMIN_IMAGE` 必须显式提供，否则安装器在第一个 Kafka
   Admin Job 就停。
3. **topic 时间戳类型**：已有 topic 若是 `CreateTime`，安装器会停止；测试环境可
   `--alter` 成 `LogAppendTime`，只影响新消息。
4. **`bkn-trace-evidence-kafka` Secret 缺失**：必须在升级前创建；安装器不会为
   外置 Kafka 生成密码。
5. **历史数据不转换**：0.1.5 的历史日志/Trace/Evidence 在 0.2.0 不可见；如果
   以后需要，必须另做兼容方案。
6. **没有默认 StorageClass**：`bkn-sample-studio` 会建 1Gi PVC；已按 3.9 预建
   `bkn-sample-studio-state-pv`。0.2.1 的 `bkn-project` 同样要先处理。
7. **自定义 Ingress**：新路径漏加会 404；装完必须跑 live/manual diff。
8. **手工补丁被覆盖**：`hostAliases` 等不在 `my-config.yaml` 里的值，升级后必须回填。
9. **Vega / bkn-agent 单副本**：升级期间有服务空窗；窗口内不要并发跑任务。
10. **外部 MariaDB 授权**：`bkn_trace` / `bkn_audit` 需要管理员预建并授权；
    安装器只校验 DSN，缺 `bkn_audit` 会让 `agent-observability` CrashLoop
    （见 3.10）。
11. **master1 Python 3.6**：安装器脚本用了 3.7+ 的 `capture_output` / `text`；
    首次安装前按 3.11 打本地补丁。
12. **`kn_proxy_outbox` 停服状态**：用 `--rm` 容器 apply 时必须把宿主目录挂到
    `/tmp`，否则失败重跑可能把 `bkn-backend` 原始副本数记成 0（见 4.5）。
13. **证书与 Ingress 文件同步**：`changhong.com` 证书轮换和 install-status
    路径都必须同时更新 Secret / `/root/openbkn-entry-tls.yaml`；`kubectl apply`
    会删除文件里没有的 live 路径（见 5.0、5.1）。

---

## 附录 A：Kafka topic 检查/创建

从 `my-config.yaml` 读取用户名/口令生成 `client.properties`（不落屏；注意它是
**文件**，不是目录）：

```bash
W=/var/lib/docker/bkn-upgrade-0.2.0
CFG="$W/backup/kafka-client.properties"
mkdir -p "$W/backup"
chmod 700 "$W"
[[ -d "$CFG" ]] && rmdir "$CFG" 2>/dev/null || true

MQ_USER="$(awk '
  /^depServices:/{d=1}
  d && /^  mq:/{m=1}
  m && /^    auth:/{a=1}
  a && /^      username:/{sub(/^[^:]*:[[:space:]]*/, ""); print; exit}
' /opt/bkn-foundry/my-config.yaml | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//')"
MQ_PW="$(awk '
  /^depServices:/{d=1}
  d && /^  mq:/{m=1}
  m && /^    auth:/{a=1}
  a && /^      password:/{sub(/^[^:]*:[[:space:]]*/, ""); print; exit}
' /opt/bkn-foundry/my-config.yaml | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//')"

{
  printf '%s\n' 'security.protocol=SASL_PLAINTEXT'
  printf '%s\n' 'sasl.mechanism=PLAIN'
  printf 'sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="%s" password="%s";\n' "$MQ_USER" "$MQ_PW"
} > "$CFG"
chmod 644 "$CFG"          # 容器内 uid 1001 需可读；$W 目录本身是 700
unset MQ_PW
```

生成的文件内容对应：

```properties
security.protocol=SASL_PLAINTEXT
sasl.mechanism=PLAIN
sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="kafka" password="<KAFKA_PASSWORD>";
```

```bash
export KAFKA_ADMIN_IMAGE='<带 kafka-topics.sh 的镜像>'
BOOTSTRAP=10.67.51.8:9092
CFG=/var/lib/docker/bkn-upgrade-0.2.0/backup/kafka-client.properties
HEAP='-Xms64m -Xmx256m'   # 小堆，降低内存压力
# Docker < 20.10.10 必须加 --security-opt seccomp=unconfined，否则 clone3 被拦截

for t in openbkn.evidence.v1 openbkn.audit.v1; do
  echo "===== $t"
  docker run --rm --network host --security-opt seccomp=unconfined \
    -e KAFKA_HEAP_OPTS="$HEAP" -v "$CFG":/tmp/client.properties:ro \
    "$KAFKA_ADMIN_IMAGE" \
    kafka-topics.sh --bootstrap-server "$BOOTSTRAP" \
      --command-config /tmp/client.properties --describe --topic "$t" \
    || docker run --rm --network host --security-opt seccomp=unconfined \
      -e KAFKA_HEAP_OPTS="$HEAP" -v "$CFG":/tmp/client.properties:ro \
      "$KAFKA_ADMIN_IMAGE" \
      kafka-topics.sh --bootstrap-server "$BOOTSTRAP" \
        --command-config /tmp/client.properties \
        --create --topic "$t" --partitions 1 --replication-factor 1 \
        --config message.timestamp.type=LogAppendTime
done
```

已有 topic 但时间戳类型不对：

```bash
docker run --rm --network host --security-opt seccomp=unconfined \
  -e KAFKA_HEAP_OPTS="$HEAP" -v "$CFG":/tmp/client.properties:ro \
  "$KAFKA_ADMIN_IMAGE" \
  kafka-configs.sh --bootstrap-server "$BOOTSTRAP" \
    --command-config /tmp/client.properties \
    --alter --entity-type topics --entity-name openbkn.evidence.v1 \
    --add-config message.timestamp.type=LogAppendTime
```

---

## 附录 B：`kn_proxy_outbox` 运行环境

`bkn-migrate:0.1.5` 是 0.1.5 升级时构建的 `python:3.9-slim + pymysql +
mariadb-client` 镜像。确认它还在：

```bash
docker images | grep bkn-migrate
```

不在的话按 `bkn-0.1.4-to-0.1.5-upgrade.md` §P1.3 重建。容器还需要：

- 挂载 `kubectl` 二进制和 `~/.kube/config`（`service_control.sh` 用它停/起
  `bkn-backend`）。上面的 `/usr/bin/kubectl` 按实际路径调整（`command -v kubectl`）。
- 设置 `HOME=/reports`，让迁移报告落到宿主机。
- 设置 `BKN_DB_*` 指向外置 MariaDB。

---

## 附录 C：后续 0.2.0 → 0.2.1

0.2.0 稳定后再做第二跳，步骤见单独方案，核心差异：

- 17 个 release，新增 beta `bkn-project`（装不装需单独决定；0.2.2 会移除它）。
- 新增 `/api/bkn-backend/v2`、`/api/ontology-query/v2`、bkn-agent public ingress 路径。
- 新增 `publicIngress.className` 配置键。
- 一次性 Object Metrics V1 迁移（dry-run → apply）。
- 0.2.1 的 `bkn-project` 需要 5Gi PVC；本集群无默认 SC，需静态 PV 或跳过。
