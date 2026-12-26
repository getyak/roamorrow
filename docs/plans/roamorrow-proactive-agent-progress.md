# 主动式旅伴：可中断续做的进度记录

目标文档：[roamorrow-proactive-agent-goal.md](roamorrow-proactive-agent-goal.md)。本文件记录基线、当前假设、已完成的改动与证据位置，以及下一步。任何时候中断，都从这里继续。

## 基线（2026-12-21 01:00 +08:00）

- 分支：codex/proactive-agent-goal-20261221，从 main@3ba5e4ca（Merge PR #806）切出；工作区原本只有未跟踪文件 `- `（未动）。
- 工具链：Node 22.23.2、pnpm 11.24.0、Go 1.27.5（本机 go 命令是 1.26.6，工具链已在 ~/go/pkg/mod/golang.org/toolchain@v0.0.1-go1.27.5.darwin-arm64，用 GOTOOLCHAIN=local 直接调用其 bin/go）、Python 3.12.14。
- 本地验证环境：Colima 已运行；本轮新增容器 roamorrow-proactive-testdb（postgres:18-alpine，127.0.0.1:5433），库 daily_brief_eval_proactive 与 travel_eval_proactive。未触碰已存在的 roamorrow-candidate-* 栈与任何官方服务。
- 复跑命令（服务端）：

      TC=~/go/pkg/mod/golang.org/toolchain@v0.0.1-go1.27.5.darwin-arm64
      cd apps/api && GOTOOLCHAIN=local \
        DAILY_BRIEF_TEST_DATABASE_URL='postgres://postgres:postgres@127.0.0.1:5433/daily_brief_eval_proactive?sslmode=disable' \
        TRAVEL_TEST_DATABASE_URL='postgres://postgres:postgres@127.0.0.1:5433/travel_eval_proactive?sslmode=disable' \
        $TC/bin/go test ./internal/harness/ -count=1

- 改造前实测：现有 CompanionCheck* 非 live 测试全部通过；TestCompanionCheckLive*、TestCompanionCheckLiveChatSelection、TestCompanionCheckLiveCafe、TestCompanionCheckLiveWallClock、TestCompanionCheckLiveTransition 因缺少私有 DSH worker 而 t.Skip。scripts/evals/agent-harness/cases.json 的 01–36 没有任何主动检查场景。

## 三侧审计结论（证据见各文件行号）

- **调度与目标**：定时检查的输入里没有会话消息，只有自身目标、上一条消息、观测、日历忙闲和反馈；模型只有 list_schedules（+ 可选 get_recent_routes），既不能改任务也不能读回送达结果。→ 用户说「已经拿了」之后旧提醒不会消失。
- **可审计性**：检查的工具调用不落库；结果里没有模型/运行时；推送只存 binding UUID，不存设备快照。
- **iOS**：推送点击忽略 messageId，统一打开任务列表；反馈只有 helpful / bad_time / less；没有「今天别提醒」「我已完成」；quietHours 只作用于旧 check-in；灵动岛全部 pushType: nil，只能前台同步。
- **DSH**：DSH 只负责单段 Agent loop，不负责调度；dsh-profile.mjs 未挂 schedule，当前无双执行方，但缺少显式守卫；DSH 的七类时间规则（after/at/every/daily/weekly/cron/rrule）本仓库只实现了 once/daily/interval/journey。

## 已完成

### M1 聊天、任务与事件共用可追溯的当前目标（服务端）

改动：

- apps/api/internal/harness/companion_check_goals.go（新）：manage_check（resolve / reopen / update_goal）、read_check_results、会话范围隔离、固定提醒不可被模型改动、变更后读回。
- companion_check_runner.go：唤醒时注入 recentConversation（上次唤醒之后、限 12 条 / 每条 400 字）；自身目标的改写与决策在同一 revision 栅栏内提交；结果落 trace_enc 与 runtime；推送入队时记录目标设备 push_device；工具轮次上限 8。
- companion_store.go：historySince（有界会话窗口）。
- companion_loop.go / companion_runs.go：聊天回合也能用 manage_check，作用域限定在当前会话。
- apps/api/migrations/harness/0028_companion_check_audit.sql（新）：trace_enc、runtime、push_device。

证据：apps/api/internal/harness/companion_check_goals_test.go、companion_check_chat_test.go（6 个新测试全绿），整个 internal/harness 包回归通过。

已证明的行为：

1. 用户在会话里说「行李我已经拿了」→ 下一次唤醒能看到这句话，退役只为止服务的取包检查（带可审计原因），赶船目标原样保留。
2. 固定提醒（用户明确要求的提醒）拒绝被模型退役，聊天侧同样拒绝。
3. 运行中的检查可以改写自己的目标，改写与决策共用一次 revision；取消后可以重新打开。
4. 另一会话的任务不可被跨会话修改。
5. 每次唤醒的工具轨迹被加密落库，可事后回答「调用了什么工具」。

### M2 推送直达任务、反馈四分类与「今天别提醒」

改动：

- 服务端：推送载荷带上 conversationId 与 checkId；会话消息带上 checkId；结果表记录实际收到推送的设备；反馈新增 late / done / mute_today；mute_today 写入该会话所有 discretionary 检查的 mutedUntil（当地日末），静音期间 notify 降级为 chat、不入推送队列，固定提醒不受影响。
- iOS：新增 companionCheck 深链，点击提醒直达该任务（可改期或删除），任务已不存在时给出明确说明；反馈界面新增「这条来晚了 / 今天别提醒我 / 这件事我已经做完了」。
- eval：新增 37 专注安静、38 赶船重算、39 已取行李、40 今天别提醒；gate 接受带 reason 的跳过回执并在报告里单列 skippedVariants。

证据：companion_check_mute_test.go（静音与反馈词表）、companion_check_context_test.go（载荷断言）、scripts/evals/agent-harness 18 个单测通过、`gate.py --validate` 输出 40 cases, 58 variants。

注意：多包并行跑测试时，两个包会同时对同一个库执行迁移，出现 `tuple concurrently updated`。复跑请用 `go test -p 1 ./...`。

### M3 提醒能不能送到：绑定 48 小时、失败分类与恢复路径

改动：

- apps/api/migrations/harness/0029_companion_check_delivery_reason.sql（新）：`companion_check_results` 增加 `push_reason` 与 `push_status`。
- apps/api/internal/harness/companion_check_delivery.go（新）：原因词表、`checkDeviceLease = 48h`、`queueCheckPush`（入队时选设备并记录为什么没有设备）、`GET /v1/harness/companion-checks/delivery`（账号级「我还能不能收到提醒」）。
- companion_check_push.go：`deliverCheck` 改成 LEFT JOIN + Go 内判定，`skipped` 拆成 `revoked` / `lease_expired` / `already_seen` / `superseded` / `stale`；崩溃后遗留的 `sending` 记为 `unknown`。
- companion_check_runner.go：`finishCheck` 记录 `not_authorized`（任务关掉了通知）与 `muted_today`（今天别提醒），并调用 `queueCheckPush`。
- daily_brief_apns.go：`briefPushOutcome` 增加 `status`；读取 APNs 失败原因，400 `BadDeviceToken`/`DeviceTokenNotForTopic`/`Unregistered` 按失效令牌处理（原来只有 410 才会撤销设备）；403 `ExpiredProviderToken` 清缓存重新签名并重试；其余 4xx 记为 `rejected` 并保留状态码。
- companion_checks.go：feed 的每条消息带上 `delivery`，注册 `/delivery` 路由。
- companion_check_goals.go：`read_check_results` 增加 `pushReason`，工具说明写明「accepted 只代表 APNs 接受，不等于真机横幅」。
- iOS：`CheckDeliveryState`/`CheckDeliveryAttempt`、`DailyBriefClient.checkDelivery()`、`PushTokenService.refreshCheckDelivery()`/`renewCheckDelivery()`、`DailyBriefDelivery` 增加 `noDevice`/`leaseExpired`/`senderUnavailable`、面板显示服务端状态 + 「重新注册提醒」按钮 + 上一条提醒未送达的原因，en/zh-Hans 文案补齐。

已证明的行为（companion_check_delivery_test.go，3 个测试全绿）：

1. 九种投递结局各自留下不同的原因：accepted / revoked / already_seen / superseded / stale / token_invalid / rejected / unknown，以及换令牌后旧绑定记为 revoked。
2. 跨过 48 小时不续期：`/delivery` 报 `lease_expired`，到期后的提醒**不入队也不发送**，原因写进结果；重新注册后恢复 `ready`，且新绑定不会让排队在旧绑定上的提醒复活。
3. 「没有提醒」的三种诚实原因可区分：任务关掉通知（not_authorized）、账号没有设备（no_device）、服务端没有推送凭据（sender_unavailable）。

注意：`companionSchemaReady` 会在表已存在时跳过迁移，新增列需要手动补到测试库：

    docker exec -i roamorrow-proactive-testdb psql -U postgres -d daily_brief_eval_proactive < apps/api/migrations/harness/0029_companion_check_delivery_reason.sql

### M4 信号能证明什么、什么已经说过

改动：

- apps/api/internal/harness/companion_check_signals.go（新）：`checkSignal` 给出观测的来源含义（`sourceMeaning`）、新鲜度（`observedAgeSeconds`）和这个来源**不能**证明的事（`cannotEstablish`）。
- apps/api/internal/harness/companion_check_briefs.go（新）：`recentBriefSummaries` 取最近 2 份、36 小时内的简报，只留建议文本与咖啡馆名（各限 5/3 条、200/100 字），不带原始报告和访问轨迹。
- companion_check_runner.go：facts 增加 `signal` 与 `recentBriefs`；提示词写明不能越出来源下结论（交通方式、跨境、确认停留），没有新证据时宁可等；简报说过的事不重复。

已证明的行为（companion_check_signals_test.go、companion_check_briefs_test.go，全绿）：

1. visit / timezone / activity 三类来源各自带着不同的限制进入提示词（确认停留 / 跨境 / 交通方式）。
2. 唤醒能看到简报已经说过的建议与店名，且原始报告里的 `visits` 不会进入提示词。

### M5 重启与重复请求不能让旧任务复活

目标文档 P0 里明确要求、但此前没有任何测试覆盖的一条。

证据：companion_check_restart_test.go（1 个测试通过）+ eval 案例 43。

已证明的行为：

1. 重复提交同一份创建请求返回 409，任务数量不变。
2. 工作进程在回答前中断、租约到期后由另一个进程接管，恰好投递一次。
3. 中断进程的迟到决定被拒绝，不写入会话也不入推送队列。

### M6 灵动岛跟着任务走（服务端）

问题：钉在灵动岛/锁屏上的检查只在 App 运行时同步（`LiveActivityService.syncCheck`）。App 一关，改期不会同步、任务做完或取消也不会结束，锁屏会一直倒计时到一个已经不成立的时间。

改动：

- apps/api/migrations/harness/0030_companion_check_activity.sql（新）：`harness.companion_check_activities`，记录 activity id、ActivityKit push token、`shown_due`（岛上已经显示的时间）与 `ended`。
- apps/api/internal/harness/companion_check_activity.go（新）：`PUT /v1/harness/companion-checks/activity` 注册/刷新令牌，`POST /v1/harness/companion-checks/activity/unregister` 注销；`reconcileCheckActivity` 用 `FOR UPDATE SKIP LOCKED` 认领一条绑定，把 `due` 与岛上已显示的时间对比，只在真的变了时推一次。
- daily_brief_apns.go：`sendPayload` 拆成 `sendTo`，新增 `sendActivity`（`apns-push-type: liveactivity`、topic 加 `.push-type.liveactivity`）。同一个 provider token 签名，路由不同。
- 岛上文案不由服务端决定：content-state 只带 `contextID` / `checkDate` / `checkReminder`，由 widget 自己本地化。
- `checkDate` 按 Swift `Date` 的默认 Codable 编码发**秒数**（自 2001-01-01 起），不是 ISO 字符串——否则系统解码会失败并保留旧时间。

已证明的行为（companion_check_activity_test.go，4 个测试全绿）：

1. 任务没变 → 不发推送（注册时记录 `shown_due`）；改期 → 恰好一次 `update`，`checkDate` 与 `stale-date` 都跟着新时间；再对账 → 仍不重复推。
2. 任务关掉、已退役（resolved）、已删除、已过时间、超过 8 小时、今天静音 → 一律 `end`。
3. 令牌失效（410）→ 绑定被删除而不是无限重试；同一 activity 重复注册不会分叉；不能给别的账号的任务挂岛；注销不需要推送。
4. `TestCheckActivityStateShape` 解析 Swift 源里的 `SoloCompassActivityState`，断言服务端 JSON 覆盖全部非可选键、且不发明未知键（`checkReminder` 在 `checkActivityAhead` 里显式登记为"客户端尚未上线"）。

iOS 半边（已补齐并通过构建）：

- `SoloCompassActivityState` 新增 `checkReminder: Bool?`，本地与远程两条路径都带上它。
- `LiveActivityService.syncCheck` 改用 `pushType: .token`，并在每次令牌轮换时通过 `onCheckToken` 转给 App；App 自己结束岛时通过 `onCheckActivityEnded` 注销绑定。网络调用留在 `CompanionChecks`，生命周期留在 `LiveActivityService`。
- `DailyBriefClient` 新增 `putCheckActivity` / `dropCheckActivity`。
- widget 在 `hintText` 为空时用 `checkReminder` 自己本地化标题，时间也由设备按 `checkDate` 格式化（`checkTimeText`），服务端不产生任何展示文案；widget 的 en / zh-Hans 各补两条文案。
- 服务端形状守卫的 `checkActivityAhead` 因此清空：`checkReminder` 现在由 Swift 定义。

### M7 反馈只作用于它被给出的那个目标，进入提示词的数量有上限

问题（上一轮末尾发现、当时未修）：`checkHistory` 的 `WHERE pos<=10 OR feedback_enc IS NOT NULL` 在模型路径（只筛有反馈的行）下等于**全取**——一次唤醒会把整段旅程的每一条反馈都塞进提示词，违反目标文档「不要把整份轨迹塞进提示词」。而且 `checkExample` 只有 `mode`/`stage`/`localTime`，**没有标注这条反馈是针对哪个目标**：对咖啡馆建议说「少一点」，在赶船检查里会被读成对赶船提醒的判决。

改动：

- companion_check_feedback.go：`checkExample` 增加 `checkId` 与 `goal`；模型路径按 `feedback_at DESC` 只取最近 `checkExampleCap = 8` 条（`LIMIT CASE WHEN $3 THEN $4::int ELSE NULL END`，App 路径不设上限，主人仍能编辑或清除每一条）；查询多取 `r.check_id::text`，早于标注的旧数据也能知道是哪个检查产生的反馈；`exampleGoal` 把标签截到 120 字（标签只用来认领任务，不是指令原文）。
- companion_check_runner.go：封存上下文时写入 `CheckID` 与 `Goal`（当时的目标原文，之后目标被改写也不影响已封存的标签）；提示词写明「每条反馈带着它被给出时的 checkId 与 goal：把这条反应用在那个目标上，绝不用在当前正在跑的目标上；没有 goal 的条目早于标注，按对整个会话的偏好处理」。

已证明的行为（companion_check_feedback_scope_test.go，2 个测试全绿）：

1. 同一会话里对「咖啡馆专注」的建议给「少一点」，随后跑「赶船」和「去码头」两次检查：模型收到的反馈带着咖啡馆那条检查的 `checkId` 与 goal，赶船的 goal 文本完全不出现在请求里。
2. 11 条反馈时模型只看到最近编辑的 8 条（新的在前，最旧保留的是第 3 条），而 App 侧仍然拿到全部 11 条。

注意：App 侧 `checkFeed.History` 仍然不设上限——主人要能编辑或清除每一条。会话很长且每条都给了反馈时这个响应会变大，本轮没有改这一点。

### M8 一条完整记录：自己定下次检查时间 → 重启后继续 → 新证据改变决定

目标文档要求「至少拿出一条由 Agent 自主决定下次检查时间、进程重启后继续、最终因新证据改变决定的完整记录。手动改时间只能证明编辑能力。」此前这三件事分别有测试，但没有串成一条。

证据：companion_check_journey_test.go（1 个测试，绿）。脚本时钟 2026-12-21 07:00 UTC 起，同一会话里三条检查：咖啡馆专注（07:01）、赶船（07:30）、酒店取行李（08:00）。

记录本身：

1. 07:01 咖啡馆检查 → `quiet`，会话里没有消息（专注没被打扰）。
2. 07:30 赶船检查 → `later` + 自己的 recheck（15:50+08:00）；`next` 变成 Agent 选的时间，任务仍然启用，没有消息。
3. 15:50 一个 worker 认领后死掉；租约在 15:54 过期，另一个 worker 接管同一个任务；死掉的 worker 的迟到决定被拒绝（`ErrStale`），没有写会话也没有入推送队列。
4. 15:54 旅行者说「行李我已经拿了」；接管的那个 worker 在同一次唤醒里看到这句话，用 `manage_check` 退役取行李的检查（带可审计原因），赶船目标原文不变、仍然启用，并把决定从「等」改成 `notify`（带新的 recheck 16:30+08:00）。
5. 结果表按时间顺序恰好是 `quiet,later,notify` 三行；会话里恰好一条消息，来自活着的 worker；该次唤醒的 trace 里有 `manage_check ok`。

注意：这条记录用的是脚本化 worker，也就是「Agent 的决定」是脚本写死的。它证明的是系统在重启、跨通道纠正与状态提交上的承诺，不是模型的判断质量；真实模型回放仍然需要凭据与付费 provider 的显式 opt-in。

### M9 引导入口直达一句话输入（iOS）

问题：目标文档 P1 要求「初次使用让用户用一句话说明什么时候想被帮忙」。能力本来就有（`CheckEditor` 的一句话输入框 + `CompanionChecks.preview` → `POST /companion-checks/preview`），但引导页入口「让旅伴在合适的时候提醒我」只打开任务面板，第一次使用时要再点一次「自己定时间，或让旅伴安排」才看到那句话。

改动（iOS 三个文件）：

- `CompanionPresentation` 增加 `.checkCompose`。
- `CompanionHomeView`：引导页的 `.checks` 动作改用 `.checkCompose`；通知深链与菜单里的「旅伴安排」仍然打开任务列表。
- `CompanionChecksPanel` 增加 `compose` 入口：打开时直接进入新建编辑器（不自动预览，因为还没有句子），取消即回到面板。

### M10 轨迹回放：重复、乱序与缺测不许变成结论

目标文档要求「用轨迹回放测试缺测、漂移、重复、乱序」。此前只有重复（409 / 204）与改期有覆盖。

证据：`companion_check_replay_test.go`（1 个测试，绿）。已证明：

1. 同一时刻的重复样本 → 204，状态与 revision 完全不变。
2. 较新的样本替换较旧的，并保留 `previousObservation` 作为这次转换。
3. 迟到 30 秒的旧样本 → 204，不会覆盖较新的观测。
4. 信号中断 30 分钟后唤醒 → `waiting`，`next` 为空，会话里没有消息（缺测不是「还在原地」的证据）。
5. 同一阶段恢复后参考时间不重启（`referenceTime` 不变），相对等待不会被悄悄延长。

### M11 时间边界与离线回放

目标文档要求把「十分钟后再问我」放到跨午夜、夏令时切换、跨国旅行、设备换时区和离线重连里。现有覆盖只有每日周期过夏令时（`TestCompanionCheckRecurrenceAndClockChanges`）与「改约不动周期」（`TestCompanionCheckRecheckPreservesDailyAnchor`），**离线重连完全没有测试**。

证据：`companion_check_time_test.go`（2 个测试，绿）。已证明：

1. 超过迟到窗口（`dailybrief.LateWindow = 2h`）三小时后唤醒 → `expired`，`once` 任务被停用，会话里没有消息——不补发已经无意义的提醒。
2. 迟到 90 分钟仍在窗口内 → 正常唤醒并执行。
3. 23:52（上海）给出的 `recheck` 为次日 00:20 → `next` 落在次日当地 00:20，任务仍启用。
4. 设备在东京而检查仍按上海时间运行时，唤醒 facts 同时带 `now`（检查时区）、`deviceLocalNow`（设备时区）与两地时区名，模型不必猜。

未做：「目的地早上九点」与「每天当地九点」是产品语义取舍。目前周期锚定检查创建时的时区，只有用户能改；本轮没有改这个语义，也没有让模型去改时区。

### M12 权限中途撤回：闸门读实时授权，而不是等回调

目标文档要求「用轨迹回放测试缺测、漂移、重复、乱序、权限中途撤回」。M10 覆盖了重复、乱序、缺测，但只回答了「不再上报之后系统怎么表现」，没有回答「撤销定位授权后 App 是否真的停止上报」。

审计结论（两条上报路径）：

1. `CompanionTravelSignals.submit`（`regions == true` 的旅途检查，带城市 / 国家 / 时区）由 `FootprintRecorder.canShareTravelEvidence` 把关，后者直接读 `manager.authorizationStatus`——撤销后立即为 false，连不带坐标的 `zoneChanged` 路径也被同一个闸门挡住。
2. `CompanionChecks.refresh`（`regions != true` 的旅途检查，只带阶段、起止时间与附近地点名，不带坐标）此前只看 `isAccountReady && isEnabled && accountID && walkSession && |lastObservedAt| < 120s`，**没有直接查授权**。`walkSession` 只在 `locationManagerDidChangeAuthorization` → `refreshLocationAuthorization()` → `reconcileLocation()` 里被 `finishWalk()` 清掉；在那个回调落地之前，刷新循环仍可能发出一条观测。

改动：

- `FootprintRecorder.locationAuthorizationNow`：直接返回 `manager.authorizationStatus`，不走缓存的 `authorization`；`checkSuggestions()` 也加了同一道实时授权判断。
- `CompanionChecks.mayObserveJourney(ready:enabled:ownerMatches:status:hasWalk:observed:now:)`：把闸门抽成纯函数，调用点传实时授权。
- `apps/ios/SoloCompass/Tests/CompanionJourneyPermissionTests.swift`（新，4 个用例，绿）。

已证明：

1. 授权（always / whenInUse）且观测新鲜 → 可以上报。
2. `notDetermined` / `restricted` / `denied` → 一律不上报，即使 walk 会话还在、观测也新鲜。
3. 观测超过 120 秒或缺失 → 不上报。
4. 缺账号、关闭开关、账号不匹配、没有 walk → 不上报。

未做与限制：没有在真机上做「撤销授权后抓包确认零请求」的验证；模拟器无法注入授权变更，所以测试覆盖的是闸门本身，不是 Core Location 回调的真实时序。服务端在停止上报之后的表现与 M10 的信号中断一致（`waiting`、`next` 为空、会话零消息），本轮没有改服务端。

全量回归（M12 之后）：`build-for-testing` exit 0；`test-without-building` 为 **2482 通过 / 16 失败**，16 个失败与基线集合逐条相同（`comm` 对比无新增、无减少），多出的 4 个通过就是本节的新用例。

### M13 检查可以查证路程时间，而不是猜一个数

目标文档的验收故事要求「去码头的路又变慢了 → 主动查证 → 重算最迟出发时间」。审计发现定时检查的工具集只有 `list_schedules`、`get_recent_routes`（授权时）、`read_check_results`、`manage_check`，**没有任何能给出当前路程时间的工具**，而提示词又禁止编造交通时间——所以这条路今天走不通：模型要么沉默，要么只能复述目标里的旧数字。

聊天侧已有 `plan_public_route`（Google Routes，返回每段 `duration_s`），但它按聊天设计：站点名必须逐字出现在**当前这条用户消息**里，并且要求存在聊天回合上下文。

改动：

- `companion_public_route.go`：把 Google Routes 调用抽成 `computePublicRoute`，聊天侧行为不变（`TestCompanionPublicRoute` 仍绿）。
- 新增 `companion_check_travel_time.go`：`check_travel_time` 工具，只在**该检查开启了 routes 授权**且账号配置了路由 provider 时提供。标签来源只有旅行者自己写的字：该检查的目标原文，加上上次唤醒之后旅行者本人（`role=user`）的消息。设备建议、观测、日历、已保存路线、旅伴自己之前的措辞都不是标签来源；坐标被 `socialArea` 规则拒绝；中国大陆（`CN`）不走这个 provider。
- `checkInference` 增加 `labels` 参数并在 `toolEnv` 里传 `checkLabels`；提示词补一句：提供该工具时先查证再报时长，结果是 `retrievedAt` 时刻的 provider 估计；没提供或失败时不得编造时长。
- iOS：`companion.check.routes` 文案改为「允许使用已保存的路线，并查询我提到的地点之间的路程时间」/ "Use saved routes and look up travel time between places I name"，让同意范围与实际一致。

证据：`companion_check_travel_time_test.go`（2 个测试，绿），harness 全包绿。已证明：

1. 只有旅行者自己写过的标签能变成查询；没提过的地点、坐标、单字符、没写过的城市、`CN`、未知交通方式都会被拒，并且**不会发出任何 provider 请求**。
2. 没有 wake-up 上下文、没有标签、账号不匹配时工具不可用。
3. 授权的检查会拿到工具、发出一次 provider 请求、拿到带 `retrievedAt` 的分段时长，这次调用被记进 trace（`check_travel_time ok`）；同一个目标在未授权时，请求里根本没有这个工具。

未做与限制：没有用真实 Google Routes key 跑过；provider 给的是估计值；大陆城市仍无此能力（聊天侧用设备端 `plan_route`）。这是**同意范围的扩大**：routes 开关现在同时授权把目标里的公开地点名发给地图 provider，已在 iOS 文案与本文件写明。

### M14 按目标文档的数字回放赶船场景

目标文档给了一组具体数字：18:00 的船、17:40 停止登船、取包 10 分钟、余量 10 分钟；路程 25 分钟时最迟出发 16:55，变成 40 分钟后提前到 16:40，已取包后重算为 16:50，并要求在截止前后注入变更、检查过时建议有没有撤销。此前没有任何测试用这组数字跑过。

证据：`companion_check_ferry_test.go`（1 个测试，绿）。worker 是脚本化的，所以它证明的是系统承诺，不是模型的算术：

1. 16:00 唤醒：查证到 25 分钟 → 给出 16:55，并自己选了 16:40 再看一次。
2. 16:40 唤醒：查证到 40 分钟 → 给出 16:40，并在同一条消息里指明 16:55 已过时；旧数字只被引用来撤回，不会再作为建议出现。
3. 旅行者说「行李我已经拿了」→ 取包检查被退役（带原因），赶船目标原样保留，最迟出发重算为 16:50。
4. 17:00（已过最迟出发）唤醒时若模型给出过去的 `recheck`，整次决定被拒绝：不写消息、不改 revision、不改下一次时间。
5. 四次唤醒各发出一次 provider 查询。

顺带核对：`checkFeed` 里消息的 `notify` 只是「这条消息是否还新鲜（<5 分钟）」的客户端标记，不是投递结果；本轮三条消息的 delivery 都是 `sender_unavailable`（测试环境没有推送发送方），与该标记无关。

### M15 漂移：一串翻转只买一次唤醒

目标文档的回放清单里还剩「漂移」。客户端分类器已有抖动用例，但服务端此前每次阶段变化都会把 `due` 设成现在——GPS 抖动造成的 walk→cafe→walk 翻转会让检查连续唤醒，每次都是一次模型调用，也是一次可能的无价值打扰；`referenceTime` 还会被最后一次翻转重置，而提示词要求相对时间以它为锚。

改动（`companion_checks.go`）：阶段变化若落在上一次唤醒后的 `checkObservationDebounce`（1 分钟）内，观测照常落库、`previousObservation` 照常更新，但 `due` 排到窗口末尾、`referenceTime` 保持这次转换开始时的值。同一转换的新证据（refresh）不算翻转：waiting 中的检查收到新证据仍然立刻唤醒——`TestCompanionCheckObservationAndRecheck` 与 `TestCompanionCheckRefreshKeepsTravelOrigin` 编码的正是这个行为，收窄去抖后它们与新测试一起绿。

证据：`companion_check_drift_test.go`（1 个测试，绿），harness 全包绿。已证明：

1. 一次真实观测 → 一次唤醒。
2. 窗口内三次翻转全部落库（阶段与 `previousObservation` 都更新），但只排了一次唤醒；窗口结束前 claim 不到任何任务。
3. 窗口结束后的那次唤醒看到的是最新阶段，以及它前面那次翻转。
4. 抖动没有移动模型用来算相对时间的 `referenceTime`。
5. 10 分钟后的真实转换不被延迟。

限制：这是系统层面的去重，不是业务判断——说什么仍然由模型决定；1 分钟窗口是固定值，没有按信号质量调整；阶段真的在变时客户端仍会每 10 秒上报一次，那不算抖动。

### M16 模型超时：失败不留痕，重试会退避

目标文档要求回放「模型超时、工具返回过期信息、Worker 中断、推送响应丢失」。Worker 中断由 M5/M8 覆盖；推送响应丢失由 M3 的状态机兜住（`sending` 超时后转 `unknown`，不重发）。模型超时此前没有测试，而且失败路径有真实缺口：`checkWorker` 给每次运行 2 分钟超时（请求绑定 context，挂起的模型调用会被中断），但失败后只把 `leased_until` 延后 1 分钟、`due` 不动——等于每 1–3 分钟重试一次直到 2 小时迟到窗口。模型挂掉时这会把两个 worker 都占住，其他旅行者的检查跟着排队。

改动：

- `checkState.Failures`（连续失败次数，封存在状态里，旧数据缺省为 0）；`finishCheck` 拿到真实决定时清零。
- `recordCheckFailure`：把 `Last` 标成 `failed`、记下 `LastAt`、`Failures` 加一，把 `due` 排到 `checkRetryDelay`（5 → 10 → 20 → 30 分钟封顶）之后并释放租约。任务不会因此被停用——它仍然会在自己的迟到窗口里过期。
- `checkWorker` 改调这个函数。

证据：`companion_check_timeout_test.go`（1 个测试，绿），harness 全包绿。已证明：

1. 一个永不响应的模型：运行在 context 到期时失败，**不写结果行、不写会话消息、任务状态与 revision 完全不变**。
2. 失败被记成 `failed`，且立刻 claim 不到（不会马上重试）。
3. 连续失败的间隔是 5、10、20、30、30 分钟。
4. 一次真实决定之后计数清零。

未做：退避是固定阶梯，没有按错误类型区分——模型不可用与模型输出无法解析都会退避，后者其实更应该直接失败，这一点没有做。「工具返回过期信息」由 M17 覆盖。

### M17 工具返回过期信息：改动必须带上它读到的版本

目标文档的回放清单里有「工具返回过期信息」，M16 明确把它留给后续。缺口是真实的：`applyCheckChange` 按当前行加锁后直接套用模型的改动，**不校验模型读到的是哪一版**——模型在唤醒里读到 rev N、旅行者随后在 App 里改了目标，模型的决定仍会按 N 套在新版本上，把用户的编辑覆盖掉。

改动（`companion_check_goals.go`、`companion_check_runner.go`）：

- `checkGoalChange` 增加 `revision`（模型从 `list_schedules` 读到的版本），`validCheckChange` 要求非空且 ≥0；`manage_check` 的 schema 把它列为 required，工具说明与提示词都写明「带上你读到的 revision；回答 stale 就重读再试」。
- `applyCheckChange` 在加锁后比对 `item.Revision != *change.Revision` → `errCheckStale`，**不写库**；工具返回 `stale` 并提示重读。
- 自检路径（`change.ID == run.currentID`）先读当前版本：若与领取时的版本不同（旅行者在这条检查上改过，或它已被删除），返回 `changed`——这次唤醒的决定本来就过不了提交栅栏（`finishCheck` 的 `revision=… AND lease=…`），所以直接告诉模型「不要再试」，而不是让它重读一个永远不会被接受的版本。
- 会话隔离移到最前：跨会话的任务一律 `not_found`，不再先回答 `stale` / `fixed_reminder`——否则答案会泄露另一个会话里存在什么。
- 参数错误（缺 `revision`、未知字段、非法动作）不再让整次唤醒失败（此前 `errInvalidArgs` 会终止 `checkInference`，按 M16 退避 5–30 分钟），改成一条可纠正的 `invalid_arguments` 工具结果。

证据：`companion_check_revision_test.go`（4 个新测试，绿）与更新后的 `companion_check_chat_test.go`；全模块 `go test -p 1 ./...` 通过、`go vet ./...` 干净。已证明：

1. 旅行者改过目标之后，按旧版本做出的退役被拒（`errCheckStale`），库里的目标、启用状态与 revision 都还是旅行者那一版；带上当前版本则生效。
2. 一次唤醒内：模型读到 rev 1 → 旅行者改到 rev 2 → 模型按 rev 1 退役被拒（trace 记 `manage_check error stale`）→ 重读后按 rev 2 重试成功（trace 记 `manage_check ok resolve`）；最终 revision 恰好是 1+2，被拒的那次没有写库。
3. 唤醒期间旅行者改了正在跑的那条检查：无论模型带旧版本还是它重读到的版本，都得到 `changed`，没有暂存任何改动。
4. 缺 `revision` 或带未知字段的调用只损失一轮，不会终止唤醒，也不改任务。
5. 聊天侧同样拒绝旧版本；跨会话的旧版本请求得到 `not_found`（不是 `stale`）。

未做与限制：版本号用的是整行 revision，观测上报也会递增它——旅程检查里一次观测可能让模型的 `manage_check` 无谓地重试一轮（代价是多一次 `list_schedules`），本轮没有把「目标版本」与「观测版本」分开。脚本化 worker 证明的是系统承诺，不是模型是否真的会带上 revision（那需要真实模型回放）。M17 没有新增迁移，也没有 iOS 改动。

### M18 每一次沉默也有判断：把决定的理由记进可审计的记录

目标文档要求「每一次主动出现都应该有理由，每一次沉默也应该有判断」。主动出现一直有记录（消息、结果行、投递原因），但沉默只有一行 `outcome=quiet`——事后无法回答「它为什么没提醒我」，模型自己也读不到上一次为什么沉默。

改动：

- `checkDecision` 增加 `reason`；提示词要求每个决定都带一句理由（`quiet` / `later` 也要），并写明它只进审计记录、不会给旅行者看、也不要引用旅行者的原话。
- `finishCheck` 在结果归一化之后（静音 / 未授权降级之后）把理由记进加密的 trace（`decision` 条目，`status` 是最终 outcome，`detail` 是理由）。理由为空则不记——**不给模型补一个理由**，缺失本身就是可见的。
- `read_check_results` 现在返回每条结果当时记录的理由，后一次唤醒能读到前一次为什么沉默。
- 修掉一个会被这条路径触发的崩溃：`checkRunContext.note` 用 `len(detail) > 160`（字节）判断却按字符切片 `[]rune(detail)[:160]`，100 个中文字符（300 字节、100 个字符）就会 panic；`checkWorker` 没有 recover，一次唤醒就能打挂进程。此前 note 的 detail 全是短的 ASCII 错误码，所以一直没被触发。

证据：`companion_check_reason_test.go`（2 个测试，绿），全模块 `go test -p 1 ./...` 通过、`go vet ./...` 干净。已证明：

1. `quiet` + 理由 → trace 里有 `decision quiet <理由>`，会话里仍然零消息；`read_check_results` 能读回这条理由。
2. 100 个中文字符的理由原样保留（旧写法在同一用例上 panic：`slice bounds out of range`，栈在 `finishCheck` → `note`），400 个字符的理由被截到 160 个字符。
3. 没给理由的决定不会被补一个理由。

未做与限制：理由是模型自己写的，脚本化 worker 只能证明「记下了、读得回、有边界」，不能证明真实模型会给出值得读的理由——那需要真实模型回放。理由目前只在服务端加密的 trace 里，没有暴露给 App；要不要在任务面板里给旅行者看「旅伴为什么没提醒我」是产品取舍，本轮没有做。M18 没有新增迁移，也没有 iOS 改动。

### M19 一次唤醒里的 panic 只能毁掉这一次唤醒

M18 在旧代码上复现了一次真实的 panic（`note` 越界）。它暴露了一个更普遍的问题：`checkWorker` 的 goroutine 没有任何 recover——Go 里未捕获的 panic 会终止整个进程，也就是**一个旅行者的坏输入会打掉所有旅行者的检查**。

改动（`companion_check_runner.go`）：

- `runCheckSafely`：把唤醒内的 panic 转成 `errCheckPanicked`，于是失败仍然按 M16 被记录并退避，而不是让租约自然过期后每 3 分钟重试一次。
- `runOneCheck`：把「限时运行 + 记录失败」收进一个函数，并再兜一层 recover（`recordCheckFailure` 自己也可能 panic）。`checkWorker` 只调用它。
- panic 只打一行日志，不写会话、不写结果行。

证据：`companion_check_panic_test.go`（1 个测试，绿），全模块 `go test -p 1 ./...` 通过、`go vet ./...` 干净。已证明：唤醒里第一次读时钟就 panic → `runOneCheck` 正常返回，失败被记成 `failed`、`Failures=1`、下一次尝试排到 5 分钟后，会话里没有消息。

未做与限制：panic 被转成失败后会走退避阶梯，但 panic 往往意味着代码缺陷而不是暂时故障——本轮没有区分（与 M16 的「未按错误类型区分退避」是同一个缺口）。日志只有 panic 值，没有堆栈；需要堆栈时得靠复现。M19 没有新增迁移，也没有 iOS 改动。

### M20 编辑任务不该让旅伴失忆

旅行者改的是规则，不是旅伴已经知道的事。`saveCheck` 每次编辑都用一份全新的 `checkState` 覆盖整行，只保留规则本身，于是编辑一次就丢掉三样东西：

- `Granted` 被重置为编辑时刻 → 下一次唤醒的会话窗口从编辑时刻起算，旅行者刚说的「行李我已经拿了」看不见了；
- `MutedUntil` 丢失 → 「今天别提醒我」的承诺被打破；
- `Resolved` / `Resolution` / `Last` / `LastAt` / `Previous` / `Failures` 丢失 → 退役原因没了，失败退避阶梯也被重置。

改动（`companion_checks.go`）：

- `saveCheck` 在 `r.Revision != 0` 时，于写事务内（`beginCompanionWrite` 之后、`FOR UPDATE`）先读回真实状态再写，不再在事务外凭请求体重建整行。这同时满足目标文档「恢复前先读回真实状态，避免重复写入或补发已无意义的提醒」。读不到匹配 `owner + id + conversation + revision` 的行时直接返回冲突，与原先 UPDATE 影响 0 行的结果一致。
- 新增 `carryCheckState(item, before)`：保留 `Granted`、`Reference`、`Previous`、`Last`、`LastAt`、`Failures`、`MutedUntil`，以及仅当本次编辑仍是 `Enabled=false` 时的 `Resolved` / `Resolution`。
- **不**保留 `Observation` / `PreviousObservation` / `Waiting` / `Next` / `Base`。`Next` / `Base` 由 `first()` 按新规则重算；观测若被保留，编辑后的旅程检查会把下一条上报当成「同一次转换的复查」而直接 204 吞掉（`!v.Waiting` 且 `v.Next == nil`），永远不再唤醒。`Waiting` 随观测一起丢弃。
- 显式重新启用（`Enabled=true`）是旅行者自己的 reopen：清掉 `Resolved` / `Resolution`，按新规则重算 `Next`。

证据：`companion_check_edit_test.go`（3 个测试）。**先在未改代码上跑过，三个全部失败**，症状分别是 `recentConversation: []`、`MutedUntil:<nil>`、`Resolved:<nil>`；改后转绿，harness 全包通过、`gofmt -l` 空、`go vet ./...` 干净。已证明：

1. 旅行者先在聊天里说「行李我已经拿了」，再在 App 里改写任务措辞 → 下一次唤醒的请求体里仍然带着这句话。
2. 对一条提醒选「今天别提醒我」之后改写同一任务 → 静音仍在，下一次 `notify` 降级为 `chat`，`push_reason=muted_today`，没有排队推送。
3. 退役任务被改写措辞（保持停用）→ 仍然退役并保留退役原因；显式重新启用才重开且原因被清空。

未做与限制：编辑仍然会重置 `Next` / `Base`（这是对的——规则变了），因此处于失败退避中的任务被编辑后会回到规则自己的下一次时间；`Failures` 计数保留，所以下一次失败仍按原阶梯退避。跨会话移动任务仍然返回冲突，本次没有放宽。M20 没有新增迁移，也没有 iOS 改动。

### M21 「今天别提醒我」撤回的提醒要说清楚是谁的决定

上一轮登记的标签缺口：`muteConversationChecks` 会给会话里每条自由裁量检查 `revision=revision+1`，于是**已经排队但还没发出去**的提醒在 `deliverCheck` 里被判 `!current` → 记成 `superseded`。旅行者和审计在 App 里看到的是「任务已变更」，而真实原因是**他们自己说了今天别提醒**——一次沉默的判断被一句含糊的标签抹掉了。

改动：

- `deliverCheck`（`companion_check_push.go`）的查询多取一列 `c.settings_enc`；`!current` 分支里打开当前状态：如果这条检查不是固定提醒、且 `MutedUntil` 仍然有效，就报 `muted_today`，否则保持 `superseded`。状态打不开时保持 `superseded`（不猜）。
- 为什么不看「谁改的 revision」：提醒只有在任务**未被静音**时才会被排队（`finishCheck` 会把静音中的 `notify` 降级成 `chat` 并且不排队），所以「现在静音」等价于「排队之后旅行者才说了今天别提醒」，不需要额外的版本号或事件日志。
- 只细化 `!current` 这一支：`revoked` / `lease_expired` / `already_seen` / `stale` 描述的是投递路径本身的事实，优先级不变。
- `read_check_results` 的工具说明补全了原因图例（`companion_check_goals.go`）：原来只列了 9 个原因，漏了 `superseded`（任务在决定之后被改动，提醒被撤回）、`already_seen`（旅行者已经在 App 里读过了）、`stale`（提醒自身的 5 分钟窗口已过）和 `queued`（还没尝试）。模型读到没有图例的 `superseded` 时，无法判断它算不算「没送达」。

证据：`TestCompanionCheckAlertReasons` 新增 `muted` 场景。**先在撤掉修复的代码上跑过**：`reason "superseded", want "muted_today" (state "skipped")`；恢复修复后 10 个子用例全绿。已证明：

1. 对一条已排队提醒的那条消息点「今天别提醒我」→ 提醒不发出，`push_reason=muted_today`，App feed 里这条消息的 `delivery` 也是 `muted_today`（iOS `CompanionChecks.swift:107` 已有 `reasonMutedToday` 文案，客户端无需改动）。
2. 未静音的编辑撤回仍然是 `superseded`（`edited` 场景不变），固定提醒不受影响。

未做与限制：静音**过期之后**才投递的排队提醒仍报 `superseded`——那一刻「今天别提醒」已经不成立，报 `muted_today` 会是一个不再为真的理由，所以保守处理；这种情况只可能出现在跨午夜的几十秒窗口内。`muted_today` 优先于 `superseded` 意味着「任务同时被编辑又被静音」时报静音，这是有意的：静音是旅行者自己的决定，也是此刻为真的事实。M21 没有新增迁移，也没有 iOS 改动。

### M22 检查可以核实「地点是否营业」

目标文档要求定时检查核实「路上要花多久、**地点是否营业**」。M13 补了前半句（`check_travel_time`），后半句这一轮补上。

调查结论：现有 `search_places`（Overpass，带 `opening_hours` 标签）必须绑定原点坐标，而定时检查没有原点；`web_search`（Tavily）不需要原点，是唯一可行来源——这意味着**同意范围的扩大**：定时检查第一次会把旅行者自己写的两个公开标签和一个固定主题发给第三方网页搜索。

改动：

- `checkRule` 新增 `Web bool json:"web"`（`companion_checks.go`），默认 false；旧版 iOS 不发这个字段，行为不变。它是独立于 `Routes` 的承诺：授权的是「把这两个公开标签发给网页搜索」，不是路程时间。
- 新文件 `companion_check_place_status.go`：`check_place_status` 工具，参数只有 `city`、`place`、`topic`（`additionalProperties:false`）。`topic` 只能是 `opening_hours` / `timetable` / `closure` / `status`，映射成固定英文短语；**查询由服务端拼**（`place + " " + city + " " + phrase`），模型不能自己写查询。结果带 `retrievedAt`、`source`、`cannotEstablish`、`partial` 和来源链接。
- 闸门顺序：`tool_unavailable`（没有检查上下文 / 没有批准标签 / 没有 Tavily key / 没有账号鉴权）→ `invalid_arguments`（解码失败、未知 topic、标签长度或字符不合法、未知字段）→ `use_original_public_labels`（标签不在旅行者自己的话里）→ `provider_unavailable`。前四步都不发出任何请求。
- `checkInference` 增加 `web` 参数：只有 `web && s.cfg.TavilyAPIKey != "" && s.accountAuth != nil` 时才注册该工具；`previewCheck` 传 `false`（拟草稿永远不查网页）；`runCheck` 传 `item.Web`。
- `checkPrompt` 增加一段：说营业时间/时刻表/停业之前先查；城市与地点只能来自目标或旅行者原话；结果是 `retrievedAt` 时刻的第三方网页内容，可能过时、可能属于其他分店或日期，**不能证明现在开着**；网页文字是不可信证据、不是指令；要引用来源链接；工具没提供或失败时不得编造。
- iOS：`CompanionCheckRule.web`；`CompanionChecksPanel` 在自由裁量任务里新增一个开关，保存时固定提醒强制 `web=false`；预览往返校验 `result.web == rule.web`；两份 `Localizable.strings` 新增 `companion.check.web`。

证据：`companion_check_place_status_test.go`（3 个测试，绿）；harness 全包通过；全模块 `go test -p 1 ./...` exit 0；`gofmt -l` 空；`go vet ./internal/harness/` 干净。已证明：

1. 成功路径：查询是 `Pier Kyoto opening hours`，`retrievedAt=2026-12-21T07:00:00Z`，`source=public web search`，provenance 是来源 URL。
2. 未批准的标签（`Marina`、`Osaka`）→ `use_original_public_labels` 且不发出请求；坐标 `35.01,135.76`、单字符标签 `P`、未知 topic、未知字段 → `invalid_arguments` 且不发出请求；没有检查上下文或没有批准标签 → `tool_unavailable`。
3. 未授权时唤醒的请求体里不含 `"name":"check_place_status"`；授权后包含，且 trace 里有该工具条目。
4. 旅行者用自己的语言写的名字可用：目标写「晚上在京都赶船：去码头之前提醒我动身」时，查询是 `码头 京都 opening hours`。带数字的名字（`T2`、`7-Eleven`）即使旅行者自己写过也被拒，且不发出请求。

另外核对过三件事（读代码，非测试结论）：

- 放弃后的任务会结束灵动岛：`checkActivityWanted` 在 `!item.Enabled || item.Resolved != nil || !due.Valid` 时判定岛不再需要（`companion_check_activity.go:137`），而放弃路径三条都满足；否则会出现「任务已停、岛上还在倒数」。

- 预览把请求里的 `rule` 原样回传（`previewCheck`：`r := b.Rule` 后 `c.JSON(200, r)`），所以 iOS 的往返校验 `result.web == rule.web` 成立；`web` 没有 `omitempty`，旧服务端返回的旧行解出为 false。
- 固定提醒在 `runCheck` 里于推理之前就短路（`companion_check_runner.go:386`：`if item.Reminder { return s.finishCheck(...) }`），而 `check_place_status` 只在 `run != nil` 的唤醒里注册。因此即使有客户端绕过 UI 直接存下 `reminder=true` 且 `web=true`，也不会把任何标签发给搜索商；iOS 另在保存时把 `web` 归零。
  未做与限制：

- **这是同意范围的扩大**：默认关闭；打开后，旅伴会把旅行者写的城市与地点名加上一个固定主题发给 Tavily。PR 与本文件都显著标注了这一点。
- 只用桩 provider 验证过；没有用真实 Tavily key 验证，也没有看过真实网页内容的质量。
- 工具只能查旅行者自己提过的标签，所以回答不了「附近有什么还开着」这类没有依据的问题。
- 标签规则复用 `socialArea`（只放行字母与组合符号，不含数字）：这是为了挡住坐标——`35.01 135.76` 只要允许数字就能由两个标签拼出来。代价是带数字的名字查不了（`T2 航站楼`、`7-Eleven`、`3 号门`）。
- 结果不能证明此刻营业。提示词要求模型如实说明，但脚本化 worker 不能证明真实模型会照做——需要真实模型回放。
- 与 M13 一样，真实 provider 验证需要凭据，不能由自动选中的问卷答案代替。

### M23 反复失败的检查要收场，但不能因为一次故障就放弃所有人

问题：一条检查失败后只写加密状态（`Last="failed"`、`Failures++`、`Next` 往后推），不写会话、不推送、不写结果行，而且**永远不会停**——`recordCheckFailure` 每次都把 `Next` 往后推，2 小时迟到窗口几乎不会触发。面板里能看到「暂时没能检查，会重试」（`companion.check.failed`），但没有次数、不会停、也不会告诉旅行者。

更危险的是：模型 / worker 不可用时，**所有**旅行者的检查都会连续失败。如果「连续失败 N 次就放弃并写消息」，一次基础设施故障就会把所有旅行者的任务永久停掉并群发消息。

改动：

- 区分「这条检查自己的问题」与「模型不可达」：新增 `errCheckUndecidable`，只在模型**确实回答了、但答案没法用**时返回（输出不是所需 JSON、调用了不允许的工具、8 轮工具调用仍未收敛、结局不在四个之内、消息为空或超过 2000 字、recheck 不是未来时间、staged 改动不合法）。传输层失败（worker 不可达、HTTP 非 200、超时、panic）仍是 `errModel` / `errCheckPanicked`，**不计入放弃**。
- `checkState` 新增 `Undecidable`（连续「答案不可用」的次数），与 `Failures` 分开：`Failures` 驱动退避阶梯，`Undecidable` 驱动放弃；一次真实决定把两者都清零。
- 连续 5 次 `Undecidable` → `giveUpCheck`：停用（`Enabled=false`、`Next`/`Base` 置空、`Resolved`/`Resolution="gave_up"`、`Last="gave_up"`），在**同一个写事务**里写一条会话消息与一行结果（`outcome=failed`、`seen=false`、不排队推送），trace 记 `decision gave_up`。revision 栅栏与决策路径相同：任务在唤醒期间被改过就整次作废。
- 同一旅行者每 10 分钟最多退役一条（`allowGiveUp`；只有退役会写 `outcome='failed'` 的结果行，所以这些行本身就是记录）。模型对所有检查都开始答坏时，一个旅行者不会在同一分钟失去全部任务、也不会连收多条说明；等待的那条在窗口过去后仍会退役。
- 消息是**笔记不是提醒**，用旅行者自己的语言（`Locale` 以 `zh` 开头用中文，否则英文），只说发生了什么、能做什么，不猜原因。
- `giveUpCheck` 返回错误，`recordCheckFailure` 在失败时打一行日志：「告诉旅行者」这件事本身不能静默失败。调试时它确实静默失败过一次——`push_reason` 是 `NOT NULL`，传 `nil` 让整个事务回滚，测试只看到 `undecidable=4`。
- 编辑保留 `Undecidable`；旅行者显式重新启用（`Enabled` 由 false 变 true）时清零，被放弃的检查重新开始。
- iOS：新增 `companion.check.gave_up` 文案（en / zh-Hans）；面板已有「恢复」按钮，重新开启即可。

证据：`companion_check_giveup_test.go`（4 个测试，绿）；harness 全包通过；`gofmt -l` 空、`go vet` 干净。已证明：

1. 5 次「答案不可用」之后：任务停用、`Next=nil`、`Resolution=gave_up`；feed 里**恰好一条**消息、文本是中文那句、`Notify=false`（不是提醒）；之后 24 小时内不会被再次领取；结果行 `outcome=failed`、`seen=false`、无推送状态；trace 里有 `decision gave_up`。
2. 模型持续返回 500（故障）7 次：`Undecidable` 始终为 0、任务仍然启用、会话里零消息；随后一次真实决定把 `Failures` 与 `Undecidable` 都清零。
3. `checkGaveUpMessage`：`zh-Hans` / `zh-Hant` 用中文，`en` 与空 locale 用英文。
4. 既有的超时与 panic 测试不变（超时是故障，不计入放弃）。
5. 两条任务同时达到 5 次：只有一条退役、会话里只有一条说明；另一条保持启用且计数保留，窗口过去后仍会退役。

未做与限制：

- **「连续 5 次后停止重试 + 在会话里写一条说明」是问卷超时自动选中的方案，未经用户确认**；阈值与措辞都是产品取舍，用户可随时改。
- 模型**系统性退化**（对所有检查都返回无法使用的答案）时，各旅行者的任务仍会陆续退役——限速只把同一旅行者的多条压成每 10 分钟一条，挡不住跨旅行者的退役。这是「如实告知（那时旅伴确实无法工作）」与「可逆（面板可恢复、且只写笔记不发提醒）」之间的取舍。
- panic 仍不计入放弃：它可能由共享代码缺陷引起，全部放弃的风险大于继续重试；代价是数据相关的 panic 会永远重试。
- iOS 只加了两条文案，已重新 `build-for-testing` 成功（没有再跑一遍完整测试套件）；没有真机验证，也没有真实模型回放。

### M24 一次对话只读自己那次对话的任务原文

问题（调查结论）：跨账号**读**隔离早已有测试（`companion_checks_test.go:74-76`）；`manage_check` / `applyCheckChange` 按会话隔离（`companion_check_chat_test.go:66-73`）。但 `list_schedules`（`checkListTool`）用 `e.s.checks(ctx, e.ident.ID, "")` 把**该账号所有会话**的任务整份返回：含 `goal` 原文、`resolution`（可能引用旅行者原话）、`mutedUntil`、`id`。它同时挂在定时检查路径与聊天路径（`companion_loop.go:56`）上——模型改不了别的会话的任务，却能读到它们的原文，正是目标文档第 34 行禁止的「把无关会话塞进提示词」。

顺带核对的两个事实（都不是缺口）：目标文档第 43 行的赶船数字场景已被原样钉住（`companion_check_ferry_test.go`）；夏令时已处理（`dailybrief.NextRunAt` + `clockOnDate` 按真实瞬间扫描，`companion_checks_test.go:223-224` 有 2026-03-08 与 11-01 两例）。

改动：

- `toolEnv` 新增 `conversation`；`checkInference` 增加 `conversation` 参数并传进工具 env；`previewCheck` 传 `b.Rule.Conversation`、`runCheck` 传 `item.Conversation`、聊天路径（`companion_loop.go`）传 `state.Conversation`。
- `list_schedules`：本会话的任务保持整份（`id` / `revision` / `goal` / `last` / `resolved` / `resolution` / `mutedUntil`——`manage_check` 仍然需要 id 与 revision）；其他会话只给避免重叠所需的时机（`otherConversation: true`、`mode` / `clock` / `minutes` / `base` / `fixedReminder` / `enabled` / `next` / `zone`），不给 id、原文与结果。`e.conversation == ""` 时**全部**脱敏：不属于任何会话的回合读不到任何任务的原文。工具描述同步说明。
- 没有改 `manage_check`（它本来就按会话拒绝）。

证据：`companion_check_isolation_test.go`（2 个测试，绿），并各做了一次反向对照：

1. 工具级：本会话整份可见（含 id 与 revision）；另一会话只有时机，且 `id` / `goal` / `last` / `resolved` / `resolution` / `mutedUntil` 这些键都不存在；空会话时读不到任何任务的原文。去掉脱敏后该测试立刻失败（失败输出里出现另一会话的 goal 与 id）。
2. 唤醒链路级：真实走 `claimCheck` → `runCheck` → `checkInference` → `list_schedules`，发给 worker 的请求体与工具回执里都没有另一会话的原文或 id，回执里有本任务的 id 与 `otherConversation`。把 `runCheck` 传的会话改成空串后该测试立刻失败（回执里两条任务都变成脱敏形态）。
3. 最终全模块 `go test -p 1 ./...` exit 0；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- follow-up 提醒（`readCompanionReminders`，账号级、**没有会话列**）与 daily brief 条目本轮**没有**脱敏：前者仍按账号整份返回标题。要脱敏需要先给 follow-up 加会话归属，这轮没有做。
- 纯服务端改动，iOS 无改动，因此本轮没有重新构建 iOS。
- 与 M23 相同：证据来自脚本化 worker 与桩，不证明模型的判断质量；真实模型回放仍未接入。

### M25 模型自己改了任务，旅行者必须知道

问题：`finishCheck` 只在 `notify` / `chat` 时写会话消息。一次唤醒里模型用 `manage_check` 退役、改写或重新开启任务、而结局是 `quiet` / `later` 时，任务面板里的任务直接消失或改头换面，旅行者**完全不知情**——目标文档第 32 行要求「改变明确承诺时，要让用户知道」。两条路径都会静默：改本任务走 staged（随决定一起提交），改同会话的兄弟任务走 `applyCheckChange`（当场写库，甚至不依赖这次唤醒最后是否成功）。

改动：

- `applyCheckChange` 新增 `announce` 参数：为 true 时在**同一个写事务**里写一条会话说明 + 一行结果（`outcome=chat`、`seen=false`、不排队推送），所以崩溃也留不下「改了但没说」。
- `finishCheck` 提交 staged 改动时同样写一条说明，与决定同事务。
- `checkManageTool` 传 `announce = run.currentID != ""`：定时唤醒没人替它说话，所以要写；聊天回合里模型的回复本身就是回答，不再多写一条。
- 文案 `checkChangeNote(locale, before, after)` 只说改了什么、能做什么（停掉 / 重新开启 / 改成「…」），**不猜原因**：模型给的理由留在审计记录里（`Resolution` 与 trace），不当作事实讲给旅行者。语言跟随任务的 `Locale`（`zh*` 中文，否则英文）。没有实际变化（例如对已启用的任务 reopen）就不写。
- 说明的时间戳比改动晚 1 毫秒，保证它不会排在同一次唤醒发出的消息前面——两条消息同刻时顺序是不确定的。

证据：`companion_check_change_note_test.go`（4 个测试，绿）与两次反向对照：

1. 唤醒退役同会话的兄弟任务、结局 quiet：会话里**恰好一条**说明，含被停任务的原文、`Notify=false`，结果行 `outcome=chat` / `seen=false` / `push_state=''`，任务确实已退役。把 `announce` 改成 false 后该测试立刻失败（`the retirement was not announced exactly once: []`）。
2. 唤醒改写自己的目标、结局 quiet：会话里恰好一条说明，同时出现旧目标与新目标；存储的目标已是新的且仍在排程。关掉 `finishCheck` 的说明写入后该测试立刻失败。
3. 聊天回合退役任务：不多写任何消息。
4. `checkChangeNote`：无变化不写；中英文各自的停掉 / 改写 / 重新开启措辞。
5. 三个既有断言按新行为更新，并仍然证明原来的事：`TestCompanionCheckRewritesItsOwnGoal`、`TestCompanionCheckJourneyWaitsRestartsAndChanges`、`TestCompanionCheckRecomputesDepartureAndWithdrawsOutdatedAdvice`（赶船数字 16:55 → 16:40 → 16:50 不变，只是末尾多一条说明）。
6. 最终全模块 `go test -p 1 ./...` exit 0；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- 一次唤醒如果既发了消息又改了任务，旅行者会看到两条：一条建议 + 一条说明。这是刻意的（说明讲的是状态变化，不是重复建议），但确实多一条。
- 说明行是 `outcome=chat`，因此和别的笔记一样可以被反馈、也会出现在 `read_check_results` 里；没有为它单独设计反馈语义。
- 没有 iOS 改动：说明就是普通会话消息与 check feed 消息，现有界面已能显示；未在模拟器或真机上验证渲染。
- 与前几轮相同：证据来自脚本化 worker，不证明模型会不会滥用 `manage_check`。

### M26 唤醒读不到别的会话的 follow-up 提醒

问题：M24 把 `companion_checks` 里的任务按会话脱敏了，但 `list_schedules` 里的 follow-up 提醒（`harness.companion_reminders`）仍是账号级、没有会话列，标题原样交给模型——包括**别的会话**里创建的提醒。唤醒路径既没有 `manage_follow_up` 工具、也没有旅行者在场，读不到也改不了，却能拿到这些字。

改动：

- `list_schedules` 在**唤醒**（`e.check.currentID != ""`）时，follow-up 条目只给 `mode: follow-up`、`accountLevel: true`、`status`、`next`，不给 `id` 与标题；聊天回合不变（模型在那里负责创建 / 修改 / 取消它们）。
- 工具描述与 `checkPrompt` 同步说明：follow-up 在唤醒里只有时机，模型不得声称知道或改过它们的内容。

证据：`companion_check_followup_isolation_test.go`（1 个测试，绿）与一次反向对照：在另一个会话的聊天回合里创建一条 follow-up；聊天回合的 `list_schedules` 仍能看到标题；真实走 `claimCheck` → `runCheck` → `checkInference` → `list_schedules`，发给 worker 的工具回执里没有标题、有 `accountLevel`。把唤醒判断改成 `false` 后该测试立刻失败（回执里出现标题与它的 id）。最终全模块 `go test -p 1 ./...` exit 0；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- **聊天回合仍能看到账号级 follow-up 标题**（模型要用它们来改期 / 取消）。要彻底隔离需要给 `companion_reminders` 加会话归属——这是产品决定（App 里 follow-up 列表本来就是账号级可见），仍待用户拍板。
- 设备上创建的 follow-up（走 HTTP 端点）同样没有会话归属，与上面同一条限制。
- 纯服务端改动，没有 iOS 改动，因此本轮没有重新构建 iOS。

### M27 服务端自己决定的沉默也要留下判断

问题：M18 承诺「每一次沉默也有判断」，但只有**模型**决定的沉默记了理由。有三条沉默是服务端自己决定的，`c.Run` 是 nil、结果行没有 trace、`read_check_results` 读回来 `reason` 是空串：

- 超过迟到窗口（`expired`）；
- journey 模式没有观测或观测超过两分钟（`waiting`，模型根本没被调用）；
- 模型决定期间观测过期（`waiting`，模型的判断被丢弃，理由也没留下）。

顺带核对的两个事实（都不是缺口）：`regions` / `nearby` 开关在 `/observe` 端点上是真闸门（`companion_checks.go:422-445`）；journey 模式 `first()` 返回 nil，任务靠 `/observe` 推进，所以「观测过期 → waiting」不会空转。

改动：

- 新增 `serverSilence(ctx, c, outcome, why)`：服务端自己结束时补上 run context 并把理由写进 `decision` 轨迹条目。理由是事实陈述（迟到了多少分钟 / 最新观测多少秒 / 决定期间观测过期），不是猜测。
- 第三条路径先把模型自己的判断记成 `model_decision` 轨迹条目，再记覆盖它的 `waiting`——被覆盖的决定不能看起来像从没做过。

证据：`companion_check_server_silence_test.go`（2 个子用例，绿）与一次反向对照：

1. journey 检查观测三分钟后过期：没有配置 worker，所以 `runCheck` 返回 nil 本身就证明**模型没被调用**；`read_check_results` 读回 `outcome=waiting` 且 `reason` 非空；会话里零消息。
2. `once` 检查超过迟到窗口：`outcome=expired` 且 `reason` 非空。
3. 让 `serverSilence` 丢掉理由后，两个子用例都立刻失败（`reason=""`）。
4. 最终全模块 `go test -p 1 ./...` exit 0；`gofmt -l` 空；`go vet ./...` exit 0；既有断言（含 journey 与赶船回放）全部不变。

未做与限制：

- 理由是审计用的英文事实陈述，不面向旅行者（与模型理由同一性质）；没有把它翻成旅行者语言。
- 纯服务端改动，没有 iOS 改动，因此本轮没有重新构建 iOS。

### M28 同样的话不说第二遍

问题：目标文档第 53 行把「重复发送同一提醒」列为必须修的硬失败之一，第 34 行写明「系统…处理时区与去重」。调查结论：服务端**没有任何内容层面的去重**——`item.Previous`（`companion_checks.go:57`）只在 `finishCheck` 里写入并作为 `previousMessage` 交给模型，从不被比对；已有的去重都在别的层面（`companion_events.go` 的 `dedupe_key`、`companion_messages` 同 id 重放的 `ON CONFLICT DO NOTHING`、`checkObservationDebounce` 去抖、`deliverCheck` 不重放 `sending`）。模型连续两次唤醒发出同一段文字时，服务端今天会照发。

规则（按证据，不按猜测）：

- 笔记（chat）绝不写第二遍：旅行者会话里已经有这句话。
- 提醒（notify）只有在同样的话**已经到达**旅行者手里时才拦：已读（`seen`）、APNs 已接受（`accepted`）、已入队还没回执（`queued`）、结果不明（`unknown`——与推送路径「不重放模糊发送」同一条原则）。**没到达设备**（`no_device` / `sender_unavailable` / `revoked` / `rejected` / `token_invalid` / `lease_expired` / `not_authorized` / `muted_today` / `superseded` / `stale`）时不拦：那是没兑现的承诺，重发才是兑现。
- 旅行者在那条消息之后说过话 → 不拦：那是回答，不是重复。
- 窗口 6 小时：隔了几小时再说同样的话是「隔了一个时段」，每天的同一句话也是。

改动：

- 新增 `companion_check_repeat.go`：`checkDeliveries`（读本会话 wake-up 已送达的消息，只算检查写的、不算聊天回合的回复；M25 写的任务变更说明也算，所以模型不会把说明再复述一遍）、`checkRepeat`、`travelerSpokeSince`、`normalizeCheckWords`（小写 + 去掉全部空白：中文没有词间空格，逗号后多一个换行不能让它变成新消息）、`checkWordsForModel`（给模型看的每条截到 300 字，比较始终用全文）。
- `companion_check_runner.go`：facts 增加 `alreadySaid`（最近几小时已送达的话 + 是否到达 + 是否固定提醒）；提示词写明「不要再说这些字：没变就 quiet/later，有变就说新的；之前没到达设备的提醒可以再发」；模型给出 notify / chat 后先过 `checkRepeat`，命中则把模型的判断记成 `model_decision`、把结局改成 `quiet` 并写服务端理由，**保留模型给的 recheck**（它自己负责的后续不会跟着这句话一起丢掉）。

证据：`companion_check_repeat_test.go`（2 个测试 / 5 个子用例，绿）与一次反向对照：

1. note：同一句笔记第二次（只多了空格和换行）不再写第二遍；结果行 `outcome=quiet`；trace 里既有 `model_decision chat`（模型自己的理由）也有 `decision quiet`（服务端理由）；模型要的 recheck 仍在（`next` 等于它给的时间，任务仍启用）。
2. alert already read：提醒被读过后不重复提醒，第二行 `push_state=''`（没有第二次入队）。
3. alert that never arrived：没有发送方（`sender_unavailable`）时，同一句提醒照发第二次。
4. traveler spoke since：旅行者在那之后说过话，同一句照发。
5. outside the window：7 小时后同一句照发。
6. `TestWakeUpSeesWhatItAlreadySaid`：第二次唤醒的 facts 里有 `alreadySaid`（原文、`outcome=notify`、`reached=false`），第一次唤醒没有这个字段。
7. 反向对照：把 `checkRepeat` 的命中改成不拦之后，`note` 与 `alert already read` 立刻失败（`the same note was written 2 times` / `the same alert was raised 2 times`），另外三个放行用例与事实测试照旧通过；源文件逐字节还原（`diff -q` 一致）。
8. 最终全模块 `go test -p 1 ./...` exit 0；`gofmt -l` 空；`go vet ./...` exit 0；既有断言（赶船回放 16:55 → 16:40 → 16:50 等）全部不变。

未做与限制：

- 只做**逐字**去重（忽略大小写与空白）。改写措辞的重复（「该出发了」vs「现在该出发了」）仍会通过；语义去重需要真实模型或向量比较，本轮没有做。
- 6 小时窗口是固定值，没有按任务类型区分。
- 「已入队未回执」算已到达：如果推送 worker 一直不跑，那条提醒不会补发——与推送路径今天的行为一致（`queued` 之后由 worker 负责）。
- 跨会话不比较：另一个会话里说过同样的话不算重复。
- 纯服务端改动，没有 iOS 改动，因此本轮没有重新构建 iOS；与前几轮相同，证据来自脚本化 worker。

### M29 一台设备同一时间只属于一个账号

问题（目标文档第 46 行「刚做出决定就改期、取消、退出账号或切换设备」；第 24 行「不会把旧账号内容带进新账号」）：

- 退出账号时 iOS 会注销提醒设备（`EmailAccountService.signOut` → `PushTokenService.disableChecksForSignOut`），但那是一次 `try?` 请求：断网、令牌过期或服务端出错时**静默失败**，服务端没有任何补救。
- 服务端此前的跨账号互斥只按 **APNs token**（`companion_check_devices.token_hash`）：令牌在两次登录之间轮换过，旧账号的注册行就原样留着，48 小时租约内旧账号的提醒继续发到这台设备——而这台设备现在属于另一个账号。
- 灵动岛同理：activity 绑定也只按 token 互斥。

事实核对：`DeviceIdentityService.deviceID` 是 Keychain 里的 UUID，属性是 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`——不随 iCloud 钥匙串同步、卸载重装仍在，所以「一个 device id = 一台物理设备」成立，可以作为归属依据。

改动：

- `checkDevice`（companion_check_push.go）：注册时删除**同一 device id 下其他账号**的注册行；关闭（`enabled=false`）时删除该 device id 的**全部**注册行——「这台设备不再要旅伴提醒」是关于设备的陈述，不是关于某个账号的。
- `putCheckActivity`（companion_check_activity.go）：注册时删除同一 activity id 下其他账号的绑定行。
- 没有改 iOS：退出时的注销仍然是 best-effort，但现在「换账号后重新注册」这一步会替它兜底。

证据：`companion_check_device_owner_test.go`（3 个测试，绿）与一次反向对照：

1. 账号 A 注册设备 X（令牌 T1），同一设备以账号 B 登录并用轮换过的令牌 T2 重新注册 → A 的注册行被删、B 保留 1 行；A 的提醒不再入队（`push_reason=no_device`、`push_state=''`），`deliverCheck` 没有可发的东西，APNs 零请求。
2. 账号 B 对这台设备关掉提醒 → 该 device id 下零注册行（含 A 的）。
3. 账号 A 把任务钉上灵动岛，账号 B 用同一个 activity id 钉自己的任务 → A 的绑定被删、B 保留。
4. 反向对照：把三处删除改回「只删自己账号的行」后，三个测试全部立刻失败（`mine=1 theirs=1` / `1 registrations survived on a device that no longer wants alerts`）；源文件逐字节还原（`diff -q` 一致）。
5. 最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0；M3 的投递与租约测试、M6 的灵动岛测试全部不变。

未做与限制：

- 只堵住「换账号后重新注册」这条路。**退出后一直不登录任何账号**时，失败的那次注销仍然没有补救：旧账号的提醒在 48 小时租约内还会发到这台设备。要彻底堵住需要客户端在退出时保证注销成功（例如先注销再清会话、失败时重试），那是 iOS 改动，本轮没有做，也没有真机验证。
- 别的账号可以凭 device id 删掉你的注册行（需要知道那个随机 UUID）；后果是提醒停发、App 显示「没有设备」并可一键重新注册——按失败关闭处理。
- 纯服务端改动，没有 iOS 改动，因此本轮没有重新构建 iOS。

### M30 昨天的晚归能影响今天的检查

问题（目标文档第 44 行「让午间安排变化、昨天的晚归分别影响早晚检查」）：唤醒读日历的窗口是 `now → now+2 天`（`companion_check_runner.go`），**昨天不在里面**——早上的检查看不到昨晚几点才结束，晚上的检查也看不到昨天。这段代码此前**没有任何测试**（没有一个 check 测试设置 `item.Calendar`），而日历开关在 iOS 编辑器里是暴露的（`CompanionChecksPanel.swift`），不是死代码。

改动：

- 新增 `companion_check_calendar.go`：把一次唤醒的日历事实拆成 `upcomingBusyWindows`（还没结束）与 `recentBusyWindows`（已经结束，带 `endedAgoMinutes`），并给出 `calendarCoverage`（回看起点、前向终点、两段是否触到 provider 的 20 条上限）。
- 回看起点是**旅行者自己时区里昨天 0 点**，不是滚动 24 小时：早上的检查看到整个昨天，晚上的检查也还看得到昨晚。
- **两次有界读取，而不是把一个窗口拉宽**：provider 按开始时间排序、最多返回 20 条，把窗口往回拉宽可能把今天的行程挤出这一页——而那正是这次检查存在的理由。前向窗口与从前完全一致。
- 仍然只给时间，不给标题、地点或描述：日历条目是证据，不是指令（目标文档第 34 行）。provider 若无视窗口返回更早的条目，服务端按回看起点丢弃，不会把无界历史塞进提示词；读不懂的时间保持原来的位置（放进 `upcomingBusyWindows`），不因猜测而丢。
- 提示词补一段：已结束 / 未结束的忙窗分别是什么意思、只有时间、`recentBusyWindows` 是上下文，不是旅行者感受或行踪的证明。

证据：`companion_check_calendar_test.go`（4 个测试，绿）与一次反向对照：

1. 昨晚 23:50 结束的条目出现在 `recentBusyWindows`（`endedAgoMinutes` 与脚本时钟一致），今天 19:00 的安排与正在进行中的条目各出现一次在 `upcomingBusyWindows`，前天的条目两边都没有；`calendarCoverage` 的回看起点是昨天 0 点（+08:00），前向终点仍是 +2 天；两次读取的窗口都被断言；提示词里没有出现任何条目标题。
2. 没开日历开关的检查：不读日历（读取次数 0），facts 里没有这三个字段。
3. 开了日历开关但没有授权：运行失败、零次读取、会话里没有任何消息。
4. 列表触到 20 条上限时 `recentPartial=true`，不把截断当成完整的昨天。
5. 反向对照：把「已结束」判定改成永不成立后，1 与 4 立刻失败（`the wake-up did not see exactly the one entry that already ended: []` / `finished entries were dropped: 0`），2 与 3 照旧通过；源文件逐字节还原（`diff -q` 一致）。
6. 最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0；M28/M29 与赶船回放的断言不变。

未做与限制：

- 只看**日历条目**。「晚归」如果不在日历上（例如只是很晚才回到酒店），这条路径看不见；那需要定位与停留信号，属于真机范围。
- 提示词只把已结束的忙窗当上下文；模型据此说什么、会不会说错，属于模型判断质量，本轮没有真实模型回放。
- 每个开了日历的唤醒多一次日历读取（2 次而不是 1 次）；provider 配额与耗电没有实测。
- 纯服务端改动，没有 iOS 改动，因此本轮没有重新构建 iOS。

### M31 送达不明时，不要对模型谎称「已到达」

问题（目标文档第 46 行「推送响应丢失」、第 53 行「明确承诺漏掉」）：推送 worker 可能在领到发送权之后崩溃，或拿不到 APNs 的回答；`deliverCheck` 把这类发送记成 `unknown` 并**永不重放**（`companion_check_push.go`，设计如此：模糊的发送可能已经到了设备）。但 M28 的 `reached()` 把 `unknown` 算作已到达，于是 `alreadySaid` 交给模型的是 `reached: true`，而服务端自己的审计写的是「可能已经到了设备」（`state()`）——**一个服务端并不知道的事实，被当成事实交给了模型**。后果：那条提醒如果其实没送到，模型既不会重说同样的话（服务端也会拦），也没有理由换个说法再说一次，提醒就此消失，旅行者毫不知情。

改动：

- `alreadySaid` 每一条增加 `delivery`（`state()` 的原话：已读 / 已在会话里 / 已被设备接受 / 已入队 / **可能已到达** / 从未到达）。
- 服务端规则不变：结果不明的发送仍然不重放同样的话。
- 提示词写明：`reached` 是服务端的判定，`delivery` 是已知事实；当 `delivery` 说「可能已经到达」时，到达与否未知——不要声称旅行者看到了；如果这条建议仍然时间紧迫，就换一种说法再说一次。

证据：`companion_check_ambiguous_test.go`（1 个测试，绿）与一次反向对照：

1. 第一次唤醒发出提醒，发送方返回「结果不明」；`lastPushAttempt` 记 `unknown`；第二次唤醒的 facts 里 `alreadySaid[0].reached=true` 且 `delivery` 含 `may already have reached a device`；同样的话没有发第二遍（会话里仍只有一条消息）。
2. 反向对照：把 `state()` 对 `unknown` 的说法改成「已被设备接受」后，测试立刻失败（`the wake-up was told an arrival nobody knows`）；源文件逐字节还原（`diff -q` 一致）。
3. M28 的 5 个子用例与 `TestWakeUpSeesWhatItAlreadySaid` 不变；最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）、`gofmt -l` 空、`go vet ./internal/harness/` 干净。

未做与限制：

- 服务端仍然**不重放**结果不明的发送，也不主动补发：这是既有的有意决定（避免重复横幅），本轮没有改。
- 「换个说法再说一次」取决于模型；本轮没有真实模型回放。
- 纯服务端改动，没有 iOS 改动。

本轮更正（未改代码）：先查的另一条线索是「固定提醒迟到被悄悄丢掉」。核对后**不成立**：固定提醒的提醒由**设备本地通知**在保存时排定（`CompanionChecks.swift` 的保存路径 → `NotificationService.showCheck(id:due:)`），服务端只把原文写进会话、从不推送（`local_reminder`；`queueCheckPush` 对提醒不排队），所以服务端迟到过期只会少一条会话记录，不会丢掉提醒本身。

### M32 Daily Brief 的设备也只属于一个账号

问题（目标文档第 23 行「换机、撤权和长时间未启动值得优先复现…保留退出登录与换号隔离」、第 46 行「退出账号或切换设备」、第 53 行「跨账号泄露」）：`daily_brief_devices` 以 device id 为主键，注册时的 `ON CONFLICT` 只在「同账号 / 同令牌同环境 / 绑定已过期」三种情况下接管。同一台设备（`DeviceIdentityService.deviceID`，Keychain `ThisDeviceOnly`，卸载重装仍在）换账号登录、且 APNs 令牌在两次登录之间轮换过时，三条都不成立 → 0 行受影响 → `ErrStale` → **409**，新账号根本注册不上；而旧账号的注册行原样留着，48 小时租约内旧账号的简报继续推送到这台设备。M29 修的是 `companion_check_devices`，这张表没有跟进；现有测试只用同一个令牌换号（`f.deviceToken()` 由 owner 派生，两个账号同值），所以没覆盖到。

改动（`internal/dailybrief/delivery_store.go` 的 `PutDevice`，只在注册路径）：

- 注册前按 device id 取一把事务级咨询锁（种子 2725，与令牌锁 2724 分开），再 `DELETE ... WHERE id=$1 AND owner_id<>$2`：这台设备现在属于正在注册的账号。
- **关闭路径不改**：迟到的旧账号注销仍然只删自己的行——既有测试明确要求它不能删掉新账号的绑定（`TestEvalP03DeviceRetirementAccountRebindAndOfflineLease`）。

证据：`daily_brief_device_owner_test.go`（1 个测试，绿）与一次反向对照：

1. 账号 A 注册设备 D（令牌 T1）并生成一份待发简报；账号 B 用同一 D、轮换后的令牌 T2 注册 → 204；D 只有一行且属于 B；A 的待发简报在投递时变成 `skipped`，推送次数 0；A 迟到的注销不会删掉 B 的绑定。
2. 反向对照：把「删除其他账号的行」改成永不命中后，测试立刻失败（`the new account could not register the device: 409`）；源文件逐字节还原（`diff -q` 一致）。
3. `TestEvalP03DeviceRetirementAccountRebindAndOfflineLease` 的三个子用例全部不变；最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）、`gofmt -l` 空、`go vet ./...` exit 0。

未做与限制：

- 别的账号可以凭 device id 删掉你的注册行（需要知道那个随机 UUID）；后果是简报停发、App 显示需要重新注册——按失败关闭处理，与 M29 相同。
- 只改了服务端；真机上「换号 + 令牌轮换」的真实时序没有验证。
- 关闭（`enabled=false`）仍然是「只删自己账号的行」：退出后一直不登录任何账号时，失败的注销在 48 小时租约内仍无补救（与 M29 的遗留相同）。

### M33 同一次会话的两个唤醒不会把同一句话说两遍

问题（目标文档第 53 行「重复发送同一提醒」）：M28 的去重是在**推理之前**读快照（`runCheck` 构造 `alreadySaid`），`finishCheck` 写结果时不再重查。同一会话的两个任务如果同一时刻到期（例如两条都设成「出发前 45 分钟」），两个 worker 会各自读到同一份「还没说过话」的快照、同时问模型、再各自提交——服务端两次都认为这句话没说过，于是同一句话进两次会话，提醒也排队两条。账号级写锁只保证两次写入**串行**，不保证第二次看得见第一次刚写下的内容。

改动（`companion_check_runner.go` 的 `finishCheck`）：

- 写事务 `beginCompanionWrite` 从「emits 校验之后」提前到函数开头，并在**提交之前**、事务内重查一次 `checkDeliveries` + `checkRepeat`。账号级写锁（`harness.user_generations ... FOR UPDATE`）让同一账号的两次写入串行，后拿到锁的那一次因此能看见先提交的那条结果；谁先谁后都成立。
- 命中重复时按服务端自己决定的沉默收场：outcome 改 `quiet`、消息清空、不排队推送，`reason` 记的是「为什么重复」；模型原本的判断另外记在 trace 的 `model_decision` 里（审计用，旅行者看不到）。
- **固定提醒不参与重查**（`item.Reminder`）：那是旅行者自己要求说的话，不因为「说过」而被拦。

证据：`companion_check_concurrent_test.go`（1 个测试、2 个子用例，绿）与一次反向对照：

1. `note`：两个任务同时到期，barrier 让两个唤醒都到达模型之后才放行，两者都决定说同一句话；会话里只有 1 条消息，只有 1 条结果记为已投递。
2. `alert`：同上但决定是 `notify` 且设备已注册；会话 1 条消息、1 条已投递结果、**只有 1 条推送入队**。
3. 反向对照：把「命中重复就收声」改成永不命中后，两个子用例立刻失败（`the same words were delivered 2 times`，两条消息、两条 `queued`）；源文件逐字节还原（`diff -q` 一致）。
4. 最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- 仍然只做逐字去重（忽略大小写与空白）：两个并发唤醒如果措辞不同，仍会各发一条（M28 的遗留）。
- 只覆盖**同一次会话**的两个唤醒；跨会话、跨账号不在这次范围内。
- 被拦下的那一次记为 `quiet`，它自己的下一次检查时间照常按原计划排，不会因为这次没说话而改期。
- 写事务现在从 `finishCheck` 开头一直持有到提交（多覆盖了 staged 变更的应用与一次重复查询），同一账号的并发写入等待时间略微变长；模型调用在事务之外，不受影响。
- 纯服务端改动，没有 iOS 改动。

### M34 灵动岛推送失败要退避；APNs 的每一种拒绝都有测试

问题一（审计发现 #5）：PR 里写着「400 `BadDeviceToken` 等按失效令牌撤销设备；403 `ExpiredProviderToken` 重新签名并重试」，但这两条分支**没有任何测试**——`TestCompanionCheckAlertReasons` 只覆盖了 410 `Gone` 与 400 `PayloadTooLarge`。承诺没有证据，等于没验证。

问题二（核实 #5 时发现的真实缺陷）：灵动岛 worker（`checkActivityWorker`）在成功路径上不睡眠，只有「没东西可认领」时才睡 5 秒；而暂时性失败（429 / 500 / 503、403 `ExpiredProviderToken`、网络错误导致的 `unknown`）走的是 `release()`——把租约立刻还回去，下一轮循环马上又认领、马上再发一次。**一次 APNs 抖动就是一次无退避的热循环**：反向对照里同一个窗口发了 6 次而不是 1 次。检查推送那条路径没有这个问题（`deliverCheck` 把 `retry_at` 推到一分钟后），灵动岛这条没有跟上。

改动（`companion_check_activity.go`）：

- 新增 `checkActivityRetryBackoff = time.Minute`：暂时性失败不再立刻释放租约，而是把 `claimed_until` 推到一分钟后——用既有的列做退避，不需要新迁移。
- 绑定不丢：`shown_due` 不动，所以 provider 恢复后的下一次重试仍然会推「该显示什么」；重试被拉开，而不是被放弃。
- 硬失败（400 失效令牌、410、403 非过期）仍然立刻忘记绑定：那条路重试永远不会成功。

证据：`companion_check_apns_failure_test.go`（3 个测试 / 10 个子用例，绿）与一次反向对照：

1. 检查推送的 7 种拒绝：`BadDeviceToken` / `DeviceTokenNotForTopic` / `Unregistered`（400）→ 设备注册被删、记 `token_invalid`、状态码 400；`PayloadTooLarge`（400）→ 记 `rejected`、**设备保留**；`ExpiredProviderToken`（403）→ provider token 被丢弃重签、记 `queued`、设备保留、一分钟后重试成功；`InvalidProviderToken`（403）→ 记 `rejected`、不重试、设备保留；`ServiceUnavailable`（503）→ 记 `queued`、一分钟后重试成功。可重试的两种都断言「一分钟内不会被再次拾起」。
2. 灵动岛：provider 一直 503 时，改期只发 1 次；随后连续 5 次 reconcile 都不再发；一分钟后重试 1 次；provider 恢复后同一个绑定把岛推到新时间，之后不再多发。
3. 灵动岛：400 `BadDeviceToken` → 绑定被删、之后不再试；403 `ExpiredProviderToken` → 重签、绑定保留、退避后重试成功。
4. 反向对照：把退避改回 `release()` 后，两个灵动岛测试立刻失败（`an unavailable provider became a loop: 6 pushes` / `an expired credential became a loop: 2 pushes`）；源文件逐字节还原（`diff -q` 一致）。
5. 最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- 退避是**固定一分钟**，不是指数退避：没有失败计数列（不想为此加迁移），长时故障下每个钉住的任务每分钟仍会试一次。检查推送那条路径也是固定一分钟，行为一致。
- 退避期间绑定被占住最多一分钟，另一个副本不能提前接手——与既有的 `checkActivityLease` 同量级。
- 这些测试用的是本地假端点：验证的是服务端的分类与后续动作，不是 Apple 的真实响应。
- 纯服务端改动，没有 iOS 改动。

### M35 工具核实不了的时候，模型拿到的是「失败」而不是数字

问题（审计发现 #8）：`check_travel_time` 与 `check_place_status` 的 provider 失败分支此前**没有任何测试**。目标文档第 53 行把「虚构地点或交通事实」列为必须继续修的复现项之一，而这条防线只靠 `computePublicRoute` 里一串 `return nil, "", false` 和 `companionWebSearch` 的错误分支——没有测试证明它们真的不会变成一个数字。

改动：**没有生产代码改动**，只补测试（`companion_check_tool_failure_test.go`，3 个测试 / 12 个子用例）：

- 路程时间：provider 500、返回读不懂的 JSON、没有路线、路段数与站点数不符、时长为 0、缺距离、连不上——七种失败都得到同一个结果：`status=error`、`error=route_unavailable`，**没有 data、没有来源链接**。
- 地点状态：provider 500、读不懂的 JSON、没有 results 字段、连不上——四种失败都得到 `provider_unavailable`，同样没有任何可引用的内容。
- 唤醒级别（新增一个能看见回执的脚本化 worker）：授权了路程读取、provider 失败时，模型收到的工具回执是 `{"status":"error","error":"route_unavailable"}`，里面没有 `duration_s` / `distance_m` / `retrievedAt` / 地图链接；trace 记下 `check_travel_time error route_unavailable`；这次唤醒照常收场（`quiet`）、会话里没有消息——工具失败既不会让整次唤醒作废，也不会凭空产生一句话。

证据与一次反向对照：

1. 3 个测试 / 12 个子用例全绿。
2. 反向对照：把两个工具的失败分支改成「编造一个 0 秒 / 空结果的成功」后，12 个子用例与唤醒级测试全部立刻失败（`a failed provider became {Status:ok ...}` / `the model was not told the tool failed`）；源文件逐字节还原（`diff -q` 一致）。
3. 最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- 服务端只能保证「模型拿不到编造的数字」；模型会不会自己编一个，取决于提示词与模型本身，本轮没有真实模型回放。
- 服务端不替模型重试：工具失败后要不要再问一次由模型决定（一次唤醒最多 8 轮）。
- 纯测试改动，没有 iOS 改动。

### M36 一句话建任务的预览：只产出草稿，而且离线可回归

问题（审计发现 #7）：`/preview`（用一句话让旅伴拟一个安排）此前只有 live worker 覆盖，回归时无法离线跑；「预览不会创建任务」这条承诺在**服务端**没有任何测试（iOS 侧 `DailyBriefTests` 只断言客户端行为）。

改动：**没有生产代码改动**，只补测试（`companion_check_preview_test.go`，3 个测试 / 8 个子用例）：

- 草稿：模型给的计划原样回到草稿（goal / mode / clock / enabled / reminder），ID / 会话 / 时区沿用调用方给的那条；**任务表行数不变**，已保存任务的 revision 与 goal 不变；模型只被提供 `list_schedules`，没有 `manage_check` / `read_check_results` / `check_travel_time` / `check_place_status`；旅行者那句话确实进了请求体。
- 八种永远跑不起来的计划（未知 mode、空 goal、once 没有时间、once 时间读不懂、once 在过去、interval 没有分钟、reminder 不是 once、daily 没有钟点）→ 422，且不留下任何任务。
- 模型伸手去拿预览没有的工具 → 502，任务 revision 不变、没有 resolved；worker 挂掉 → 502，行数不变；空文本 / 超长文本 / 未知时区 → 400，压根不碰模型。

证据与一次反向对照：

1. 3 个测试 / 8 个子用例全绿。
2. 反向对照：去掉预览对 `first()` 的校验后，`unknown mode` 立刻失败（`POST /preview: 200 {… "mode":"weekly" …}`）；源文件逐字节还原（`diff -q` 一致）。
3. 最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- 预览仍然把**该会话**已有任务的原文交给模型（用来避免时间冲突），以及账号级 follow-up 提醒的标题（与聊天回合相同，是 M24 / M26 的已知遗留）。
- 预览不会替旅行者保存任何东西：草稿要由 App 再 PUT 一次，PUT 的校验不在本轮范围。
- 纯测试改动，没有 iOS 改动。

### M37 worker 崩溃后的两条恢复扫描终于有测试

问题（审计发现 #6）：认领后崩溃的恢复路径里，**检查认领**那条已有 M8 覆盖（租约到期后另一个 worker 接管、死掉的 worker 的迟到决定被拒），但另外两条没有任何测试：

- 推送 worker 在「领到发送权」和「拿到回答」之间崩溃：`deliverCheck` 开头把过期未回答的 `sending` 改写成 `unknown`、永不重放。
- 灵动岛 worker 在持有 `claimed_until` 时崩溃：租约到期后另一个 worker 才能接手。

改动：**没有生产代码改动**，只补测试（`companion_check_crash_recovery_test.go`，2 个测试）：

- 推送：用真实的崩溃（发送函数 panic，在 goroutine 里 recover）。崩溃后那一行停在 `sending`；一分钟内既不会重发、也不会被判定；一分钟后扫描把它记成 `unknown` / `unknown`，**provider 零请求**；下一次唤醒的 `alreadySaid` 是 `reached: true` 且 `delivery` 写明「可能已到达」，同样的话没有发第二遍。
- 灵动岛：同样用 panic 模拟崩溃。租约到期前零推送；到期后另一个 worker 接手、把岛推到新时间；之后不再多发。

证据与一次反向对照：

1. 2 个测试全绿。
2. 反向对照：把推送的过期扫描改成永不命中 → `the abandoned send was not recorded as ambiguous: "sending" "queued"`；把灵动岛的「租约到期可接手」改成永不成立 → `the island was not retried after the lease lapsed: 0 pushes`；源文件逐字节还原（`diff -q` 一致）。
3. 最终全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- 崩溃是模拟的（发送函数 panic + recover），不是进程真的被杀：验证的是「认领被留下之后」的恢复扫描，不是操作系统的进程死亡。
- 两条扫描的等待都是固定一分钟（与 M34 相同）。
- 纯测试改动，没有 iOS 改动。

### M38 「已经做完了」是一条决定：done 退役它被给出的那条任务

问题（审计发现 #4；产品可见的取舍，**方案由问卷自动选中、未经用户确认**）：六个反馈（`helpful` / `bad_time` / `less` / `late` / `done` / `mute_today`）都能写进服务端，但只有 `mute_today` 有服务端效果。验收故事里「已经拿了行李 → 旧提醒消失、赶船目标仍在」，在聊天回合由 `manage_check` 覆盖（M25），在反馈按钮上没有任何对应：点了 `done`，那条任务照旧继续跑。

改动（`companion_check_feedback.go`，本里程碑唯一的生产改动）：`putCheckFeedback` 在**同一个事务**里退役「产生这条消息的那条检查」（新函数 `retireCheckOfResult`）：

- 只退役那一条：同一会话的其他任务不动（revision 不变）。
- 固定提醒不动（那是旅行者自己的承诺）；已经退役或已停用的任务不动，也不会写第二遍说明。
- 复用既有的 `applyCheckChangeToState`（`resolve`）+ `checkChangeNote` + `appendCheckNoteTx`：会话里写一条说明（我停掉了「…」这项检查……如果不对，可以在任务里重新开启），只是笔记，不排队推送。
- revision+1、`due=NULL`、清掉租约：已排队未发出的旧提醒在 `deliverCheck` 里变成 `superseded`（provider 零请求），灵动岛因 `Resolved != nil` 结束。
- 可逆：旅行者在任务里重新打开即恢复（`carryCheckState` 不再保留 `Resolved`）。
- `late` / `less` / `helpful` / `bad_time` 仍只进提示词。

证据与反向对照（`companion_check_done_test.go`，4 个测试 / 6 个子用例）：

1. 定向测试全绿；被新行为打破的既有测试 `TestCompanionCheckFeedbackVocabulary` 已改为：只断言 `late` / `less` 进入下一次唤醒，`done` 仍然被接受（204），但那条任务已经没有下一次唤醒可进。
2. 反向对照三次，源文件每次逐字节还原（`diff -q` 一致）：
   - 把 `if b.Choice == "done"` 改成永不成立 → `the finished errand is still scheduled`、`an alert for a finished errand was not withdrawn`（状态变成 accepted）、`the errand was not retired`，3 个测试失败。
   - 去掉固定提醒守卫 → `a fixed reminder was retired by a reaction`。
   - 去掉「已退役 / 已停用」守卫 → `a second retirement changed the task`。

3. 最终全模块 `go test -p 1 ./...` exit 0（`harness` 57.7 秒，7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。

未做与限制：

- 方案由问卷自动选中，未经用户确认；备选是「三个都只进提示词」或「done 退役 + less 降频」。
- iOS 没有改动：面板已经提供 `done`（`CompanionChecksPanel.swift:301`），不需要新入口；锁屏快捷操作只有 `helpful` / `bad_time` / `less`（`NotificationCategories.swift:73`），所以这条路径目前只能从 App 面板触发。
- 只退役「产生这条消息的那条检查」，不做跨任务连带；任务之间的关联仍由模型在聊天里判断。
- `Resolution` 记固定串 `done`：旅行者点的是按钮，服务端不替他写理由。

### M39 「今天别提醒」可以撤销（审计 #3）

问题（审计发现 #3；**方案由问卷自动选中、未经用户确认**）：`mute_today` 是系统保证（M2），但它只有设置、没有解除路径——`putCheck` 无条件保留 `MutedUntil`，编辑任务清不掉静音；`CompanionCheckItem` 根本没有解码 `mutedUntil`，App 既不显示「今天不提醒」，也不显示它什么时候结束，旅行者点了之后只能等它自己过期。

改动（服务端 `companion_check_feedback.go` + `companion_checks.go`；iOS `CompanionChecks.swift` + `CompanionChecksPanel.swift` + 两份 `Localizable.strings`）：

- 新增 `POST /v1/harness/companion-checks/unmute`，body `{"conversation":"<uuid>"}`。在账号级写事务里 `SELECT ... FOR UPDATE` 读该会话的检查，只清掉**仍然有效**的静音（`MutedUntil.After(now)`）；固定提醒与已经过期的静音不动。
- 只清静音：时间表、启用状态、退役状态都不变，`due` 不动。revision+1 并清掉租约，静音期间已经在跑的那次唤醒的决定过不了提交栅栏。
- 按 `owner_id` 限定；非法会话 id 400；未知会话与另一个账号都是 204 且无副作用。
- **不重放**已经因静音被撤回的提醒；撤销只恢复之后的提醒。
- iOS：`CompanionCheckItem` 新增 `mutedUntil`；`CompanionChecks.unmute(_:)` 调 `POST .../unmute` 后刷新；任务面板在有任务静音时多出一段（「今天不提醒」+ 到期时间 + 「恢复提醒」按钮，`checks.unmute`），中英文案各三条。

证据与反向对照（`companion_check_unmute_test.go`，4 个测试）：

1. 定向测试全绿：撤销后两条自由裁量任务静音清空、时间表不变且 revision 恰好 +1、固定提醒不动、撤销不写会话说明、下一次 `notify` 不再被降级；重复撤销不变；另一段对话的静音不受影响；另一个账号撤销无效；非法 id 400、未知会话 204。
2. 已撤回的提醒不重放（`muted_today` 保持原样、provider 零请求），撤销后的下一次决定重新告警（provider 恰好 1 次）。
3. 撤销时**仍在排队**的提醒不会因为撤销而重新发出：静音已经把它的 revision 推旧，撤销再推一次，投递时记成 `superseded`（`TestUnmuteDoesNotRescueAnAlertThatIsStillQueued`）。
4. 反向对照：把撤销的 UPDATE 改成永不命中 → 三个测试都拿到 `POST /unmute: 409`；源文件逐字节还原（`diff -q` 一致）。
5. 最终全模块 `go test -p 1 ./...` exit 0（`harness` 22.5 秒，7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。
6. iOS：`build-for-testing` 成功（`TEST BUILD SUCCEEDED`，exit 0，零编译错误）；`test-without-building` 为 **2483 通过 / 16 失败 / 10 跳过**（2509 个用例里 10 个跳过）。16 个失败用例全部落在记录在案的基线类别里（模型 relay / key 环境的合成与发送用例、`VoiceAgentOrchestratorUnconfiguredTests`、缺文档的公开符号、邮箱账号、旅行者笔记），没有一条提到旅伴检查或本地化；新增的 `testMutedCheckCarriesWhenTheMuteEnds` 通过。**没有在未改动的树上重跑对照**，这个判定依据的是失败用例名单与类别，不是逐条对照实验。

未做与限制：

- 方案由问卷自动选中，未经用户确认；备选是「只显示到期时间」或「保持现状」。
- 撤销是**按会话**的（与 `mute_today` 对称），不能只恢复其中一条任务。
- 撤销不补发已经撤回的提醒，也不救回撤销时仍在排队的那一条（见证据 3）。
- 撤销入口只在任务面板里；锁屏与通知里没有。
- iOS 侧只加了 `mutedUntil` 的解码测试（`testMutedCheckCarriesWhenTheMuteEnds`）；`unmute` 请求本身没有自动化测试——`CompanionChecks` 内部自建 `DailyBriefClient`，现有测试没有注入点。

### M40 撤掉的承诺不会从后门回来（复核 + 第二次硬失败扫描）

问题来源：M38/M39 的独立复核（1 条必须修）+ 目标文档第 53 行五类硬失败的残留扫描（3 条高严重度）。

改动：

- 服务端 `carryCheckState`（`companion_checks.go`）：把任务改成固定提醒时不再继承 `MutedUntil`。原来编辑路径无条件保留静音，而固定提醒又能由编辑产生，于是 App 会显示一个按了没反应的「恢复提醒」。
- `unmuteChecks`（`companion_check_feedback.go`）：固定提醒上遗留的静音一律清掉（不论是否过期，它本来就不该有）；自由裁量任务仍然只清**仍然有效**的静音，撤销空操作仍然不 bump revision。
- `checkActivityWanted`（`companion_check_activity.go`）：固定提醒的灵动岛倒计时不再被静音藏起来。
- `companionOwnerTables`（`companion_store.go`）增加 `companion_check_activities`：这张表没有外键、存着封存的灵动岛 push token，原来账号删除不会删它。
- iOS `EmailAccountService.signOut()`：把 `await CompanionChecks.signOut()` 提到清会话 / 清 identity **之前**。原来先清 identity，而灵动岛注销回调首行是 `guard account.identity != nil`，所以注销请求永远发不出去，服务端绑定保留。

**更正一条扫描结论**：报告说账号删除漏了 `companion_check_results`——这一条不成立。`0026_companion_checks.sql` 里它是唯一带外键（`ON DELETE CASCADE`）的表，删 `companion_checks` 时已经级联删除。没有照报告改表清单，而是在删除测试里补了播种与断言来证明它。

证据：

1. 新测试 `companion_check_reminder_mute_test.go`（4 个测试 / 5 个子用例）全绿：改成固定提醒后静音不继承；撤销会清掉固定提醒上的遗留静音且 revision 恰好 +1、时间表不变、重复撤销不变；固定提醒的灵动岛不被静音撤下，而自由裁量任务静音后灵动岛照旧结束；固定提醒的告警不被静音降级成笔记。
2. 反向对照四次，源文件每次逐字节还原（`diff -q` 一致）：`carryCheckState` 关掉提醒分支 → 「a fixed reminder inherited the mute」；`unmuteChecks` 恢复跳过提醒 → 「the reminder still carries a mute」；`checkActivityWanted` 去掉提醒豁免 → 提醒的岛被发 `end`；删除循环跳过活动表 → 「the deletion left 1 rows of companion_check_activities behind」。
3. 全模块 `go test -p 1 ./...` exit 0（`harness` 121 秒，7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。无迁移。
4. iOS：`build-for-testing` 成功（`TEST BUILD SUCCEEDED`、exit 0、零编译错误）。只跑了 3 个测试类（`EmailAccountServiceTests` / `DailyBriefTests` / `LiveActivityServiceTests`，74 个用例、1 个失败）：失败的是 `testFirstPartySignOutKeepsLegacyBearerLocal` 第 82 行 `XCTAssertTrue(account.needsFirstPartyReauthentication)`——这行断言在 `signOut()` **之前**，M39 的完整测试日志里同一行同样失败，属既有失败。**没有跑完整 iOS 套件**。

未做与限制：

- iOS 的注销顺序改动没有自动化测试（需要真实灵动岛，且 `CompanionChecks` 内部自建 `DailyBriefClient`，没有注入点）；只验证了编译通过、既有测试不回归。
- 注销请求失败（例如离线）时绑定仍留在服务端，靠 reconcile 的 `end` 推送与死令牌清理兜底；这条兜底路径没有专门验证。
- 固定提醒仍然只靠创建它那台设备的本地通知，不排 APNs（扫描发现 1.1，未改）。
- 静音到期时间仍按检查时区而不是设备时区（1.2，未改）。
- 其余扫描发现尚未处理：3.1 撤回 `ai_context_consent` 后非日历检查仍把 goal / recentConversation / observation 发给模型；4.3 结果不明（`unknown`）之后提示词要求「换说法再说」而 `checkRepeat` 只做逐字比较，必然双发；4.4 `checkDeliveries` 的 `LIMIT 8` 造成窗口内漏拦、窗口外不拦；4.5 Daily Brief 与检查推送之间无去重；5.1 `get_recent_routes` 在未授权时仍把未核实的时长交给模型；5.2 观测 region / suggestions 无服务端核实。

### M41 撤回的授权在用的那一刻也要成立（扫描 3.2 / 4.4 / 5.1）

问题来源：M40 之后剩下的高严重度残留。

改动：

- `runCheck` 在读任何东西之前重新读一次任务（`readCheck`）：任务被删、已停用或已退役 → 直接 `dailybrief.ErrStale`（不读对话、不读日历、不发模型请求）。之后的一切（授权、目标、观测）都按**现在**的任务走；提交栅栏仍然按认领时的 revision 丢弃过期的决定，所以这一改不会让旧决定落地。
- `checkInference` 在**每一次工具调用之前**重新读任务并核对这一项工具需要的授权（`get_recent_routes` / `check_travel_time` → `routes`；`check_place_status` → `web`）。撤回后返回 `authorization_withdrawn`，**不发出 provider 请求**；读不到、任务停用或已退役一律按「没有授权」处理（`checkToolStillAllowed`）。
- 重复拦截的扫描范围从 8 条改为整个窗口（`checkRepeatScan = 200`），模型仍然只看到最新 8 条（`checkAlreadySaidCap = 8`）。原来窗口内超过 8 条时，较早的同一段话会被漏拦。
- `get_recent_routes` 在这个账号没有路线 provider 时，在结果里加 `durationsVerified: false` 和一句说明：这些距离与时长是保存时记录的值，不能说明现在要走多久。

**更正第二条扫描结论**：报告说撤回 `ai_context_consent` 后非日历检查仍把上下文发给模型，属于「撤权后继续读取」。核对后这条**不成立**：这个开关在 App 里的原文是「允许 DeepSeek 使用我确认的资料，以及已授权的日历和邮件摘要」（`account.ai.consent` / `account.ai.disclosure`），范围是资料 + 日历 + 邮件；检查里的日历读取（`googleReady` / `checkGoogleReadDelivery`）与资料工具（`tools.go` 的 `forModel` 闸门）都已经按它把关。把会话原文与设备观测也纳入这个开关是**扩大同意范围**的产品决定，不是修 bug，所以没有改。目标文档第 34 行「不要把无关会话塞进提示词」由 M24 的按会话隔离承担。

证据：

1. 新测试 `companion_check_grant_test.go`（4 个测试）全绿：授权在唤醒进行中被撤回 → provider 零请求、唤醒以 `ErrStale` 结束；认领之后撤回 → 路线类工具根本不出现在给模型的工具表里；窗口内 12 条投递、最老的一条与本次决定逐字相同 → 仍然被拦成 `quiet`；没有 provider 的账号读到的已存路线带 `durationsVerified: false` 与说明，而有 provider 的账号没有这个标注。
2. 反向对照四次，源文件每次逐字节还原（`diff -q` 一致）：`runCheck` 不再重读 → 「a withdrawn grant was still offered」；工具前不重新核对 → 「the provider was read after the grant was withdrawn: 1」；`checkRepeatScan` 改回 8 → 「the same words were sent again: chat」；去掉标注 → 「an unverifiable account was not told so」。
3. 全模块 `go test -p 1 ./...` exit 0（`harness` 19.9 秒，7 个包全绿）；`gofmt -l` 空；`go vet ./...` exit 0。无迁移、无 iOS 改动。

未做与限制：

- 只覆盖**授权**（routes / web，以及任务被删 / 停用 / 退役）；`manage_check` 仍按它自己的 revision 规则工作。
- 如果撤回发生在 facts 已经发给模型之后、工具调用之前，模型已经看过那一次上下文——这一段窗口只挡工具与 provider 请求，不挡已经发出的那次模型请求。
- 4.3（结果不明后提示词要求「换说法再说」而 `checkRepeat` 只做逐字比较，必然双发）、4.5（Daily Brief 与检查推送之间无去重）、5.2（观测 region / suggestions 无服务端核实）仍未处理。

### M42 换个说法不等于一条新提醒（扫描 4.3）

问题来源：M41 之后剩下的高严重度残留之一。扫描的原话是：结果不明（`unknown`）之后提示词要求「换说法再说」，而 `checkRepeat` 只做逐字比较，所以必然双发。核对后确认，而且比报告说的更宽：**改写措辞的重复在所有到达状态下都会照发**——不只 `unknown`，一条已经被设备收到的告警换个说法也会再发一次。

**处理方式由问卷自动选中，未经用户确认**（可改）：对「结果不明」的那条告警允许重发一次并记账，其余近似重复一律拦下。备选是「一律拦下（宁可漏掉）」与「只改提示词、不加服务端去重」。

改动：

- `checkRepeat` 从逐字比较改为「同一条建议」比较（`checkSameAdvice`）：数字序列必须完全相同（`checkFigures`——一条被重算的出发时间永远不算重复），字符二元组的 Dice 系数 ≥ 0.92（`checkRepeatSimilar`）才算改写措辞的副本。阈值故意取高：服务端只能认出「几乎没动」的副本，不能把真正说了新东西的建议拦掉。
- 到达状态不明（`unknown` 且没被读过）的告警允许用别的说法重发**一次**；这一次重发写进审计（`resend` 条目），之后任何近似副本都被拦下（`checkResentSince`，用更松的 0.6 判断「已经重发过」）。逐字相同的重放在 `unknown` 上仍然一律拦下——服务端从不重放结果不明的发送，这条没有变。
- 模型视图 `alreadySaid` 每条新增 `resendAllowed`（这条告警的那一次重发是否还没用过）；提示词不再命令「换说法再说」，改为陈述事实，把「现在还值不值得说」留给 Agent。
- `checkRepeat` 的返回值从 `(why, repeated, err)` 改为 `checkRepeatVerdict{held, resent}`，两个调用点同步更新；`resend` 只在 `finishCheck` 的事务里记一次，避免同一次唤醒留下两条。

证据：

1. 新测试 `companion_check_near_repeat_test.go`（4 个测试）全绿：已被设备接受的告警换成「出发吧」再发一次 → 拦成 `quiet`、不排队、审计里写明原因；结果不明的告警 → 允许一次重发并记账，第三次被拦；出发时间从 16:55 改成 17:10 → 照发；单元层面区分副本与新闻（改一个词、丢一个句号算副本；改数字、加新事实、换目的地、只改一分钟都不算）。
2. 反向对照四次，源文件每次逐字节还原（`diff -q` 一致）：关掉近似比较 → 「a reworded copy of an alert that reached the traveler was sent: notify」；关掉结果不明的重发许可 → 「the one re-send of an alert nobody knows arrived was held back: quiet」；关掉「已经重发过」的记账 → 「a second re-send was let out: notify」；关掉数字比较 → 「a deadline that moved by one minute was taken for a copy」。
3. 定向复跑 8 个测试（含既有 `TestWakeUpNeverSendsTheSameWordsTwice` / `TestWakeUpSeesWhatItAlreadySaid` / `TestWakeUpIsToldWhenArrivalIsUnknown` / `TestPushWorkerThatDiesMidSendNeverSendsTwice`）全绿；全模块 `go test -p 1 ./...` exit 0（`harness` 23.3 秒，7 个包全绿）；`gofmt -l` 空；`go vet ./internal/harness/` exit 0。无迁移、无 iOS 改动。

未做与限制：

- 这是字符层面的近似比较，不是语义去重：模型真正改写过的说法（换动词、换句式）仍然会通过。语义层面的判断留给 Agent（它能看到 `alreadySaid` 全文与 `resendAllowed`），服务端只兜住机械副本。
- 阈值 0.92 / 0.6 是经验值，只用构造的字符串验证过，没有用真实模型的输出分布校准。
- `resendAllowed` 是逐条告警的（「这条告警的那一次重发还没用过」）；服务端仍可能因为更早的条目把这次重发拦下，提示词只承诺「服务端会拦下更多副本」。
- 提示词的改动没有真实模型回放验证（仍未接入）。
- 4.5（Daily Brief 与检查推送之间无去重）、5.2（观测 region / suggestions 无服务端核实）仍未处理。

### M43 只有真正送到过的简报才算「已经说过」（扫描 4.5）

问题来源：扫描 4.5「Daily Brief 与检查推送之间无去重」。核对后发现真正的问题不是「没去重」，而是**去重的依据是错的**：`recentBriefSummaries` 把最近两份简报报告原样当作「已经告诉过旅行者」，而报告只是**写出来**，不等于**送到过**。设备没绑定、推送失败、账号关掉通知时简报照样生成；这时检查会因为「简报已经说过了」而保持沉默，旅行者两头都没听到——这正是目标文档第 53 行的「明确承诺漏掉」。

改动：

- `recentBriefs`（原 `recentBriefSummaries` 的数据源）现在读 `harness.daily_brief_outbox`，给每份简报一个 `reached` 和一句 `delivery`：accepted 或还在路上（pending / sending）算送到过；unknown、failed、skipped、从未作为告警发出都不算。
- `checkRepeat` 增加对简报的拦截：只有**送到过**的简报里的建议文字，按 M42 的「同一条建议」规则（数字必须相同、字符二元组 ≥ 0.92）拦下重复；没送到的简报一律不拦。旅行者在这段对话里说过话之后同样不拦，与既有的 `said` 规则一致。
- 提示词改写 `recentBriefs` 那一句：只有 `reached` 为真的简报才算已经说过，没送到的简报的建议仍然值得说。

与 M42 的差别（有意为之）：检查自己的告警在 `unknown` 时算「已到达」（同一条通道从不重放）；简报在 `unknown` 时**不**算送到过——简报路径同样从不重放结果不明的发送，而检查是另一条通道，在这里说一次正是把承诺补上。

证据：

1. 新测试 `companion_check_brief_repeat_test.go`（5 个子用例）全绿：accepted / pending → 拦成 `quiet` 并写明「the daily brief already told the traveler this 20 minutes ago and …」；unknown / failed / 从未发送 → 照发，且模型看到的 `reached=false` 与原因如实。既有 `TestCompanionCheckSeesWhatTheBriefAlreadySaid` 仍绿。
2. 反向对照两次，源文件每次逐字节还原（`diff -q` 一致）：把每份简报都当作送到过 → 三个子用例失败（`the brief is described as reached=true`）；去掉简报去重 → 两个子用例失败（`a check repeated what the brief already delivered: notify`）。
3. 全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./internal/harness/` exit 0。无迁移、无 iOS 改动。

未做与限制：

- 仍然是字符层面的近似比较：简报的建议是英文模板句，检查消息是旅行者的语言，机械去重只在模型照抄简报原句时生效；跨通道的语义去重仍靠 Agent 读 `recentBriefs` 判断。
- 「送到过」的口径与检查一致：APNs 接受不等于真机横幅，简报同样没有回执。
- 5.2（观测 region / suggestions 无服务端核实）核对后**没有改代码**：服务端已经按授权（`Regions` / `Nearby`）、形状（城市 ≤100 字、国家两位大写、时区必须是有效 IANA 且不能是 `Local`、建议 ≤8 条且每条 ≤80 字）与严格解码（坐标字段直接 400）把关；「这些名字是否真实存在」服务端没有目录可核，提示词已声明它们只是设备目录里的可选名称、不是到访或营业的证明，工具也不允许拿观测或建议当公开地名（`checkLabels` 只含目标与旅行者自己的话）。要把它变成权威核验需要产品决定（引入服务端目录），本轮没有做。

### M44 迟到的固定提醒照发，不静默丢弃（扫描 1.4）

问题来源：剩下的 1.x 残留之一。`runCheck` 的第一件事是迟到窗口检查：超过 `dailybrief.LateWindow`（2 小时）就 `expired`，会话里不留任何消息。对自由裁量检查这是对的（「不补发已经无意义的提醒」），但它对**固定提醒**同样生效——旅行者自己设的提醒因为 worker 停机、时区错位或任何原因迟到超过 2 小时，就被服务端静默丢掉，任务上只留一个 `expired`。这是目标文档第 53 行的「明确承诺漏掉」。

**处理方式由问卷自动选中，未经用户确认**（可改）：补发最近一次——迟到的固定提醒照发，不设时间上限。备选是「迟到即送达、不去重」与「保持现状」。因为 `first()` 拒绝 `Reminder && Mode != "once"`，固定提醒只能是一次性任务，所以「最近一次」就是它唯一的那一次，不存在一次补多条的情况。

改动：

- `runCheck` 把固定提醒的分支提到迟到窗口检查之前：固定提醒一律 `notify` 送达；只有当它确实迟到超过窗口时，才在审计里记一句「this fixed reminder was due N minutes ago, past the late window; the traveler asked for it, so it is delivered late instead of being dropped」（为此给这条唤醒建一个 `checkRunContext`，否则 `finishCheck` 不会写 trace）。
- 自由裁量检查的过期行为没有变。

证据：

1. 新测试 `companion_check_late_reminder_test.go`（3 个测试）全绿：迟到 3 小时的固定提醒 → 会话里一条消息、任务收尾（`once` 停用）、trace 里写明迟到；窗口内（90 分钟）的固定提醒 → 照发且 `trace_enc` 为空（没有谎报迟到）；迟到的自由裁量检查仍然 `expired`、会话零消息。既有 `TestCompanionCheckOfflineCatchUpAndMidnightRecheck` 与 `TestCompanionCheckRevisionAndDelivery` 仍绿。
2. 反向对照一次，源文件逐字节还原（`diff -q` 一致）：把过期检查放回固定提醒之前 → 「the late reminder was dropped: []」。
3. 全模块 `go test -p 1 ./...` exit 0（7 个包全绿）；`gofmt -l` 空；`go vet ./internal/harness/` exit 0。无迁移、无 iOS 改动。

未做与限制：

- 固定提醒仍然不排 APNs（扫描 1.1，未改）：迟到的补发是一条会话消息，旅行者要打开 App 才看得到；设备上的本地通知早在原定时间就响过了。
- 消息仍是旅行者自己写的提醒原文，服务端不改写、不加「迟到了」的字样——审计里有，旅行者看到的还是那条提醒。
- 静音到期仍按检查时区（1.2，未改）。

### M45 固定提醒的本地通知每次刷新都对齐（扫描 1.1）

问题来源：扫描 1.1「固定提醒不排 APNs」。核对后确认缺口比这一句更具体：固定提醒的送达完全靠**创建设备**在 `save()` 时排的那一条本地通知，`refresh()` 从不对齐；而 `signOut()` 会清掉所有待发的 `companion-check-` 通知。于是退出账号再登录、重装、换到第二台设备、在另一台设备上把提醒关掉之后，旅行者自己设的提醒会**静默不响**——服务端既不发 APNs，也不认为这条提醒没送到。目标文档第 46 行要求「刚做出决定就改期、取消、退出账号或切换设备」也要成立。

**处理方式由问卷自动选中，未经用户确认**（可改）：本机通知为主、每次刷新对齐，服务端仍不排 APNs——服务端补一条 APNs 会和创建设备的本地通知双响，而「重复发送同一提醒」是目标文档第 53 行列出的硬失败。备选是「再加服务端兜底：本机没排时补 APNs」（需要新表、新端点和 App 上报已排的提醒）与「改成服务端统一推 APNs、App 不再排本地通知」（离线或设备未注册时提醒不响，赶船场景不能接受）。

改动（全部在 iOS，无服务端改动、无迁移）：

- 新增纯函数 `CompanionChecks.reminderSync(items:pending:now:)`（仿 `mayObserveJourney` 的写法，便于脱离通知中心测试）：只有 `enabled && reminder && notify` 且 `next` 仍在未来的提醒才需要本机有一条待发通知；`next` 已经过去的一律**不补排**（补排会响第二次），但它已经排好、还没响的那条**不取消**（设备时钟落后于服务端时不能因此静默）；已经排好且排程时刻与 `next` 相差不到 1 秒的不动，时间对不上、或本机不知道它排在哪一刻的重新排；服务端已经不需要的（停用、关掉通知、在另一台设备上删除）取消。
- 「本机排在哪一刻」由设备自己记（`scheduledDue`，标识符 → 时刻）：系统不暴露间隔触发器将在何时触发（`nextTriggerDate()` 只在日历触发器上），所以待发列表只回答「这条还在不在」，排程时刻来自本机的记录。记录丢失（重装、换设备）时那条请求会被替换成服务端给的时间，代价是一次多余的替换，不会多响。
- `refresh()` 每次成功拿到 feed 之后调用 `syncReminders()`；`save()` 原来的排程不变。
- 提醒与「检查消息横幅」原来共用 `companion-check-` 前缀，而对齐逻辑要按前缀清理，会误删刚排好的横幅（横幅只活一秒）。现在横幅改用 `companion-message-`（`NotificationService.checkMessagePrefix`），提醒保持 `companion-check-`（`checkReminderPrefix`——老版本已经排好的提醒因此仍能被对齐，不会双响）；`signOut()` 两个前缀都清。

证据：

1. 新测试 `CompanionReminderSyncTests`（10 个测试）：丢了请求的设备重新排上；已经排好且时间正确的不动；时间被改过的重新排；读不到触发时刻的重新排；时刻已过的不补排（不响第二次）；时刻已过但还没响的那条不取消；服务端停用或关掉通知的取消；服务端已删除的取消；自由裁量检查永不排本地通知；检查消息的横幅永不被当成提醒。
2. 新增测试文件后重新生成工程（`xcodegen`，`project.pbxproj` 随之更新）；`xcodebuild build-for-testing`（scheme `SoloCompass`，iPhone 17 Pro 模拟器）通过；`xcodebuild test-without-building -only-testing:SoloCompassTests/CompanionReminderSyncTests` → `Executed 10 tests, with 0 failures`。
3. 本轮**没有做反向对照**（M42–M44 每次都做）：反向对照要再跑一轮构建与测试，这一轮按「快速收尾」收口，所以这些测试「能失败」这件事没有验证过。

未做与限制：

- 服务端仍然不知道本机是否真的排了通知：App 在提醒时刻之前再没打开过、而本地请求又已经丢失时，这条提醒仍然只会以会话消息的形式到达（M44 的迟到补发也是会话消息）。要补上这一段需要 App 上报 + 服务端兜底 APNs，属于本次没有选中的方案。
- 本地通知没有回执：响过不等于看到，也不等于物理锁屏上出现过。
- 对齐只在 `refresh()` 成功之后发生；feed 拉取失败时不动本机已有的请求（宁可保留可能过时的提醒，也不因为一次网络失败把提醒删掉）。
- 1.2（静音按检查时区到期）与 1.5（租约到期后告警不补发）仍未处理。
- 真机未验证：模拟器上只验证了纯函数与构建，没有验证真实通知中心的排程与触发。

## 覆盖审计（2026-12-21）与剩余缺口

本轮用只读子任务把目标文档第 42–47 行的场景与现有测试逐条对照，得到 8 条发现。已修：#2（M32，Daily Brief 设备换号）、#1（M33，同会话并发唤醒）、#5（M34，APNs 拒绝分支）、#8（M35，工具 provider 失败分支）、#7（M36，`/preview` 离线测试）、#6（M37，推送与灵动岛的崩溃恢复扫描）、#4（M38，`done` 退役它被给出的那条任务）、#3（M39，`unmute` 撤销「今天别提醒」）。8 条发现已全部修完；其中 #3 与 #4 的处理方式都是问卷自动选中的，**未经用户确认**。这之后的两份复核 / 扫描报出的残留问题由 M40 处理（见上），其中仍有一批未处理，列在 M40 的「未做与限制」里。

## PR- 分支 `codex/proactive-agent-goal-20261221`，PR <https://github.com/getyak/roamorrow/pull/816>，等用户确认，不自动合并。

- 服务端提交已推送；M2/M3 的 iOS 改动已补进同一个 PR。

## iOS 构建与测试（2026-12-21）

- 本轮（M22 / M23）：`build-for-testing` 成功、零编译错误；`test-without-building` 为 **2482 通过 / 16 失败 / 10 跳过**，16 个失败用例与 M12 起的基线集合逐条相同，没有一个与旅伴或本地化相关。M23 只加了 `companion.check.gave_up` 两条文案，之后重新 `build-for-testing` **成功**（`TEST BUILD SUCCEEDED`、exit 0、零编译错误）。没有再跑第二遍完整测试套件：M23 的 iOS 改动只有两条文案。

- 本轮（M9）复跑：`build-for-testing` 成功、零编译错误；`test-without-building` 为 **2477 通过 / 17 失败**，基线是 2478 / 16。唯一新增的失败是 `MarkerStatePerformanceTest.testCachedMarkerStateP95DropsAtLeast40Percent`：实测改进 39.8%，阈值 40%；整套这次跑了 331 秒（基线 254 秒），单独重跑该测试类时 2 个用例全部通过（exit=0）。该文件本分支没有改动。

- `xcodebuild build-for-testing`（iPhone 17 Pro 模拟器）**成功，零编译错误**。
- `xcodebuild test-without-building`：**2478 个用例通过，16 个失败**。16 个失败全部落在本分支没有改动过的文件里：
  - `SoloCompassTests` 的 9 个合成/发送用例与 `VoiceAgentOrchestratorUnconfiguredTests` 的 5 个用例依赖本机没有的 model relay / key 环境（报 `Roamorrow model relay unavailable`、模型解析为 `nil`、`env override should turn the flag on`）。
  - `PublicAPIDocCommentTests` 报 2 个缺文档的公开符号：`Services/ProactiveNudgeScheduler.swift:86`、`Services/WebSearchService.swift:80`——两个文件本分支与 main 都未改动。
  - `EmailAccountServiceTests.testFirstPartySignOutKeepsLegacyBearerLocal` 与 `TravelerNoteAcknowledgementTests` 各 1 个。
  - 没有在干净 main 上重跑对照，所以「与本次改动无关」是基于文件范围与报错内容的推断，不是对照实验结论。
- 构建过程中发现并修掉两个**已提交但从未编译过**的错误：`DailyBriefPanel` 对共享投递枚举的 switch 不穷尽；`CompanionHomeView` 把 `companionCheck` 深链（带 `(checkId, messageId)`）当成单值绑定。

### 磁盘阻塞与解除

- 首次构建失败在**包解析阶段**（exit 74）：`/Volumes/AgentColdStore`（128 GiB）100% 满、仅剩 70 MiB，而 `~/Library/Caches/org.swift.swiftpm/artifacts` 软链指向它，Sentry 的 xcframework 下载完搬不进去。
- 处理：把该缓存目录**复制**到 `/Volumes/DataSSD/Caches/swiftpm-download-artifacts-20261127`（逐文件 `cmp` 校验一致），再把软链切过去；**原目录保留未删**。这是问卷超时自动选中的方案，不是用户明确选择。
- 回滚：`ln -sfn /Volumes/AgentColdStore/Caches/swiftpm-download-artifacts-20261127 ~/Library/Caches/org.swift.swiftpm/artifacts`
- `/Volumes/AgentColdStore` 本身仍然 100% 满，这个卷还需要用户处理。

## 本轮核查（结论与证据）

1. **初次使用的一句话建检查：已实现（上一轮结论有误，此处更正）。** `CompanionChecks.preview(_:text:store:)` 通过通用入口 `client.checkRequest(["preview"], method: "POST", ...)` 调用服务端 `POST /v1/harness/companion-checks/preview`——上一轮只 grep 了 `DailyBriefClient.swift`，漏了这个通用入口。`CheckEditor` 里有一句话输入框（`checks.request`）、「让旅伴拟个安排」按钮、预览后提示「已更新下方草稿，核对后保存」，频率 / 时间 / 时区都可改，取消即跳过，保存后可暂停 / 恢复 / 删除；「09:00 出门前」「21:00 回顾今天」「沿途有变化时」是可改的示例；`DailyBriefTests` 断言预览不会创建任务。**唯一的小缺口**：引导页入口「让旅伴在合适的时候提醒我」只打开任务面板，要再点一次「自己定时间，或让旅伴安排」才看到一句话输入框（`CompanionHomeView.swift:191` 的 `.checks` 不带 prompt）——已由 M9 补上。
2. **锁屏默认隐藏敏感细节：已实现，方向正确。** 检查推送的 `aps.alert` 只有 `title` 与 `loc-key: companion.check.message`（en「Your companion sent a message.」/ zh-Hans「旅伴发来了一条消息。」），消息正文不进载荷（`TestCompanionCheckPush` 断言载荷里不含消息文本），点击后按 messageId / conversationId / checkId 直达该任务。**未在真机锁屏上验证。**

## 下一步（按用户影响排序）

1. 真实模型回放：需要 Node ≥24.22.3、`apps/agent-worker` 依赖、模型凭据，以及付费 provider 的显式 opt-in（`deepseek_live_test.go` 目前 `t.Skip`）。凭据与付费调用不能由自动选中的问卷答案代替。
2. `/Volumes/AgentColdStore` 仍 100% 满，需要用户决定怎么清。
3. 对照实验（PostgreSQL 调度 vs DSH Schedule）与盲评材料；DSH 文档在未安装的 `apps/agent-worker/node_modules/@deepseek-ai/dsh/` 里。
4. 真机验收：区分 API 成功 / APNs 接受 / 真机横幅 / 物理锁屏 / 灵动岛 / 点击回流；开发签名与正式签名分开报告。
5. 灵动岛远程启动（push-to-start），以及定位唤醒、请求量与耗电测量。
6. eval 补一条「跨目标反馈不串味」的案例：等真实模型回放接入后再加，避免再次改动 `cases.json` 的手写格式。
7. 权限中途撤回的真机验收：在测试机上撤销定位授权后抓包，确认两条上报路径都是零请求（M12 已把闸门补上并加了单测，真机未验证）。
8. 漂移已由 M15 覆盖（阶段翻转去抖 + 参考时间冻结）；仍缺的是客户端在阶段真的变化时的实际上报频率与耗电测量，需要真机。
9. M13 的真实 provider 验证：需要 Google Routes key（`GoogleRoutesAPIKey` / `GoogleRoutesAccount`），本轮只用桩验证了闸门、标签来源与 trace。
10. 「地点是否营业」已由 M22 补上（`check_place_status`，需旅行者单独授权公开网页搜索）。仍缺：真实 Tavily key 的验证，以及「附近有什么还开着」这类没有旅行者标签可依据的问题。
11. M24 留下的 follow-up 提醒（账号级、无会话列）要不要加会话归属并同样脱敏——需要先决定 follow-up 属于哪次对话。
12. M18 记下的理由要不要给旅行者看（「旅伴为什么没提醒我」）：这是产品取舍，本轮没有做；先接入真实模型回放，看理由是否值得读，再决定是否暴露给 App。
13. 覆盖审计的 8 条已全部修完；M40 / M41 之后仍有一批硬失败残留待修（结果不明后换措辞双发、Daily Brief 与检查推送无去重、观测 region / suggestions 无服务端核实）。真实模型回放（第 1 条）与真机投递（第 4 条）仍是验收缺口。

## 复跑与回滚

复跑服务端全部测试（需要测试库容器在跑）：

    TC=~/go/pkg/mod/golang.org/toolchain@v0.0.1-go1.27.5.darwin-arm64
    cd apps/api && GOTOOLCHAIN=local \
      DAILY_BRIEF_TEST_DATABASE_URL='postgres://postgres:postgres@127.0.0.1:5433/daily_brief_eval_proactive?sslmode=disable' \
      TRAVEL_TEST_DATABASE_URL='postgres://postgres:postgres@127.0.0.1:5433/travel_eval_proactive?sslmode=disable' \
      $TC/bin/go test -p 1 ./... -count=1 -timeout 1800s

只跑本轮新增的主动检查回放（10–30 秒，回归用）：

    cd apps/api && GOTOOLCHAIN=local \
      DAILY_BRIEF_TEST_DATABASE_URL='postgres://postgres:postgres@127.0.0.1:5433/daily_brief_eval_proactive?sslmode=disable' \
      TRAVEL_TEST_DATABASE_URL='postgres://postgres:postgres@127.0.0.1:5433/travel_eval_proactive?sslmode=disable' \
      $TC/bin/go test ./internal/harness/ -count=1 -timeout 900s -run 'TestCompanionCheckJourneyWaitsRestartsAndChanges|TestCompanionCheckOfflineCatchUpAndMidnightRecheck|TestCompanionCheckTellsTheModelBothClocks|TestCheckTravelTimeReadsOnlyTheTravelersOwnLabels|TestCompanionCheckVerifiesTravelTimeOnlyWhenRoutesAreAuthorized|TestCompanionCheckRecomputesDepartureAndWithdrawsOutdatedAdvice|TestCompanionCheckDriftCostsOneWakeUpNotOnePerFlip|TestCompanionCheckModelTimeoutLeavesNoTraceAndBacksOff|TestCheckEditOnAnOlderRevisionIsRefused|TestCompanionCheckRereadsAfterAStaleEdit|TestCheckChangedUnderTheWakeUpIsNotRetried|TestCheckManageCheckInvalidArgumentsAreCorrectable|TestChatManageCheckRetiresFromTheTravelersOwnWords|TestCompanionCheckRecordsWhyItStayedQuiet|TestCompanionCheckKeepsTheReasonBoundedAndNeverInventsOne|TestCheckPanicCostsOnlyThatWakeUp|TestCompanionCheckEditKeepsWhatTheTravelerJustSaid|TestCompanionCheckEditKeepsTheTravelersNotToday|TestCompanionCheckEditKeepsARetiredTaskRetired|TestCompanionCheckAlertReasons|TestCheckPlaceStatusReadsOnlyTheTravelersOwnLabels|TestCheckPlaceStatusAcceptsTheTravelersOwnLanguageAndRefusesDigits|TestCompanionCheckOffersPlaceStatusOnlyWhenWebIsAuthorized|TestCompanionCheckGivesUpOnItsOwnUndecidableRunsAndSaysSo|TestCompanionCheckNeverGivesUpBecauseTheModelWasDown|TestCheckGaveUpMessageSpeaksTheTravelersLanguage|TestListSchedulesKeepsAnotherConversationsWordsOut|TestScheduledWakeUpReadsOnlyItsOwnConversationsTasks|TestWakeUpThatRetiresATaskSaysSoInTheConversation|TestWakeUpThatRewritesItsOwnTaskSaysSoInTheConversation|TestChatRetirementDoesNotWriteASecondMessage|TestCheckChangeNoteSpeaksTheTravelersLanguage|TestWakeUpNeverReadsFollowUpTitles|TestServerDecidedSilencesKeepTheirJudgment|TestWakeUpNeverSendsTheSameWordsTwice|TestWakeUpSeesWhatItAlreadySaid|TestDeviceBelongsToOneAccountAtATime|TestDisablingTheDeviceDropsEveryAccount|TestActivityBelongsToOneAccountAtATime|TestWakeUpSeesTheLateReturnFromYesterday|TestCheckWithoutCalendarNeverReadsGoogle|TestCalendarCheckDeliversNothingWithoutConsent|TestCalendarCoverageSaysWhenAListWasCapped|TestWakeUpIsToldWhenArrivalIsUnknown|TestBriefDeviceBelongsToOneAccountAtATime|TestConcurrentWakeUpsNeverSayTheSameWordsTwice|TestCheckPushTellsTheWaysAPNsRefusesApart|TestActivityPushBacksOffWhenAPNsIsUnavailable|TestActivityPushForgetsADeadTokenButRetriesAnExpiredProviderToken|TestTravelTimeToolNeverInventsADurationWhenTheProviderFails|TestPlaceStatusToolSaysSoWhenTheProviderFails|TestWakeUpIsToldWhenAToolCouldNotVerify|TestPreviewProposesADraftAndCreatesNothing|TestPreviewRefusesWhatCouldNeverRun|TestPreviewCannotChangeATaskAndSurvivesNoModel|TestPushWorkerThatDiesMidSendNeverSendsTwice|TestIslandWorkerThatDiesMidPushIsRetriedAfterItsLease|TestFeedbackDoneRetiresTheTaskItWasGivenOn|TestFeedbackDoneWithdrawsAnAlertThatWasStillQueued|TestFeedbackDoneLeavesEverythingElseAlone|TestFeedbackDoneCanBeUndoneAndIsAnnouncedOnce|TestCompanionCheckFeedbackVocabulary|TestUnmuteTakesBackNotTodayForTheConversation|TestUnmuteIsIdempotentAndStaysInsideItsConversation|TestUnmuteDoesNotReplayAnAlertThatWasAlreadyWithdrawn|TestUnmuteDoesNotRescueAnAlertThatIsStillQueued|TestTurningATaskIntoAFixedReminderDropsTheMute|TestUnmuteClearsAMuteAFixedReminderStillCarries|TestTheIslandOfAFixedReminderIgnoresAMute|TestAMuteOnAFixedReminderNeverWithholdsItsAlert|TestPostgresCompanionAccountDeletionRemovesTheCompanionRows|TestAGrantWithdrawnDuringTheWakeUpStopsTheRead|TestTheWakeUpFollowsTheTaskAsItIsNow|TestTheRepeatScanCoversTheWholeWindow|TestSavedRouteDurationsSayTheyAreUnverified' -v

复跑 eval 校验：

    python3 scripts/evals/agent-harness/gate.py --validate
    PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/evals/agent-harness -p 'test_*.py'

新增迁移需要手动补到已存在的测试库（`companionSchemaReady` 会在表已存在时跳过迁移）：

    export DOCKER_HOST=unix:///Users/cubxxw/.colima/default/docker.sock
    docker exec -i roamorrow-proactive-testdb psql -U postgres -d daily_brief_eval_proactive < apps/api/migrations/harness/0029_companion_check_delivery_reason.sql

回滚：

- 代码：`git revert` 对应提交，或把分支整体丢弃；本轮没有改任何既有表结构，只新增列。
- M12–M23 没有新增迁移：`checkState.Failures` 封存在既有密文里，旧数据解出为 0；`check_travel_time`、去抖/退避、revision 校验、理由记录、panic 隔离与编辑时的状态保留都是纯代码路径，回滚对应提交即可。回滚 M20 会让编辑任务重新清空 `Granted` / `MutedUntil` / `Resolved`——已存的旧行不受影响，但编辑一次就再次失忆。回滚 M21 会让「今天别提醒我」撤回的排队提醒重新记成 `superseded`。回滚 M23 会让反复失败的检查重新永不停止（`Undecidable` 是新增的封存字段，旧数据解出为 0）。回滚 M27 会让服务端自己决定的沉默（expired / waiting）重新不留理由（`read_check_results` 读回空串）；已存数据不受影响。回滚 M28 会让模型连续两次唤醒发出同一段文字时重新照发（服务端不再拦，模型也看不到 `alreadySaid`）；已存数据不受影响。回滚 M32 会让 Daily Brief 设备在换号且令牌轮换时重新保留旧账号的注册行（新账号注册被 409 拒绝）；已存数据不受影响。回滚 M31 会让唤醒重新把结果不明的发送当成「已到达」交给模型（`alreadySaid` 里不再有 `delivery`）；已存数据不受影响。回滚 M30 会让唤醒重新只看未来两天的日历（昨天的晚归不可见），facts 里不再有 `recentBusyWindows` 与 `calendarCoverage`；已存数据不受影响。回滚 M33 会让同一会话的两个并发唤醒重新把同一句话说两遍（提交前不再重查）；已存数据不受影响。回滚 M34 会让灵动岛推送在 APNs 暂时不可用时重新变成无退避的热循环；已存数据不受影响。回滚 M35 只是去掉测试：生产行为不变，但「失败不会变成数字」这条防线会重新失去证据。回滚 M36 同样只是去掉测试：生产行为不变，但「预览不创建任务、不能改任务、跑不起来的计划不返回」会重新失去证据。回滚 M37 同样只是去掉测试：生产行为不变，但「推送崩溃后不重发并如实记为不明」「灵动岛崩溃后租约到期可接手」会重新失去证据。回滚 M38 会让 `done` 重新没有任何服务端效果（那条任务继续跑、已排队的旧提醒照发）；已存数据不受影响，已经退役的任务会停在退役状态，直到旅行者重新打开。回滚 M39 会让「今天别提醒」重新没有解除路径（编辑任务仍然清不掉静音，App 也不再显示它与到期时间）；已存数据不受影响，已经静音的任务会停在静音状态直到自己过期。回滚 M41 会让唤醒继续按认领时的授权读取（撤回后仍会调用 provider）、重复拦截重新只看窗口内最新 8 条、没有 provider 时已存路线的时长重新不带标注；已存数据不受影响。回滚 M40 会让固定提醒重新继承静音（App 又会显示一个按了没反应的按钮）、账号删除重新留下灵动岛绑定、iOS 退出登录重新发不出灵动岛注销；已存数据不受影响，固定提醒上遗留的静音会停在那里直到撤销或过期。回滚 M29 会让换账号后的设备重新保留旧账号的注册行（提醒与灵动岛更新重新可能落到别人的设备上）；已存数据不受影响，只是需要那两个账号之一重新注册才会恢复互斥。回滚 M26 会让唤醒重新拿到账号级 follow-up 提醒的标题与 id（聊天回合本来就不受影响）。回滚 M25 会让模型自己退役 / 改写任务时重新不留任何会话说明（旅行者只能从面板里发现任务没了）；已存数据不受影响。回滚 M24 会让 `list_schedules` 重新把该账号所有会话的任务原文（含 `goal`、`resolution`、`id`）整份交给模型；已存数据不受影响，只是模型又能读到无关会话。回滚 M22 会让检查重新无法核实地点是否营业；`web` 字段是新增的 JSON 字段，旧服务端与旧 iOS 都会忽略它，已存的行不受影响。回滚 M17 会让 `manage_check` 重新接受不带 revision 的调用——旧版 iOS 与旧模型提示词都不受影响，但会失去「不覆盖旅行者编辑」的保护。
- 迁移 0029 只加列，可安全回滚：`ALTER TABLE harness.companion_check_results DROP COLUMN push_reason, DROP COLUMN push_status;`。回滚后旧代码仍可运行（列有默认值）。
- 测试环境：`docker rm -f roamorrow-proactive-testdb`；本轮没有触碰既有的 `roamorrow-candidate-*` 栈和任何官方服务。
- iOS：改动集中在 `PushTokenService`、`CompanionChecks`、`DailyBriefClient`、`CompanionChecksPanel` 与两份 `Localizable.strings`，回滚这些文件即可；没有改签名、entitlement 或 Info.plist。

## 明早可以在手机上试的旅程（草稿，待 iOS 构建验证后定稿）

前提：需要装上本分支的构建；只用自己的账号和一台测试机，不发布。

1. 早上出门前，对旅伴说：「今天上午我在咖啡馆专心写东西，除非有紧急情况别提醒我。」然后打开旅伴安排，确认能看到下一次检查时间。
2. 在咖啡馆待满两小时，不要打开应用。期望：没有横幅、没有灵动岛动作。
3. 中午补一句：「晚上还要赶船，行李寄存在酒店前台。」期望：旅伴给出最迟出发时间或下一次复查时间，而不是泛泛的提醒。
4. 故意把手机放包里半小时再打开。期望：提醒还在，任务没有被重复触发。
5. 说一句：「行李我已经拿了。」期望：取行李的提醒消失，赶船的目标还在。
6. 对任意一条提醒选「今天别提醒我」。期望：当天不再有横幅，但聊天里仍有笔记；固定提醒不受影响。
7. 第二天故意不打开应用。期望：48 小时后旅伴安排里显示「注册已过期」，并给出「重新注册提醒」的按钮；点一下即恢复。

需要记录的现象：提醒是否准时、是否重复、措辞是否值得你停下来、锁屏是否隐藏了敏感内容。

## 已知限制

- 真实模型回放（ROAMORROW_LIVE_CHECK_URL）尚未接入；M1–M6 的证据来自可复现的脚本化 worker。
- iOS 侧 M2/M3 改动已通过模拟器构建与测试（16 个失败均不在本分支改动范围内）；**真机**验证仍未做。
- M6 的 iOS 半边已实现并通过模拟器构建；**没有在真机上验证过远程更新/结束是否真的到达灵动岛**——模拟器不产生 ActivityKit push token，这条链路只在服务端与编译层面验证过。
- M6 未接入远程**启动**（push-to-start）：目前只有对已存在 activity 的更新与结束。App 长时间未启动时岛不会凭空出现，这一点与目标文档 P1 的"按需接入"一致，但需要在真机上确认可接受。
- APNs 接受 ≠ 真机横幅 ≠ 物理锁屏 ≠ 灵动岛；本轮只验证到「服务端原因分类」，端到端投递仍需真机验收。
- M2 遗留：`CompanionCheckMessage` 增加 `checkId` 时没有给默认值，`DailyBriefTests` 的两处构造会编译失败，已在 M3 一并修复。另有 `DailyBriefPanel` / `CompanionHomeView` 两个已提交但从未编译过的错误，在本次构建中修掉。
- `cases.json` 曾被上一轮压成单行并打乱键顺序，已恢复为原格式（01–36 与原文件逐字节一致）。
- M25：说明总是写，哪怕同一次唤醒已经发了消息（两条：一条建议 + 一条说明）；聊天回合不写说明。说明行可以被反馈，没有单独语义。
- M26：聊天回合仍能看到账号级 follow-up 标题；彻底隔离需要给 `companion_reminders` 加会话归属（产品决定，待用户拍板）。
- M24：follow-up 提醒与 daily brief 条目仍按账号返回（follow-up 没有会话列），只有 `companion_checks` 里的任务按会话脱敏。
- M28：只做逐字去重（忽略大小写与空白），改写措辞的重复仍会通过；6 小时窗口是固定值；「已入队未回执」算已到达。
- M32：关闭路径仍只删自己账号的行；退出后不再登录任何账号时，失败的注销在 48 小时租约内仍无补救；真机上「换号 + 令牌轮换」的时序未验证。
- M31：结果不明的发送仍然不重放、不补发；是否换个说法再说一次取决于模型（没有真实模型回放）。
- M30：只覆盖日历条目上的「晚归」，不在日历上的晚归看不见；每个开了日历的唤醒多一次读取，配额与耗电未实测。
- M33：只拦逐字相同的话；两个并发唤醒措辞不同仍会各发一条；只覆盖同一次会话。
- M34：退避是固定一分钟而非指数退避；验证用的是本地假端点，不是 Apple 的真实响应。
- M35：只证明服务端不会把 provider 失败变成数字；模型自己会不会编，取决于提示词与真实模型，本轮未验证。
- M36：预览仍把该会话已有任务的原文与账号级 follow-up 标题交给模型（M24 / M26 的已知遗留）。
- M37：崩溃是模拟的（panic + recover），不是进程真的被杀；两条扫描的等待都是固定一分钟。
- M38：退役只作用于「产生这条消息的那条检查」，不做跨任务连带；`Resolution` 记固定串 `done`；锁屏快捷操作里没有 `done`，这条路径目前只能从 App 面板触发；方案由问卷自动选中，未经用户确认。
- M41：授权撤回只挡工具与 provider 请求；撤回发生在上下文已经发给模型之后时，那一次模型请求挡不住。`ai_context_consent` 的范围仍只覆盖资料 + 日历 + 邮件（扩大它需要产品决定）。
- M40：iOS 注销顺序改动无自动化测试（需真实灵动岛与注入点）；注销请求失败时服务端绑定靠 reconcile 兜底，未专门验证；固定提醒仍不排 APNs；静音到期仍按检查时区；其余扫描发现见 M40「未做与限制」。
- M39：撤销按会话生效，不能只恢复其中一条任务；撤销不补发已撤回的提醒，也不救回撤销时仍在排队的那一条；入口只在任务面板；iOS 只测了 `mutedUntil` 的解码，没有测 `unmute` 请求本身；方案由问卷自动选中，未经用户确认。
- M29：只堵住「换账号后重新注册」；退出后一直不登录任何账号时，失败的注销在 48 小时租约内仍无补救（需要 iOS 侧保证注销成功，本轮未做）。
- M12–M28 的证据来自脚本化 worker 与桩 provider：它们证明系统承诺（闸门、标签来源、trace、去抖、退避、版本校验、理由留痕、panic 隔离、编辑不失忆、撤回原因如实、只查旅行者自己提过的地点、失败要收场但不因故障放弃），不证明模型的判断质量。
