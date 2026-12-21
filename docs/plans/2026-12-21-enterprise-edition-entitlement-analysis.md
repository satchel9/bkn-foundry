# BKN Foundry 企业版功能认证机制与开发方案分析

- 日期：2026-12-21
- 分析基线：仓库 `main`（HEAD `f7d8eb0d0`，`VERSION` 为 `0.3.0`）
- 范围：公开仓库 `bkn-foundry` 的源码、许可文本与随仓库维护的文档；不包含私有仓库 `openbkn-ee` 的实现
- 声明：本文是技术分析，不构成法律意见；许可条款以 [`LICENSE-OPENBKN.txt`](../../LICENSE-OPENBKN.txt) 原文为准

## 0. 结论摘要

1. 这里的“认证”要拆成两层，二者互相独立：
   - **部署级许可认证（entitlement）**：决定“这台部署买了哪一档、某个付费能力当前能不能用”。答案对全集群所有用户一致，这是“企业功能”真正的开关。
   - **用户级身份认证（authentication）与授权（authorization）**：决定“谁在调用、能对哪个资源做什么”，由 Hydra OAuth2/OIDC、`bak_` AppKey 和 bkn-safe（Casbin）负责。
2. 许可认证的信任根是 **Ed25519 签名的 `.lic` 证书**。验签公钥编译在每个服务二进制里（`licverify` 的 `key-01`），私钥只在 OpenBKN 签发服务。bkn-safe 充当集群 License Hub：持有、导入、激活、续期、校验绑定并向下发原文；其它服务拉取后各自在本地验签，再按 **edition 阶梯**（`community < professional < enterprise < industry`）在每个调用点做 `AtLeast(minEdition)` 判定，热生效、无需重启。
3. **关键事实：企业版实现代码不在本仓库。** 本仓库只有社区版能力、扩展插座（sockets）、部分付费门控外壳与契约测试；Workshop、Execution Factory、sandbox、EE 连接器、EE Agent 发行包（`openbkn.ee`）、SSO/对象级权限解析器、业务溯源路由等实现在私有仓库 `openbkn-ee` 及其商业镜像里。因此：
   - 修改配置、伪造或篡改许可检查**拿不到企业功能**，因为社区镜像里根本没有这些实现；
   - [`LICENSE-OPENBKN.txt`](../../LICENSE-OPENBKN.txt) 的 Additional Conditions 1(b) 明确禁止绕过、禁用、修改或干扰许可检查、激活机制、entitlement 控制或使用限制，并要求 Professional / Enterprise / Industry 商业权益必须有对应商业订阅；
   - “开发全部功能”的现实选项是：**取得商业授权（最快、最合规）**、**在合规边界内独立自研等价能力（工作量极大）**，或两者结合。

---

## 1. 企业功能的许可认证机制（部署级）

### 1.1 证书格式、签名与档位

- 证书文本格式：`v1.<base64url(payload)>.<base64url(Ed25519 签名)>`。签名覆盖传输的原始 payload 字节，服务端完全离线验签（`github.com/openbkn-ai/licverify v0.5.1`：`verify.go:68,187`）。
- Payload 字段：`lic_id / kid / edition / customer / issued_at / expires_at / contract_expires_at / features / limits / hw_fingerprint`（`verify.go` `Payload`）。
- 验签公钥表编译进二进制：`keys.Official()`，当前只有 `key-01`（`licverify/keys/keys.go:26-28`）；私钥只存在于签发服务，不在仓库内。
- 档位阶梯：`community ⊂ professional ⊂ enterprise ⊂ industry`；所有判定都用 `AtLeast`；未知档位按 community 处理（`licverify/edition.go`）。这是“新档位二进制不认识时也不会误授权”的设计。
- **`features[]` 和 `limits` 只用于展示与审计，不参与任何门控**；门控只看档位（`comm-go/entitlement/entitlement.go:30-32,140-148`）。全仓库检索也没有业务代码按 feature 或 limit 分支。

### 1.2 状态机

`licverify.Eval` 给出状态，产品侧只有 **`valid` 与 `grace`** 能拿到付费档位：

| 状态 | 含义 | 是否授予付费档位 |
| --- | --- | --- |
| `valid` | 签名有效且在有效期内（`expires_at=0` 视为永久） | 是 |
| `grace` | 过期 ≤ 30 天，且在合同期（`contract_expires_at`）内 | 是 |
| `fallback_community` | 过期超过宽限期，或超出合同期 | 否（回到社区能力，数据仍可读/导出） |
| `invalid` | 格式、签名、密钥或绑定错误 | 否 |
| `trial`（无证前 30 天） / `unlicensed` | 未安装证书 | 否（本来就是社区能力，只影响激活提示） |

详见 `licverify/verify.go:73,127-149,162-181` 与 [`comm-go/entitlement/snapshot.go:27`](../../comm-go/entitlement/snapshot.go)。签发时间有 24 小时时钟容差。

### 1.3 实例指纹与激活绑定

- 指纹：`fp_` + `hex(SHA-256("openbkn-license-fp-v1\x00" + identity))[:8]`（`licverify/fingerprint.go:45,70`）。
- identity 优先级：`OPENBKN_INSTANCE_ID` → 系统 machine-id → 出厂烧录的物理 MAC（容器动态 MAC 被明确拒绝）。
- K8s 下由 chart 从节点 `systemUUID`（兜底 `machineID`）派生，存 `<release>-instance-id` ConfigMap 并标注 `helm.sh/resource-policy: keep`（[`bkn-safe/charts/bkn-safe/templates/_helpers.tpl:1-35`](../../bkn-safe/charts/bkn-safe/templates/_helpers.tpl)）。不能随机生成，否则升级/重建后已激活证书会失效。
- 激活时签发方把 `hw_fingerprint` 写回证书；复制到别的实例会被 `VerifyBound` 拒绝（`fingerprint.go:78`）。
- 在线部署由 bkn-safe 调签发服务 `/api/licenses/activate` 激活、`/api/licenses/renew` 自动续期（到期窗口最后 1/3 及 grace 期）、每 6 小时调 `/api/licenses/status` 检查绑定/吊销（页面打开时另有限流检查）。见 [`bkn-safe/server/internal/license/service.go:58-63,312-460`](../../bkn-safe/server/internal/license/service.go) 与 [`client.go:58,105`](../../bkn-safe/server/internal/license/client.go)。
- 纯离线部署：`config.license.serverURL` 留空，走离线 request-code / receipt 流程（管理端 `/api/safe/v1/license/receipt`）。`service.go` 还会持久化时钟高水位并审计大幅回拨，但从不因此锁数据。

### 1.4 bkn-safe 作为 License Hub

- 证书存于数据库（`model.License`，固定 `id="current"`，[`model.go:548-571`](../../bkn-safe/server/internal/model/model.go)）；DB 只是“信箱”，真正被信任的是签名。
- 管理接口（需 `admin-license` 权限）：`GET/DELETE /api/safe/v1/license`、`POST /license/import`、`/receipt`、`/activate`、`GET /license/fingerprint`、`/activation-code`（[`bkn-safe/server/internal/httpapi/license.go:24-135`](../../bkn-safe/server/internal/httpapi/license.go)）。
- 内部下发接口（**无 token**，ClusterIP + NetworkPolicy 边界）：`/api/safe/v1/internal/license/current`（原文 + ETag，304 省流量，无证或不绑定时返回 404）、`/status`、`/capabilities`（[`license.go:137-200`](../../bkn-safe/server/internal/httpapi/license.go)、[`router.go:324-343`](../../bkn-safe/server/internal/httpapi/router.go)）。
- 前端菜单读取的 `GET /api/safe/v1/capabilities`（需登录）返回 `licensed / edition / state / features / capabilities / extensions / limits`；`capabilities` = 本二进制编译进了且档位覆盖的能力，`extensions` = 本二进制编译进了的能力。真正的拦截始终在各调用点服务端完成（[`capabilities.go:69-170`](../../bkn-safe/server/internal/httpapi/capabilities.go)）。

### 1.5 其它服务如何获取许可并判定

- `entitlement.GateWithRunner()`：未配置 `BKN_SAFE_URL` → `deniedGate`，按社区运行（这是社区部署的正常稳态，不报错）；配置了 → `HubGate` 从 bkn-safe 拉取证书并在本地验签（[`gate_release.go:57-90`](../../comm-go/entitlement/gate_release.go)、[`hub.go:30-260`](../../comm-go/entitlement/hub.go)）。
- 冷启动失败 1s 起指数重试到 30s；稳态每 5 分钟轮询；hub 不可达时**保留上次验签通过的快照**，但仍按当前时间重新评估（所以 grace 到期仍会生效，不会因 hub 宕机永久免费）；404 = 无证书 → 社区。
- 每次调用都读当前快照（原子指针 + 档位比较），不缓存 bool，因此导入、过期、降级、吊销立即生效，无需重启。

### 1.6 组装期 + 调用期双重门控（社区/付费分界）

- 付费实现从编译/镜像期就与社区分离：付费入口（`openbkn-ee`）复用同一套 `Boot()`，在 `Boot` 与 `Run` 之间注册扩展，随后 `entitlement.Freeze()` 冻结注册表。社区二进制里没有注册者。
- 插座机制：`MarkAssembled(capability, minEdition)` + `socket.Registry.Add`，每个能力必须声明最低档位，零值或拼错档位直接 panic（防止付费能力误注册成免费）；`MustBeAssembling` 防止启动后再注册（[`comm-go/entitlement/registry.go:81-160`](../../comm-go/entitlement/registry.go)、[`socket/socket.go:78-150`](../../comm-go/entitlement/socket/socket.go)）。
- 各服务门控形态：
  - **bkn-backend**：按档位构建多套 gin router，每个请求按当前档位选择 router；未达档的路径变体直接 404，与“没挂这条路由”无法区分（[`edition_routes.go:27-96`](../../adp/bkn/bkn-backend/server/app/edition_routes.go)）；付费服务由付费入口通过 `app.Options` 注入（`NewActionTypeService`、`NewKNVersionService`、`Query.Options` 等，[`app.go:74-80,560-570`](../../adp/bkn/bkn-backend/server/app/app.go)）。
  - **context-loader**：工具、路由、概念类型、监听器、trace 扩展、`kn_version/draft_revision` 都带 `MinEdition`；低于档位时工具不出现、参数不暴露（`server/extension/mcptool`、[`knversionkit.go:30-39`](../../adp/context-loader/agent-retrieval/server/extension/knversionkit/knversionkit.go)、`restroute` 等）。
  - **VEGA**：连接器按 `connectorRequiredEditions` 判定可用性；社区内置只有 MySQL/MariaDB/PostgreSQL/OpenSearch/AnyShare，付费连接器由 EE 调 `RegisterLocalConnector` 注册（[`factory.go:165-230`](../../vega/vega-backend/server/logics/connector/factory/factory.go)）。
  - **bkn-safe**：一组扩展插座——`authzresource`（资源类型级 `RequireEdition`）、`authzseed`、`adminwrite`、`finegrained`、`permdata`、`permobject`、`rowfilter`、`permissionmatrix`、`permissionproposal`、`federation/identity`——由 EE 注入实现；未达档时路由 404、判定默认拒绝或回退（例如 `rowfilter` 回退为不施加限制的 TRUE 计划，但其 resolver 仅 EE 提供）。
  - **bkn-trace**：`enterpriseroute` 插座，EE overlay 注册业务溯源路由与历史投影处理器；社区二进制没有注册者（[`socket.go:130-180`](../../bkn-trace/agent-observability/src/extension/enterpriseroute/socket.go)）。
  - **bkn-agent（Python）**：通过 Python entry point group `openbkn.ee` 加载付费发行包（[`extension.py`](../../infra/bkn-agent/app/extension.py)）；`ProfessionalMounts` 提供 `toolbox / 外部 mcp / skills` 加载器、`licensed()` 与 `edition()` 回调；内置 Agent ID 在 `public_auth.py` 预留，专业版/企业版 Agent 在 EE 仓库实现；社区加载不到时直接按社区行为处理（保存付费挂载返回 403，已有挂载运行时跳过，[`public_auth.py`](../../infra/bkn-agent/app/public_auth.py)）。
  - **Workshop**：社区仓库只有骨架（探针、`Authenticate`、`RequireEdition`、扩展注册点），业务路由由 `workshop-ee` 在 `Boot` 与 `Run` 之间装配；未达档返回与社区版一致的 404（[`routers.go:87-105`](../../workshop/server/driveradapters/routers.go)）。

### 1.7 `ee_dev` 开发桩与发布防护

- 只有 `-tags ee_dev` 才会编译 `gate_dev.go`：用 `OPENBKN_EDITION` 环境变量直接设定档位；**编译期存在、发布二进制中不存在**；bkn-safe 本身不读它（必须真证书或测试注入）。
- CI 的 `reusable-no-dev-gate.yml` 会构建发布镜像并检查二进制：必须包含 release gate 特征串，且**不得包含 `OPENBKN_EDITION`**。因此不存在“生产打开开发开关”的合法路径。

---

## 2. 用户身份认证与授权（企业功能被谁调用）

- **OAuth2/OIDC**：ORY Hydra 签发 token，bkn-safe 提供 `/login`、`/consent`、`/device` 流程；各服务用 Hydra Admin `/admin/oauth2/introspect` 校验，并映射为 `Visitor`（[`comm-go/hydra/hydra.go:154,233`](../../comm-go/hydra/hydra.go)）。
- **API Key**：`bak_<keyid>_<secret>`，由 bkn-safe 签发；服务通过 bkn-safe `/api/safe/v1/api-keys/introspect` 校验，按 key 所属人身份行事（Workshop、mf-model-api、bkn-agent 等均如此；[`api_key.go`](../../workshop/server/drivenadapters/auth/api_key.go)、[`hydra_auth_access.go`](../../workshop/server/drivenadapters/auth/hydra_auth_access.go)）。
- **授权**：bkn-safe 的 Casbin 引擎；业务服务以服务端推导的账户 ID 调 `/api/safe/v1/authz/checks`、`/resource-filter` 等。bkn-agent 公共接口要求真实 OAuth token 或 `bak_`，并转发调用者自己的 token 到 Context Loader（不用服务 AppKey 顶替，避免丢失按用户授权）。
- **企业 SSO**：社区仓库只提供扩展边界（`federation.RegisterIdentityProvider`、`SAFE_SSO_HOOK_KEY` token hook、核心的 LDAP 联邦配置）；具体 OIDC/SAML 等 SSO 实现由付费扩展装配。
- **数据安全边界**：许可过期只降级付费能力，不会锁数据、不会关闭用户授权；entitlement 与 authorization 被刻意分开（[`comm-go/entitlement/entitlement.go:8-16`](../../comm-go/entitlement/entitlement.go)）。

---

## 3. 付费功能地图（实现位置）

| 模块 | 专业版 | 企业版 | 本仓库现状 |
| --- | --- | --- | --- |
| Execution Factory + sandbox | 整服务 | | 0.2.2 已移出社区（#3478/#3484），随付费版发布 |
| BKN Project / BKN Eval | 整模块 | | 付费/私有侧；0.2.2 社区安装不再包含 bkn-project |
| BKN Engine 建模增强 | 行动类、事件类、对象指标、能力挂载、草稿/版本 | 完整版本历史、比较与回退 | 路由/服务外壳与部分逻辑在仓库，由付费入口注入服务实现并做 `AtLeast(Professional)`；企业版版本历史在付费侧 |
| Context Loader | `kn_version/draft_revision`、额外工具 | | 插座与门控在仓库，工具实现由 EE 注册 |
| VEGA | 高级连接器（SQL Server/Oracle 等）、衍生/复合逻辑视图 | SAP HANA（以及 Oracle/Doris 等登记型连接器） | 社区仅有 5 个内置连接器；付费连接器由 EE 注册 |
| BKN Safe | 自定义角色、细粒度授权 | SSO、对象级授权、行过滤、权限矩阵、行动管控 | 插座 + 部分核心判定在仓库，解析器/提供方由 EE 注册 |
| BKN Agent | 工具箱、外部 MCP、Skill 挂载；Eval/图探索等内置 Agent | 沙盘推演（what-if）、任务分析助手、处置输入助手、业务知识助手、业务溯源 Agent | 社区只保留运行时与 `openbkn.ee` 插座；付费 Agent/挂载实现已移至 EE 仓库（#3593 等） |
| BKN Trace | | 业务溯源（时间链/证据链/数据溯源） | `enterpriseroute` 插座；EE overlay 提供路由与处理器 |
| Workshop | | 整服务（应用/发布版本、构建器 AI 对话、事件与任务、图探索画布） | 仅社区骨架 + chart 不发布；`workshop-ee` 在 `openbkn-ee` 构建 |
| kb-api（知识库） | | 是 | 代码注释明确“仅 Enterprise 部署运行”，本仓库无实现 |

档位划分的权威描述见 [`README.zh.md:167-181`](../../README.zh.md)；修订记录见 [`release-notes/0.2.2.zh.md`](../../release-notes/0.2.2.zh.md)。

---

## 4. 开发全部功能的可行方案

### 4.1 先明确合规红线

- [`LICENSE-OPENBKN.txt`](../../LICENSE-OPENBKN.txt) Additional Conditions 1(b)：使用 Professional / Enterprise / Industry 商业权益必须有对应商业订阅；**禁止**直接或间接绕过、禁用、修改或干扰许可检查、激活机制、entitlement 控制或使用限制；禁止共享、复用、转移许可或以隐瞒部署规模等方式规避商业授权。
- 同一节也明确**不禁止**“通过文档化接口独立开发 extensions、connectors、Skills、ontologies、applications”，前提是不复制商业代码、不绕过上述控制。
- 仓库是混合许可：上游 kweaver 文件为 Apache-2.0，OpenBKN 净新文件为 OpenBKN License；分发或自研时要逐文件保留许可头与 NOTICE，不能移除 OpenBKN 商标、版权与许可声明（1(b)(2)）。
- 本地工作区中若删除了 `LICENSE`、`LICENSE-APACHE.txt`、`LICENSE-OPENBKN.txt`，在 fork、分发或提交前必须恢复。
- 下列方案不包含任何绕过许可检查的做法，也不应尝试。

### 4.2 方案 A：购买商业授权，部署官方 EE（推荐）

适用：想要“全部功能”、以生产使用为目标。

步骤概览：

1. 按第 3 节确认所需 edition（Professional / Enterprise / Industry）与功能范围；
2. 通过 license 文件中的商务邮箱（`community@openbkn.ai`）或官方渠道签订阅，获取 `.lic` 与 EE 发行包、安装器、镜像；
3. 准备稳定实例身份：保留 `<release>-instance-id` ConfigMap / `OPENBKN_INSTANCE_ID`（由宿主机 `systemUUID` 派生，不可随机生成，不可在升级或重装中丢失）；
4. 在线部署配置 `config.license.serverURL` 并导入/激活；离线部署使用 request-code + receipt；
5. 验证 `GET /api/safe/v1/capabilities` 中的 `edition / state / capabilities / extensions`；
6. 运维：续期窗口为到期前最后 1/3，过期后 30 天 grace；多副本、升级、备份都要保留实例身份与 `t_license` 行。

优点：最快、全功能、合规、有升级与支持。
缺点：采购成本、与厂商绑定。
对现有 0.1.5 集群：需要先按目标版本升级（注意 0.2.2 起付费/社区模块布局变化和迁移约束），并让厂商确认升级路径与 EE 安装器兼容性。

### 4.3 方案 B：独立自研等价能力（合规边界内，工作量大）

适用：商业采购不可行，或只需要少数特定能力 / 深度定制。

注意：**不要**把自研实现注册进现有付费插座后指望社区版可用——那些调用点仍会做 `AtLeast`，而修改门控本身触犯 1(b)。正确形态是做成你自己的独立模块或服务，通过 Public API 与社区版集成（或作为社区新功能以兼容方式进入你维护的分支），自研代码采用你自己的许可与门控策略。

建议分期（工作量为量级估算，非承诺）：

| 阶段 | 内容 | 粗估 |
| --- | --- | --- |
| M0 | 需求收敛、法务审查、接口与数据模型设计、验收矩阵 | 2–4 周 |
| M1 治理与数据接入 | SSO 扩展、细粒度角色、对象级授权、行过滤、权限矩阵；SQL Server/Oracle/Doris/HANA 连接器与复合视图 | 3–6 个月，3–5 人 |
| M2 引擎增强 | 知识网络版本历史/比较/回滚；事件/行动/对象指标/能力挂载（如确需）；知识库服务 | 3–6 个月，3–5 人 |
| M3 Agent 与溯源 | toolbox/外部 MCP/Skill 挂载、what-if 阶段、任务分析/处置输入/业务知识助手、业务溯源路由与投影 | 4–8 个月，4–6 人 |
| M4 重模块 | Workshop 后端 + 前端页面、BKN Project/Eval、Execution Factory + 沙箱运行时 | 8–18+ 个月，6–10 人（含 Studio 前端） |

全量对齐估计在 **15–30 人年**量级；只做 1–2 个高价值场景通常 3–6 个月可出 MVP。

验证策略：沿用仓库现有的契约测试与边界测试作为行为基线（如 `community_routes_test.go`、`edition_routes_test.go`、`test_paid_mounts_edition.py`、`TestCommunityBuildHasNoEnterpriseRoutes`、`capabilities_test.go`），为自研能力补契约测试；不要在 fork 中削弱或删除许可门控测试。

长期成本：与上游 API、迁移、协议演进分叉，维护成本高；Studio 前端在另一仓库，企业页面可能也在闭源侧，后端自研不等于产品可用。

### 4.4 方案 C：混合 / 合作（多数企业的最优解）

- 购买 EE 覆盖通用能力（Workshop、版本历史、SSO、对象级权限等），**只自研差异部分**：自定义连接器、Skill、工具、Agent、业务应用，通过文档化接口或 socket 扩展。这是许可明确允许的。
- 或与 OpenBKN 谈合作、OEM、源码托管、联合开发；也可把你们实现的通用能力回馈上游。注意贡献条款：提交贡献即授予 OpenBKN 可商用、可再许可的权利，需先评估。

### 4.5 建议

先做一张“业务场景 → 所需能力 → 档位”的矩阵：

- 如果需求覆盖企业版的大部分能力，**方案 A 的总成本大概率远低于自研**；
- 如果只有少量场景或大量定制，选 **方案 C**；
- 把“全部自研”当作最后手段，并分阶段验证商业可行性。

另外需要确认实施基线：是现有 0.1.5 部署，还是仓库当前 `main`（0.3.0）——两者模块布局与门控点已有差异。

---

## 5. 待确认事项

1. “开发全部功能”的具体目标：自研等价能力、落地商业版授权，还是只评估机制与风险？
2. 目标功能优先级（建议列 3–5 个业务场景）。
3. 目标基线版本：现有 0.1.5 部署升级，还是以当前 `main` / 0.3.0 为准。

---

## 附录：关键代码与文档索引

| 主题 | 位置 |
| --- | --- |
| 许可验证库（证书格式、验签、状态机、指纹、自动续期） | Go module `github.com/openbkn-ai/licverify v0.5.1`（`verify.go`、`edition.go`、`fingerprint.go`、`guard.go`、`keys/keys.go`） |
| entitlement 对外接口与快照 | `comm-go/entitlement/entitlement.go` |
| release gate / hub 拉取 | `comm-go/entitlement/gate_release.go`、`hub.go`、`snapshot.go` |
| 组装登记与冻结 | `comm-go/entitlement/registry.go`、`socket/socket.go` |
| 开发桩（仅 `ee_dev`） | `comm-go/entitlement/gate_dev.go`、`.github/workflows/reusable-no-dev-gate.yml` |
| License Hub 服务 | `bkn-safe/server/internal/license/service.go`、`client.go` |
| License 管理/下发/能力接口 | `bkn-safe/server/internal/httpapi/license.go`、`capabilities.go`、`router.go` |
| 许可与实例身份 chart 逻辑 | `bkn-safe/charts/bkn-safe/templates/_helpers.tpl`、`bkn-safe/charts/bkn-safe/values.yaml` |
| bkn-backend 档位路由 | `adp/bkn/bkn-backend/server/app/edition_routes.go`、`app.go` |
| context-loader 扩展与档位 | `adp/context-loader/agent-retrieval/server/extension/` |
| VEGA 连接器档位 | `vega/vega-backend/server/logics/connector/factory/` |
| bkn-safe 扩展插座 | `bkn-safe/server/extension/` |
| bkn-trace 企业路由插座 | `bkn-trace/agent-observability/src/extension/enterpriseroute/` |
| bkn-agent 付费扩展入口 | `infra/bkn-agent/app/extension.py`、`app/public_auth.py` |
| Workshop 骨架与档位门 | `workshop/server/app/app.go`、`workshop/server/driveradapters/routers.go` |
| 用户身份校验 | `comm-go/hydra/hydra.go`、`workshop/server/drivenadapters/auth/`、`bkn-safe/server/internal/auth/` |
| 档位与模块说明 | `README.zh.md`、`rules/ARCHITECTURE.zh.md`、`release-notes/0.2.2.zh.md` |
| 许可条款 | `LICENSE-OPENBKN.txt`、`LICENSE`、`NOTICE` |
