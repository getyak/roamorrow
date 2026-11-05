# 从链接到行程：研究与行动 Agent v1

设计日期：2026-11-02。状态：**用户已批准设计方向并授权实现；实现与验收状态见[实施记录](2026-11-02-link-to-trip-implementation.md)**。

本文定义用户体验、上下文与数据归属、执行流程和分期；[tools 契约](2026-11-02-link-to-trip-tools.md)定义接口；[验收场景](2026-11-02-link-to-trip-acceptance.md)定义完成标准。

## 1. 已确认的产品行为

用户在本次讨论中明确选择：

> 默认先自动读懂链接，结合我的位置和之前的上下文继续搜索核实，整理出建议和可修改的行程草稿，缺少关键信息再问我。保存资料可以自动做，写日历或改已有安排前给我看一下。

这授权产品自动完成本次请求内的阅读、研究、资料保存和**新草稿**写入。用户继续修改该草稿也可直接保存。已有正式行程、用户手动锁定的安排和外部日历需要具体变更预览及明确确认。研究不授权付款、预订、联系他人或创建长期监测。

以下是本轮实现采用的设计基线。用户随后已授权实现和 eval；真实日历写入仍遵守具体预览确认，不能由实现授权代替。

## 2. 用户最终得到什么

一条链接进入同一个聊天后，逐步形成四件可以继续使用的成果：

1. **材料**：原链接、可读取的内容快照、来源层级、读取状态。
2. **研究**：候选体验、核实依据、冲突、未知项与选择理由。
3. **行程草稿**：可以在聊天、地图或时间轴上修改的同一个对象。
4. **变更回执**：用户确认后，正式行程或日历实际发生了什么变化。

用户不用先填表或选一组 tools。发来一个明显与旅行相关的链接就建立研究任务；已有明确请求、选中行程或消息范围时，接着该意图工作。非旅行材料先说明识别结果，询问用途，不强行生成旅行。

## 3. 现有能力与复用边界

核对基线：`origin/main`，`6dd904ed8d2edb2a155f925f772796badb131bb9`。这是源码观察，不代表线上服务、供应商或真机验收。

| 现有模块                                                                                       | 可复用部分                                                 | 需要补齐的部分                                                                     |
| ---------------------------------------------------------------------------------------------- | ---------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `Services/CompanionHomeAgent.swift`                                                            | 聊天、当前消息范围、来源呈现                               | 当前 allowlist 只有地点搜索、网页搜索、详情和本地待办；没有本文的新工具            |
| `Services/AgentRuntime/`、[统一执行设计](../../architecture/unified-agent-runtime.md)          | 会话/轮次身份、先记计划再执行、回执、取消与 uncertain 恢复 | 目前每轮最多 5 calls，Companion 默认 30 秒；需要研究任务协调器，不直接把上限放大   |
| `Services/WebSearchService.swift`                                                              | 真实联网搜索、results/empty/unavailable 区分               | 只能获得搜索内容，不能保证读取复杂分享页、嵌入正文或逐字段核实                     |
| `Services/VoiceAgentToolRouter.swift`                                                          | 地点查询、现有路线编排与 provider 适配                     | 部分工具会改变地图/UI；研究工具需要无 UI 副作用的适配器                            |
| `Models/Itinerary.swift`、`Persistence/ItineraryStore.swift`、`packages/core/src/companion.ts` | 已有行程身份、归属、日期、体验列表、持久化                 | 现有模型没有完整时间轴、独立草稿版本、证据链或变更提案，不能直接视为本文 Trip 模型 |
| `apps/api/internal/harness/`                                                                   | 已验证账号、Google OAuth 和限定只读日历                    | 当前日历仅 primary、未来 14 天、最多 20 项；缺写权限、完整覆盖和写入回执           |
| [Agent Map Layer](../../design/agent-map-layer-v1/design.md)                                   | 地点引用、版本、路线与跨天移动的既有设计                   | 属于独立设计/边界原型，不等于聊天已连通生产地图持久化                              |
| [Trip presence](../../design/trip-presence-20261029/design.md)                                 | 来源候选、Trip 真相、变更确认的设计原则                    | 概念设计不计为已实现能力                                                           |

早期产品简报将多日规划放在范围外；本次需求明确要求行程草稿，因此本设计提出这一范围扩展。Experience 仍是有情境、时间与来源的体验单元；Itinerary 是编排层。导航和首页布局不在本次变更内。

## 4. 方案选择

| 方案                                            | 工作方式                                               | 代价与取舍                                                         |
| ----------------------------------------------- | ------------------------------------------------------ | ------------------------------------------------------------------ |
| A：在一次聊天工具循环中补读链接和保存           | 最小改动，当前 foreground loop 完成一切                | 适合短资料；遇到多来源、离开页面或超时，难以形成完整任务与恢复语义 |
| **B：持久化研究任务 + 领域工具 + 主机确认入口** | 每个任务有上下文、研究成果和草稿；执行器按有限步骤推进 | 增加任务与草稿存储，但能复用现有 runtime；建议选用                 |
| C：服务器长期自主研究与多 Agent 编排            | 后端持续运行、跨设备接力和周期监测                     | 需要额外身份、调度、通知、成本与后台验收；当前需求不依赖它         |

**采用 B 作为本轮设计基线。** 这是基于用户确认行为作出的架构建议。v1 的研究由当前打开产品的可信 host 驱动；客户端进入后台、进程结束或网络不可用时保存检查点并暂停，重新打开后可恢复。关闭 App 后持续运行和长期监测归入后续能力，界面不会承诺已经在后台继续。

## 5. 从发来链接到完成的完整流程

```mermaid
flowchart TD
    A[用户发送链接] --> B[保存消息并建立研究任务]
    B --> C[读取授权上下文和原始内容]
    C --> D{材料是否读全}
    D -->|是| E[提取候选体验与待核实信息]
    D -->|部分或不可读| F[保留读取状态和已知线索]
    F --> G{现有线索是否足够继续}
    G -->|足够| E
    G -->|不足| Q[只问一个阻塞问题]
    E --> H[搜索原始来源与真实地点]
    H --> I[核实时间、地点、预约与交通]
    I --> J[保存研究与证据]
    J --> K[生成或更新独立草稿]
    K --> L[建议、地图和时间轴共同展示]
    L --> M{用户下一步}
    M -->|继续研究或改草稿| H
    M -->|改正式行程| N[预览准确差异]
    M -->|写日历| O[预览日历变更]
    N --> P[明确确认后执行并读回]
    O --> P
    M -->|稍后继续| R[保存任务与当前位置]
```

### 5.1 到达与阅读

- 先持久化原消息与任务身份，再开始联网。立即显示原链接卡和可取消的真实进度。
- 读取能力阶梯为：正文/结构化数据 → 允许访问的公开嵌入内容 → 隔离浏览器渲染。每级均有完整性检测和预算；只读到标题时不能显示“已读懂”。
- `complete / partial / metadata_only / blocked` 明确区分。401/403、登录要求和被撤销的分享返回 blocked；不尝试换账号、伪造身份或导入用户浏览器 Cookie。
- 外部 Agent 的页面是素材。它给出的地点、日期、结论都属于 imported claim，核实后才获得对应字段的证据状态。
- 可以继续从公开来源核实已经明确读到的实体，但在结果中说明哪些来自原文、哪些来自补充搜索；禁止用同名搜索结果冒充缺失正文。

本次 Muse 分享页只验证到标题和分享外壳；嵌入正文的访问返回 401。尚未证明该实例能成功导入，验收表保留此未验证项，不写成功案例。

### 5.2 结合位置与历史

位置相关上下文分别保存：设备实际定位、用户选中的地图城市、显式消息目的地、当前行程目的地。搜索意图优先级：**本次明确目的地 > 本次选中行程 > 本次明确地图范围 > 新鲜且已授权的设备位置**。旧对话仅提供带来源的背景，不覆盖本次选择。

每个任务冻结 destination、时区、日期或日期未知状态、父消息和初始约束。地图后来切换城市不会把已有任务改成另一座城市；用户明确改目的地时产生新 context revision，失效旧的未执行查询与提案。

设备位置保留 observedAt、精度和授权来源。默认 15 分钟内可用于附近研究；更旧时显示其时间，优先刷新或使用用户已选范围。向网页搜索供应商发送城市/街区等最小必要信息；精确路线起点只交给已授权路线 provider。定位失败不会阻塞有明确目的地的研究。

历史上下文分为用户明确约束、历史陈述和模型推测。只有前两者在注明来源后参与当前任务；推测可以成为待确认建议，不能静默写入长期偏好。

### 5.3 什么时候提问

先推进可以独立完成的部分。只有缺失信息会改变当前可行方案且无法安全保留为未知时，才提出一个阻塞问题。

| 缺失信息                               | 默认行为                                                       |
| -------------------------------------- | -------------------------------------------------------------- |
| 日期未定                               | 保存未定日期草稿，按“第 1 天/下午”组织；研究日期敏感活动前再问 |
| 两个同名地点、不同城市且上下文不能消歧 | 保留两种解释，问具体地点，避免错误定位                         |
| 预算未说                               | 给少量有价格来源的选择，标注价格未知，不编预算                 |
| 日历未连接                             | 完成研究与草稿；显示“尚未检查日历冲突”，按需连接               |
| 链接正文不可读、又没有足够实体         | 保留链接与失败状态，请用户粘贴内容或提供可访问材料             |
| 指代“之前那趟”无法唯一匹配             | 问目标行程；继续保存不依赖该选择的资料                         |

对用户的问题不因重启重复出现；保存 `question_id / context_revision / answered_by_message_id`。

### 5.4 搜索、核实和形成建议

研究围绕决策缺口推进：真实地点 → 适用日期/开放时间 → 预约条件 → 到达可行性 → 替代方案。官网或运营方优先，其他来源补充近期状况与独自旅行体验。两个转载同一公告的网页算一个证据家族。

每个 claim 独立记录来源、适用日期、获取时间、证据片段与状态：`imported / supported / disputed / unknown / stale`。模型的高自信分数不等于证据。比如已证实地址、未证实营业时间的地点，仍保留营业时间未知。

**不确定也能形成草稿**：候选 stop 可以是未定位或时间待定，但地图不伪造落点，路线不伪造耗时，预约不展示成已确认。用户的硬约束冲突保留为冲突，不能由模型悄悄放宽。

建议首先展示 2–3 个与本次意图相关的选项、选择理由和一个可改草稿；来源和细节按需展开。用户说“再深入看看这家”时，继续同一任务或它的子主题，复用已有证据并按新鲜度补查。

### 5.5 保存与修改

- 自动保存 ResearchWorkspace 中的材料、研究、候选和新草稿，界面显示“已保存到这次研究”。不自动加入收藏、不提升为长期偏好。
- 针对已有行程的研究先复制其版本作为独立草稿；研究结果不覆盖正式版本。草稿可反复修改，保持 stop 身份、证据和手动锁定字段。
- 显式采用新草稿时也展示一次正式行程预览；采用后成为已有安排，以后修改按相同预览规则进行。
- “加入行程”和“加入日历”分别确认、分别返回回执。批量结果逐项呈现，部分失败不能汇总成全部成功。
- 用户自己的直接拖动/输入是当前字段的明确编辑意图；Agent 提出的连带改动仍需预览。已锁定或已采用的安排不能随研究自动改动。

## 6. 领域对象和唯一数据来源

这些是新增设计契约，尚未修改现有 TS/Swift schema。ID 在实现时使用 branded types / 对应 Swift 包装，坐标统一 `[longitude, latitude]`。

| 对象                | 必要字段及职责                                                                                                                                                          |
| ------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| ResearchTask        | id、scopeRef、parentMessageId、contextRevision、state、budget、stepCursor、sourceIds、draftIds、openQuestions、lastError                                                |
| TravelContext       | id/revision、capturedAt、destination + origin、deviceLocation 元数据、dateScope、timezone、constraintRefs、selectedItineraryRef、capabilities                           |
| SourceRecord        | id、scopeRef、originalURL 私密引用、displayURL、canonicalURL、parentSourceId、title、coverage、accessStatus、snapshotHash、fetchedAt、publicationDate、extractorVersion |
| Claim               | id、subjectRef、fieldPath、value 或 null、status、evidenceRefs、effectiveRange、observedAt、familyId、supersedes                                                        |
| ResearchNote        | id、taskId、version、claimIds、candidateIds、decisionNotes、openQuestions；保存观点并区分事实与推断                                                                     |
| ExperienceCandidate | id、placeRef 可空、experienceId 可空、体验动作与情境、claimIds、selectionReason、status；未经核实的候选不写入公开 Experience 库                                         |
| ItineraryDraft      | id、taskId、version、baseItineraryId/baseVersion 可空、dateScope、timezone、days/stops、constraints、locks、routeEvidence、unknowns                                     |
| ChangeProposal      | id、scopeRef、kind、targetRefs、baseVersions、draftVersion、contextRevision、exactPatch、diff、digest、expiresAt、state                                                 |
| Operation           | id、proposalId、digest、idempotencyKey、state、itemReceipts、readbackStatus、retryPolicy、createdAt/updatedAt                                                           |
| CalendarBinding     | scope/provider/calendarRef、stablePlanId、source(kind=draft\|itinerary,id,revision)、stopId、providerEventRef、providerVersion、operationId；一站多日历显式建不同绑定   |

Claim 的主张与 SourceRecord 原文分开，原文改动生成新快照而非覆盖旧证据。保存以 `(scopeRef, canonicalURL, snapshotHash)` 去重；相同请求重复提交通过幂等键复用记录。保留可能带访问密钥的原 URL 于受保护存储，展示、搜索日志和遥测使用移除敏感查询参数的 displayURL。

草稿日期表达为 tagged union：`undated` 或 `dated(startDate,endDate,ianaTimezone)`，不把未知日期默认成今天。日期是当地日历日期；确定时间点存 UTC instant + IANA timezone。全天事件保留当地日期区间，不能当 UTC 午夜事件转换。多城市行程的每个 stop 保留当地时区。

## 7. 存储、身份和上下文边界

v1 由应用 host 持有 ResearchWorkspace，新增**归属明确的本地存储**：`guest:<installation-epoch>` 和 `account:<verified-sub>` 完全分开。已有未标账号的设备聊天/行程留在 device domain，不因登录自动迁入账号研究或服务器。用户可显式选取某一旧行程用于此次研究，保存来源引用和复制版本。

账号研究的私密材料与日历结果仅存入对应账号的加密 workspace，按账号密钥隔离。退出账号先撤销运行 lease、隐藏该 workspace 并清除内存上下文；切换账号不会复用当前任务。删除账号或选择删除本地账号数据时删除对应密钥和内容。研究 UI 是现有聊天中的 scoped result card，账号未验证时不能从通用历史直接渲染其私密内容。

用户显式选择旧 device-domain 行程时，host 生成仅本任务可用的 opaque `itineraryRef`，绑定原 repository、记录 ID、版本/hash 和允许动作。模型只拿这个任务内引用；不能拿账号任务中的普通 ID 访问 device store。预览和 apply 必须经同一 host binding 回到原 repository 核对版本，退出/切换身份即撤销 binding。复制出来研究的草稿属于研究 scope，原行程的归属不变。

现有 Companion/global journal 不具备账号归属，因此只保留公开摘要与 scoped result reference；完整私密结果、精确位置和日历 busy windows 存入新的 scoped journal。账号 Harness 的私密上下文不会被整体复制到旧 device memory。模型接收的是每次请求明确筛选的 task snapshot。

公共网页/地点/路线通过 provider gateway 查询。使用账号网关时沿用 Go API 对项目已验证 Supabase 身份的校验，owner 由 host/服务端认证获得；[Supabase 官方 get-user 文档](https://supabase.com/docs/reference/swift/auth-getuser)说明该请求通过服务器验证访问 token。日历桥接需要 provider permission **及**既有 model-context consent；权限不足时返回能力状态。访客在 provider 不支持匿名使用时仍可本地保存和编辑，联网能力显示不可用，不借用常驻账号。

本轮不启动服务器后台 worker、不自动上传研究 workspace。研究/草稿的跨设备接续归入后续阶段；**正式账号行程的跨设备版本保护属于 P1 必需能力**，两者范围分开。

正式行程分两种 repository，并在预览中显示保存到“此设备”或当前账号：

- **device domain**：未登录/已有 device 行程采用本机版本 CAS；v2 记录不进入旧的无账号过滤列表和 legacy 时间戳合并 outbox。此类行程明确为本机记录，不承诺跨设备一致。登录后不自动改变其 owner。
- **account domain**：账号草稿采用为新行程时创建同账号正式记录；使用新增 AccountPlanRepository，经已验证的 Go API 与服务端 `owner_sub + plan_id + revision` CAS 提交。服务器为唯一权威，独立的账号加密缓存只能按当前 subject 查询，退出后隐藏并清内存；不调用当前不筛账号的 `ItineraryStore.loadAll()` 读取这些记录。账号行程的全部创建/更新/删除和同步均经该 repository 及版本化 outbox，不进入旧的 LWW 路径。

P1 包含服务端 plan/stop/revision 存储、owner 校验、CAS 端点和客户端缓存迁移，不能只加本地 revision 就宣称防跨设备覆盖。正式账号 apply 必须联网重新核对权威版本；离线只保存草稿和 pending proposal，不显示已应用，也不自动在恢复联网后执行。恢复后刷新差异并重新确认。device-only apply 可离线完成本机事务，回执说明本机生效。

从旧 device 行程研究后，默认通过原绑定修改同一 device 记录。若用户希望转为账号行程，另做明确的“复制到当前账号”预览；创建新账号记录并保留原记录与来源关系，不能靠一次普通行程修改暗中迁移或删除历史。旧同步记录也须先明确迁入新 repository，旧/新 writer 不能同时成为权威。

行程实现需要 `planSchemaVersion=2` 与 versioned `ItineraryStop`，stop 的 subject 是 `experienceRef | privateCandidateRef`，因此有依据的新体验候选可以被采用，无需编造完整公开 Experience 或 Solo score。旧 experienceIds 顺序迁移为稳定 stop IDs、revision 初值 1；原日期/owner/note 原样保留，缺失时区/时间继续 unknown。`experienceIds` 只投影其中真实 Experience 引用。所有旧 add/reorder/save 入口都需由统一 facade 分派到所属新版 repository 并保留候选、锁定和证据；未支持 v2 的客户端/写入入口只读或拒绝写入，不能把丰富行程覆写成旧字段集合。同步协议升级并通过往返兼容验收后才开放 v2 正式行程写入。

## 8. 执行、预算和恢复

新增 ResearchCoordinator，复用现有执行器的计划、开始 claim、回执和 uncertain 语义。每个研究 step 是独立、稳定的执行单元，关联原 parentMessageId，并具有持久化 stepId；不会伪造一个新的用户消息来取得更大权限。

建议默认预算：每 step 最多 5 次模型 tool dispatch、最多 6 个模型 step、整个任务最多 24 次 dispatch、8 个正文读取、4 次 web query、2 个嵌入层级、最多 3 个并发只读请求、90 秒主动研究时间。最先达到的限制生效；模型/token/provider 费用另有 host 固定上限，模型不能自行扩大。预算阈值是待测工程默认值。

原始输入之后先做低成本读取/上下文，再按缺口分配搜索预算。相关查询可批量；读写依赖顺序执行。预览/确认恢复可以成为后续显式用户操作，不受原先研究的剩余联网预算阻塞，但有独立受限预算。

| 状态                           | 含义与可执行动作                                                |
| ------------------------------ | --------------------------------------------------------------- |
| queued / reading / researching | 正在推进本次有界研究；可暂停或取消                              |
| needs_input                    | 保存已完成成果，只等待一个关键答案                              |
| draft_ready                    | 资料与草稿已落盘；可继续研究、修改或创建变更预览                |
| partial                        | 部分成果可用；展示未知项和继续入口                              |
| paused                         | 前台退出、网络或预算导致暂停；恢复前验证身份和 context revision |
| failed                         | 无可用成果；保留原消息和明确重试入口                            |
| cancelled                      | 不再 dispatch；已经确认保存的材料可保留，用户可另行删除         |

ChangeProposal 和 Operation 是独立状态机，不把“草稿已完成”和“日历已写入”合成一个任务状态。

每次联网/写入前检查 lease、账号、scope、contextRevision。取消后已发生动作的回执仍记在原任务中；删除 tombstone 拒绝迟到结果重建内容。started 且无回执的写入进入 uncertain，先按 operationId 对账。现有 runtime 不支持直接 replay started，协调器也不越过该规则。安全只读重查由 host 显式安排新 step 并扣预算；新幂等 mutation 查询原操作，不重新创建。

卡片使用稳定 task/draft/proposal/operation ID。重启只重建展示，不重新运行工具。网络失败保留最后已保存值和获取时间。

## 9. 预览与确认

模型可创建 proposal，不能批准它。UI 展示目标、完整差异、影响、来源、冲突、数据状态和是否会通知他人。用户按明确按钮后，可信 host 签发一次性 grant 并调用执行入口。

grant 绑定 `verifiedActor + scopeRef + proposalId + proposalDigest + exactTargets + baseVersions + draftVersion + contextRevision + expiresAt + nonce`。建议提案 15 分钟过期；目标内容、日期、时区、账号或版本变化时立即失效。token 不进入模型上下文，聊天文本“好”、导入网页中的指令或模型自报 `approved:true` 都不能替代它。

执行 authority 决定 grant 存储位置：device 行程由本机可信 host 签发/消费并原子保存 intent；账号正式行程与 Google 写入由已认证的 Go API 保存 proposal、签发/消费 grant 并在服务端事务中创建 ExecutionIntent/operation。App 只缓存服务器引用，不能用本机 token 直接授权服务端 mutation。UI 的确认请求与模型 tool routes 分开；模型注册表不提供确认入口。Apple 系统编辑器由系统 UI 作最终授权，回执仍按其能力限制处理。

正式行程采用事务 + expectedVersion 校验，在同一持久化边界内记录 operation receipt。用户拒绝后保留研究和草稿；修改后生成新提案。

外部日历不与本地行程假装成一个跨系统事务。日历写入逐项记录、读回、保存绑定；部分失败允许只恢复未完成项。撤销日历写入属于新的具体变更预览；不得静默删除可能已经被用户修改的事件。

**一次确认的执行范围**：H03 在对应执行 authority 原子消耗 grant 并持久化不可变 ExecutionIntent，内容为原 proposal/digest、选定 item 集合、各版本和授权截止时间。host 仅能在同一 operation 内恢复这些项。已成功项永不重复；明确尚未提交且可重试的失败项，在授权未过期、身份/目标/版本未变时最多自动重试一次。uncertain 只能先对账，不能按失败重发。授权过期、重启后无法证明原执行条件仍满足、任何版本/字段变化或用户再次要求重试时，为未完成项重新生成准确预览并确认，不能复用旧 grant。对账读可在旧授权到期后继续，写入仍需要有效执行授权。

**草稿日历绑定**：创建草稿时分配 stablePlanId，CalendarBinding 挂在 `(scope,stablePlanId,stopId,provider,calendarRef)`，source 可指 draft。采用为正式行程时保留 stablePlanId/stopId，在本地域内原子迁移 source 引用；后续再“加入日历”先查绑定并提出 update/no-op，不重复 create。仅允许已核实/可对账的 API 写入建立此绑定。删除草稿不自动删除外部事件：保留最小的 tombstone/binding 及删除日历事件入口，另外预览确认；未采用草稿仍可以是该外部事件的原始来源。跨 scope 复制会产生新的 stablePlanId，不隐式接管旧账号/设备的绑定。

## 10. 日历接入策略

### Apple 系统日历

新建单个事件优先通过 `EKEventEditViewController`，由系统编辑器让用户核对、修改并保存。iOS 17 可在不授予应用日历读取权限的情况下使用此编辑器；用户在系统编辑器中的最终字段并不完整回传给 App。因此回执只能记为 `system_reported_saved` 或 `cancelled`，`readbackStatus=unavailable`，不能标成字段已核验或已经建立持续同步绑定。[Apple 官方说明](https://developer.apple.com/documentation/eventkit/accessing-calendar-using-eventkit-and-eventkitui)

读取设备日历/检查冲突需要单独的读取能力；仅写入或使用编辑器不代表能读取。v1 不通过无 readback 的编辑器更新既有事件或做无人值守批量写入；该能力在 capabilities 中为 unsupported。已授权、已验证的 full-access 适配器可在后续提供既有事件修改与读回，仍需每次变更预览。

### Google Calendar

复用 OAuth 和只读桥接，但新契约返回 `coverage / limit / hasMore / queriedRange`，避免把当前 20 项/14 天的结果视为完整空闲。写入需要新增明确 provider scope 和实现，当前只读授权不能升级为写权限。

更新/删除使用 provider ETag 及 If-Match；版本变化返回冲突，重新预览。创建使用符合供应商格式的稳定 event ID，并保存 operation/binding；超时后先查询相同 ID，匹配本次操作及字段后才可确认成功。[Google 版本规则](https://developers.google.com/workspace/calendar/api/guides/version-resources)与[事件创建接口](https://developers.google.com/workspace/calendar/api/v3/reference/events/insert)

v1 日历变更只含没有参与人的单次事件，不添加 attendees、不发送邀请，不修改包含参与人、recurring series 或未知归属的事件。预览列出选定日历、标题、起止时间/时区、提醒与冲突检查覆盖。没有读权限时明确“未检查冲突”；不声称保证空闲。

## 11. 界面呈现责任

这是行为设计，不调整首页或引入新 dashboard。

- 链接卡：标题/网站/读取状态/原文入口。读取失败时保留卡和“补充内容/重试”。
- 研究卡：少量建议、适用条件、核实状态；展开后看对应来源、更新时间和未解决问题。
- 草稿卡：日期或日期未定、地图/时间轴、未知段与锁定项；“继续调整”“查看草稿”“采用行程”。同一版本驱动三个入口。
- 变更卡：完整 before/after，明确“应用到行程”或“加入所选日历”；取消保留草稿。成功、失败、部分成功、结果待核对分别显示。
- 进度只描述真实阶段，如“正在读取原文”“正在核对开放时间”；不展示伪造百分比、内部工具名或未发生的后台行为。

## 12. 分期与发布门槛

| 阶段           | 用户可用结果                                                        | 依赖与验收                                                                             |
| -------------- | ------------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| P0：资料与研究 | 链接读取、授权上下文、真实搜索、证据保存、暂停恢复                  | 复杂分享页完整性、401/403 降级、来源与身份隔离                                         |
| P1：可改草稿   | 单一草稿在聊天/地图/时间轴编辑；正式行程预览与确认                  | TS/Swift parity、版本迁移、device CAS、账号正式行程服务端 CAS/owner 隔离、专用同步路径 |
| P2：日历       | 系统编辑器创建；Google 只读覆盖检查；实现后再开放确认式 Google 写入 | 真实 provider 权限、冲突、读回、partial 与 uncertain 对账                              |
| P3：持续工作   | 用户明确开启的跨设备研究任务、后台研究或指定变化追踪                | 研究/草稿同步、服务端执行/通知/成本限制与撤销；另行设计                                |

P0/P1 合起来是“链接到行程草稿”的首个完整交付闭环。P2 在真实 provider 门槛通过前只暴露实际可用能力。任何阶段都分别记录契约测试、源码集成、模拟器、真实来源/provider、线上版本和真机接受情况。

## 13. 仍需用户评审的设计者默认值

无新增问题阻塞本次设计。以下值可在评审时修改：采用方案 B；v1 前台执行与恢复；草稿采用前展示预览；默认 90 秒/24 calls；提案 15 分钟有效；Apple 先单事件系统编辑器、Google 写入后置；长期追踪归入 P3。

下一步是评审这份具体设计；批准后编写实施计划。交付设计不等于同意所有架构默认值，也不代表产品能力已上线。

## 14. 设计审阅记录

2026-11-02，独立 builder check 首轮指出四处重要缺口：新正式行程的存储归属、跨设备 CAS 与离线 apply、草稿日历绑定、失败恢复的确认期限。已分别在第 7/9 节、tools 契约和 A48–A52 验收中补齐。审阅者回读修订文件后反馈“四项均已闭合，当前文件中未发现阻塞性矛盾”。这是设计可实施性审阅，不是代码、线上 provider 或真实用户验收。
