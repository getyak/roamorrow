# Roamorrow — Independent UX Evaluation · Round 3

**整体体验：76 / 100，较 Round 2 的 71 分提高 5 分。** 探索地图成为实际启动页，地图小卡补齐样例说明，中文出行须知和辅助字号时间卡有可见进步。主要未解决项是：修正后的地点资料没有更新到返回用户的数据、中文网页执行链路断层，以及离线和登录阻塞后的恢复。证据见下表和 I01–I10；这是指定本地环境的评估，不是生产发布认证。

评估日期：2027-01-02。仓库 `/Users/cubxxw/data/solo-compass`，分支 `codex/ux-loop-20270102`，**受测基线为 `644cabea`。** 13:43 收尾时，共享分支由另一工作推进到 `e48dae94`（I05/I06/I07 后续修复）；本评估没有提交代码，也没有把该新提交算作已验收。本文评分与主要截图针对受测基线，不代表新 HEAD 的最终状态。源码行号均指 `644cabea`；关键文件冻结副本在 `source-baseline/`，详见 `logs/baseline-verification.json`、`logs/concurrent-head-change.txt`。先读 Round 2 报告，沿用原问题编号；不把旧截图当成本轮证据。下文截图路径相对 `/tmp/ux-loop/round_3/screenshots/`，日志相对本报告目录，源码路径相对仓库根目录。

## 评分

分数是有证据约束的体验判断，不是通过率或用户研究统计。加权总分 **76.25，四舍五入 76**。

| 维度                             | 分数 | 权重 | 本轮证据与扣分依据                                                                                                                                                                                                                                                                          |
| -------------------------------- | ---: | ---: | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 首次理解与引导（iOS + web）      |   80 |  15% | 普通冷启动和重开账号引导后的游客路径均进入探索地图；绘本仍可达。`01_returning.png`、`06_onboarding_zh.png`、`07_guest_map_light.png`、`14_atlas_en.png`。网页中文 CTA 到执行工具仍突然变英语：`web/zh-hero.png` → `web/zh-to-app.png`。未测真正全新安装。                                   |
| 地图核心链路：发现 → 理解 → 行动 |   77 |  25% | 实际走通标记 → 小卡 → 详情、筛选空态/恢复、收藏与重启找回；新增须知可读。`02_marker_sample.png`、`03_detail_zh_dark.png`、`08_filter_empty.png`、`12_saved_en.png`。旧地址仍出现在导航旁；实际后端完成出行未获验证。I03、E01。                                                              |
| 视觉工艺与层级                   |   81 |  15% | 普通字号明暗详情层次明确；Web 桌面/手机布局稳定、主 CTA 清楚。`03_detail_zh_dark.png`、`13_detail_en_light.png`、`web/app-1280.png`、`web/zh-hero.png`。最大字号的地图结果被前置控件挤出首屏，英文时间备注仍在较窄右列多次换行。`05_map_accessibility_xxxl.png`、`13_detail_en_light.png`。 |
| 文案、信任与本地化               |   81 |  15% | 原生小卡的样例标识、两条中文限制、Web 单卡 sample score / unverified 均实看通过。`02_marker_sample.png`、`03_detail_zh_dark.png`、`web/sample-list.png`。已有数据的地理冲突、设备时区判断和中文备注缺失限制可信度。I02、I03、I04。                                                          |
| 无障碍                           |   75 |  10% | 最大辅助字号已用标签在上、值在下，时间和时长完整可读；筛选/收藏选中态可由 AX 读取。`04_visit_accessibility_xxxl.png`、`12_saved_en.png`。地图面板首屏仍看不到首条结果；未实际开启 VoiceOver 听读。I06。                                                                                     |
| 跨端一致性                       |   64 |  10% | iOS 默认地图与 Web 附近体验方向更一致，样例标签也更接近。`07_guest_map_light.png`、`web/app-390.png`。网页执行工具和 Bot 固定英语，Bot Did it 仍只是分析事件。`apps/bot/src/lib/guide.ts:13`、`:145`，`apps/bot/src/conversation.ts:220`。I04、I09。                                        |
| 工程体验风险                     |   68 |  10% | 筛选清除、拒绝语音权限有退路；但旧 seed 修正没有迁移到返回用户，登录恢复重启丢失，网页离线换请求丢失旧列表。`08_filter_empty.png`、`09_chat_voice_denied.png`、`10_chat_relaunch.png`、`web/offline.png`、`03_detail_zh_dark.png`。I03、I05、I07、I10。                                     |

## Round 2 修复逐项验收

| 修复承诺                                | 本轮结果                                                                                                                                                                                                                                                                                                             | 剩余边界                                                                                                                                                                                        |
| --------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| I01：默认标准探索地图，绘本仍可达       | **通过实际 UI。** 普通启动是东京地图；`-forceOnboarding` → “先在本机使用”也是地图。点击底栏返回绘本按钮确实进入 Kyoto Sample map。`01_returning.png`、`07_guest_map_light.png`、`14_atlas_en.png`。                                                                                                                  | 这是已有安装上的游客引导，不是无任何本机历史的新安装。旧路线 Hog Island 是已有记录，不能当作新生成的假数据。                                                                                    |
| I03：placePeek 明示示例                 | **通过。** 点 Aoyama 标记后，小卡显示“示例资料 · 仅供演示，非真实核验”。`02_marker_sample.png`。                                                                                                                                                                                                                     | 没有逐个覆盖聊天地点、分享、邀请等全部入口；不宣布整个产品的样例语义已彻底统一。                                                                                                                |
| I03：Aoyama 地址与坐标/步骤对齐         | **源文件和暖包已改，返回用户界面未生效。** 当前详情仍显示 `Roppongi 6-1-20…`。`03_detail_zh_dark.png`、`13_detail_en_light.png`；增量构建并运行两组 XCTest 后再开详情仍是旧地址，`16_rebuilt_detail_stale_address.png`；新 JSON 为 Minami-Aoyama，`apps/ios/SoloCompass/Resources/JSON/seed_experiences.json:1908`。 | 已核对暖包 JSON 同样是新地址，见 `logs/seed-provenance.json`。普通启动 `seedImported` 为真即返回，没有内容迁移，`Persistence/ExperienceRepository.swift:41`。不能把“文件改了”评为升级体验通过。 |
| I02：时钟判断、简化标签和单处免责声明   | **时段内分支通过 UI。** 中英文均显示当前时间及在建议时段内的句子；中文标签为“建议当地时段 / 预计停留”，卡片脚注一次。`03_detail_zh_dark.png`、`13_detail_en_light.png`。                                                                                                                                             | 未通过调时实测时段外/跨午夜/季节分支。代码仍用设备时区和不完整的下一适用日计算，见 I02。                                                                                                        |
| I02：39 条内置注意事项中文翻译          | **Aoyama 两条通过真实 UI；表内 39 条由静态核对确认。** 咖啡区关闭时间、书籍归还都直接显示中文。`03_detail_zh_dark.png`；`logs/new-localization-parity.json`。                                                                                                                                                        | 未逐条在 UI 展开 39 条，也没有重新认证译文所述商业事实。未知文本不编译文的边界由源码和 focused test 检查。时间 note 仍未翻译。                                                                  |
| I06：辅助字号采用堆叠行                 | **通过。** 最大辅助字号实际滚到卡片，标签、10:00–22:00、约 45–180 分钟均可读。`04_visit_accessibility_xxxl.png`。                                                                                                                                                                                                    | 地图结果面板的内容顺序问题未修；时间卡可滚到不等于首屏行动效率已解决。                                                                                                                          |
| I08：Web 列表 sample score / unverified | **通过桌面和手机。** 单卡直接显示 `Sample score 8.6/10` 和 `Unverified sample`，没有原来的 `may be gone`。`web/app-1280.png`、`web/app-390.png`、`web/sample-list.png`。                                                                                                                                             | 结论针对当前 sample 模式，真实营业健康状态由 fixture 回归检查，不等于真实营业核验。                                                                                                             |
| focused XCTest / localization           | 原生 focused XCTest **7 + 4 = 11 项通过**，包含本轮新增两项；本地化 key 检查通过，1688 个 key；新增时间句 en/zh-Hans 的占位符数量一致。                                                                                                                                                                              | 键齐全和“译文含中文”测试不能证明完整语义、地理真实性、缓存升级或时区正确。`apps/ios/SoloCompass/Tests/CompanionPlacePresentationTests.swift:161`、`:220`。                                      |

## 实际执行范围

### 环境与控制

- 主机 `smile-m4-minideMac-mini.local`；类型：模拟器；iPhone 17 Pro，iOS 26.5；UDID `02B4F0C1-A92F-469D-9DCC-5ED13F119507`。已用 `hostname` 和 `xcrun simctl list devices available` 核对。
- 成功取得 `dev-ios-session run --reason ux-eval-r3` 会话，队列约 0.1 秒开始。没有绕过共享锁。最初与 storage audit 串联的重复等待项在审计完成后取消，只保留本任务已取得的会话；没有停止其他项目进程。
- `dev-storage-guard resources` 显示磁盘约 17.23 GiB 空闲、swap 23.20 GiB；执行完整 audit。`logs/resources.txt`、`logs/storage-audit.txt`。原生构建与交互分阶段顺序进行。
- 初始 UI 复用已安装暖构建，主二进制和 debug dylib SHA256 与 `/tmp/uxloop_derived` 指定产物一致：`logs/build-identity.json`。新增界面另以截图确认，不能只凭哈希声称产物由完全干净的当前 HEAD 构建。
- 没有 `pnpm install`、fetch、切分支、commit 或人工修改 tracked 文件。构建复用用户指定外置 DerivedData；本轮脚本、截图、测试结果与日志位于本目录。Xcode 自身会更新构建缓存和忽略的生成文件。
- 复用已有 `http://localhost:4300`，没有启动或停止该服务器。浏览器为本任务的隔离无头 Chrome，脚本结束关闭；没有借用个人登录态。

### iOS 真正操作的路径

| 路径                  | 实际结果                                                                                         | 本轮截图                                                           |
| --------------------- | ------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------ |
| 返回用户冷启动        | 标准地图，顶部东京/附近/收藏，地图标记可见                                                       | `01_returning.png`                                                 |
| 首次账号页重开 → 游客 | 显示账号页与“先在本机使用”；点击后直接地图                                                       | `06_onboarding_zh.png`、`07_guest_map_light.png`                   |
| 标记 → 小卡 → 详情    | Aoyama 小卡样例提示、中文须知、当前时间句可见；旧地址仍在                                        | `02_marker_sample.png`、`03_detail_zh_dark.png`                    |
| 辅助字号              | 切为 accessibility-extra-extra-extra-large，滚到详情时间卡；另打开地图结果面板                   | `04_visit_accessibility_xxxl.png`、`05_map_accessibility_xxxl.png` |
| 筛选/空态             | 咖啡 → 0 条 → “清除筛选” → 3 条恢复                                                              | `08_filter_empty.png`                                              |
| 收藏与持久性          | 收藏 Aoyama → Saved 1 条 → 经冷启动/换语言后仍有 1 条；随后撤销本轮收藏，Saved 0 条，再回 Nearby | `12_saved_en.png`                                                  |
| 旅伴恢复              | 对已有 `A quiet reading spot.` 重试，出现登录入口；杀进程重开后同条内容回到普通重试              | `09_chat_voice_denied.png` → `10_chat_relaunch.png`                |
| 语音失败路径          | 点击录音触发麦克风权限；拒绝后提示仍可打字/选音频。收尾重置本次麦克风权限至未决定                | `09_chat_voice_denied.png`                                         |
| 行程                  | 查看已有列表与日本示例，明确“示例行程 · 仅供预览”                                                | `11_trip_preview.png`                                              |
| 英文与明暗            | 英文 light 详情与中文 dark 详情；中英文内容、脚注与按钮均实看                                    | `03_detail_zh_dark.png`、`13_detail_en_light.png`                  |
| 绘本入口              | 从底栏按钮进入 illustrated atlas，明确 Sample map / 无今日足迹                                   | `14_atlas_en.png`                                                  |

XcodeBuildMCP 的 tap 返回成功但界面不变，改用 Simulator 原生 AX 操作后能够完成以上路径；**没有把自动化点击失败记作产品缺陷**。大字号截图是在滚动后实看，不把首屏未显示误称为无法访问。

**原生未验证：**没有卸载 App、清除 Keychain 或既有数据库，因此未完成真正全新安装与完整 Terms → onboarding 验收；`-forceOnboarding` 只重开账号页。没有验证真实账号下 AI 成功回复、真实语音转录、路线实际到达、创建/同步新行程、后台定位、原生离线缓存、iPad/真机、VoiceOver 实际听读或对比度数值。未使用已有私有数据推断新用户体验。没有用测试快捷入口强制覆盖 seed 来掩盖 I03。未清除旧聊天、旧行程或 Hog Island 路线。

### 原生测试与收尾

- 增量 `xcodebuild test`：`CompanionPlacePresentationTests` **7/7 通过**，`logs/ios-focused-tests.log`、`FocusedTests.xcresult`。
- 随后 `test-without-building`：`CompanionMapRefinementTests` **4/4 通过**，包括 `testEvaluationFixturesAreSampleNotCuratedOrVerified` 与 `testBuiltInCautionsCarryReviewedChineseOnlyForVettedCopy`。`logs/ios-refinement-tests.log`、`RefinementTests.xcresult`。两个 class 位于同一文件，首次按文件名对应 class 过滤只跑了 7 项，之后已补齐另一个 class；不是新增测试缺失，也没有改断言。
- 编译通过，但有现存 Sendable 警告；模拟器测试启动日志出现 Sentry ANR warning，未取得可归因的现场卡顿时长，不能由这个日志单独判断生产性能。`logs/ios-focused-tests.log`、`logs/ios-refinement-tests.log`。
- 收尾恢复 dark / large，重置本轮麦克风权限，撤销本轮 Aoyama 收藏，普通启动 App（`17_restored_returning.png`）；共享模拟器保持启动，收藏清理的实际界面为 `15_saved_cleanup.png`。开始和结束 Git 状态均为空；**HEAD 在收尾时被并行工作推进**，前后 revision 分别记录于：`logs/git-before.txt`、`logs/git-after.txt`、`logs/head.txt`、`logs/head-after.txt`。关键源码哈希见 `logs/source-provenance.json`。

### Web 实际访问与自动化

- 实际访问 `/`、`/zh`、`/app`、`/mobile-preview`，分别 1280×800、390×844。8 次均 HTTP 200，没有页面 JS 异常或整页横向溢出：`logs/web-observations.json`。已打开桌面/手机截图目视检查，另以 `web/zh-hero.png`、`web/sample-list.png` 查看正常尺度细节。
- 真正点击中文 CTA → `/app` → 样例列表 → Ristr8to 详情；`web/zh-to-app.png` 是实际跳转结果，不是单独拼接两个页面。详情评分、Confidence、Sources 仍明确 sample：`web/sample-trust-390.png`、`web/sample-trust-1280.png`。
- Ask 输入 `Quiet coffee within 10 minutes` 后返回样例提示；浏览器离线，改为 `A short walk`，已加载列表消失但文案仍说 showing what already loaded；联网后恢复。`web/ask-result.png`、`web/offline.png`、`web/online-recovery.png`，`logs/web-states.json`。
- 浏览器语音被拒绝时保留 `Keep this draft` 并给提示：`web/web-voice-denied.png`、`logs/web-voice.json`。详情点击 `I did this` 显示保存失败/Retry，没有假报成功：`web/checkin-result.png`。
- 落地页现有评分 **100/100，1 项通过**，暖机本地 LCP **108 ms**：`logs/landing-test.log`、`landing-report/score.md`。该 rubric 偏重 DOM、基本布局、文案、SEO 与暖加载，不等于全产品体验 100 分，也不代表公网或首次冷缓存性能。
- `map-first.spec.ts`：**19 通过、1 失败**，约 1.9 分钟。包括多宽度、明暗、键盘/焦点、200% 文字、定位拒绝等。这是 API 拦截 fixture 回归。失败仍是 `Try again` 被 `<nextjs-portal>` 开发浮层阻挡：`logs/map-first-tests.log`、`test-results/map-first-Map-first-experi-aa2c5-in-usable-without-expanding/error-context.md`。未测 production build，不推断生产同样失败。
- Web 相关单测 **4 文件、18 项通过**：`logs/web-unit-tests.log`。
- 为避免 repo 产物，将已有 Playwright spec/config 复制到本目录，仅调整导入、输出路径与 Chrome executablePath，断言不改；本轮所有浏览器脚本也保存于本目录。

**E01 · 环境边界：**当前 Web 无可用底图、显示开发样例，Ask 不做真实 AI 排序，check-in 保存失败。界面已诚实说明，但本轮不能验证“找到真实体验 → 出发 → 到访记录读回”。证据 `web/app-390.png`、`web/ask-result.png`、`web/checkin-result.png`，`apps/web/src/lib/dev-fallback.ts:1`。不把本地配置边界冒充生产故障，也不把演示成功计作真实旅行闭环。

### Bot

`pnpm --filter @solo-compass/bot test`：**11 通过，0 失败**，`logs/bot-tests.log`。检查 `/start`、`/nearby`、公共 Old City 起点/位置、文字与语音请求、详情/地图、Did it/Skip/Report、`/reset`、`/privacy`、`/optout` 的当前代码与文案。

公共起点提供不共享个人位置的入口，下一步需求示例明确；详情包含时长、时段、不便事项与 demo 提醒。证据 `apps/bot/src/lib/guide.ts:13`、`:29`、`:37`、`:110`。这些测试注入服务，不是 Telegram 现场操作（`apps/bot/src/lib/guide.test.ts:64`）。没有启动 polling、连接真实 Telegram 或向别人发消息；未验证气泡实际排版、端到端延迟、真实语音成功率和业务落库。I09/I10 明确以源码证据保留，不声称现场复现。

### 主要实际命令

```sh
hostname
xcrun simctl list devices available
dev-storage-guard resources
dev-storage-guard audit
dev-ios-session run --reason ux-eval-r3 -- bash -c 'printf "SESSION_READY %s\n" "$IOS_SIMULATOR_ID"; exec sleep 1200'
xcrun simctl launch 02B4F0C1-A92F-469D-9DCC-5ED13F119507 com.solocompass.app
xcrun simctl launch 02B4F0C1-A92F-469D-9DCC-5ED13F119507 com.solocompass.app -forceOnboarding -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN
xcrun simctl ui 02B4F0C1-A92F-469D-9DCC-5ED13F119507 content_size accessibility-extra-extra-extra-large
xcrun simctl launch 02B4F0C1-A92F-469D-9DCC-5ED13F119507 com.solocompass.app -devSkipOnboarding -AppleLanguages '(en)' -AppleLocale en_US -SoloCompass.LanguageOverride en
xcrun simctl io 02B4F0C1-A92F-469D-9DCC-5ED13F119507 screenshot /tmp/ux-loop/round_3/screenshots/13_detail_en_light.png
pnpm --filter @solo-compass/bot test
pnpm localization:check
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_3/playwright.config.ts
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_3/map-playwright.config.ts
pnpm --filter @solo-compass/web exec vitest run src/lib/checkin-state.test.ts src/lib/detail-resolution.test.ts src/lib/solo-score-label.test.ts src/lib/guide-hours.test.ts
node /tmp/ux-loop/round_3/web-eval.cjs
node /tmp/ux-loop/round_3/web-journey.cjs
node /tmp/ux-loop/round_3/web-states.cjs
node /tmp/ux-loop/round_3/web-trust.cjs
node /tmp/ux-loop/round_3/web-voice.cjs
# 在 apps/ios，复用指定暖 DerivedData：
export IOS_DERIVED_DATA_PATH="$(cat /tmp/uxloop_derived)"
dev-ios-session run --reason ux-eval-r3 -- bash -c 'xcodebuild test -project SoloCompass.xcodeproj -scheme SoloCompass -configuration Debug -destination "platform=iOS Simulator,id=$IOS_SIMULATOR_ID" -derivedDataPath "$IOS_DERIVED_DATA_PATH" -resultBundlePath /tmp/ux-loop/round_3/FocusedTests.xcresult -only-testing:SoloCompassTests/CompanionPlacePresentationTests -parallel-testing-enabled NO'
# 新用例属于同文件内的另一个 class：
dev-ios-session run --reason ux-eval-r3 -- bash -c 'xcodebuild test-without-building -project SoloCompass.xcodeproj -scheme SoloCompass -configuration Debug -destination "platform=iOS Simulator,id=$IOS_SIMULATOR_ID" -derivedDataPath "$IOS_DERIVED_DATA_PATH" -resultBundlePath /tmp/ux-loop/round_3/RefinementTests.xcresult -only-testing:SoloCompassTests/CompanionMapRefinementTests -parallel-testing-enabled NO'
```

## 问题优先级

**P0：未发现有证据支持的 P0。** S≈半天到一天，M≈2–4 天，L≈一周以上；均为粗估。

### I03 · P1 · 地址修正没有迁移给返回用户；样例标识缺口已修

- **症状 / 影响：**同一轮二进制能显示新须知，但导航按钮旁仍是旧 Roppongi 地址；源 JSON 和暖包都为 Minami-Aoyama。用户可能按地址文字和地图坐标走向不同地方。这里证明的是资料内部/版本不一致，没有外部认证实际店址。
- **证据：**`03_detail_zh_dark.png`、`13_detail_en_light.png`；`logs/seed-provenance.json`；`apps/ios/SoloCompass/Resources/JSON/seed_experiences.json:1908`；`apps/ios/SoloCompass/Persistence/ExperienceRepository.swift:47`、`:49`、`:65`。普通启动已导入即跳过，只有 Debug 特定参数才覆盖旧内容。
- **建议：**在 `ExperienceRepository.swift` 增加按 catalog/记录版本的内容迁移，更新官方 seed 内容时保留用户收藏、笔记和用户创建记录；加“旧库安装 → 新包启动 → 详情地址更新，用户数据不丢”的升级测试。保持 sourceStatus 的现有样例说明，不把样例变成已核验推荐。
- **工作量 / 验收：M。** 普通返回用户无需重装或 Debug 参数即可看到新地址；新装与升级展示相同资料。全部出发入口继续可见样例属性。

### I02 · P2 · 中文须知已补齐；时间判断仍缺地点时区与适用日语义

- **症状 / 影响：**中文已能读到 Aoyama 两条关键限制，但英文中的 weekday quiet-hours note 在中文仍省略。新句子把设备的 13:30 配上东京地点的“建议当地时段”；跨城市浏览时可能得出错误的现在/明天建议。
- **证据：**`03_detail_zh_dark.png` 对比 `13_detail_en_light.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionPlaceSheet.swift:325` 的 formatter 未指定地点时区，`:358` 仅格式化小时/可用语言 note；`apps/ios/SoloCompass/Services/NowScore/BestTimesSignal.swift:42` 使用 `Calendar.current`。`apps/ios/SoloCompass/Models/Experience.swift:927`、`:932`、`:962`、`:968` 在无今日适用窗口时回退整个池，再按小时判今天/明天，不能推出下一个实际适用日。这是源码确认的边界；本轮没有调时现场复现跨时区错误结论。
- **建议：**在 `CompanionPlaceSheet.swift` 和 `Experience.swift` 共用可注入 clock/calendar 的格式化服务，按地点时区计算下一真实适用日期；时间行保留星期/季节条件。缺地点时区时明确标“按设备时间”，不要用确定的当地判断。对内置时间备注提供审核译文，未知 note 保留原文入口。
- **工作量 / 验收：M。** 测跨时区、周末/工作日、季节、跨午夜、多窗口、刚过结束时间；中英文输出语义一致。资料脚注不能替代时区正确性。

### I04 · P2 · 中文营销页到实际工具仍切成英语 · 本轮复现

- **症状 / 影响：**“打开网页地图”之后出现 Explore by list / Sample experiences，详情和错误也为英语；中文旅客在行动阶段失去语言连续性。Bot 文案同样固定英语。
- **证据：**`web/zh-hero.png` → `web/zh-to-app.png`、`web/experience-detail.png`；`apps/web/src/components/marketing/sections.tsx:136`，`NearbySheet.tsx:118`；`apps/bot/src/lib/guide.ts:13`、`:29`。
- **建议：**CTA 传递 locale，`/app` 的卡片、详情、导航、离线/错误共用 en/zh 字典；刷新保持语言。Bot 按 language_code 默认并提供切换，优先主路径。
- **工作量 / 验收：M。** `/zh → app → 详情 → 保存失败 → 返回` 连续中文；Bot 需真实 Telegram 验收。

### I05 · P2 · 登录阻塞的恢复动作重启后丢失 · 本轮复现

- **症状 / 影响：**已有访客消息重试后明确需要登录；重启后同条消息又提示普通失败/重试，可能让用户反复执行不可能成功的动作。
- **证据：**`09_chat_voice_denied.png` → `10_chat_relaunch.png`；`apps/ios/SoloCompass/Services/CompanionHomeStore.swift:149` 的 Snapshot 未保存 notice，`:2101` 的认证错误创建登录 notice。
- **建议：**持久化结构化阻塞类型和恢复动作，在 `CompanionHomeStore.swift`、消息状态及 `CompanionHomeView.swift` 重建“登录继续”；访客发送前解释要求，保留消息和草稿。
- **工作量 / 验收：M。** 发问/重试 → 登录阻塞 → 冷启动仍显示登录继续；登录后续跑另用真实测试账号验证。

### I06 · P2 · 时间卡大字号已修，地图结果仍在辅助控件之后 · 本轮复现

- **症状 / 影响：**最大字号的时间卡能完整读到时段和时长；地图结果面板首屏仍只有附近标题、横向筛选、问问这片区域和旧下一站，看不到第一个候选。可继续滚动，未证明内容不可访问。
- **证据：**`04_visit_accessibility_xxxl.png`、`05_map_accessibility_xxxl.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionNearbyView.swift:1435`、`:1449`、`:1462`。
- **建议：**辅助字号默认收起筛选为摘要，把第一条候选置于 Ask/旧路线之前；路线保留独立可达入口。维持 `apps/ios/SoloCompass/Views/CompanionHome/CompanionPlaceSheet.swift:342` 已有效的堆叠布局。
- **工作量 / 验收：M。** 最大字号展开结果后首屏出现首条候选开头；实际 VoiceOver 听读顺序为区域/结果数 → 候选 → 辅助动作。避免仅缩小字体来通过截图。

### I07 · P2 · 离线改请求丢失旧列表，状态文案却声称保留 · 本轮复现

- **症状 / 影响：**在线有 5 条样例，离线改请求后列表为空，仍写 Showing what already loaded。旅途中失网时用户丢失刚才可看的备选。
- **证据：**`web/ask-result.png` → `web/offline.png` → `web/online-recovery.png`；`logs/web-states.json`；`apps/web/src/lib/use-nearby.ts:48`，`apps/web/src/components/NearbySheet.tsx:116`。
- **建议：**保留上一结果集与原请求，标明新请求待联网；无缓存则明确“此请求无离线结果”，可回上一组。修改 `use-nearby.ts`、`app/app/page.tsx`、`NearbySheet.tsx`，不要把旧结果伪装成新请求答案。
- **工作量 / 验收：S–M。** 离线换 intent/地图区域、回旧请求、联网刷新，结果归属与状态文案都正确。

### I09 · P2 · Bot 完成/举报仍是分析事件，回执先于确认 · 当前源码复核

- **症状 / 影响：**Did it / Report 给出感谢回执，之后调用 track，没有可读回的到访、举报原因或处理状态；用户可能以为与网页足迹是同一完成动作。未现场验证 Telegram。
- **证据：**`apps/bot/src/lib/guide.ts:141`；`apps/bot/src/conversation.ts:220`、`:226`、`:243`；`apps/bot/src/lib/analytics.ts:62` 无 key 只输出日志，`:68` 未检查 HTTP 成功状态。
- **建议：**区分 demo 反馈与“保存到访”；承诺保存时接业务写入，成功后再回执，举报先收原因。修改 `conversation.ts`、`guide.ts` 与业务存储接口；给失败明确重试。
- **工作量 / 验收：M。** 真实 Telegram 成功可读回、失败不假报完成；跨端记录关系明确。

### I10 · P2 · Bot 退出分析偏好仍随进程重启失效 · 当前源码复核

- **症状 / 影响：**文案诚实说明 until bot restarts，但用户无法掌握服务重启时刻；隐私选择依赖部署周期。未声称本轮观察到真实账号重新被跟踪。
- **证据：**`apps/bot/src/lib/analytics.ts:33`、`:39` 的进程内 Set；`apps/bot/src/conversation.ts:96`、`:111`。
- **建议：**最小持久化 opt-out，存储故障时不要恢复跟踪，`/privacy` 可查询当前状态；修改 `analytics.ts` 与偏好存储。
- **工作量 / 验收：M。** opt-out → 重启 → 再请求仍不跟踪，增加重启级测试后做 Telegram 实测。

### 已关闭的原问题

- **I01：本轮关闭“默认进入回忆而非探索”的 P1。** 新首页确实是地图，绘本仍可达，证据 `01_returning.png`、`07_guest_map_light.png`、`14_atlas_en.png`。真正新安装、无历史/无定位的独立验收仍欠缺；不把这个未测试范围再次包装成已复现故障。底栏 chevron 实际是“返回绘本”，可考虑改成明确地图/绘本图标或文字，但目前只是低成本建议（S），不是继续扣原 P1。
- **I08：本轮关闭样例列表状态残项。** 桌面和手机单卡均写 Sample score / Unverified sample，详情声明保留。`web/app-1280.png`、`web/sample-list.png`、`web/sample-trust-390.png`；实现 `apps/web/src/components/NearbySheet.tsx:269`、`:275`。

## Top 3 highest-leverage moves

1. **让已经修正的资料真正到达用户，并校正“现在去”的时间语义。** 先做 I03 的 seed 升级迁移，再做 I02 的地点时区/下一适用日与中英文时间条件。验收使用旧数据库和跨时区日期，不靠重装或 Debug force；这直接影响 25% 权重核心链路和 15% 信任。
2. **把开始行动后的语言和恢复路径接起来。** 优先 I04 的中文网页闭环、I05 的登录阻塞持久化、I07 的离线旧结果保留。收尾时出现的 `e48dae94` 已声称处理 I05/I06/I07，须用其新构建重新验收后关闭，不要重复实现。下一轮配可用后端和一条经核验体验，实测从找到、出发到到访记录读回；当前演示测试不能替代这一步。
3. **让大字号用户先看到候选，再看到辅助动作。** 保留已修好的详情卡，重新排列 I06 地图面板；用真实 VoiceOver 顺序和最大字号截图验收。Bot 的 I09/I10 同时进入独立功能修复队列，避免只打磨回执文字。

SCORE: 76
