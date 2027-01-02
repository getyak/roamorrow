# Roamorrow — Independent UX Evaluation · Round 5

**整体评分：77 / 100（加权 76.8），较第 4 轮 79 分下降 2 分。当前分支不能通过本轮验收。** Web 的失败刷新保留结果已真正修复；Bot 正常重启持久化与反馈文案有改善。但当前 iOS 源码构建失败，无法交付或实测承诺的迁移和时间卡修复；Bot 的隐私选择在写盘失败后的重试中仍会假报持久化成功。分数下降主要来自交付与恢复可靠性，不表示已经看到新版 iOS 视觉退步。

评估：2027-01-02，约 14:06–14:20 CST。仓库 `/Users/cubxxw/data/solo-compass`，分支 `codex/ux-loop-20270102`，受测 HEAD **`eb3e1db68457ba910549a025bafa2828c3e73187`**。先读第 4 轮报告并沿用 I01–I10。源码位置均相对此仓库；截图引用如 `01_*.png`、`web/*.png` 均相对本目录的 `screenshots/`，显式以 `screenshots/` 开头的路径则相对本报告目录；关键源码已冻结到 `source-baseline/`，哈希在 `logs/source-provenance.json`。

**证据边界：**本轮 Web 是当前工作区提供的运行页面；Bot 是当前源码测试及本地失败注入，未连接 Telegram。所有 iOS 截图都是**原先已安装的基线包**，不是本轮 HEAD 的新包。构建失败后没有安装残留构建产物、修改源码或伪造升级成功。已安装版本为 1.1.0 (2)，主程序及 debug dylib 的哈希见 `logs/installed-build.json`；它们也不等于第 4 轮报告记录的安装包哈希，因此不把该包精确标成某个历史 commit。原生分数参考本轮实看基线，新增修复不加验收分；这不是当前 HEAD 全产品运行通过的认证。

## 评分

| 维度                             | 分数 | 权重 | 证据与判断                                                                                                                                                                                                                                                                                                             |
| -------------------------------- | ---: | ---: | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 首次理解与引导（iOS + web）      |   81 |  15% | 手机/桌面落地页主行动明确，中文解释附近体验、来源、步行导航：`screenshots/web/zh-hero.png`、`web/home-hero-desktop.png`。基线账号页可选游客并到地图：`07_baseline_onboarding.png`、`08_baseline_guest_map.png`。中文进入英文工具扣分 I04；真正全新安装未完成。                                                         |
| 地图核心旅程：发现 → 理解 → 行动 |   80 |  25% | 基线地图 → Aoyama 详情、筛选空态 → 清除、收藏跨启动可操作：`01_before_upgrade.png`、`02_baseline_filter_empty.png`、`03_baseline_saved_relaunch.png`。Web 详情保留固定导航入口：`web/experience-detail.png`。旧地址问题未获新版升级验收 I03，真实到访记录闭环未成功 E01。                                              |
| 视觉工艺与层级                   |   83 |  15% | 落地页标题、照片、主按钮分工清楚；详情有来源/出行提醒分组，手机导航 CTA 可见：`web/home-hero-desktop.png`、`web/zh-hero.png`、`web/experience-detail.png`。基线明暗地图/行程可读：`08_baseline_guest_map.png`、`09_baseline_itinerary.png`、`11_baseline_restored.png`。新版长时间备注的纵向布局未能运行，不计改进分。 |
| 文案、信任与本地化               |   82 |  15% | 样例、非实时、保存失败均明示：`web/sample-trust-390.png`、`web/checkin-result.png`。Bot 按钮和回执已写 feedback/no visit record/no case，`apps/bot/src/lib/guide.ts:145`、`apps/bot/src/conversation.ts:239`。I02 的下一时段仍有算法缺口、I04 语言断层、I10 保存承诺不可靠。                                           |
| 无障碍                           |   82 |  10% | 基线最大辅助字号可滚读但首屏仅露候选名称片段：`04_baseline_accessibility.png`。Web 320/390/1280 宽度、明暗、键盘焦点和 200% 文字用例见 `logs/map-first-tests.log`；没有据此声称 VoiceOver 听读和全站对比度已认证。                                                                                                     |
| 跨端一致性                       |   67 |  10% | iOS/Web 都从地图或附近体验进入详情；Bot 不再把分析反馈伪装成保存到访：上述地图截图及 `guide.ts:141`。中文行动链仍切英语：`web/zh-to-app.png`；Bot 主路径固定英语：`guide.ts:13`、`:29`。功能与状态不形成跨端记录闭环 E01。                                                                                             |
| 工程体验风险                     |   50 |  10% | Web 5→5→5→0→5 的离线/503/空结果/恢复断言通过：`logs/web-retention-run.log`、`web/retention-503.png`。但 iOS 当前 HEAD 不能编译：`ExperienceRepository.swift:80`、`:97`、`:119`；Bot 保存失败重试和恢复语义存在可执行反例：`analytics.ts:47`、`:57`。I03/I10 是主要扣分。                                               |

加权：81×0.15 + 80×0.25 + 83×0.15 + 82×0.15 + 82×0.10 + 67×0.10 + 50×0.10 = **76.8 → 77**。评分是体验与可信度判断，不是测试通过率；未测项不当作通过，也不把开发环境缺配置直接判为生产故障。

## I01–I10 状态

| ID  | 第 5 轮结论                                                        | 证据与边界                                                                                                                                                                                                             |
| --- | ------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| I01 | 原默认地图问题保持关闭；仅基线现场复测                             | 普通冷启动和游客引导最终到地图，`08_baseline_guest_map.png`、`11_baseline_restored.png`。没有真正全新安装当前 HEAD。                                                                                                   |
| I02 | **P2 保留，部分源码改进但原生验收阻塞**                            | 地点时区、共享判断、25 条翻译和长行纵排已在源码；完整 App 不能构建。纯函数复现“下一适用窗口”选错及未知城市 off-day 缺设备时钟说明，详见条目。                                                                          |
| I03 | **P1 保留：新增构建阻塞，迁移不能验收**                            | 覆盖升级前旧安装仍为 Roppongi：`01_before_upgrade.png`；当前构建报 `UserPreferences` 无 `seedContentVersion`：`logs/ios-build.log:1115`。未执行成功升级，不把旧图冒充升级后失败图。                                    |
| I04 | **P2 保留，现场复现**                                              | `/zh` 点击“打开网页地图”进入英语 `/app` 和详情：`web/zh-hero.png` → `web/zh-to-app.png` → `web/experience-detail.png`。                                                                                                |
| I05 | 原登录恢复问题保持关闭，当前版本成功续跑未验收                     | 基线冷启动后既有访客消息仍显示登录动作与草稿提示，`05_baseline_chat.png`。未登录真实账号、未执行登录后续跑；不是对新版持久化路径的完整确认。                                                                           |
| I06 | 原首屏候选被辅助动作完全挡住的问题保持关闭，当前新版未验收         | 基线最大字号已露出 Aoyama 候选，`04_baseline_accessibility.png`，但整张卡仍需滚动。未开展 VoiceOver 听读。                                                                                                             |
| I07 | **关闭本轮失败刷新丢结果问题**                                     | 断网换请求 → 重连 503 仍 5 条，并标旧结果；成功空响应清为 0；重试恢复 5：`web/retention-503.png`、`web/retention-success-empty.png`、`web/retention-recovered.png`。在线换 intent 503 另有 `web/refresh-failure.png`。 |
| I08 | 保持关闭                                                           | 手机/桌面样例分数、未核验、无实时信心均标明，`web/sample-trust-390.png`、`web/sample-trust-1280.png`。                                                                                                                 |
| I09 | 原“到访/举报业务已完成”的误导在代码文案层修复；Telegram 现场未验收 | `guide.ts:145`、`:148` 标 feedback；`conversation.ts:239` 明确不存 visit，`:244` 不开 case。没有真实 Telegram 回执、送达或记录读取证据，不能宣布端到端关闭。                                                           |
| I10 | **正常重启持久化通过；失败路径升为 P1**                            | 现有 15 项测试通过；独立本地反例证明保存失败重试假成功、opt-in 失败却改内存。`logs/bot-failure-retry.log`，详见条目。                                                                                                  |

## 实际执行了什么

### 环境与构建

- 主机 `smile-m4-minideMac-mini.local`；模拟器 **iPhone 17 Pro / iOS 26.5 / 02B4F0C1-A92F-469D-9DCC-5ED13F119507**。执行 `hostname`、`xcrun simctl list devices available` 核对。
- `dev-ios-session run --reason ux-eval-r5` 约 0.1 秒取得共享会话，覆盖原生构建及交互。没有绕过重任务队列；`logs/session.log` 含取得/释放记录。已持有共享锁后使用 `/usr/bin/xcodebuild`，避免包装器再次申请同一锁。
- 已运行 storage audit/resources；起始 Data 空闲约 12.58 GiB、swap 25.95 GiB；收尾可用块数见 `logs/disk-final.txt`。未做并行原生重构建或清理他人任务。
- `agent-qa doctor` 显示配置齐全且监控原已暂停。本轮按用户指定的现有 Primary iPhone 测返回用户，未用 `agent-qa open` 改切另一台注册 QA 设备或覆盖安装包；没有使用账号密码或更换后台。
- 复用 `/tmp/uxloop_derived` 指向的外置暖 DerivedData。未改 project.yml，故未运行会改变生成文件的 xcodegen。实际 build 失败于三处同一缺失实例属性，**没有成功 build、install 或执行当前 HEAD 的 XCTest/XCUITest**。
- 已记录安装包主程序、debug dylib、seed JSON 的 SHA-256（仅文件身份校验）到 `logs/installed-build.json`。未下载或替换源码，未修改 tracked 文件、提交或切换分支，未运行 pnpm install。

实际构建命令（在 `apps/ios`）：

```bash
export IOS_DERIVED_DATA_PATH="$(cat /tmp/uxloop_derived)"
/usr/bin/xcodebuild build -project SoloCompass.xcodeproj -scheme SoloCompass \
  -configuration Debug \
  -destination 'platform=iOS Simulator,id=02B4F0C1-A92F-469D-9DCC-5ED13F119507' \
  -derivedDataPath "$IOS_DERIVED_DATA_PATH"
# 完整输出：logs/ios-build.log；失败，不安装产物
```

### iOS 现场交互（全部为已安装基线）

| 操作                                    | 实际结果 / 截图                                                                                                                                                                                                                                      |
| --------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 返回用户冷启动、地图标记、小卡 → 详情   | 东京地图可达，Aoyama 样例标识/出发须知/导航可见，但旧地址仍在：`01_before_upgrade.png`。没有升级后截图。                                                                                                                                             |
| 咖啡筛选 → 0 条 → 清除                  | 有明确空态和清除动作，清除恢复 3 条：`02_baseline_filter_empty.png`。                                                                                                                                                                                |
| 收藏 Aoyama → terminate/launch → 收藏页 | 1 条仍在：`03_baseline_saved_relaunch.png`。随后取消本轮收藏并确认 0 条，未改他人旧行程。                                                                                                                                                            |
| 最大 Dynamic Type                       | 使用 `accessibility-extra-extra-extra-large`；收起筛选后候选名称进入首屏，内容仍须滚动：`04_baseline_accessibility.png`。收尾恢复 large。                                                                                                            |
| 聊天/登录恢复                           | 已有访客失败消息、登录动作及草稿提示可见：`05_baseline_chat.png`。没有新发 AI 请求或获取真实成功回复。                                                                                                                                               |
| 语音权限                                | 实际点录音 → 系统权限 → Don’t Allow，得到可打字或选已有音频的提示：`06_baseline_voice_denied.png`。收尾将本次麦克风权限重置为未决定。                                                                                                                |
| 引导                                    | `-forceOnboarding` 显示中文账号页，点击“先在本机使用”进入地图：`07_baseline_onboarding.png`、`08_baseline_guest_map.png`。这是重开引导，**不是清空数据库/Keychain 的全新安装**。                                                                     |
| 行程                                    | 查看现有行程页：`09_baseline_itinerary.png`；未新建、同步或修改已有计划。                                                                                                                                                                            |
| 英文及明暗                              | 以 `-AppleLanguages '(en)' -AppleLocale en_US` 启动后，基线详情系统/部分 UI 为英文，说明和时间段仍混中文：`10_baseline_en_detail.png`。这不是已证实的当前 HEAD 回归，也不是完整英文模式验收。随后恢复中文、dark、large：`11_baseline_restored.png`。 |

原生明确未验证：当前 HEAD 的 seed 迁移及用户统计/标签/删除记录保全、地点时钟与结果行/详情一致性截图、25 条中文备注/长行新版布局、真正全新安装 Terms、真实账号 AI 回复/登录后续跑、成功语音转录、跨时区真实设备调时、导航到达、到访业务写入读回、后台定位、原生离线恢复、跨设备同步、真机/iPad、VoiceOver 听读。构建阻塞后没有用旧 XCTest 产物假装新版测试通过。

另对**当前源码抽出的纯函数**做了独立 Swift 探针：原样提取 `NowJudgment/nowJudgment/nowHint/placeTimeZone` 与 `TimeWindow`，只给 Experience/location 和本地化函数提供最小宿主。`time-logic-probe.swift`、`logs/time-logic-probe.log`。它验证算法反例，不验证 App 布局、SwiftData 或完整 XCTest。

### Web 现场页面与自动检查

- 复用已有 `http://localhost:4300` 服务，未启动/停止该服务。所有脚本使用隔离无头 Google Chrome，并关闭自己创建的浏览器。
- `/`、`/zh`、`/app`、`/mobile-preview` 在 **1280×800、390×844** 共 8 次访问均 HTTP 200、无页面 JS 异常、无整页横向溢出，`logs/web-observations.json`。已打开截图目视检查，另外保存桌面首屏 `web/home-hero-desktop.png`、`web/zh-hero-desktop.png`、`web/preview-desktop.png`。
- 中文 CTA → `/app` → 样例列表 → Ristr8to 详情真实点击；Ask 提交、离线/重连、空足迹、语音拒绝保留草稿、到访保存失败均执行。`logs/web-journey.json`、`logs/web-states.json` 及 `screenshots/web/`。
- 落地页既有 rubric **100/100，1 test 通过**，本地暖加载 LCP **192 ms**：`logs/landing-test.log`、`landing-report/score.md`。这不是公网冷启动性能或 UX 总分。
- Map-first Playwright **19 通过、1 失败**：`logs/map-first-tests.log`。失败在空结果页点击 Try again 被开发工具 `<nextjs-portal>` 拦截（`map-first.spec.ts:164`）；与第 4 轮同类。未做 production build，**不判为已证实生产回归，也不把失败算通过**。截图/上下文在 `test-results/`。这些用例使用 fixture API，包含多宽度、明暗、键盘/焦点、200% 文字、定位拒绝；不等同真实服务业务成功。
- I07 独立验证：真实页面先载本地服务的 5 条样例；浏览器级断网/503 注入；断言旧候选保留与旧结果提示；再注入成功空响应确保不会错误永久保留旧列表；最后解除注入恢复 5 条。`web-retention-check.cjs`、`logs/web-retention-run.log`。恢复采用正常键盘 focus/Enter，未 force click。较早复用的 `web-offline-edges.cjs` 恢复步骤用了 force click，仅其独立的 503 截图用于保留验证，不用那次点击作触控验收。
- 无历史结果离线路径：`web/offline-no-results.png` 显示没有保存结果；`web/offline-no-cache.png` 是较早脚本捕获的中间加载帧，不用它判定该分支。
- Web 单测 **18/18、4 文件通过**：local-hour、today-copy、checkin-state、solo-score-label；`logs/web-unit-tests.log`。

复用既有 specs 时仅在本报告目录复制并改绝对 import/输出目录/Chrome 路径，没有改断言或仓库文件。主要命令：

```bash
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_5/playwright.config.ts
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_5/map-playwright.config.ts
pnpm --filter @solo-compass/web exec vitest run src/lib/local-hour.test.ts src/lib/today-copy.test.ts src/lib/checkin-state.test.ts src/lib/solo-score-label.test.ts
node /tmp/ux-loop/round_5/web-eval.cjs
node /tmp/ux-loop/round_5/web-journey.cjs
node /tmp/ux-loop/round_5/web-offline-edges.cjs
node /tmp/ux-loop/round_5/web-refresh-failure.cjs
node /tmp/ux-loop/round_5/web-retention-check.cjs
node /tmp/ux-loop/round_5/web-states.cjs
node /tmp/ux-loop/round_5/web-voice.cjs
node /tmp/ux-loop/round_5/web-trust.cjs
node /tmp/ux-loop/round_5/web-no-cache.cjs
node /tmp/ux-loop/round_5/web-viewports.cjs
```

**E01 · 本地环境不是完整旅行闭环。** 底图不可用时有列表退路，Ask 明示没有 AI 排序，I did this 返回保存失败并保留评分：`web/app-390.png`、`web/ask-result.png`、`web/checkin-result.png`。不能据此声称真实推荐、导航到达、保存/读回完成，也不能把本地缺配置等同生产故障。

### Telegram Bot

`pnpm --filter @solo-compass/bot test` **15/15 通过**，`pnpm --filter @solo-compass/bot typecheck` 通过；`logs/bot-tests.log`、`logs/bot-typecheck.log`。复核 `/start`、`/nearby`、公共 Old City 起点、位置/文字/语音、详情/地图、反馈、`/reset`、`/privacy`、`/optout`、`/optin`。公共 pin 和资料明示为独行旅客提供了不分享自身位置的路径：`apps/bot/src/lib/guide.ts:13`、`:37`、`:112`。

新增独立失败注入仅使用本地假用户 ID 和本轮专属文件路径，不发送分析事件、不访问 Telegram：

```bash
pnpm --filter @solo-compass/bot exec tsx /tmp/ux-loop/round_5/bot-failure-retry.mts
```

**没有 Telegram 现场验收**：未启动 polling、发用户消息、看实际按钮/回执气泡、验证真实重启部署卷、网络延迟或送达。正常持久化通过是模块测试证据，不是部署验证；错误分支反例是本地执行证据，不冒充 Telegram 复现。

## 按优先级排列的问题

P0：未发现有证据支持的 P0。工作量 S≈半天–一天，M≈2–4 天，L≈一周以上。

### I03 · P1 · seed 迁移补丁缺少实例状态，整个 iOS 候选不能编译

- **症状与用户影响：**新包无法构建，返回用户无法得到承诺的内容修正；旧安装仍显示 Roppongi 地址。当前只能证明升级前问题仍存在，无法证明迁移运行结果。
- **证据：**`screenshots/01_before_upgrade.png`；`logs/ios-build.log:1115`、`:1123`、`:1131`。`apps/ios/SoloCompass/Persistence/ExperienceRepository.swift:80`、`:97`、`:119` 访问不存在的 `UserPreferences.seedContentVersion`。`apps/ios/SoloCompass/Models/UserPreferences.swift:70` 只加在 Snapshot；实例字段 `:346` 后、加载 `:510` 后、持久化调用 `:592` 后都没有接线，Snapshot 显式 initializer 的 `:175` 也没有版本参数。只补一个能编译的实例字段仍不足以让版本跨启动保存。
- **建议：**在 `UserPreferences.swift` 完成实例属性/didSet、snapshot initializer、加载、persist 的完整往返；保留旧快照默认 0。随后重跑普通增量 build，在**同一现有安装**覆盖升级，截图比较 Roppongi → Minami-Aoyama，并校验收藏、completion stats、userTags、自建记录和被删 seed。`ExperienceRepository.swift` / `Persistence/Models/ExperienceRecord.swift` 增加旧库→新版本和 save 失败→回滚→下次重试测试，不能仅检查 JSON 或强制重导入。
- **工作量 S 修接线 + M 完整迁移验收。** 验收：正常构建；版本 0→2 跨重启保留；升级后旧地址消失；用户状态保留；保存失败不推进版本。

### I10 · P1 · 隐私选择写盘失败后，重试回执与实际状态不一致

- **症状 1（实际本地复现）：**制造目标为目录令保存失败，首次 `optOut(4242)` 返回 false；移除阻塞后再次调用却返回 true，文件仍不存在；重新加载模块后 `isOptedOut(4242)` 为 false。对应 `/optout` 会告诉用户“saved across restarts”，但退出状态没有存下。
- **症状 2（实际本地复现）：**已有 opt-out 后令保存失败，`optIn(5555)` 返回 false，同时内存已移除退出状态；界面文案声称未重新启用，后续 track 的内存闸门却已开启。
- **影响：**罕见文件错误会转化为用户无法察觉的隐私偏好失效；不能因为正常重启测试通过而关闭 I10。P1 针对这些故障恢复路径，不表示正常写盘路径普遍失败。
- **证据：**`logs/bot-failure-retry.log`；`apps/bot/src/lib/analytics.ts:49`（已在内存即返回 true）、`:52`–`:53`（先改内存再保存）、`:59`–`:63`（opt-in 同类逻辑）、`:72`（分析闸门）；`apps/bot/src/conversation.ts:112`、`:129`（回执）。另 `apps/bot/src/lib/optout-store.ts:19`、`:25`–`:28` 将损坏/读取错误折成空 Set，隐私偏好读失败会恢复为可分析状态，这是源码确认的风险；现有 corrupt-file 测试接受该行为。
- **建议：**`analytics.ts` 区分“当前运行时选择”和“已持久化选择”；重复 opt-out 必须重试未完成落盘。opt-in 保存失败时维持退出状态，或准确表达仅本次进程已开启的状态，优先采用保持退出。`optout-store.ts` 返回 missing/loaded/error 明确结果，读取错误时暂停分析而非默默当空偏好。`conversation.ts` 只在确认持久化后作跨重启承诺。补“写失败→同进程重试→重启”“opt-in 失败仍不发事件”“损坏文件读失败”生命周期断言；部署时另核对持久卷。
- **工作量 S–M。** 验收：内存状态、磁盘状态、回执和重启读回一致；无法保存/恢复时默认保护已有退出选择。

### I02 · P2 · 共享时钟已有进展，但“下个适用时段”没有按下一实际日期搜索

- **当前已存在的改进：**已知城市使用 IANA 时区，结果行与详情均调用 `nowJudgment`；25 条内置备注有译文，长值纵排。证据：`CompanionPlacePresentation.swift:37`、`:98`、`:296`，`CompanionNearbyView.swift:1550`，`CompanionPlaceSheet.swift:324`、`:346`、`:372`（路径均在 `apps/ios/SoloCompass/Views/CompanionHome/`）。因 I03，未获取这些新版界面的截图，不宣布视觉通过。
- **可执行反例：**东京周一 18:00，窗口为周一 10–11 与周二 8–9。当前函数输出 nextApplicable(10–11)，但按时间顺序下一窗口应是周二 8–9。它在过滤为“今天适用”的集合里挑最早窗口，没有搜索未来日期：`CompanionPlacePresentation.swift:45`、`:66`。`time-logic-probe.swift` / `logs/time-logic-probe.log` 是当前源码函数的执行证据；不是实际 App 日期切换。
- **另一处明确残留：**未知城市 `.notApplicableToday` 行直接返回文本，漏拼设备时间 suffix；详情仍会显示设备时间。`CompanionPlacePresentation.swift:78`、`:81` 对比 `CompanionPlaceSheet.swift:328`。探针输出“今天不在适用日”无设备说明。
- **邻接风险（源码确认，未现场排名复现）：**`apps/ios/SoloCompass/Services/NowScore/BestTimesSignal.swift:43` 仍用 `Calendar.current`，评分时钟未与显示服务共用。不能把“两个显示组件共用函数”等同所有推荐时钟一致。
- **建议：**将地点时钟与窗口计算下沉为可注入 date/calendar 的领域服务，在未来实际日期上搜索可用窗口，返回开始日期、结束日期和 clock-source；显示层和 BestTimesSignal 共用。补异日不同窗口、跨午夜星期归属、月/季节边界、未知时区所有 kind 的测试；再以可运行包截图比对结果行和详情。
- **工作量 M。** 验收：上述周一例返回周二 8–9；未知城市每个判断都标设备时间；跨时区显示与排序符合一致定义。

### I04 · P2 · 中文入口到实际行动阶段仍突然切英语

- **症状/影响：**中文旅客已理解“打开网页地图”，下一步却面对英文列表、详情、错误和离线恢复；Bot 的起点选择、问题及隐私说明也固定英语。行动阶段比营销阶段更需要语言连续性。
- **证据：**`screenshots/web/zh-hero.png` → `web/zh-to-app.png` → `web/experience-detail.png`；`apps/web/src/components/marketing/sections.tsx:136` 固定 `/app`；`apps/web/src/components/NearbySheet.tsx:62`、`:123`；`apps/bot/src/lib/guide.ts:13`、`:29`。
- **建议：**中文 CTA 携带 locale；`apps/web/src/app/app/page.tsx`、`NearbySheet.tsx` 与详情/语音/错误共用 en/zh 字典并持久保留选择。Bot 基于 Telegram language_code 给初值并提供切换，优先覆盖起点→意图→详情→反馈→隐私，不必先翻所有营销内容。
- **工作量 M。** 验收：`/zh → app → 详情 → 保存失败 → 刷新/返回` 持续中文；Bot 另用真实 Telegram 验收。

## Top 3 highest-leverage moves

1. **先让本轮 iOS 候选能构建，并完成一次保留旧数据的真实覆盖升级（I03）。** 这同时解锁迁移、时间提示与布局三组承诺的验收；验收必须包含地址改正、用户状态保全、版本跨启动保存。代码入口 `Models/UserPreferences.swift` 与 `Persistence/ExperienceRepository.swift`。当前证据：构建日志及 `01_before_upgrade.png`。
2. **把 Bot 隐私选择做成可重试、与回执一致的持久状态（I10）。** 已有正常路径测试，缺的是错误后恢复。用本轮两条失败反例作为回归输入，收益比继续润色 feedback 回执高。代码入口 `apps/bot/src/lib/analytics.ts`、`optout-store.ts`、`conversation.ts`。
3. **打通中文从入口到行动/恢复的完整路径（I04）。** 当前落地页已经能解释产品，真正阻碍中文旅客的是下一页突然换语言。先做好 Web 主路径，再补 Bot 语言选择与真实 Telegram 验收。证据 `web/zh-to-app.png`，入口 `components/marketing/sections.tsx:136`。

I02 的窗口搜索应在 I03 恢复可构建后紧接补齐；不建议在没有可运行候选时继续把纯源码声明计作 UX 提升。

收尾：共享会话已释放，模拟器保留开机并恢复中文/dark/large/地图，本轮收藏已取消、麦克风权限恢复未决定，旧聊天/行程未清空；未停止原有 Web 服务。Git 前后干净、HEAD 未变，见 `logs/git-before.txt`、`logs/git-after.txt`、`logs/head-before.txt`、`logs/head-after.txt`。没有提交、PR 或发布。

SCORE: 77
