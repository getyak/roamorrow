# Roamorrow — Independent UX Evaluation · Round 6

**整体评分：79 / 100（加权 78.9），上一轮 77。修复验收尚未通过。** iOS 已能构建并运行，地点时钟、长备注布局、下一适用窗口选择已获得新包/测试证据；Web 刷新失败保留结果继续有效。但返回用户的旧地址仍未迁移，Bot 的 opt-in 失败路径仍会给出与实际状态相反的回执。

评估时间：2027-01-02 14:39–14:55 CST（原生操作于 14:51 结束，随后整理及核对证据）。仓库 `/Users/cubxxw/data/solo-compass`，分支 `codex/ux-loop-20270102`。**构建、原生截图、Bot 测试和评分锁定 `851c0956bfec46065e4d41c2ace01d474e37b7a8`**，包含 `9efa5ed5` 修复。14:51 检查点 HEAD 为 `59f0c413`，该提交只格式化文档。约 14:50 起出现非本评估操作产生的产品修改，并于报告核对阶段提交为 `f050abbf`（详情 `logs/concurrent-commit.txt`）；14:54 最后检查工作区已干净。**这些并发产品修改没有重新构建验收：本评分针对 851c0956，不能视为 f050abbf 的评分，也不能据本报告断言其中已改过的失败路径仍失败。**

所有截图与日志路径相对此报告目录。下文 `apps/...:行号` 均指受测提交，其可逐行核对的副本位于 **`source-at-tested-head/apps/...`**，不是后来变化的工作区。`logs/source-version-comparison.json` 证明关键早期源码快照与受测 HEAD 相同；`logs/build-identity.json` 证明安装包的主程序、debug dylib、seed JSON 与本次成功构建产物一致。

## 评分

| 维度                             | 分数 | 权重 | 证据及扣分依据                                                                                                                                                                                                                                                                                                                        |
| -------------------------------- | ---: | ---: | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 首次理解与引导（iOS + Web）      |   81 |  15% | Web 主行动与旅行动机明确：`screenshots/web/home-hero-desktop.png`、`screenshots/web/zh-hero.png`。原生游客入口可到地图：`screenshots/23_onboarding_ready.png` → `screenshots/27_guest_light_map.png`。原生第一屏以账号/同步解释为主，尚未展示附近体验的收益；中文 Web 下一步切英语（I04）。真正清空后的首次条款流程未测，不记作通过。 |
| 地图核心旅程：发现 → 理解 → 行动 |   80 |  25% | 新包标记 → 小卡 → 详情可达：`screenshots/08_current_aoyama_card.png`、`screenshots/09_current_detail.png`；列表时间提示、收藏重启、空态恢复见 `12_results_clock.png`、`21_saved_after_restart.png`、`14_filter_empty.png`。旧错误地址仍在导航按钮下（I03），未来时段缺日期且出现 26 点（I02）。                                       |
| 视觉工艺与层级                   |   85 |  15% | Web 首屏留白、照片、主按钮分工明确；原生明暗详情标题、时间、出发须知和导航有清楚层次：`screenshots/web/home-hero-desktop.png`、`screenshots/09_current_detail.png`、`screenshots/28_english_detail.png`。时间长备注已纵排。最大字号首屏仍只露出部分地名，无法直接比较行动信息（I11）。                                                |
| 文案、信任与本地化               |   80 |  15% | 样例/非实时说明清楚，语音拒绝有替代路径：`screenshots/web/experience-detail.png`、`screenshots/20_voice_denied.png`；Bot feedback 回执明确不创建到访或举报工单，`apps/bot/src/conversation.ts:239`、`:244`。地址仍旧、opt-in 回执失实、时间范围缺日期和中文行动链断裂，分别见 I03/I10/I02/I04。                                       |
| 无障碍                           |   82 |  10% | 实测最大辅助字号，文字会增大；原生地图主要按钮 AX frame 为 44pt，详情导航 52pt，见 `logs/09_current_detail.json`。Web 320/390/1280、明暗、键盘与 200% 文字用例通过部分见 `logs/map-tests-retry.log`。最大字号信息密度问题见 I11；未做 VoiceOver 听读或全站对比度审计，不称为无障碍认证。                                              |
| 跨端一致性                       |   68 |  10% | 三端均围绕起点/附近体验，但中文 Web 从营销到行动换语言；Bot 主流程固定英文且从清迈开始（I04，`apps/bot/src/lib/guide.ts:13`、`:37`）。Web 本地环境为样例降级，原生为游客，Bot 只有代码/本地测试；没有验证统一账号下的跨端保存闭环。                                                                                                   |
| 工程体验风险                     |   70 |  10% | 当前原生编译成功、14 项定向 XCTest 通过，Bot 16 项通过；Web 断网/503/空结果/恢复有执行断言：`logs/ios-build.log`、`logs/ios-tests.log`、`logs/bot-tests.log`、`logs/web-retention.log`。但单测没覆盖生产迁移装配（I03），opt-in 失败仍有反例（I10）；不能因纯函数测试全绿就宣布升级体验完成。                                         |

加权：81×0.15 + 80×0.25 + 85×0.15 + 80×0.15 + 82×0.10 + 68×0.10 + 70×0.10 = **78.9 → 79**。这不是测试通过率，也不把本地缺少地图/AI 配置直接判为生产故障。

## 本轮修复核验结论

| 修复点                                                   | 本轮结论                       | 证据与边界                                                                                                                                                                                                |
| -------------------------------------------------------- | ------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `UserPreferences.seedContentVersion` 实例属性 / iOS 编译 | **编译阻塞关闭**               | `build-for-testing` exit 0；安装包匹配本次产物；`logs/ios-build.log`、`logs/build-identity.json`。                                                                                                        |
| 旧安装种子更新 / 青山地址                                | **I03 P1 仍未关闭**            | 不清空数据覆盖安装；旧地址从升级前到升级后、再到多次冷启动均保留。生产 `ExperienceService()` 没给 repository 传 preferences，详见 I03。                                                                   |
| 目的地时钟、结果行与详情                                 | **这部分通过**                 | 设备 14:45、东京详情 15:45；Aoyama 行为“此刻在建议时段内”，详情相同：`screenshots/09_current_detail.png`、`screenshots/12_results_clock.png`。未修改系统日期，也未声称完成所有跨时区实机场景。            |
| 周一 18:00，周一 10–11 / 周二 8–9                        | **选窗回归通过**               | 当前 XCTest 内的确定性断言通过，`apps/ios/SoloCompass/Tests/CompanionPlacePresentationTests.swift:297`；独立源码探针也返回 `08:00–09:00`，`logs/time-probe.log`。返回值没有“周二”日期信息，见 I02。       |
| 未知城市 off-day 的设备时钟后缀                          | **分支行为通过，测试覆盖有限** | 当前函数独立探针输出“今天不在适用日（按设备时间）”。该探针用无有效适用日的人工输入触发分支，不是现场找到未知城市的实际记录；现有 XCTest 只核对未知城市 clock flag，不能称该具体文案已有完整 XCTest 覆盖。 |
| 长时间备注纵排                                           | **通过**                       | 新包详情完整显示中文工作日说明：`screenshots/09_current_detail.png`；`CompanionPlaceSheet.swift:343`。                                                                                                    |
| Web 刷新失败保留既有结果                                 | **通过，I07 保持关闭**         | 5 初始 → 5 离线 → 5 重连 503 且标明旧结果 → 0 成功空响应 → 5 重试恢复，`logs/web-retention.log` 和 `screenshots/web/retention-*.png`。                                                                    |
| Bot opt-out 失败后重试                                   | **目标修复通过**               | 首次 false，磁盘恢复后 retry true、文件存在、模块重载后仍 opt-out：`logs/bot-failure-retry.log`；新增生命周期回归包含在 16 项通过测试中。                                                                 |
| Bot opt-in 邻接失败路径                                  | **I10 P1 残留**                | failed save 返回 false，但内存已开启；第二次直接 true。受测回执说“could not be re-enabled”，详见 I10。                                                                                                    |

上一轮 I01（地图入口）、I05（访客恢复入口）、I06（候选先于辅助动作）、I08（样例可信度披露）在本轮可见状态没有发现新的相反证据；I05 的真实登录后续跑仍未完成。I09 的反馈语义在代码中仍清楚，但未用真实 Telegram 发送、收取回执。

## 实际执行与未验证范围

### 原生

- 主机 `smile-m4-minideMac-mini.local`，iPhone 17 Pro，iOS 26.5，UDID `02B4F0C1-A92F-469D-9DCC-5ED13F119507`。已执行 `hostname` 和 `xcrun simctl list devices available` 核对。
- `dev-storage-guard resources` / `audit` 已完成；开始磁盘约 15.6 GiB 可用，swap 24.85 GiB，未另开并行原生重活。`agent-qa doctor` 显示 configured、监控原已 paused；按用户指定使用 Primary iPhone，未切换另一台 QA 设备或覆盖其包。
- `dev-ios-session run --reason ux-eval-r6 -- bash /tmp/ux-loop/round_6/ios-session.sh` 约 0.1 秒获得共享会话，覆盖构建、测试与交互，收尾已释放。没有使用繁忙时绕过队列的备用方案。
- `IOS_DERIVED_DATA_PATH=$(cat /tmp/uxloop_derived)`，复用外置暖 DerivedData。未改 project.yml，未运行会修改生成项目的 xcodegen，未运行 pnpm install。按用户要求复用暖目录，构建缓存留在原目录；本轮截图、日志、测试结果、探针和报告归档在 round_6。
- 实际编译：`/usr/bin/xcodebuild build-for-testing -project SoloCompass.xcodeproj -scheme SoloCompass -configuration Debug -destination 'platform=iOS Simulator,id=02B4F0C1-A92F-469D-9DCC-5ED13F119507' -derivedDataPath "$IOS_DERIVED_DATA_PATH"`。日志 `logs/ios-build.log`，`build-exit.txt=0`。
- 实际测试：同 project/scheme/destination/DerivedData，`test-without-building -parallel-testing-enabled NO -only-testing:SoloCompassTests/CompanionPlacePresentationTests -only-testing:SoloCompassTests/CompanionMapRefinementTests -resultBundlePath /tmp/ux-loop/round_6/TimingTests.xcresult`。**14 tests，0 failures**，`logs/ios-tests.log`。不是全量 XCTest/XCUITest。
- 通过 `simctl install/launch/terminate/ui` 与 AXe 的实际触摸、可访问性树及截图操作。AXe 初次模拟点击未引发状态变化，改用 physical tap；部分启动过早/重名定位未命中，之后按实际界面重试。这些工具未命中没有被算成 App 故障。

| 实测旅程                           | 结果与代表截图                                                                                                                                                                                                                                                                  |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 返回用户冷启动、原数据覆盖升级     | 76 条体验、1 条收藏、1 条 itinerary record 保留；旧地址仍在。`logs/store-before.json`、`store-after.json`、`store-final.json`；`screenshots/03_current_home.png`、`09_current_detail.png`。                                                                                     |
| 地图 → 标记 → 小卡 → 详情          | 实际点选 Aoyama；详情显示来源披露、当地时间、出发提醒和导航动作：`08_current_aoyama_card.png`、`09_current_detail.png`。未执行真实步行或到达记录。                                                                                                                              |
| 咖啡筛选 → 空 → 恢复               | 0 条时有清除入口，取消筛选回到候选列表：`14_filter_empty.png`、`15_large_type.png`。                                                                                                                                                                                            |
| 收藏 → terminate/launch → 收藏列表 | 新增 Aoyama，数据表计数 1→2，冷启动后仍在 Saved，`21_saved_after_restart.png`；随后取消本轮收藏恢复为 1。                                                                                                                                                                       |
| 行程、聊天                         | 看到了原有行程与访客消息/登录恢复入口，`17_itinerary.png`、`18_chat.png`。未修改旧行程，未新建计划或发送新的 AI 请求。                                                                                                                                                          |
| 语音拒绝                           | 点录制 → 系统麦克风提示 → Don’t Allow → 可打字/选已有音频提示，`19_voice_permission.png`、`20_voice_denied.png`。最后把本次麦克风授权恢复为未决定。                                                                                                                             |
| 最大 Dynamic Type                  | `content_size accessibility-extra-extra-extra-large`，查看列表后恢复 large，`15_large_type.png`。未做 VoiceOver 听读。                                                                                                                                                          |
| 引导、英语、明暗                   | `-forceOnboarding -AppleLanguages '(en)' -AppleLocale en_US`；账号页 → Continue on this device → 地图，`23_onboarding_ready.png`、`27_guest_light_map.png`。明暗详情见 `09_current_detail.png`、`28_english_detail.png`。这是重开引导，**不是擦除存储/Keychain 后的全新安装**。 |

英语启动参数测试中，系统字符串为英文，应用内已有的 LanguageOverride 仍为中文，故正文/说明出现混合，见 `28_english_detail.png`；`LanguageService.swift:46`、`:69` 与 `CompanionPlaceSheet.swift:32` 解释了两套语言来源。**没有通过设置把应用语言切成 English 并重启，因此不把这张图单独当作正常英文设置流程失败的证明。**

原生明确未验证：真正全新安装的 Terms/首次权限组合；真实测试账号登录与 AI 成功回复；登录后的任务续跑；成功语音转录；定位拒绝/离线恢复的原生完整链路；新建计划→保存→重启；实际导航到达、跨端同步、后台定位、真机/iPad、VoiceOver 听读、全部 seed 用户标签/删除墓碑的迁移保护。本轮统计/标签摘要不变只能证明这些既有行未被改动，不能证明迁移逻辑已正确执行。

### Web

复用原有 `http://localhost:4300` 服务，没有启动或停止它。使用独立 headless Google Chrome，所有本轮创建的浏览器均由脚本关闭。

- `/`、`/zh`、`/app`、`/mobile-preview`，1280×800 与 390×844 共 8 次访问：均 HTTP 200、无 pageerror、无整页横向溢出。`web-eval.cjs`、`logs/web-observations.json`、`screenshots/web/{home,zh,app,mobile-preview}-{1280,390}.png`。另拍首屏并实际打开检查 `home-hero-desktop.png`、`zh-hero.png`、`preview-desktop.png`。
- 真实点击 `/zh → 打开网页地图 → 样例列表 → Ristr8to 详情`；`web-journey.cjs`、`logs/web-journey.json`。主导航 CTA 可见，中文不延续。
- Ask 输入、提交、离线、回连、空足迹：`web-states.cjs`、`screenshots/web/ask-result.png`、`offline.png`、`footprint-empty.png`。本地明确提示 request 未由 AI 排序，不能视作成功的真实推荐。
- 语音拒绝后输入框仍为 `Keep this draft`：`web-voice.cjs`、`logs/web-voice.json`、`screenshots/web/web-voice-denied.png`。
- 保留结果失败注入脚本 `web-retention-check.cjs`，通过 5→5→5→0→5 断言。503/空响应是明确注入的测试故障，不是声称线上正在故障。
- `pnpm --filter @solo-compass/web exec playwright test -c /tmp/ux-loop/round_6/playwright.config.ts`：现有 landing-score 规则 **100/100，1 passed**；`landing-report/score.md`。其 local LCP 88ms 是本机合成结果，不是生产性能结论，也不等于本报告体验评分。
- 现有 `map-first.spec.ts` 拷到 round_6 执行，仅重定向测试导入/输出。最初相对 fixture 导入失败，修正临时副本路径后为 **19 passed / 1 timeout**。超时确切原因：Next.js dev badge 的 `nextjs-portal` 拦截空态 Try again 点击，`logs/map-tests-retry.log`。保留原失败证据；再用单独临时键盘版本运行该用例，**1 passed**，`logs/map-keyboard-retry.log`。未修改仓库测试、未用 force click，也不把这个结果写成“原始 20 项全通过”。
- 第一遍 landing 测试沿用原 spec 的 report 输出位置生成了两个 ignored score 文件；随后移入 `initial-landing-report/`，修正临时 spec 输出到 round_6 并重新执行。没有改 tracked 文件。

本地没有可用地图影像，界面提供 Explore by list 与样例入口，见 `screenshots/web/app-1280.png`。这验证了降级浏览，不验证生产地图服务、实时推荐、真实到访存储或统一账号闭环。`/mobile-preview` 是单独的演示界面，未把其中绘制的地图/示例到访当成真实能力。

### Bot

`pnpm --filter @solo-compass/bot test`：**16 passed，0 failed**；`pnpm --filter @solo-compass/bot typecheck` 成功，见 `logs/bot-tests.log`、`logs/bot-typecheck.log`。另执行 `pnpm --filter @solo-compass/bot exec tsx /tmp/ux-loop/round_6/bot-failure-retry.mts`，在隔离文件路径模拟目录阻塞写盘，未碰运行中 Bot 的真实 opt-out 文件，也没有真实用户数据或凭据。

阅读起点→意图→推荐卡→路线→反馈→隐私流程：私聊引导、公共 Old City 起点、音频由 OpenAI 转录的披露、样例 Solo Score、反馈不代表到访/工单的文案均明确（`apps/bot/src/lib/guide.ts:13`、`:37`、`:55`、`:141`；`apps/bot/src/conversation.ts:64`、`:87`、`:239`）。**未连接 Telegram，未测真实按钮回调、消息送达、provider 结果、实际重启进程或多实例部署；模块重新载入的持久化测试不等于 Telegram 端到端验收。**

## 优先问题

本轮受测范围内未发现 P0；有 2 项 P1 和 3 项 P2。以下均为受测版本的结论。

### I03 · P1 · 迁移函数存在，但生产启动没有接入，返回用户仍看到旧地址

**症状与影响：**升级后 Aoyama 详情的“地址（保留原文便于导航）”仍是 `Roppongi 6-1-20, Minato-ku (Aoyama Book Center HQ)`，而构建包内已是 Minami-Aoyama。旅行者按文字地址查找或交给司机时会得到过期资料；不能认为修正 JSON 就修正了现有安装。

**现场证据：**`screenshots/09_current_detail.png`，以及 `logs/store-before.json` → `store-after.json` → `store-final.json`。没有擦除数据库、注入 migration flag 或加 `-uiTestBypassLocationPrompt`。最终 `seedImported=false`、`seedContentVersion=0`，旧地址跨多次启动不变。原数据 76 条、收藏/行程保留，stats/tags 摘要相同。

**根因：**`apps/ios/SoloCompass/App/SoloCompassApp.swift:121` 创建 `ExperienceService()`；`Services/ExperienceService.swift:29` 创建无参数 `ExperienceRepository()`，而 `Persistence/ExperienceRepository.swift:31` 的 preferences 默认 nil。`:47`/`:49` 只有 `preferences.seedImported == true` 才会进入 refresh；nil 路径仅插入不存在的 ID，已有内容不替换（`:58`–`:73`）。所以这不是只针对本机 false flag 的偶然反例：生产装配本身没提供迁移状态。新版实例属性解决了编译，却没解决这个调用链。

**建议 / 文件：**在 App/ExperienceService 的生产装配中显式注入同一 `UserPreferences`；让内容版本刷新独立于“是否首次导入”的 flag，处理已有 rows + false/旧缺省 flag 的合法升级状态。只有数据库保存成功才推进版本；继续保全用户内容、统计、收藏和删除状态。增加使用真实生产 service 入口的覆盖升级集成测试，旧地址→新地址→再次重启稳定，不能只测 repository 的人工构造分支。

**工作量 M。验收：**本轮这个原封不动的安装覆盖升级即可改正地址，`seedContentVersion=2`，用户状态不变；全新安装与既有安装均覆盖。

### I10 · P1 · opt-out 重试修好了，opt-in 写盘失败仍提前启用且回执说没启用

**症状与影响：**用户请求重新启用统计，保存失败时收到“could not be re-enabled”，内存里实际上已经解除 opt-out；再次命令会说 already on，不再可靠地重试持久化。重启后的状态可能又不同，隐私选择与回执不一致。

**证据：**受测 `apps/bot/src/lib/analytics.ts:60`–`:66` 在 save 之前执行 `optedOut = next`，并以 `!optedOut.has(id)` 提前 true；`apps/bot/src/conversation.ts:119`–`:130` 使用该内存状态和相反的失败回执。`logs/bot-failure-retry.log` 实测 `optInResult=false`、`optedOutInMemory=false`，磁盘仍阻塞时第二次 `retryInResult=true`。同一日志中 opt-out 首次失败→恢复重试→重载保持关闭已通过，不能把两个方向混为一个未修复问题。

**建议 / 文件：**`analytics.ts` 的 opt-in 先构造候选并持久化，成功后再替换生效内存；失败保持之前的 opt-out 并保留重试能力。`conversation.ts` 根据已生效状态回执。补“失败→失败重试→磁盘恢复→成功→重启”测试，断言每一步内存、磁盘和文案一致。

**工作量 S。验收：**失败回执时统计仍关闭，下一次成功保存才开启，重载后仍保持。评估后出现的并发 opt-in 修改未纳入本轮测试。

### I02 · P2 · 下一时段选对了范围，但没有日期，且原始 24–26 点直接进入建议

**症状与影响：**列表出现“更适合 24:00–26:00 前后”和“下个适用时段：05:00–08:00”。对独自旅行者，明天、下周一与下个季节不是同一个行动；用户也不应自行把 26 点换算成次日凌晨。

**证据：**`screenshots/12_results_clock.png`、`logs/12_results_clock.json`。`CompanionPlacePresentation.swift:29` 仅保存 window 字符串，`:71`–`:77` 找到实际未来日期后把日期丢弃；`:101` 直接格式化整数。原 seed `Resources/JSON/seed_experiences.json:1819` 为 24–26；`Models/Experience.swift:73` 的 contains 直接比较 0–23 的当前 hour。独立提取原样函数的 `time-probe.swift` 在“只有 24–26 窗口”的东京 01:00 返回 later 而非 inside，`logs/time-probe.log`。**该探针是边界反例；真实一兰另有 0–6 窗口，所以不能据此声称一兰整条记录凌晨 1 点一定被判错。**

**邻接风险：**`Services/NowScore/BestTimesSignal.swift:43` 仍用 `Calendar.current`，显示的目的地时钟与推荐评分不是同一来源；本轮没有复现实际排名差异，仅记录源码风险。

**建议 / 文件：**把判断结果改为含 destination timezone、开始/结束 Date、日期偏移的领域值；列表与详情显示“明天 00:00–02:00”或明确日期/星期。统一/迁移 24+ 小时的历史数据语义，并让评分共用同一时钟。补跨午夜星期归属、月边界、24+ 小时、未来一周才适用和 row/detail 一致性测试。

**工作量 M。验收：**周一 18:00 的回归既选中周二 8–9，也明确显示“周二/明天”；记录不会呈现 26 点；已有 14 项回归继续通过。

### I04 · P2 · 中文入口没有延续到 Web 行动与 Bot 对话

**症状与影响：**中文落地页点击“打开网页地图”后，体验、详情、错误、重试动作全变成英语。愿意探索的中文旅客在决定何时去、如何恢复失败时重新遇到语言门槛。

**证据：**`screenshots/web/zh-hero.png` → `zh-to-app.png` → `experience-detail.png`；`apps/web/src/components/marketing/sections.tsx:136` 固定跳 `/app`，`NearbySheet.tsx:108`、`:121`、`:136` 直接写英语。Bot 的起点/意图也固定英语，`apps/bot/src/lib/guide.ts:13`、`:37`。Bot 是代码/文案证据，未声称现场收到英文消息。

**建议 / 文件：**中文 CTA 携带并持久保存 locale；Web app、NearbySheet、详情、语音、空态/错误共用 en/zh 字典。Bot 用 Telegram language_code 初始化并提供语言切换，先覆盖起点→意图→详情→反馈→隐私的完整主路径。不要只补营销翻译。

**工作量 M。验收：**`/zh → app → 详情 → 失败 → 重试/返回` 全程中文；Bot 用真实 Telegram 对同一语言链验收。

### I11 · P2 · 最大辅助字号下，列表首屏仍难以完成一次候选判断

**症状与影响：**附近标题、距离来源说明与长地名占据可用面板，首屏只露 Aoyama Book Center 的一部分；时间、距离、收藏要继续滚动才能使用。信息没有被永久截断，但视力较弱的旅客需要更多操作才能决定是否出发。

**证据：**`screenshots/15_large_type.png` 与 `logs/15_large_type.json`：地点名起点约 y=603，时间提示已到 y=856，超出主要可见面板。`apps/ios/SoloCompass/Views/CompanionHome/CompanionMapPanel.swift:21`、`:43`–`:56` 的固定可用高度/滚动布局；普通字号对照 `screenshots/12_results_clock.png`。没有把可滚动内容误报为不可达，也没有声称 VoiceOver 失败。

**建议 / 文件：**在辅助字号下给结果更大的可用高度，压缩/折叠非行动性元数据（例如重复的距离来源说明），让每条候选保留名称、时间判断和主行动的连续阅读。保留可访问性标签中的完整来源，不缩小用户选择的字号。

**工作量 M。验收：**最大字号进入附近时，首个候选及判断能在更少滚动中完整理解；清除筛选、返回、收藏仍可达，并实测 VoiceOver 顺序。

## Top 3 highest-leverage moves

1. **把种子版本迁移接到真实 App 启动，并用当前旧安装验收（I03）。** 当前阻塞不是再补一个属性，而是生产 dependency wiring。修复 `ExperienceService.swift` / `ExperienceRepository.swift`，用旧地址与用户状态读回证明升级成立。
2. **让 Bot 隐私选择的内存、磁盘与回执成为同一次成功操作（I10）。** 先补 opt-in 的失败回滚/重试，复用本轮反例；这比继续润色提示更直接地恢复信任。评估后并发修改须重新跑失败路径后才能关闭。
3. **把中文从“理解产品”接到“采取行动/恢复错误”（I04）。** 优先 Web `/zh → /app → 详情 → 失败恢复` 和 Bot 关键回执。收益覆盖文案、首次行动与跨端一致性三个评分维度。I02 的日期/跨午夜模型可作为下一项定向修复。

## 收尾与复验边界

没有修改 tracked 文件、提交、创建 PR 或发布。初始工作区干净；14:51 时存在其他操作产生的未提交修改（`logs/git-after.txt`、`logs/concurrent-worktree-stat.txt`），随后其他操作提交为 f050abbf，14:54 最后工作区干净（`logs/git-final.txt`、`logs/head-final.txt`）。没有覆盖或回退这些修改。测试源码已按受测 SHA 冻结，后续应对并发修改另行构建/复验，不能拿本轮日志为它们背书。

模拟器保留开机，恢复中文、dark、large，麦克风权限恢复未决定；本轮新增 Aoyama 收藏已取消，原有收藏/聊天/行程/路线未清空。最终 76 条体验、1 条收藏、1 条 itinerary record，与起始一致，统计/标签摘要相同；`logs/store-final.json`、`screenshots/30_restored.png`。共享 iOS 会话已释放，原 Web 服务保留。

SCORE: 79
