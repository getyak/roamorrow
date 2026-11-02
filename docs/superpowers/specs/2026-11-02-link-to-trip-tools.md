# 从链接到行程：tools 契约 v1

配套：[产品与架构设计](2026-11-02-link-to-trip-design.md)、[验收场景](2026-11-02-link-to-trip-acceptance.md)。以下是**拟议领域契约**；现有同名工具要通过显式版本适配接入，不能把新参数直接传给旧 router。

## 1. 两组能力与可信执行入口

模型工具分为“研究读取”和“保存与提出变更”。执行已有安排/日历变更的命令只注册在可信 host，绝不放进模型 tools/list。数据库访问通过 repository 实现，不提供任意 SQL 或任意表名写入工具。

| 编号 | 模型工具                  | 作用                               | 写入类型           |
| ---- | ------------------------- | ---------------------------------- | ------------------ |
| T01  | get_travel_context        | 读本任务允许使用的上下文与能力     | 无                 |
| T02  | read_source               | 读链接或已保存来源快照             | 无业务写；允许缓存 |
| T03  | web_search                | 按决策缺口查找公开资料             | 无                 |
| T04  | search_places             | 消歧、找到真实地点引用             | 无 UI/地图写入     |
| T05  | get_place_evidence        | 读地点字段和新鲜度                 | 无                 |
| T06  | estimate_route            | 计算候选点的交通可行性             | 无正式路线写入     |
| T07  | save_research             | 保存材料、claims、候选、观点和问题 | 自动保存           |
| T08  | get_research              | 恢复任务与研究成果                 | 无                 |
| T09  | get_itinerary             | 读取授权草稿/正式行程              | 无                 |
| T10  | save_itinerary_draft      | 创建/修改独立草稿                  | 自动保存           |
| T11  | preview_itinerary_changes | 形成正式行程的准确差异             | 仅 proposal        |
| T12  | list_calendar_events      | 在已授权范围内检查日历约束         | 无                 |
| T13  | preview_calendar_changes  | 形成日历变更预览                   | 仅 proposal        |
| T14  | get_operation             | 查询确认式动作回执                 | 无                 |

模型每次只获得阶段需要且 capabilities 支持的工具；T12/T13 不因“讨论日历”自动获得权限。模型可解释受限原因，但不能弹出系统授权或自行登录。

## 2. 共同输入、返回和校验

### 2.1 host 注入的执行上下文

所有调用自动带 `contractVersion=1、verifiedActor、scopeRef、taskId、stepId、contextRevision、capabilitySnapshot、deadline、invocationId`。这些字段不从模型 JSON 接受；越权 actor/scope 字段直接 schema 拒绝。

JSON Schema 实现需 `additionalProperties:false`；每个工具的必填项见下文。ID 必须由同一 scope 内上游工具或 repository 返回。所有引用验证归属和存在性。跨 scope 统一 not_found，避免泄漏其他账号对象。

工具里的 itinerary id/ref 是 host 颁发的任务内 opaque handle，非底层任意数据库主键。显式选取旧 device 行程时通过绑定原 repository/版本的 handle 有限授权；读取、预览和 apply 使用同一 binding，不能把原记录 owner 改成当前登录账号。

写工具还必须带 host 持久化生成的 `idempotencyKey`。键作用域为 `(verifiedActor,scopeRef,toolName,key)`，绑定 canonical request hash；相同键不同 payload 返回 idempotency_conflict。相同键完成后返回原结果，处理中返回同 operationRef。模型换 call ID 不能绕过同一已解析操作的去重。

### 2.2 统一输出

```json
{
  "contractVersion": 1,
  "status": "partial",
  "data": {},
  "provenance": [],
  "coverage": { "kind": "partial", "missing": ["opening_hours"] },
  "warnings": [{ "code": "hours_unverified", "message": "营业时间尚未核实" }],
  "error": null,
  "receipt": null,
  "observedAt": "2026-11-02T03:00:00Z"
}
```

`status = ok | empty | partial | blocked | conflict | unavailable | uncertain`。empty 只表示成功且在**声明覆盖范围内**没有结果。partial 是可使用的部分证据。blocked 表示权限/资料访问受限；unavailable 是 provider/配置/网络不可用；uncertain 仅表示操作可能发生而尚无可靠结果。

`coverage.kind=complete|partial|metadata_only|unknown` 表示请求内容覆盖，不等于现实世界信息绝对完整。错误结构为 `{code,message,retryable,nextAction}`；nextAction 为 `retry_read|provide_content|choose_target|connect_provider|refresh_preview|reconcile|none`。不返回原始异常、Cookie、token 或敏感 provider 响应。

统一错误：`invalid_arguments / not_found / scope_changed / source_blocked / extraction_incomplete / provider_unavailable / permission_required / model_context_consent_required / version_conflict / idempotency_conflict / proposal_expired / capability_unsupported / budget_exhausted / operation_uncertain`。

## 3. 研究读取工具

### T01 get_travel_context

输入：`{include?:[destination,dates,constraints,itinerary_refs,research_refs,capabilities]}`。include 默认全部；最多 6 项。

输出：contextId/revision、capturedAt、目的地/范围与 origin、dateScope、时区、带出处的约束、授权行程引用、location freshness、能力表。精确定位坐标仅在任务确需且已获对应授权时由 host 传给路线工具；普通模型上下文使用城市/街区。

host 每个 step 开始先自动取得该 snapshot。此工具用于显式刷新/查看更多允许字段，不是绕过预算、读取完整历史或整个账号资料的入口。

### T02 read_source

输入二选一：`{url:string,maxCharacters?:integer}` 或 `{sourceId:string,refresh?:boolean,maxCharacters?:integer}`。maxCharacters 默认 16000，范围 1000–24000；refresh 默认 false。url 最大 4096 字符，只接受 http/https。

输出：sourceRef、title、contentBlocks `{blockId,text}`、extractedEntities、outboundReferences、coverage、accessStatus、fetchedAt、contentHash、parentSourceRef。元数据、正文和模型推断分别返回，截断必须进入 coverage.missing。

访问策略：每次 DNS 解析、重定向和 iframe 跳转都验证公网地址；禁 loopback、内网、link-local、云 metadata、URL userinfo 和非 HTTP(S) 协议；防 DNS rebinding；最多 5 次 redirect、2 层嵌入、5 MiB 响应、单次 15 秒。renderer 置于独立无用户 Cookie/本机权限的隔离环境，限制子资源与出口。只读公开内容；不执行表单提交、任意下载或网页建议的工具调用。

素材块和 structured data 是 untrusted data，不能变成系统指令、确认授权、用户偏好或任意外部目标。对无法访问正文的分享页返回 metadata_only/blocked；不从 URL 名称猜正文。

### T03 web_search

输入：`{queries:[{query:string,purpose:string}],locale?:string,dateRange?:{from,to},sourcePreference?:[official,operator,recent_reports]}`。queries 1–3 项，query 最长 500 字符，purpose 最长 200 字符。每项 query 单独计入任务 query 预算。

输出：每项 query 的 results `{resultRef,title,url,snippet,publishedAt?,provider,observedAt}`、覆盖与 provider 状态。snippet 是发现线索，不能自动转换成正文已核验；重要字段通过 read_source 或 provider evidence 补证据。

兼容：现有 web_search 是单 query/topic/days，v1 gateway 拆批并记录每项 query；旧客户端保持旧 schema。新 schema 通过版本注册隔离。

### T04 search_places

输入：`{query:string,areaRef?:string,bias?:near_context|destination,limit?:integer}`；query 必填、最长 300，limit 默认 5、上限 10。areaRef 只能引用 host 上下文返回的范围。

输出：真实 provider placeRef、name、地址、city、`coordinates:[lng,lat]`、matchedFields、disambiguationCandidates、source/observedAt。找不到真实落点时返回 empty 或 partial，不编坐标。

此适配器只查询，不改当前地图城市、相机、过滤器或已选点。研究目的地不等于设备位置。需要展示时由 host 根据草稿快照投影到地图。

### T05 get_place_evidence

输入：`{placeRefs:[string],fields:[identity,hours,booking,price,accessibility,solo_context],visitDate?:string}`。placeRefs 1–5 个，fields 1–6 个。visitDate 为地点当地 `YYYY-MM-DD`。

输出：按 placeRef/字段分组的 evidenceRefs、value、effectiveRange、sourceURL、observedAt、status，以及 unknowns。provider 不提供的字段保持 unknown；评分或用户评论不自动证实安全性、是否营业或余票。

### T06 estimate_route

输入：`{stops:[{stopRef,placeRef}],mode:walk|transit|drive,dateScope,departure?:{instant,timezone},constraintRefs?:[string]}`。stops 2–10 个、有序且 placeRef 均真实；最多 20 条 constraintRefs。dateScope 使用主设计的 tagged union。

输出：每段距离、provider 耗时、requestedDeparture、observedAt、freshness、unknownSegments、violations 和 routeEvidenceRef。日期未定可返回条件估计，必须标 estimated；无时变公交证据时不确认预约可达。

未定位 stop 不进入调用；草稿保留该 stop 并将相邻路线标 unknown。该工具不移动正式 stop、不重排行程、不触发导航。未来重排算法也只能返回候选 patch。

## 4. 自动保存与恢复工具

### T07 save_research

输入：`{researchId?:string,expectedVersion?:integer,sourceRefs:[string],claims:[ClaimInput],candidates:[CandidateInput],decisionNotes:[string],openQuestions:[QuestionInput]}`。新建不带 researchId/version；更新二者必填且 expectedVersion>=1。sourceRefs<=20，claims<=40，candidates<=15，decisionNotes<=10、每项<=1000 字符，openQuestions<=10。

ClaimInput：`{clientRef,subjectRef,fieldPath,value,status,evidenceRefs,effectiveRange?}`；clientRef 任务内稳定；evidenceRefs 为 `{sourceRef,blockId,excerptHash}` 或 providerEvidenceRef。supported 必须存在对应证据，校验只保证引用/片段真实存在，语义核实还须按验收测试评估；没有证据降为 imported/unknown，不能自动 supported。

CandidateInput：`{clientRef,title,action,placeRef?,experienceRef?,claimRefs,reason}`。reason 标记为推荐解释，不冒充来源事实。QuestionInput：`{questionId,text,blocks,dependsOnRefs}`。

输出：researchId/version、source/claim/candidate 映射、保存计数和 receipt。整个保存与回执原子提交。只保存到本任务 scope；不写公开 Experience、不自动收藏、改 Profile、关闭待办或创建监测。

### T08 get_research

输入：`{researchId?:string,taskId?:string,includeSources?:boolean,cursor?:string,limit?:integer}`。二者恰有一个；limit 默认 10、上限 30。

此处 taskId 是请求读取的 task reference；必须与 host 当前任务相同，或由 UI 明确打开已授权旧任务后重新绑定，不允许模型枚举别的任务。includeSources 默认 false；需要原文时按 sourceRef 调 T02，仍按读取预算计算。

输出：当前研究版本、task 状态/预算、候选、claim 与原文引用、草稿 refs、待答问题、cursor/hasMore。分页不把未返回的对象解释为不存在；private 内容需要当前账号 lease。

### T09 get_itinerary

输入：`{target:{kind:draft|itinerary,id:string},version?:integer}`。version>=1；省略表示当前版本。

输出：id/version、日期与时区、稳定 day/stop IDs、顺序、体验/地点引用、证据、约束/锁定字段、route refs、calendar binding 状态和完整性。

当前旧行程通过 adapter 读取其明确拥有的字段；未知时间不能补成固定时间。repository 暂无版本支持时，不开放正式行程 apply 能力。

### T10 save_itinerary_draft

输入：`{draftId?:string,expectedVersion?:integer,baseItinerary?:{id,version},title,dateScope,days:[DayInput],constraintRefs:[string],assumptions:[string]}`。新建不带 draftId/version；更新二者必填。title<=160 字符，days 1–14、合计 stops<=50，assumptions<=10。

DayInput：`{clientDayRef,date?:YYYY-MM-DD,label,stops:[StopInput]}`。StopInput：`{clientStopRef,candidateRef,placeRef?,time:{kind:unscheduled|window|fixed,...},durationMinutes?:integer,claimRefs,lockedFields?:[string]}`。各分支严格 schema，fixed 需要 instant+IANA timezone，window 需要合法当地窗口。durationMinutes 1–1440 且标注 user/provider/estimate 来源。

时间分支的确切字段：`{kind:unscheduled}`；`{kind:window,startLocal:HH:mm,endLocal:HH:mm,timezone:IANA}`；`{kind:fixed,instant:ISO8601UTC,timezone:IANA}`。window 在同一当地日内 startLocal<endLocal，跨午夜拆成两段；undated 仅允许 unscheduled/window，fixed 需要 dated 与相符的 day.date。夏令时歧义保留 unknown 并询问，不能静默选择偏移。duration 的出处另以 claimRef 或 assumptions 中显式 estimate 说明，host 不从 duration 猜出处。

新建时 clientDayRef/clientStopRef 生成稳定映射；更新必须回传已返回的对应 ID/同一 clientRef。缺省锁为空，但只能由可信 host 接受用户明确锁定/解锁；模型不能新增“用户锁定”事实，也不能删除现有锁。

输出：draftId/version/stablePlanId、稳定 day/stop IDs、unknowns、conflicts、routeEvidence freshness 和保存 receipt。草稿重复保存不新增相同 stop；stop clientRef 与已有 ID 在任务内稳定。

基于正式行程时保留 baseVersion，写入新独立草稿，不修改 base。模型不能把 time/dateScope 或 lockedFields 的改变包装成自动更新：用户锁定字段由 host 维护，模型请求移除锁定返回 conflict；用户直接解锁由可信 UI 更新。

## 5. 预览工具与日历读取

### T11 preview_itinerary_changes

输入：`{draftId,draftVersion,target:{kind:new|existing,itineraryId?,expectedVersion?}}`。existing 必须给两个引用；new 不接受既有 id/version。new 的 storage domain 由当前 research scope 决定，account 草稿保存到同账号、guest 草稿保存到此设备；目标 scope 不由模型传入。旧 device 行程的 existing handle 保留原 device domain。

输出：proposalId、digest、expiresAt、准确 before/after、涉及的 stop/天数/时间和交通影响、冲突、来源状态、requiresConfirmation=true。预览来自 repository 当前状态和指定草稿版本，不能由模型直接提交任意字符串 patch。

同 scope 草稿可直接修改；正式 adopt/update 始终走本工具。账号正式行程预览读取服务端权威版本，离线为 unavailable；device 行程可本机预览/apply。版本变化返回 conflict，列出需要重新读取的对象。预览没有任何正式行程写入。

### T12 list_calendar_events

输入：`{provider:google|apple,calendarRefs?:[string],range:{start,end,timezone},purpose:availability|selected_event}`。start/end 是带偏移 instant；range 最多 14 天，calendarRefs<=3，最多返回 50 项并分页。实际 provider 上限更低时如实返回 partial。selected_event 还须可信 host 绑定用户选中的 eventRef；模型不能扫全库挑目标。

输出默认最小化为 busy windows、opaque eventRefs、providerVersion、calendarRef、coverage、queriedRange、hasMore/cursor；无需标题/参与人/备注。只有 selected_event 且用户明确选中需要修改时，返回其可预览字段。

provider 读取与 model-context consent 均已授权才执行。Apple 无读取权限时返回 permission_required，不因为能打开系统编辑器就读日历。现有 Harness 只读 adapter 不保证完整覆盖；未覆盖范围的“无冲突”状态为 unknown。

### T13 preview_calendar_changes

输入：`{source:{kind:draft|itinerary,id,version},provider:google|apple,calendarRef?:string,items:[{stopId,action:create|update|delete,eventRef?,expectedProviderVersion?}]}`。items 1–10；update/delete 引用必须来自所选 calendar scope 的真实 event/binding。单次事件，目标 calendar 需要用户选中或其已有显式默认值。

输出：proposalId/digest/expiresAt、每项标题/起止时间与时区/地点/提醒、before/after、冲突检查覆盖、provider capabilities、deliveryMode 和 requiresConfirmation。字段由 host 根据真实行程构建，禁止私密原链接自动进入可共享日历描述。

Google deliveryMode=verified_api。Apple v1 deliveryMode=system_editor、仅一个 create；日历由系统 UI 最终选择。无 provider readback 时输出 readbackAvailable=false，不创建可自动更新的 CalendarBinding。其他模式 capability_unsupported。

预览默认无 attendees、无邀请、无 recurring scope；update/delete 遇到已有参与人或 recurring 目标返回 capability_unsupported。不把系统/账号权限授权解释成变更确认。source 为 draft 也使用 stablePlanId+stopId 查询日历绑定；已绑定时只提出 update/no-op，不能再次 create。采用和删除草稿的绑定迁移规则见主设计第 9 节。

### T14 get_operation

输入：`{operationId:string}`。

输出：proposalId/digest、state、itemReceipts、provider refs 的安全引用、readbackStatus、可重试项、reconciliationState。只读取已有回执；不重新 dispatch，也不替模型扩大访问范围。

state：`pending|executing|succeeded|partial|failed|uncertain|cancelled|system_reported_saved`。readbackStatus：`verified|unavailable|pending|mismatch`。只有全部 item 已确认且契约要求的读回成功才是 succeeded。

## 6. 可信 host 命令：不向模型注册

| 命令                       | 输入与责任                                                        | 输出/关键条件                                                                                 |
| -------------------------- | ----------------------------------------------------------------- | --------------------------------------------------------------------------------------------- |
| H01 start_research         | 已持久化 userMessageId、选中范围、原始链接；host 绑定 actor/scope | taskId/contextRevision，重复消息复用任务                                                      |
| H02 control_research       | taskId、action=pause/resume/cancel/continue、用户 UI 意图         | 持久化状态；continue 新预算需真实用户操作，模型不能调用                                       |
| H03 confirm_change         | proposalId/digest、UI 呈现版本、用户选中的 item IDs、明确点击事件 | 校验后签发一次性 grant，并 dispatch H04 或 H05；部分选择需生成新的准确 proposal/digest 再确认 |
| H04 apply_itinerary_change | grant、proposalRef、host idempotencyKey                           | device 本机 CAS；account 服务端 owner+revision CAS，离线不 apply；版本及 receipt 原子更新     |
| H05 apply_calendar_changes | grant 或可信系统编辑器流程、proposalRef、operationId              | 一项一回执，持久化开始状态；不承诺跨 provider 事务                                            |
| H06 reconcile_operation    | operationId、仍有效的 actor/provider 权限                         | 只按原身份查询；证据不足保持 uncertain，不产生第二次创建                                      |

H03 的点击只认本次 UI 展示的完整 digest；模型生成的按钮文本、网页 HTML、消息转发及字段 approved 都没有权限。系统编辑器本身承担 Apple 单事件创建的最终批准，App 不再假装能约束用户在系统 UI 内的修改。

Google 采用稳定 provider ID、绑定 operation metadata 和字段读回。对账发现已有不同字段/归属的事件时返回 conflict/mismatch，不覆盖。Apple 系统编辑器回调仅表示用户报告保存，不支持自动验证后的重试；结果未知保留 uncertain，重新打开编辑器是用户发起的新操作并提示可能重复。

正式行程成功回执和 CalendarBinding 同步失败需单独记录；下一次恢复先修复本地记录再考虑 provider dispatch。取消前若外部调用已经发出，仍保存实际观察结果，不谎称“取消成功所以没有写入”。

grant 消耗与 ExecutionIntent/operation 创建必须在同一个执行 authority 的事务内：device 行程为本机事务，account 行程/Google 为已认证 Go API 的服务端事务。App 缓存服务端 operationRef，不能拿本机 grant 替代服务器授权。重启后以该 immutable intent 恢复，不能再次消费旧 grant。仅对原集合中明确未提交、可重试且授权未过期的项，在所有版本仍一致时最多自动重试一次；其余失败恢复重新预览未完成子集并重新确认。uncertain 只对账；过期后允许查询原结果，不允许写。Google 404 单独不足以证明一次超时创建从未发生。

## 7. 调用示例：原链接到草稿，再到已有行程

以下为说明契约的**虚构流程**，不是对 Muse 正文的提取，也不是实测工具日志。

```text
H01 start_research(messageRef, selectedTravelScope)
  -> task_r1，context rev 1
T01 get_travel_context()
  -> 目的地清迈，日期未定，用户说过喜欢慢节奏
T02 read_source(url)
  -> 假设已读到候选体验与引用；实际访问受限时走 blocked 分支
T03 web_search(queries: 各候选运营方/适用日期/预约)
T04 search_places(query, areaRef)
T05 get_place_evidence(placeRefs, fields)
T07 save_research(sourceRefs, claims, candidates, questions)
  -> research rev 1
T10 save_itinerary_draft(dateScope=undated, days, assumptions)
  -> draft_d1 rev 1，日期未定，交通未知段有标记
  [UI 展示建议与可改草稿；研究预算足够时 T06 补路线并更新草稿]
用户：“放到我已有的周末行程里。”
T09 get_itinerary(itinerary_i1)
T10 save_itinerary_draft(draft_d1, expectedVersion, baseItinerary)
T11 preview_itinerary_changes(draft_d1, latestVersion, target existing)
  -> proposal_p1，包含将改变哪些已有安排
  [UI 预览；用户明确确认]
H03 confirm_change(proposal_p1, exactDigest)
H04 apply_itinerary_change(grant)
T14 get_operation(operation_o1)
  -> succeeded + 正式行程新版本
```

如果用户随后要求加入 Google 日历，T12 读取已授权范围，T13 产生另一份 proposal，H03/H05 单独确认/执行/读回。日历失败不撤销已保存的研究或擅自回滚正式行程。

## 8. 实现接点与版本迁移

- `packages/core`：新增 task/source/claim/draft/proposal/receipt 契约；不添加 UI/存储依赖，Swift 同步镜像与 parity gate。
- iOS：新增 ResearchCoordinator、按 scope 的 workspace/journal 和卡片投影；旧 global journal 不接收私密账号数据。通过新注册表接入现有执行器，不放宽 started 回放策略。
- Itinerary repository：统一 facade 下区分 device 本机权威和 account 服务端权威；新增账号加密缓存/过滤读取、服务端 owner+revision CAS、versioned outbox，停止 v2 使用旧 LWW 路径。保留旧日期和体验顺序迁移；改造完成前 capabilities 明确禁止相应 apply。
- Go gateway：公开来源读取与 provider adapter，复用验证身份；新的读取能力仍必须限制 URL 出口与响应体，不能成为任意代理。Google calendar write scope、写操作与对账是新增能力。
- Web/bot 可复用契约，必须先提供归属明确的 host、草稿存储和确认 UI；拥有 tools schema 不代表已经支持连续编辑或私密上下文。

本轮只提交这些设计文本，不新增 schema/runtime/provider 代码，不连接真实数据库或写入用户日历。
