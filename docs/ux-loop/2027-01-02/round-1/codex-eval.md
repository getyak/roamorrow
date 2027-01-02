# Roamorrow — Independent UX Evaluation · Round 1

**整体体验：67 / 100。** 这里评的是本轮实际可运行的产品，而非概念图，也不是测试通过率。网页解释了“找一个附近体验”的价值，iOS 的筛选、收藏、导航入口已能操作；但 iOS 默认首页把足迹回忆放在探索之前，地点详情遗漏决策所需的时间信息，三个端对样例、语言和完成动作的表达不一致。证据及对应扣分见 I01–I10。

评估日期：2027-01-02，约 04:31–04:49 UTC（约 18 分钟）。仓库 `/Users/cubxxw/data/solo-compass`，分支 `codex/ux-loop-20270102`，HEAD `77b76a1dea97d7ff2b4765a61c43d520dbb4207d`。本报告的 `apps/...:行号` 均相对此仓库。截图目录为 `/tmp/ux-loop/round_1/screenshots/`。

## 评分

分数是独立评估判断，不是统计用户研究。未执行的能力不记作已通过，也不直接当作已确认缺陷。加权值为 **66.65，四舍五入 67**。

| 维度                             | 分数 | 权重 | 证据与扣分依据                                                                                                                                                                                                                                                                               |
| -------------------------------- | ---: | ---: | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 首次理解与引导（iOS + web）      |   64 |  15% | 网页有明确体验承诺与主按钮；iOS 首次流程先解释数据使用、再登录，游客进入的首页突出自动回忆。截图 `web/zh-hero.png`、`20_first_run_terms.png`、`04_onboarding_zh.png`、`14_home_en_light.png`；I01、I05。                                                                                     |
| 地图核心链路：发现 → 理解 → 行动 |   62 |  25% | 真实走通筛选、详情、收藏并找回；详情未直接显示已有 `bestTimes` / `durationMinutes`，网页本地仅能浏览样例。截图 `07_map_filters.png`、`08_filter_empty.png`、`09_place_detail.png`、`11_saved_place.png`、`web/experience-detail.png`；I01、I02、E01。                                        |
| 视觉工艺与层级                   |   80 |  15% | 网页标题、卡片与固定导航按钮层级清楚；原生明暗主题、卡片留白一致。扣分集中于 iOS 首页主动作偏离探索，以及大字号下结果被辅助操作挤出首屏。截图 `web/zh-hero.png`、`09_place_detail.png`、`16_map_dark_en.png`、`15_map_accessibility_xxxl.png`；I01、I06。                                    |
| 文案、信任与本地化               |   65 |  15% | 存在来源、样例、距离估算及语音拒绝说明；仍有 fixture 被称为精选、样例报告数、中文入口跳到英文应用、访客登录提示晚到。截图 `17_source_fixture.png`、`web/checkin-result.png`、`web/zh-to-app.png`、`13_guest_chat_voice_denied.png`；I03–I05、I08。                                           |
| 无障碍                           |   73 |  10% | 原生筛选有已选状态和清除入口，收藏按钮标签随状态变化；网页键盘/焦点及 200% 字号测试通过。原生最大辅助字号首屏无结果，详情主动作需继续滚动。截图 `08_filter_empty.png`、`10_detail_accessibility_xxxl.png`、`15_map_accessibility_xxxl.png`；I06。未完成实际 VoiceOver 听读，不声称全面通过。 |
| 跨端一致性                       |   55 |  10% | Web 主打附近体验，iOS 默认足迹回忆，bot 是英语清迈 demo；web 的完成记录、iOS 收藏、bot “Did it”语义不同。截图 `14_home_en_light.png`、`web/app-390.png`；`apps/bot/src/lib/guide.ts:13`、`:141`，`apps/bot/src/conversation.ts:220`；I01、I04、I09、I10。                                    |
| 工程体验风险                     |   70 |  10% | 筛选空态、语音拒绝、网页失败提示有退路；离线换请求清空列表却声称显示已加载内容，登录失败类型在重启后退化为普通重试。截图 `web/offline.png`、`web/online-recovery.png`、`13_guest_chat_voice_denied.png`、`19_chat_after_relaunch.png`；I05、I07。性能数据仅为暖机本地 dev，不外推线上。      |

## 实际执行及边界

### 环境与改动控制

- 主机 `smile-m4-minideMac-mini.local`；iPhone 17 Pro，iOS 26.5；UDID `02B4F0C1-A92F-469D-9DCC-5ED13F119507`。
- 使用 `dev-ios-session run --reason ux-eval -- bash -c '...; exec bash --noprofile --norc'` 持续持有共享会话；所有 simctl 操作在这一个会话中执行，原生窗口操作绑定同一设备。
- 复用已有 Debug App，未运行 xcodegen、编译或 XCTest。已安装 App 为 **1.1.0 (2)**，其主可执行文件和 `SoloCompass.debug.dylib` 的 SHA256 均与指定暖构建一致。证据：`logs/build-identity.json`。这验证了暖构建一致性，**没有独立证明二进制恰好由当前 HEAD 无脏文件构建**。
- 未修改任何 tracked 文件，未提交。开始即存在的 `apps/ios/SoloCompass.xcodeproj/project.pbxproj` 修改（4 增 4 删）及未跟踪的 `apps/web/AGENTS.md` 保留；结束状态见 `logs/git-status-current.txt`。
- 收尾恢复原来的深色主题、`large` 字号和中文普通启动，确认首页截图 `21_restored_home.png`；撤销测试收藏，恢复原有草稿，重置本轮拒绝的麦克风权限。共享模拟器保持开机。
- 复用已有 4300 端口服务，没有启动或停止用户的服务。未安装 Node 依赖或浏览器；使用已安装 Google Chrome，由 Playwright 启动隔离无头会话。
- 资源检查显示约 18–19 GiB 空闲、较高 swap；因此复用构建，只做 UI、浏览器及轻量测试，不启动重编译。

### iOS：真实操作

| 路径                | 实际结果                                                                                                                              | 截图                                                                 |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| 返回用户冷启动      | 默认进入绘本足迹首页；有之前已有的下一站                                                                                              | `01_returning_zh.png`                                                |
| 首次条款页          | 用临时启动参数 `-SoloCompass.hasAcceptedTerms NO` 显示并检查；未接受新的条款                                                          | `20_first_run_terms.png`                                             |
| 首次账号页 / 游客   | `-forceOnboarding`，中英文均检查；实际点击“先在本机使用”进入首页                                                                      | `04_onboarding_zh.png`、`18_onboarding_en.png`                       |
| 搜索入口 → 标准地图 | 点击搜索图标后进入东京标准地图                                                                                                        | `07_map_filters.png`                                                 |
| 筛选 → 空态 → 恢复  | 咖啡筛选 0 条；“清除筛选”恢复 3 条                                                                                                    | `08_filter_empty.png`                                                |
| 选体验 → 详情       | 打开 Aoyama Book Center；检查摘要、地址、步行导航按钮及来源/原文披露                                                                  | `09_place_detail.png`、`17_source_fixture.png`                       |
| 收藏 → 找回 → 撤销  | 点击收藏，列表显示 1 条，标签变为取消收藏；随后撤销本轮收藏                                                                           | `11_saved_place.png`                                                 |
| 行程                | 打开已有行程列表及明确标注只读的日本示例；没有新建真实行程或发邀约                                                                    | `12_trip_preview.png`                                                |
| 旅伴 / 错误         | 访客提交后出现登录提示；重启后同条消息显示普通失败与重试                                                                              | `13_guest_chat_voice_denied.png`、`19_chat_after_relaunch.png`       |
| 语音                | 点击录音，见启动反馈和麦克风请求；拒绝后可继续打字/选择音频；最后重置本次麦克风权限到未决定状态                                       | `13_guest_chat_voice_denied.png`                                     |
| 明暗主题 / 英文     | 检查 light、dark；`-AppleLanguages '(en)' -AppleLocale en_US`，并补充临时 `-SoloCompass.LanguageOverride en` 避免既有中文偏好影响比较 | `14_home_en_light.png`、`16_map_dark_en.png`、`18_onboarding_en.png` |
| Dynamic Type        | `accessibility-extra-extra-extra-large` 检查详情和地图，再恢复原来的 `large`                                                          | `10_detail_accessibility_xxxl.png`、`15_map_accessibility_xxxl.png`  |

**边界与操作异常：**没有卸载 App、清空 Keychain 或清除既有测试数据。因此是“真实首次页面重开 + 既有数据上的游客流程”，**不是全新安装验收**。既有下一站、旧会话和旧行程不能当作产品自动伪造内容。XcodeBuildMCP / AXe 的初始点按返回成功但界面不动，改用 Simulator 原生 AX 操作后路径正常；这些失败没有计入产品缺陷。初始 `02_search_zh.png`、`03_search_open.png`、`06_guest_home.png` 是未成功切换时的截图，不用作成功路径证据。

会话控件 AX `setValue` 一度只改变显示值，实际提交的是原有无敏感测试草稿 **“A quiet reading spot.”**，不是拟输入的长请求。之后用粘贴恢复原草稿，并只读检查草稿文件确认一致。本轮留下一条访客本地测试消息；没有获得 AI 回复或完成真实登录。截图中旧的 12 月消息不是本轮发送。未对该输入工具行为作产品缺陷结论。

未验证：登录后真实模型响应、多人聊天/邀约送达、语音识别成功率、外部地图实际到达路线、全新安装权限全流程、iPad、真机、实际 VoiceOver 听读、断网重启后的完整原生缓存行为。

### Web：真实服务 + 独立标注的 fixture 回归

- 真实访问 `/`、`/zh`、`/app`、`/mobile-preview`，分别 1280×800、390×844；全部返回 200，本次 DOM 宽度检查无整页水平溢出。页面文字、链接、错误和宽度见 `logs/web-observations.json`。所有对应截图都已打开目视检查。
- 点击中文落地页主按钮 → 英文 `/app` → 展开样例列表 → 详情，检查实际导航链接。脚本 `web-journey.cjs`，记录 `logs/web-journey.json`。
- Ask 输入真实请求，页面明确告知未使用 AI 排序；离线后提交不同请求，再联网，观察列表恢复；检查足迹空态。脚本 `web-states.cjs`，记录 `logs/web-states.json`。
- 网页语音按钮实测返回麦克风拒绝提示，输入框仍保留 `Keep this draft`。截图 `web/web-voice-denied.png`，记录 `logs/web-voice.json`。首次脚本误用大小写敏感的按钮匹配超时，改用实际无障碍名称 `Start voice input` 后通过；不计作产品故障。
- 对样例点击 `I did this`，显示保存失败并保留评分，**没有假成功**。截图 `web/checkin-result.png`；`logs/web-actions.json`。未声称成功保存真实完成记录。
- 落地页现有评分：**100/100，1 项通过**，本地暖页面 LCP 164ms；见 `landing-report/score.md`、`logs/landing-test.log`。该指标不能代表公网、冷缓存或真机性能。
- 现有 `map-first.spec.ts`：**19 通过、1 失败（1.9 分钟）**。这是拦截 API 的 fixture 回归，不能冒充真实后端验收。覆盖 320/390/1280 宽度、键盘焦点、200% 文字、定位拒绝、空状态等。失败是空状态“Try again”被 `<nextjs-portal>` 拦截点按；`logs/map-first-tests.log` 和 `test-results/map-first-Map-first-experi-aa2c5-in-usable-without-expanding/empty-390.png`。没有证据表明生产构建同样被挡，不按线上 P1 上报。
- 为避免原评分脚本在 repo 写 `e2e/report`，将现有 spec 复制到本报告目录，只修改 import、输出目录和 Chrome executablePath；测试断言不变。执行命令：

```sh
pnpm --filter @solo-compass/bot test
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_1/playwright.config.ts
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_1/map-playwright.config.ts
node /tmp/ux-loop/round_1/web-eval.cjs
node /tmp/ux-loop/round_1/web-journey.cjs
node /tmp/ux-loop/round_1/web-states.cjs
node /tmp/ux-loop/round_1/web-actions.cjs
node /tmp/ux-loop/round_1/web-voice.cjs
```

**E01，本地环境限制，不等于线上故障：**`/app` 底图不可用、列表是开发样例、Ask 未调用排序、check-in 保存失败，均有可见说明。证据 `web/app-390.png`、`web/ask-result.png`、`web/checkin-result.png`；`apps/web/src/lib/dev-fallback.ts:1`、`:68`，`apps/web/src/components/MapView.tsx:77`、`:91`。这些约束限制本轮“真实出行价值”的评分可信范围；下一轮应提供同一环境中的可用底图/数据源/测试后端，再复测真实发现与完成链路。不要通过隐藏样例警告提高分数。

### Telegram bot

`pnpm --filter @solo-compass/bot test`：**11 测试通过、0 失败**，包括公共起点、详情地图、语音长度、群聊边界、重置后忽略迟到回复、空结果与失败恢复、Markdown 和日志处理。日志 `logs/bot-tests.log`。测试使用注入服务，源码依据 `apps/bot/src/lib/guide.test.ts:64`。

评估了 `/start`、`/nearby`、位置/Old City、文本/语音、详情、地图、Did it/Skip/Report、`/reset`、`/privacy`、`/optout` 的代码与文案。没有启动 bot polling、没有连接 Telegram 真实账号或发真实 Telegram 消息；bot 的延迟、实际气泡、按钮拥挤和真语音转录均未验证。不会用代码走查冒充 Telegram 现场测试。

## 问题优先级

P0：本轮没有证据支持 P0；这不是完整安全或可靠性认证。S≈半天到一天，M≈2–4 天，L≈一周以上，均为粗估。

### I01 · P1 · iOS 默认首页让“找附近体验”成为隐藏操作

- **现象 / 影响：**冷启动、游客完成账号页后，首屏是京都示例足迹地图、“开启自动回忆”、今天/7 天/30 天和空足迹。探索入口是无文字的放大镜，标准地图在菜单里。第一次到陌生城市的人很难从首屏判断怎样找到当下可做的体验；与 web 的“现在，去哪里走走？”承诺不一致。
- **证据：**`14_home_en_light.png`、`01_returning_zh.png`、`web/zh-hero.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionHomeView.swift:21` 默认 `illustrated = true`，`:509` 选择 Atlas；`AtlasHome.swift:275` 的主要文字按钮用于回忆，`:302` 是搜索图标，`:317` 才是标准地图菜单。
- **建议 / 文件：**没有足迹的新用户优先显示真实探索地图及“选择城市 / 查看附近体验”的明确文字入口；没有定位授权时提供手动城市，样例状态就地标注。绘本回忆仍可保留为明确入口。改 `CompanionHomeView.swift`、`AtlasHome.swift`，不要增加全新的导航体系。
- **工作量 / 验收：**M。游客无需打开“更多”或猜图标，即能在首屏看到探索入口和至少一个体验，或有明确解释的真实空态。

### I02 · P1 · 地点详情缺少决定“现在是否值得去”的信息

- **现象 / 影响：**打开书店后显示名称、摘要、直线距离和地址，紧接步行导航与同行邀约；已有的建议时间、停留时长未呈现。到达步骤和不便事项藏在原文折叠中。用户需要自己拼凑是否适合剩余一小时、几点去、有什么限制。
- **证据：**`09_place_detail.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionPlaceSheet.swift:73`、`:263`、`:292`；对应数据 `apps/ios/SoloCompass/Resources/JSON/seed_experiences.json:1913` 有 10–22 点建议时段、`:1920` 有 45–180 分钟，`:1924` 有步骤。原文列表也没有纳入 `bestTimes` / `durationMinutes`。
- **建议 / 文件：**在 `CompanionPlaceSheet.swift` 的导航按钮之前显示“做什么 / 预计停留 / 建议当地时段 / 出发前须知”，保留“资料标注、非实时营业”的限制说明。把同行邀约降为次要操作；不要把建议时段包装为实时营业状态。卡片首层也显示一条最关键时间信息。
- **工作量 / 验收：**M。无需展开原文就能回答“做什么、要多久、什么时候合适、有何限制”，中英文都可读；最大辅助字号下仍能顺序读取和导航。

### I03 · P1 · iOS 出行资料混入评估 fixture，且文字内部存在地点冲突

- **现象 / 影响：**地图列表称 Aoyama 为“精选 / Curated”；展开来源才看见 `curator: rubric fixture`。该条原文说 Omotesando，地址却写 Roppongi。**未外部核验真实地址，不能宣布哪个字段正确**，但内部不一致已足以阻止把它作为可靠出行建议。
- **证据：**`11_saved_place.png`、`16_map_dark_en.png`、`17_source_fixture.png`、`09_place_detail.png`；`seed_experiences.json:1903`、`:1908`、`:1927`、`:1964`，其 `:1978` 还存有 trusted reporter / active reports 的说法。`CompanionPlacePresentation.swift:85`、`:106` 使用来源类型回落到 curated 标签。
- **建议 / 文件：**给 bundle 样例引入明确的 demo/验证状态，或把测试 fixture 移出实际用户默认可见数据；核对坐标、地址与来源同一实体后再推荐。修改 `Resources/JSON/seed_experiences.json` 的数据生成/校验及 `CompanionPlacePresentation.swift` 的标签逻辑；若引入 schema 字段，保持 TS/Swift 一致。不能只把“rubric fixture”换成好听的来源名。
- **工作量 / 验收：**M（全量数据复核另计）。任何可导航的样例在卡片第一层明确标注；无虚构报告数/实地验证；本条地址、坐标、原文统一并留真实来源。

### I04 · P2 · 中文落地页进入英文工具，bot 也没有语言延续

- **现象 / 影响：**真实点击 `/zh` 的“打开网页地图”后进入英语 `/app`，包括错误提示和详情。中文读者在承诺页理解产品后，恰在执行阶段失去语言支持。bot 起点、选项、异常固定为英文。
- **证据：**`web/zh-hero.png` → `web/zh-to-app.png`；`apps/web/src/components/marketing/sections.tsx:136` 固定 `/app`，`apps/web/src/components/NearbySheet.tsx:118`、`VoiceIntent.tsx:245` 固定英文；`apps/bot/src/lib/guide.ts:13`、`:29`、`:37`。另有预览内部小问题：`apps/web/src/app/mobile-preview/page.tsx:279` 未传 lang，DOM 在英文预览含中文地图说明（`logs/web-observations.json`）。
- **建议 / 文件：**主 CTA 携带 locale；`/app` 的卡片、状态、导航、错误共用 en/zh 文案；bot 首次沿 Telegram language_code 默认，可显式切换并记住。先保证主流程和错误消息，再做营销长文统一。
- **工作量 / 验收：**M。`/zh → /app → 详情 → 失败恢复` 全链路保持中文；返回不丢语言。

### I05 · P2 · 访客直到发送后才知道需登录，重启又丢失明确恢复动作

- **现象 / 影响：**访客能进入消息输入和发送，提交后才出现“登录后可以提问”。重新启动同条消息变成普通“Companion couldn’t reply / Retry”，登录入口提示消失，容易让人重复重试。
- **证据：**`13_guest_chat_voice_denied.png` 与 `19_chat_after_relaunch.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionHomeView.swift:624` 只按运行时 notice 呈现登录提示；`Services/CompanionHomeStore.swift:150` 的 Snapshot 未保存 notice；`:2100` 明确区分 authenticationRequired。
- **建议 / 文件：**访客输入前说明回复需要登录，同时允许保留草稿；为消息持久化可恢复的阻塞原因，重启后显示“登录继续”，而不是普通重试。改 `CompanionHomeView.swift`、`CompanionHomeStore.swift` 和消息状态模型。
- **工作量 / 验收：**M。发问→需登录→冷启动，原因和正确恢复动作保持一致；草稿不丢。

### I06 · P2 · 大辅助字号下，地图面板首屏只有控件，没有体验

- **现象 / 影响：**最大辅助字号时，Nearby 标题、咖啡筛选、Ask about this area 和既有下一站占满面板，第一条结果在屏幕下方。不是“字体没有放大”，而是放大后任务层级未调整。详情也是长标题和摘要先占满一屏，导航需向下寻找。
- **证据：**`15_map_accessibility_xxxl.png`、`10_detail_accessibility_xxxl.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionNearbyView.swift:1336`、`:1438`、`:1449` 将辅助操作排在结果前；`CompanionMapPanel.swift:19`、`:43`。面板确实有滚动容器，**未证明结果不可滚动到达**。
- **建议 / 文件：**辅助字号下将筛选折叠为摘要，Ask/已有路线移到结果之后或独立入口，允许结果面板接近全屏；详情保留可达的主要行动。改上述三个文件，保留字号放大，不用缩小字体掩盖问题。
- **工作量 / 验收：**M。最大辅助字号中打开列表能看到至少一条结果或其明确开头，筛选和导航仍可操作；补 VoiceOver 实机听读。

### I07 · P2 · 网页离线改请求后丢失列表，提示却说显示已加载内容

- **现象 / 影响：**已加载 5 条样例，离线后把请求从 quiet coffee 改成 short walk，列表清空，仍说“Showing what already loaded”。旅行网络差时，用户失去刚才可看的候选，又看不到“回到上一组”的恢复动作。联网后恢复正常。
- **证据：**`web/ask-result.png`、`web/offline.png`、`web/online-recovery.png`；`apps/web/src/lib/use-nearby.ts:47` 以 intent 改 query key，没有保持前一数据；`apps/web/src/app/app/page.tsx:66` 空 data 回落空数组；`NearbySheet.tsx:116` 无条件使用同一句离线文案。
- **建议 / 文件：**离线保留上一组结果并标明“不匹配新请求，等待联网”；无缓存则明确“此请求没有离线结果”，提供返回上一请求。不要把旧结果冒充新请求答案。
- **工作量 / 验收：**S–M。离线改词、回到旧词、联网均有准确状态，候选与请求来源明确。

### I08 · P2 · Web 样例显示真实报告数和实地来源的外观

- **现象 / 影响：**虽然顶部正确写了 sample，往下仍出现“8.6 / 10 · based on 12 reports”“Field Visit”，再往下才解释是 dev fixture。示例和真实证据的外观过于接近；全部卡片同时“may be gone”也无法帮助选一个。
- **证据：**`web/checkin-result.png`、`web/app-1280.png`；`apps/web/src/lib/dev-fallback.ts:48`、`:59`、`:61`；`apps/web/src/components/ExperienceSheet.tsx:217` 未根据 sampleMode 改报告数表述。
- **建议 / 文件：**在 sampleMode 下显示“示例评分 / 非真实报告”，不要展示捏造的报告数量或 field-visit 可信度；用“未核验的示例”而非按过期样例日期推导真实地点可能消失。修改 `dev-fallback.ts`、`ExperienceSheet.tsx`、`NearbySheet.tsx`。
- **工作量 / 验收：**S。截取详情任意可信度片段，仍能识别是样例。

### I09 · P2 · Bot 的完成/举报只是分析事件，文案容易被理解为业务回执

- **现象 / 影响：**“Did it”和“Report an issue”给感谢提示，实际路径只 track analytics；没有完成记录、问题详情采集或处理状态。与 web 的 footprint、iOS 的行程/收藏不能形成同一行为预期。此项是代码证据，非 Telegram 现场复现。
- **证据：**`apps/bot/src/lib/guide.ts:141`；`apps/bot/src/conversation.ts:220`、`:243`；`apps/bot/src/lib/analytics.ts:62`、`:68`（无 key 时仅 stdout，fetch 未检查响应状态）。
- **建议 / 文件：**先明确“发送反馈”与“保存我的到访”的区别。若按钮承诺完成记录，使用有成功/失败回执的业务写入；举报先收原因，再确认已受理。无后端时明确“仅本次 demo 反馈”。
- **工作量 / 验收：**M。写入失败不显示成功；跨端完成记录要么可读回，要么明确彼此独立。

### I10 · P2 · Bot 的 opt-out 随服务重启失效

- **现象 / 影响：**文案诚实说明“until the bot restarts”，但服务何时重启对用户不可见；旅途中一次选择退出分析，不应依赖运维重启时间。此项是代码风险，未做真实重启测试。
- **证据：**`apps/bot/src/lib/analytics.ts:33`–`:40` 内存 Set；`apps/bot/src/conversation.ts:105`–`:114`。会话起点也只在内存中（`apps/bot/src/session.ts:10`），但隐私偏好比临时搜索状态更需要稳定。
- **建议 / 文件：**将 opt-out 作为最小化的持久偏好保存；故障时避免悄悄恢复跟踪，`/privacy` 可查询当前状态。修改 `analytics.ts` 和偏好存储，不需要保存原始定位来实现。
- **工作量 / 验收：**M。选择退出→重启→继续使用，偏好仍有效。

## Top 3 highest-leverage moves

1. **让“选城市 → 找体验”成为原生首屏的主路径。**处理 I01，沿用已有标准地图和筛选，不先重画整套 UI。验收是首次用户无需猜图标就能看见可做的事。预计最直接改善首次理解与 25% 权重的核心旅程。
2. **重做详情的信息顺序，同时清理 fixture 的信任表述。**把时间、时长、步骤、不便与资料状态放到行动之前；修复 I02 / I03 / I08。不是增加更多文字，而是让现有事实能够支持一次可靠选择。
3. **补齐执行阶段的语言与失败恢复连续性。**优先 `/zh → /app`、访客登录恢复和离线旧结果，处理 I04 / I05 / I07；随后统一 bot 的完成/反馈语义。避免用户在已投入输入或选择后才发现能力边界。

下一轮应复测同一组截图状态，加一条真正可用的数据源与登录后 AI 链路；不能仅靠落地页 100 分或 fixture 测试通过宣布体验已经完成。

SCORE: 67
