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

## 下一步（按用户影响排序）

1. iOS：推送点击带上 messageId 直达会话/续聊，任务已删除与换账号时给出明确说明。
2. 反馈四分类（晚了 / 以后少一点 / 今天别提醒 / 我已完成）与「今天别提醒」的真实生效路径。
3. 投递失败分类与用户可理解的恢复路径（区分模型沉默、缺证据、无设备、未获权限、发送失败、状态未知）。
4. eval：新增主动检查案例（专注安静 / 赶船重算 / 已取行李），并让 gate 单列「条件未满足的跳过」。
5. 灵动岛远程生命周期与跨通道去重。

## 已知限制

- 真实模型回放（ROAMORROW_LIVE_CHECK_URL）本轮尚未接入；M1 的证据来自可复现的脚本化 worker。
- iOS 侧改动尚未开始，真机与模拟器验证待做。
