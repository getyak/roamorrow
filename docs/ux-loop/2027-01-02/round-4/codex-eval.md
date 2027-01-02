# Roamorrow — Independent UX Evaluation · Round 4

**整体体验：79 / 100，较第 3 轮 76 分提高 3 分。** 登录阻塞恢复与大字号结果顺序有截图支持的改进；Web 离线等待也确实保留结果。但 I07 只能算部分修复：重连后新请求返回 503，上一组结果仍会消失。最应优先处理的仍是 I03：新安装包里的正确资料没有迁移到返回用户的数据库。以下结论针对指定本地环境，不是生产上线认证。

评估日期：2027-01-02；仓库 `/Users/cubxxw/data/solo-compass`，分支 `codex/ux-loop-20270102`。受测及收尾 HEAD 均为 **`e48dae9466a53fa9aab6c1607522776d1ebb720a`**。先读第 3 轮报告，沿用 I01–I10；本轮没有修改 tracked 文件、提交、安装依赖或切换分支。截图路径均相对本报告目录下的 `screenshots/`；源码引用相对仓库根目录，行号针对上述 HEAD。关键源码冻结副本位于 `source-baseline/`，哈希见 `logs/source-provenance.json`。

## 评分

评分是基于本轮体验证据的判断，不是测试通过率。加权合计 **78.75，四舍五入 79**；未实测能力不按通过计分，也不把环境故障直接当成生产缺陷。

| 维度                             | 分数 | 权重 | 证据与主要扣分依据                                                                                                                                                                                              |
| -------------------------------- | ---: | ---: | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 首次理解与引导（iOS + web）      |   81 |  15% | 重开账号引导 → 游客 → 地图可走通，落地页主行动清楚：`09_onboarding_zh.png`、`10_guest_map.png`、`web/zh-hero.png`。中文 CTA 后切英语：`web/zh-to-app.png`。真正全新安装未测。                                   |
| 地图核心旅程：发现 → 理解 → 行动 |   80 |  25% | 标记、小卡、详情、筛选清除、收藏跨启动均实际操作：`02_marker.png`、`03_detail_zh.png`、`05_filter_empty.png`、`11_saved_after_relaunch.png`。旧地址仍出现在导航旁；真实出行和业务到访闭环未通过验收。I03、E01。 |
| 视觉工艺与层级                   |   83 |  15% | 明暗详情、行程、手机落地页的字号/分组/主行动清楚：`03_detail_zh.png`、`12_itinerary.png`、`13_detail_en.png`、`web/zh-hero.png`。最大字号结果开始进入首屏；普通英文时间备注仍挤在窄右列，`13_detail_en.png`。   |
| 文案、信任与本地化               |   81 |  15% | 小卡、详情、Web 单卡都明示样例，中文出行限制仍在：`02_marker.png`、`03_detail_zh.png`、`web/sample-list.png`。地址版本冲突、地点时间语义和中文行动链断层仍扣分：I02/I03/I04。                                   |
| 无障碍                           |   82 |  10% | 最大辅助字号先出现候选开头，辅助动作在候选后；时间卡内容可滚读：`04_map_accessibility_xxxl.png`、`14_detail_accessibility.png`。首屏仍只露出候选名称开头；未实际进行 VoiceOver 听读、命中区域或对比度数值认证。 |
| 跨端一致性                       |   64 |  10% | iOS 与 Web 都从地图/附近体验出发，样例标识可见：`10_guest_map.png`、`web/app-390.png`。中文 Web 链路断裂，Bot 固定英语、Did it 仅分析反馈：I04/I09；`apps/bot/src/lib/guide.ts:13`、`:145`。                    |
| 工程体验风险                     |   74 |  10% | 登录阻塞提示跨重启保留、语音拒绝可退回文字、离线保留旧列表：`07_chat_relaunch.png`、`15_voice_denied.png`、`web/offline.png`。503 后丢列表、seed 无升级迁移、Bot 偏好不持久化仍在：I07/I03/I10。                |

## 第 3 轮修复验收与问题状态

| ID  | 本轮状态                             | 实际证据与边界                                                                                                                                                                                                                                                                                                                |
| --- | ------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| I01 | **保持关闭**：默认探索地图           | 普通冷启动最终为地图，游客引导亦到地图，绘本仍可进入：`17_returning_restored.png`、`10_guest_map.png`、`18_atlas.png`。没有抹除数据库，不能宣称全新安装 Terms → onboarding 已验收。                                                                                                                                           |
| I02 | **P2 保留**                          | 中英文时间备注不对等、判断使用设备时区的实现未改；`03_detail_zh.png`、`13_detail_en.png`，详见问题条目。                                                                                                                                                                                                                      |
| I03 | **P1 保留**；样例标识保持通过        | 增量重建并安装新包后，返回用户仍看到旧 Roppongi 地址；新包 JSON 为 Minami-Aoyama。`03_detail_zh.png`、`13_detail_en.png`、`logs/bundled-aoyama.json`。                                                                                                                                                                        |
| I04 | **P2 保留**                          | 实际点中文“打开网页地图”，进入英文 `/app`，继续打开英文详情。`web/zh-hero.png` → `web/zh-to-app.png` → `web/experience-detail.png`。                                                                                                                                                                                          |
| I05 | **关闭原“重启丢登录恢复”问题**       | 对已有访客失败消息重试，出现登录动作；terminate → 普通 launch → 旅伴，同一消息仍为登录动作。`06_signin_blocked.png` → `07_chat_relaunch.png`。新游客提示可见，点击后最终打开账号页：`16_signin_sheet_retry.png`。第一次打开有系统绘制停滞，重试恢复，见 E02；没有验证登录成功后的续跑，也没实测删除关联消息后的 notice 清理。 |
| I06 | **关闭原“辅助动作挡住全部候选”问题** | 最大 accessibility XXXL 展开面板，首屏已出现 Aoyama 开头；AX 顺序为距离说明/候选，再 Ask 和旧路线。`04_map_accessibility_xxxl.png`；`CompanionNearbyView.swift:1435`、`:1446`、`:1454`。不等于完整候选能放在首屏，也不等于 VoiceOver 实际听读已通过。                                                                         |
| I07 | **部分通过，P2 保留**                | 断网换 intent 保留上一组 5 条，并解释待联网；相同请求断网提示也正确。`web/offline.png`、`web/offline-same-query.png`。但重连后 503 清空列表：`web/reconnect-503.png`。                                                                                                                                                        |
| I08 | **保持关闭**                         | 手机/桌面样例卡清楚写 Sample score / Unverified sample，详情也有 sample rating / no live confidence：`web/sample-list.png`、`web/app-1280.png`、`web/sample-trust-390.png`。                                                                                                                                                  |
| I09 | **P2 保留，源码复核**                | Did it / Report 的回执和分析写入语义未改；没有 Telegram 现场验收。                                                                                                                                                                                                                                                            |
| I10 | **P2 保留，源码复核**                | opt-out 仍为内存 Set，文案仍是 until the bot restarts；没有真实用户重启跟踪实验。                                                                                                                                                                                                                                             |

## 实际执行范围

### 环境、构建与证据控制

- 主机 `smile-m4-minideMac-mini.local`；模拟器 iPhone 17 Pro、iOS 26.5，UDID **`02B4F0C1-A92F-469D-9DCC-5ED13F119507`**。执行 `hostname` 与 `xcrun simctl list devices available` 核对。
- `dev-ios-session run --reason ux-eval-r4` 约 0.1 秒取得共享会话，未绕过排队。会话覆盖原生构建、安装、交互及 XCTest。最初 PATH 上的 xcodebuild 包装器等待本任务自己持有的锁，取消该等待进程后，在已有锁保护下调用 `/usr/bin/xcodebuild`；未停止他人任务。
- 复用 `/tmp/uxloop_derived` 指定的外置 DerivedData，增量 **build 成功**后安装，保留旧数据，再做 UI 验收。安装包与暖产物的主程序、debug dylib、seed JSON 哈希核对见 `logs/build-identity.json`。没有把原先安装的 round-1 包当成本轮构建。
- 执行 storage audit；收尾资源约 13.61 GiB 空闲、25.26 GiB swap，见 `logs/storage-audit.txt`、`logs/resources.txt`。本轮报告、截图、脚本、日志和 xcresult 均在 round_4，构建缓存按用户要求复用既有外置目录。
- `agent-qa doctor` 显示配置存在、监控原本已暂停；本轮按用户指定设备做游客路径，没有让 `agent-qa open` 改用另一台注册 QA 设备或替换所测构建。保留原监控状态。未使用账号密码、未改服务器、未建立真实账号会话。
- CUA 原生 AX 实际操作 Simulator。一次坐标点 Done 未改变界面，改用 sheet grabber/关闭区域完成；这不记作产品缺陷。

### iOS 实际操作

| 路径               | 结果 / 截图                                                                                                                                            |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 返回用户冷启动     | 实际进入东京标准地图，`17_returning_restored.png`。最早 `01_returning.png` 抓到启动过渡帧，**不用于判断首页成功或启动性能**。                          |
| 标记 → 小卡 → 详情 | Aoyama 示例标识、距离来源、出行须知、导航按钮可见；旧地址复现。`02_marker.png`、`03_detail_zh.png`。                                                   |
| 大字号             | `accessibility-extra-extra-extra-large`：结果顺序修复可见，详情英文长 note 可滚读。`04_map_accessibility_xxxl.png`、`14_detail_accessibility.png`。    |
| 筛选空态           | 咖啡 → 0 条 → 清除 → 3 条恢复。`05_filter_empty.png`。                                                                                                 |
| 收藏               | 收藏 Aoyama → 冷启动/账号引导重开后 Saved 1 条；随后取消本轮收藏并确认 0 条。`11_saved_after_relaunch.png`。                                           |
| 访客聊天恢复       | 重试已有 A quiet reading spot. → 登录阻塞 → terminate/relaunch → 登录动作仍在；新 composer 提示也在。`06_signin_blocked.png`、`07_chat_relaunch.png`。 |
| 登录入口           | 新游客 hint 首次引起停滞，冷启动后重试打开账号页。`08_guest_hint_tap.png`、`16_signin_sheet_retry.png`，E02。                                          |
| 引导               | `-forceOnboarding` → 中文账号页 → “先在本机使用” → 地图。`09_onboarding_zh.png`、`10_guest_map.png`。这不是清空数据库/Keychain 后的新装。              |
| 语音               | 点击录音触发权限，拒绝后提示“仍可打字或选择已有音频”。`15_voice_denied.png`。收尾恢复麦克风权限为未决定。                                              |
| 行程/绘本          | 查看已有行程及日本只读示例，绘本入口可达。`12_itinerary.png`、`18_atlas.png`。未创建/同步新行程，也未修改旧路线 Hog Island。                           |
| 语言与明暗         | 中文 dark、英文 light、恢复中文 dark/large；`03_detail_zh.png`、`13_detail_en.png`、`17_returning_restored.png`。                                      |

原生 focused XCTest **12/12 通过**：认证错误 1 项、CompanionPlacePresentationTests 7 项、CompanionMapRefinementTests 4 项。`logs/ios-focused-tests.log`、`FocusedTests.xcresult`。认证测试当前只检查 restored message/status，未断言 restored notice（`apps/ios/SoloCompass/Tests/CompanionHomeStoreTests.swift:74`）；本轮对持久化提示的确认来自真实冷启动截图，不能用该旧测试替代。

**原生未验证：**真正全新安装与 Terms 接受、真实账号 AI 成功回复及登录后续跑、语音成功转录、真正到达/导航终点、后台定位、原生断网缓存、跨设备同步、iPad/真机、VoiceOver 听读。未为扩大覆盖清除共享模拟器既有聊天、数据库和 Keychain。评分不把这些范围写成通过。

### Web 实际访问与测试

- 复用已有 `http://localhost:4300`，没有启动或停止该服务器。隔离无头 Chrome，脚本结束关闭浏览器。
- `/`、`/zh`、`/app`、`/mobile-preview`，各 **1280×800 / 390×844**，8 次 HTTP 200；无页面 JS 异常或整页横向溢出。`logs/web-observations.json`。截图已打开目视检查；长落地页图看整体布局，`web/zh-hero.png`、`web/sample-list.png`、`web/experience-detail.png` 看正常尺度细节。
- 实际中文 CTA 跳转、样例列表/详情、Ask 输入、断网换请求/重连、空足迹、语音拒绝保留草稿、到访保存失败均操作。脚本与 DOM/文本日志在本目录的 `web-*.cjs`、`logs/web-*.json`。
- 离线对照：相同请求 → 仍有已载结果；新 intent → 旧 5 条保留、明确待重连；正常重连 → 恢复。`web/offline-same-query.png`、`web/offline-new-query.png`、`web/online-recovery.png`。
- 无成功缓存时，首次 nearby 请求失败后切离线，明确显示“no results are saved for this request yet”：`web/offline-no-results.png`、`logs/web-no-cache.txt`。早先 `web/offline-no-cache.png` 抓到了页面资源未加载完的状态，不用它验收这个分支。
- **故障注入**：只在隔离浏览器拦截 nearby API 返回 503，未改服务。在线换请求失败、离线换请求后重连失败两条路径，最终均丢旧列表。`web/refresh-failure.png`、`web/reconnect-503.png`。解除拦截再重试恢复；因开发浮层可能遮挡，该最后一次恢复使用 Playwright force click，**不作为真实触控可用性通过**。`web/reconnect-retry-recovered.png`。
- 落地页 rubric **100/100，1 项通过**，本地暖加载 LCP **132 ms**：`landing-report/score.md`、`logs/landing-test.log`。该分数只覆盖既有 DOM/布局/文案/暖加载规则，不等于产品 UX 满分或公网冷启动性能。
- Map-first Playwright **19 通过、1 失败**：`logs/map-first-tests.log`。失败为 Try again 被 `<nextjs-portal>` 拦截，错误上下文在 `test-results/`。这是与上轮相同的开发环境遮挡；未用 production build 判定其生产复现性。其余用例包含多宽度/明暗、焦点/键盘、200% 字号、定位拒绝，API 为 fixture，不能当作真实后台成功。
- Web focused 单测 **18/18 通过（4 文件）**，`logs/web-unit-tests.log`。现有 Playwright spec/config 复制到本目录后只调整引用/输出路径与 Chrome executablePath，未改断言。

**E01 · 当前环境没有真实旅行闭环。** Web 底图不可用但提供列表退路；Ask 明说未 AI 排序；I did this 显示保存失败，没有假报成功。证据 `web/app-390.png`、`web/ask-result.png`、`web/checkin-result.png`；`apps/web/src/lib/dev-fallback.ts:1`。因此不能宣布真实体验 → 出发 → 到访记录读回已验收，也不能把本地缺配置等同生产故障。

**E02 · 一次登录 sheet 打开停滞，随后恢复。** 首次点游客 hint 后聊天画面保留约一分钟、AX 内容暂时消失；`08_guest_hint_tap.png`。进程采样主线程停在 `ASAuthorizationAppleIDButton` 绘制及 dyld 链，`logs/signin-process-sample.txt:53`；入口为 `CompanionHomeView.swift:162`，系统按钮构建在 `AccountSetupView.swift:712`。冷启动重开引导能显示，随后相同 hint 再次点击正常出现账号 sheet（`16_signin_sheet_retry.png`）。仅证明本机发生过停滞；根因与生产影响未确定，不归入稳定 P1。建议在干净模拟器与真机复测并保留 hang 采样；不以重写业务登录作为已证实修复方向。

### Telegram Bot

执行 `pnpm --filter @solo-compass/bot test`：**11/11 通过**，`logs/bot-tests.log`。源码复核 `/start`、`/nearby`、Old City 公共起点、位置请求、文字/语音、详情/地图、Did it/Skip/Report、`/reset`、`/privacy`、`/optout`。起点/下一步提示具体，公共 pin 提供不分享个人位置的路径（`apps/bot/src/lib/guide.ts:13`、`:37`）；详情有时段、时长、不便和来源，动作可读（同文件 `:110`、`:141`）。

**未连接真实 Telegram，没有启动 polling、发送用户消息或验证真实气泡/网络延迟/业务写入。** 既有测试采用注入服务（`apps/bot/src/lib/guide.test.ts:64`）；I09/I10 为当前源码证据，不称为现场复现。

## 按优先级排列的问题

**P0：未发现有证据支持的 P0。** 工作量估计：S≈半天到一天，M≈2–4 天，L≈一周以上；不含等待发布/审批。

### I03 · P1 · 修正后的 seed 内容没有迁移到返回用户

- **症状/影响：**新包已包含 Minami-Aoyama，实际详情仍为 Roppongi 6-1-20。用户按文字地址和地图坐标可能得到不同目的地。样例标签已补齐，但不能解决资料版本冲突；本轮没有外部认证店铺真实信息。
- **证据：**`03_detail_zh.png`、`13_detail_en.png`；`logs/bundled-aoyama.json`、`logs/build-identity.json`；`apps/ios/SoloCompass/Resources/JSON/seed_experiences.json:1908`；`apps/ios/SoloCompass/Persistence/ExperienceRepository.swift:41`、`:47`、`:49`、`:59`。正常路径已导入就跳过，覆盖旧记录仅 Debug force 路径。
- **建议：**在 `ExperienceRepository.swift` 做 catalog/记录版本驱动的内容迁移，更新 seed 拥有的字段，保留收藏、笔记和用户创建记录；加入旧库 → 新包普通启动的升级测试，比较地址/坐标/步骤及用户数据。不要要求重装或用 Debug 参数掩盖。
- **工作量 M；验收：**返回用户与新装用户看到一致的新资料，收藏和个人内容不丢，所有出发入口仍保留样例状态。

### I07 · P2 · 离线保留已修，但新请求最终失败仍清空旧结果

- **症状/影响：**已有 5 条 → 断网改为 Walk after rain → 旧列表保留 → 重连且 nearby 503 → 0 条，只剩通用错误。弱网旅客刚才可看的备选在失败后消失。同样的问题可在在线换 intent 后直接 503 复现。
- **证据：**`web/offline-new-query.png` → `web/reconnect-503.png`；另一条路径 `web/refresh-failure.png`；`logs/web-offline-edges.json`、`logs/web-refresh-failure.txt`。`apps/web/src/lib/use-nearby.ts:47`、`:54` 只有 placeholderData；`apps/web/src/app/app/page.tsx:66` 将无 data 转空数组，`:267`、`:273` 的“previous results”分支依赖 results 非空。
- **建议：**在 `use-nearby.ts` / `app/app/page.tsx` 显式保留最后成功的结果及其查询归属，新 query 终止失败也不释放；`NearbySheet.tsx` 同时显示旧结果来源、新请求失败/可重试，防止误认成新答案。成功加载真实空结果时应按新结果展示空态。增加“离线→重连503→重试成功”与“在线换 query 503”端到端断言。
- **工作量 S–M；验收：**待联网、重试耗尽、恢复后的结果归属始终清楚，失败不丢旧候选；无历史结果时明确说明无离线结果。

### I02 · P2 · “现在去”仍按设备时间，下一适用日和中文时间备注不足

- **症状/影响：**东京详情使用与设备一致的 13:56，标为 Suggested local times，并作现在适合出发的判断。英文列出 weekday quiet-hours note，中文只剩 10:00–22:00。跨时区或受星期/季节限制的体验可能给出错误的现在/明天判断。
- **证据：**`03_detail_zh.png` 对比 `13_detail_en.png`。`apps/ios/SoloCompass/Views/CompanionHome/CompanionPlaceSheet.swift:324`、`:325` 未设地点时区，`:358`、`:363` 省略非中文 note；`apps/ios/SoloCompass/Services/NowScore/BestTimesSignal.swift:43` 使用 Calendar.current。`apps/ios/SoloCompass/Models/Experience.swift:921`、`:932`、`:956`、`:966`、`:972` 在今日无适用窗口时回退全池，再仅按小时决定明天。
- **证据强度：**本轮实看了中英文差异；时区与下一适用日为当前代码确认的算法边界，**未调设备日期实测周末、季节、跨午夜分支**，不把可能错误写成本轮全覆盖复现。
- **建议：**`Experience.swift`、`BestTimesSignal.swift`、`CompanionPlaceSheet.swift` 共用可注入 clock/calendar 的地点时间服务，按 IANA 时区搜索下一个实际适用日期；缺时区时明确按设备时间。为内置 note 提供审核译文和星期/季节条件；普通字号的长备注也改为纵向行，避免右列拥挤。
- **工作量 M；验收：**跨时区、周末/工作日、季节、跨午夜、多窗口与结束边界，中英文输出一致。

### I04 · P2 · 中文营销入口到执行工具仍突然切英语

- **症状/影响：**中文旅客点“打开网页地图”，后续列表、详情、离线/错误都为英语。品牌名一致，但真正行动阶段语言断裂；Bot 主路径同样固定英语。
- **证据：**`web/zh-hero.png`、`web/zh-to-app.png`、`web/experience-detail.png`；`apps/web/src/components/marketing/sections.tsx:136` 固定 `/app`；`apps/web/src/components/NearbySheet.tsx:118`；`apps/bot/src/lib/guide.ts:13`、`:29`。
- **建议：**CTA 传 locale；`apps/web/src/app/app/page.tsx`、`NearbySheet.tsx` 和详情/错误组件共用 en/zh 字典且刷新保留。Bot 按 language_code 默认并允许切换；先完成起点→推荐→详情→反馈主路径。
- **工作量 M；验收：**`/zh → app → 详情 → 保存失败 → 返回/刷新` 持续中文，Bot 另做真实 Telegram 验收。

### I09 · P2 · Bot 的完成/举报是分析反馈，回执先于确认

- **症状/影响：**Did it / Report 给感谢回执，然后 track；没有可读回的到访记录、举报原因或处理状态。用户容易把它理解为与 Web 足迹相同的完成动作；分析服务失败也不影响已发回执。
- **证据：**`apps/bot/src/lib/guide.ts:145`、`:148`；`apps/bot/src/conversation.ts:220`、`:226`、`:243`；`apps/bot/src/lib/analytics.ts:62`、`:68`。无 key 时只有 stdout，fetch 未核对 HTTP 成功状态。未在 Telegram 现场测试。
- **建议：**在 `conversation.ts` / `guide.ts` 区分“样例反馈”和“保存到访”；若承诺保存，接业务写入并成功后回执。举报先收原因、给状态与失败重试。明确跨端是否同一记录。
- **工作量 M；验收：**成功可读回，写入失败不假报完成，关闭分析不应关闭用户主动提交的业务反馈。

### I10 · P2 · Bot 的退出分析偏好随进程重启失效

- **症状/影响：**文案诚实写 until bot restarts，但用户不能掌握部署重启时间；隐私选择没有稳定期限。未声称本轮看到真实账号重新被跟踪。
- **证据：**`apps/bot/src/lib/analytics.ts:33`、`:39` 的进程内 Set；`apps/bot/src/conversation.ts:96`、`:111`。
- **建议：**在 `analytics.ts` 引入最小持久偏好存储；读取失败不默认恢复分析；`/privacy` 显示当前状态。用进程重启级测试验证，不只测同一内存实例。
- **工作量 M；验收：**opt-out → 重启 → 请求仍不跟踪，Telegram 实测确认文案与真实行为一致。

## Top 3 highest-leverage moves

1. **把资料升级与时间正确性放在视觉继续打磨之前。** 先修 I03 的返回用户迁移，再修 I02 的地点时区/下一适用日，直接影响核心旅程和信任两大权重。验收必须带旧库，不以重装通过替代。证据：`03_detail_zh.png`、`13_detail_en.png`。
2. **完成“失败仍能继续”的最后一段。** I05/I06 已实看通过对应承诺，不要重复实现；重点补 I07 的终止失败后旧结果保存，并补回归测试。随后在可用真实后端验证登录后续跑、到访写入读回。证据：`07_chat_relaunch.png`、`04_map_accessibility_xxxl.png`、`web/reconnect-503.png`、`web/checkin-result.png`。
3. **贯通中文行动链，同时给 Bot 明确业务语义。** 优先 `/zh → app` 的主路径与错误文案，再做 I09/I10 的业务反馈与持久隐私偏好。否则落地页再精致，也只能改善开始前的印象。证据：`web/zh-to-app.png`；`apps/bot/src/conversation.ts:220`、`:111`。

## 可复核命令与收尾

脚本均保留在本目录，日志位于 `logs/`。关键执行如下；原生 `/usr/bin/xcodebuild` 和 simctl 均在已取得的共享会话期间运行：

```sh
hostname
xcrun simctl list devices available
dev-storage-guard resources
dev-storage-guard audit
dev-ios-session run --reason ux-eval-r4 -- bash -c 'printf "SESSION_READY %s\n" "$IOS_SIMULATOR_ID"; while test ! -f /tmp/ux-loop/round_4/session-release; do sleep 2; done'
# apps/ios 下，复用暖缓存
export IOS_DERIVED_DATA_PATH="$(cat /tmp/uxloop_derived)"
/usr/bin/xcodebuild build -project SoloCompass.xcodeproj -scheme SoloCompass -configuration Debug -destination 'platform=iOS Simulator,id=02B4F0C1-A92F-469D-9DCC-5ED13F119507' -derivedDataPath "$IOS_DERIVED_DATA_PATH"
/usr/bin/xcodebuild test -project SoloCompass.xcodeproj -scheme SoloCompass -configuration Debug -destination 'platform=iOS Simulator,id=02B4F0C1-A92F-469D-9DCC-5ED13F119507' -derivedDataPath "$IOS_DERIVED_DATA_PATH" -resultBundlePath /tmp/ux-loop/round_4/FocusedTests.xcresult -only-testing:SoloCompassTests/CompanionHomeStoreTests/testAuthenticationFailureKeepsMessageAndSurfacesAccountAction -only-testing:SoloCompassTests/CompanionPlacePresentationTests -only-testing:SoloCompassTests/CompanionMapRefinementTests -parallel-testing-enabled NO
pnpm --filter @solo-compass/bot test
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_4/playwright.config.ts
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_4/map-playwright.config.ts
pnpm --filter @solo-compass/web exec vitest run src/lib/checkin-state.test.ts src/lib/detail-resolution.test.ts src/lib/solo-score-label.test.ts src/lib/guide-hours.test.ts
node /tmp/ux-loop/round_4/web-eval.cjs
node /tmp/ux-loop/round_4/web-journey.cjs
node /tmp/ux-loop/round_4/web-states.cjs
node /tmp/ux-loop/round_4/web-refresh-failure.cjs
node /tmp/ux-loop/round_4/web-offline-edges.cjs
node /tmp/ux-loop/round_4/web-no-cache.cjs
node /tmp/ux-loop/round_4/web-voice.cjs
node /tmp/ux-loop/round_4/web-trust.cjs
```

收尾恢复中文/dark/large，重置本轮麦克风权限、取消本轮收藏、普通启动地图，保留旧聊天/行程/路线与共享模拟器。共享会话已释放；没有停止原有 Web 服务。Git 前后均干净，HEAD 未变，见 `logs/git-before.txt`、`logs/git-after.txt`、`logs/head-before.txt`、`logs/head-after.txt`。没有 PR、commit 或发布操作。

SCORE: 79
