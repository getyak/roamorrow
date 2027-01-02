# Roamorrow — Independent UX Evaluation · Round 2

**整体体验：71 / 100，比上一轮 67 分提高 4 分。** 新增出行信息卡和样例说明在已安装 App、真实本地网页中均可见，不是仅凭 diff 判定。改善集中在“理解一个体验”；首次用户如何开始探索、中文用户如何连续完成操作、失败后如何继续，仍是主要失分来源。I02 从 P1 降为 P2；I03、I08 部分修复；其他问题的本轮复核状态如下。

评估日期：2027-01-02。仓库 `/Users/cubxxw/data/solo-compass`，分支 `codex/ux-loop-20270102`，HEAD `efe8c82d3dd85d59da2b16354249d7401a409f1e`。这是限时独立体验评估，不是全面发布认证。本文 `apps/...:行号` 相对此仓库；截图路径相对 `/tmp/ux-loop/round_2/screenshots/`，日志路径相对本报告目录。上一轮报告只用于问题编号和对照，不作为本轮已经执行的证据。

## 评分

分数为有证据约束的体验判断，不是用户研究统计或测试通过率。加权值 **71.15，四舍五入 71**。环境限制会限制这套可运行版本展示出的出行价值，但不据此宣称线上产品同样故障。

| 维度                             | 分数 | 权重 | 本轮证据与扣分依据                                                                                                                                                                                                                                                                        |
| -------------------------------- | ---: | ---: | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 首次理解与引导（iOS + web）      |   64 |  15% | 网页明确解释附近体验；iOS 游客进入后仍以自动回忆为主要文字按钮、探索为图标。`11_onboarding_zh.png`、`12_guest_home_zh.png`、`07_home_en_light.png`、`web/zh-hero.png`；I01、I04。                                                                                                         |
| 地图核心链路：发现 → 理解 → 行动 |   72 |  25% | 走通筛选、清除、打开详情、收藏及重启找回；时间与时长现在在导航前可读。中文须知仍只剩数量提示，地图点选小卡缺少样例提醒，数据内部地址冲突未修。`04_detail_zh_dark.png`、`10_detail_en_light.png`、`17_saved_sample_zh.png`、`03_map_selected_sample.png`；I02、I03、E01。                  |
| 视觉工艺与层级                   |   80 |  15% | 网页桌面/手机层级清晰，详情导航固定可达；原生标准字号明暗主题没有在新增卡片处观察到重叠。首页任务重心和辅助字号的长页面仍拖累操作。`web/home-1280.png`、`web/zh-hero.png`、`web/sample-trust-390.png`、`04_detail_zh_dark.png`、`06_visit_fit_accessibility_xxxl.png`；I01、I06。         |
| 文案、信任与本地化               |   77 |  15% | 原生列表与来源、网页评分/Confidence/Sources 已明确是样例；仍有未标样例的小卡、样例列表的“may be gone”和 `/zh → /app` 断层。`05_sample_source_zh.png`、`08_map_list_sample_en.png`、`17_saved_sample_zh.png`、`web/sample-trust-1280.png`、`web/zh-to-app.png`；I03、I04、I08。            |
| 无障碍                           |   72 |  10% | AX 可读筛选选中态、收藏状态和样例；网页键盘/焦点/200% 文字相关回归通过。原生最大辅助字号地图首屏无结果，时间卡两列过度换行。`16_map_accessibility_xxxl.png`、`06_visit_fit_accessibility_xxxl.png`、`logs/map-first-tests.log`；I06。未实际开启 VoiceOver 听读。                          |
| 跨端一致性                       |   58 |  10% | 样例说明更接近，但 iOS 首屏是回忆，web 是附近体验，bot 是英语清迈 demo；收藏、到访、反馈依然不是同一完成动作。`12_guest_home_zh.png`、`web/app-1280.png`；`apps/bot/src/lib/guide.ts:13`、`:141`、`apps/bot/src/conversation.ts:220`；I01、I04、I09。                                     |
| 工程体验风险                     |   70 |  10% | 筛选空态、语音拒绝有退路，网页 check-in 失败未假报成功；离线改请求清空旧列表、重启丢失登录恢复动作仍复现。`09_filter_empty.png`、`13_guest_chat_voice_denied.png`、`14_chat_after_relaunch.png`、`web/offline.png`、`web/checkin-result.png`；I05、I07。Bot 偏好持久性仍是代码风险，I10。 |

## 上一轮修复验收

| 承诺                                             | 真实界面结论                                                                                                                                                                                                           | 剩余边界                                                                                       |
| ------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| iOS 导航前显示建议时段、时长、须知和记录信息说明 | **通过。** 中文显示 `10:00–22:00`、`约 45–180 分钟`、另有 2 条原文提示和非实时说明；英文显示 weekday 说明、21:30 咖啡区关闭和归还书籍两条须知。`04_detail_zh_dark.png`、`10_detail_en_light.png`。                     | 中文数量提示符合本轮明确范围，但仍不能直接帮助中文读者决策（I02）。大字号两列换行过多（I06）。 |
| fixture 列表 badge 改为 示例 / Sample            | **通过列表与收藏路径。** 英文附近列表和中文收藏列表均可见；收藏重启后仍保留。`08_map_list_sample_en.png`、`17_saved_sample_zh.png`。                                                                                   | 点地图标记后的 placePeek 小卡漏掉标识（I03），所以不能宣布所有入口都完成。                     |
| 原生 overview、来源名称、虚构核验话术            | **通过已测详情。** 顶部明确“示例资料”；展开来源显示“示例来源（评估样例）”，尾部为演示文案说明，没有再显示虚构的 reporter 句。`04_detail_zh_dark.png`、`05_sample_source_zh.png`。                                      | 源数据仍保留冲突地址与虚构字段。仅证明这个展示路径处理正确，未覆盖所有复用数据的页面。         |
| Web sample rating / Confidence / Sources         | **通过桌面与手机。** 真实访问样例详情并滚到下部，三个标签均可见；旧的“based on 12 reports”与 Field Visit 已不在此详情中出现。`web/sample-trust-390.png`、`web/sample-trust-1280.png`；`logs/web-trust.json`。          | 列表仍统一展示“may be gone”；I08 部分关闭，保留这一残项。                                      |
| 本地化与回归                                     | `pnpm localization:check` 通过，1688 个 NSLocalizedString key 在英文资源中存在；另逐一核对新增 11 个 key 在 en/zh-Hans 中存在，`%d` 占位数量相同。`logs/localization-check.log`、`logs/new-localization-parity.json`。 | 资源键齐全不等于旅行资料翻译齐全。未运行 XCTest；原生回归为实际 UI 复测。                      |

## 实际执行与未验证范围

### 环境、构建和文件控制

- 主机 `smile-m4-minideMac-mini.local`；类型：模拟器；设备 iPhone 17 Pro，iOS 26.5；UDID `02B4F0C1-A92F-469D-9DCC-5ED13F119507`。用 `hostname`、`xcrun simctl list devices available` 核对。
- 先调用 `dev-ios-session run --reason ux-eval-r2 -- bash -c 'printf "SESSION_READY %s\n" "$IOS_SIMULATOR_ID"; exec bash --noprofile --norc'`，共享重任务队列持续等待超过 60 秒。按本轮 HEAVY QUEUE NOTE 取消自己的等待项，再直接对指定 UDID 操作。未抢占、终止其他项目任务。
- 复用 `/tmp/uxloop_derived` 指定的暖 DerivedData 与安装 App，**没有 xcodegen、重新编译或安装**。安装包 `SoloCompass` 和 `SoloCompass.debug.dylib` 的 SHA256 与指定暖构建一致，`logs/build-identity.json`。这证明二进制与暖产物一致，不能独立证明它由无脏文件的当前 HEAD 构建；本轮新增界面本身另有截图确认。
- 资源检查约 16.69 GiB 空闲、23.07 GiB swap；完整 storage audit 后约 15.62 GiB 空闲。只做 UI、已有服务器访问和轻量测试，不扩充原生构建负载。`logs/resources.txt`、`logs/storage-audit.txt`。
- 仓库开始和结束均无 tracked/untracked 改动；未 commit，未 fetch 或切换分支。`logs/git-before.txt`、`logs/git-after.txt`；关键源码 SHA256 留在 `logs/source-provenance.json`。
- 网页复用已有 `http://localhost:4300`，未启动/停止该服务，未 `pnpm install`。Playwright 使用已安装 Google Chrome 的隔离无头会话，脚本完成后关闭本任务浏览器。测试脚本、报告和截图全部输出到本目录。

### iOS：本轮真实操作

| 路径                | 实际执行结果                                                                                                                                           | 截图                                                                             |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------- |
| 普通启动 / 返回用户 | 初始有遗留的 Open in Roamorrow 系统提示，处理后观察到条款页；最终普通冷启动进入绘本首页。初始 `01_returning.png` 不作为稳定首页证据。                  | `02_first_run_terms_en.png`、`18_restored_returning.png`                         |
| 首次页面 / 游客     | `-forceOnboarding` 重开中文账号页，实际点击“先在本机使用”。进入绘本首页；没有登录。                                                                    | `11_onboarding_zh.png`、`12_guest_home_zh.png`                                   |
| 地图与体验          | 从搜索图标进入东京地图，选择 Aoyama 标记、小卡、完整详情，展开原文及来源。                                                                             | `03_map_selected_sample.png`、`04_detail_zh_dark.png`、`05_sample_source_zh.png` |
| 筛选与空态          | Coffee → 0 条 → Clear filters → 3 条恢复。                                                                                                             | `09_filter_empty.png`、`08_map_list_sample_en.png`                               |
| 收藏                | 收藏 Aoyama → Saved 找回 → 经 App 重启后中文收藏列表仍有 1 条 → 撤销本次收藏，列表恢复 0 条，再回附近。                                                | `17_saved_sample_zh.png`                                                         |
| 行程                | 进入已有行程列表与日本示例，明确显示“示例行程 · 仅供预览”。未创建真实行程/邀约，未验证多人送达。                                                       | `15_trip_preview.png`                                                            |
| 旅伴失败恢复        | 对上一轮已有的无敏感测试消息 `A quiet reading spot.` 点重试，得到明确登录提示；重启后同一消息变回通用失败/重试。没有新增聊天消息，没有模型成功回复。   | `13_guest_chat_voice_denied.png`、`14_chat_after_relaunch.png`                   |
| 语音                | 点击录音，观察麦克风权限请求；拒绝后可继续打字或选已有音频。结束重置本次麦克风权限到未决定。                                                           | `13_guest_chat_voice_denied.png`                                                 |
| 英文 / 明暗         | 用 `-AppleLanguages '(en)' -AppleLocale en_US -SoloCompass.LanguageOverride en` 比较；中文使用相应 zh-Hans 参数。实看中文 dark 详情、英文 light 详情。 | `04_detail_zh_dark.png`、`10_detail_en_light.png`                                |
| Dynamic Type        | `accessibility-extra-extra-extra-large` 检查新增详情卡与地图；实际通过 AX 滚动到时间卡，确认没有把“首屏看不到”等同于“不可到达”。                       | `06_visit_fit_accessibility_xxxl.png`、`16_map_accessibility_xxxl.png`           |

**原生范围限制：**未卸载/重装、清空 Keychain 或清除既有测试数据，所以不是全新安装验收。已有下一站 Hog Island、旧聊天和旧行程不能被当成产品本轮凭空生成。初始资料同意状态未单独备份，使用用户指定的 `-devSkipOnboarding` 后该 Debug 入口会写 `hasAcceptedTerms = true`（`apps/ios/SoloCompass/App/SoloCompassApp.swift:186`）；因此不能声称还原了初始首次同意状态。收尾已恢复原始 dark / large、普通启动、撤销本轮收藏并重置本次麦克风权限；没有改动旧行程、下一站或消息正文。

模拟器坐标滚动有未生效的尝试，改用 AX 元素定向滚动/点击后可操作；不把自动化工具失败记为产品缺陷。未验证登录后真实 AI、完整语音转录、真实路线到达、后台定位、离线原生持久缓存、iPad/真机或 VoiceOver 实际听读。没有以截图或 AX 标签替代这些验收。

### Web：真实访问与明确区分的 fixture 回归

- 真实访问 `/`、`/zh`、`/app`、`/mobile-preview`，各 1280×800、390×844；8 次均 HTTP 200、无页面 JS 异常、无整页水平溢出。`web-eval.cjs`、`logs/web-observations.json`、`screenshots/web/{home,zh,app,mobile-preview}-{1280,390}.png`。已打开这些截图目视检查；营销长页截图用于整体结构，`web/zh-hero.png` 用于正常尺度的首屏细节。
- 真实点击 `/zh` 主 CTA → 英文 `/app` → 样例列表 → 详情；滚到评分/Confidence/Sources。`web-journey.cjs`、`web-trust.cjs`、`logs/web-journey.json`、`logs/web-trust.json`。
- Ask 输入 quiet coffee，明确得到未使用 AI 排序的样例提示；模拟浏览器离线后改为 short walk，旧列表消失；联网后数据文本恢复。`web-states.cjs`、`logs/web-states.json`、`web/ask-result.png`、`web/offline.png`、`web/online-recovery.png`。没有把样例展示当成真实推荐。
- 语音被浏览器拒绝时显示明确提示，`Keep this draft` 输入仍保留。`web-voice.cjs`、`logs/web-voice.json`、`web/web-voice-denied.png`。
- 点 `I did this` 后显示无法保存与 Retry，没有假报已完成；该测试未成功保存真实到访记录。`web/checkin-result.png`。
- 现有落地页评分 **100/100，1 项通过**；暖本地页面 LCP **296 ms**。`landing-report/score.md`、`logs/landing-test.log`。这套评分主要检查 DOM、基本布局、文案存在和暖机加载，不代表地图出行链路 100 分，也不是公网性能结果。
- 现有 `map-first.spec.ts` **19 通过、1 失败**，约 2 分钟。明确是拦截 API 的 fixture 回归，包含 320/390/1280、明暗、键盘焦点、200% 文字、定位拒绝等。失败仍为 `Try again` 被 `<nextjs-portal>` 开发浮层拦截，与上一轮同型。证据 `logs/map-first-tests.log`、`test-results/map-first-Map-first-experi-aa2c5-in-usable-without-expanding/error-context.md`。未跑 production build，不推断生产同样失败。
- 相关网页单测 **4 文件、18 项通过**：checkin-state、detail-resolution、solo-score-label、guide-hours，`logs/web-unit-tests.log`。
- 为避免测试写入 repo，复制已有 spec/config 到本目录，只更改导入/输出路径和 Chrome executablePath；断言未改变。没有为了评分隐藏开发浮层或修改应用。

**E01，环境限制：**本地 web 底图不可用、展示 5 条开发样例、Ask 不做真实 AI 排序、check-in 保存失败。都有界面说明，但缺少真实“找到 → 出发 → 完成”的闭环证据。`web/app-390.png`、`web/ask-result.png`、`web/checkin-result.png`；`apps/web/src/lib/dev-fallback.ts:1`、`apps/web/src/components/MapView.tsx:77`。这是已测环境边界，不直接上报为生产 P1，也不能用 sample-mode UI 测试替代真实后端验收。

### Telegram bot

`pnpm --filter @solo-compass/bot test`：**11 通过，0 失败**。覆盖公开 Old City 起点、带地图的详情、语音限制、群聊边界、reset 后迟到回复、空结果与错误、Markdown 和日志。`logs/bot-tests.log`。这些是注入服务的测试，依据 `apps/bot/src/lib/guide.test.ts:64`，不是 Telegram 现场会话。

本轮重新阅读 `/start`、`/nearby`、Old City/位置、intent/语音、详情、地图、Did it/Skip/Report、`/reset`、`/privacy`、`/optout`。起点选择不强求定位，详情提供本地时段与不便事项，步行时间明确是估算（`apps/bot/src/lib/guide.ts:13`、`:35`、`:84`、`:111`）。没有启动 polling、没有连接真实 Telegram 账号/发消息。因此不评判真实气泡拥挤、端到端延迟、语音成功率或实际反馈落库；I09/I10 是当前代码证据，明确保留为非现场结论。

主要实际命令：

```sh
hostname
xcrun simctl list devices available
dev-storage-guard resources
dev-storage-guard audit
dev-ios-session run --reason ux-eval-r2 -- bash -c 'printf "SESSION_READY %s\n" "$IOS_SIMULATOR_ID"; exec bash --noprofile --norc'
# 队列超过 60 秒后取消自己的等待项，使用指定 UDID：
xcrun simctl launch 02B4F0C1-A92F-469D-9DCC-5ED13F119507 com.solocompass.app -devSkipOnboarding -AppleLanguages '(en)' -AppleLocale en_US -SoloCompass.LanguageOverride en
xcrun simctl ui 02B4F0C1-A92F-469D-9DCC-5ED13F119507 content_size accessibility-extra-extra-extra-large
xcrun simctl io 02B4F0C1-A92F-469D-9DCC-5ED13F119507 screenshot /tmp/ux-loop/round_2/screenshots/06_visit_fit_accessibility_xxxl.png
pnpm --filter @solo-compass/bot test
pnpm localization:check
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_2/playwright.config.ts
pnpm --filter @solo-compass/web exec playwright test --config /tmp/ux-loop/round_2/map-playwright.config.ts
pnpm --filter @solo-compass/web exec vitest run src/lib/checkin-state.test.ts src/lib/detail-resolution.test.ts src/lib/solo-score-label.test.ts src/lib/guide-hours.test.ts
node /tmp/ux-loop/round_2/web-eval.cjs
node /tmp/ux-loop/round_2/web-journey.cjs
node /tmp/ux-loop/round_2/web-states.cjs
node /tmp/ux-loop/round_2/web-voice.cjs
node /tmp/ux-loop/round_2/web-trust.cjs
```

## 问题优先级

**P0：本轮未发现有证据支持的 P0。** S≈半天到一天，M≈2–4 天，L≈一周以上，均为实施粗估，不含全量内容核验。

### I01 · P1 · 首次用户的主入口仍然是回忆，而非发现体验 · 本轮复现

- **症状与影响：**游客完成账号页后看到京都示例绘本、自动回忆、今天/7 天/30 天；真正探索依赖右上放大镜或菜单内标准地图。第一次到陌生城市、只有一小时的人仍要猜入口。美术吸引力没有转化为明确下一步。
- **证据：**`12_guest_home_zh.png`、`07_home_en_light.png`、`18_restored_returning.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionHomeView.swift:21` 默认 illustrated，`:510` 展示 Atlas；`AtlasHome.swift:275`、`:302`、`:317` 是回忆主按钮、图标搜索和菜单内标准地图。对照网页 `web/zh-hero.png`。
- **建议：**在 `CompanionHomeView.swift`、`AtlasHome.swift` 对没有足迹/尚未探索的游客首屏提供文字动作“看看附近 / 选择城市”；直接复用现有标准地图与结果，不先引导后台回忆。已有回忆用户保留原入口。
- **工作量 / 验收：M。** 无定位时也能手动选城市；首次用户无需菜单和图标猜测就能进入可做的事或真实空态。

### I03 · P1 · 样例标识存在入口缺口，资料内部冲突仍可进入路线流程 · 部分修复

- **症状与影响：**列表和完整详情已诚实标样例；直接点地图标记的选中小卡只写“附来源链接 · 详情可核对”。该小卡仍提供“开始前往这里”，并未强制经过已标样例的完整详情。Aoyama 原文/步骤指 Omotesando，地址仍写 Roppongi。未外部核实哪个地址正确，不能宣布真实地点地址错误；内部矛盾与标识漏出足以降低出发可信度。
- **证据：**`03_map_selected_sample.png` 对照 `04_detail_zh_dark.png`、`17_saved_sample_zh.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionNearbyView.swift:1590`、`:1612`、`:1613`、`:1805`。冲突内容 `apps/ios/SoloCompass/Resources/JSON/seed_experiences.json:1903`、`:1908`、`:1927`；原始虚构核验字段仍在 `:1978`，本轮详情已正确隐藏。
- **建议：**先让 `placePeek/sourceStatus` 与列表复用相同的样例状态，在开始路线前可见。将评估 fixture 与可供真实出行的数据明确隔离，逐条核对地址、坐标、原文与来源为同一实体；不要仅改标签就把 fixture 升为实用推荐。
- **工作量 / 验收：S（标识补齐）+ M（首批数据核验）。** 从标记、收藏、聊天地点等任一入口出发都不会漏掉样例属性；同一体验的所有地理字段一致，有可追溯来源。

### I02 · P2（原 P1）· 时间与时长已补齐，但中文仍缺少关键限制 · 部分修复

- **症状与影响：**英文用户直接知道咖啡区 21:30 关闭、书籍须归还；中文用户只看到“另有 2 条原文提示”，并且时间旁的工作日清静时段说明被省略。中文数字信息有进步，却仍要展开英语原文才能判断晚间去是否合适。此实现符合本轮“中文或计数提示”的限定，问题是剩余体验价值，不是把该限定判成实现失败。
- **证据：**`04_detail_zh_dark.png` 与 `10_detail_en_light.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionPlaceSheet.swift:275`、`:313`、`:334`；原内容 `seed_experiences.json:1917`、`:1941`、`:1945`。
- **建议：**在 `CompanionPlacePresentation.swift` 为已审定的内置资料补可追溯中文译文，优先翻译“关闭时间、预约、现金、礼仪”这类行动限制；保持原文和资料日期可核对。未知资料继续明确未翻译，不生成未经依据的新事实。
- **工作量 / 验收：S–M。** 同一体验中英文都能直接回答何时去、多久、最重要限制；无来源时继续显示未知而非补写事实。

### I06 · P2 · 最大辅助字号首屏无结果，新增时间卡双列排版过长 · 本轮复现并发现新布局压力

- **症状与影响：**地图结果面板前部被标题、筛选、Ask 和旧下一站占据，看不到第一条体验；新增时间卡在最大字号仍使用左右两列，中文标签拆成 4–5 行，时间/时长又分行。可以滚动到达，未观察到文字重叠或证明内容不可访问，但大字号用户需要更多阅读和滚动才能行动。
- **证据：**`16_map_accessibility_xxxl.png`、`06_visit_fit_accessibility_xxxl.png`；`apps/ios/SoloCompass/Views/CompanionHome/CompanionNearbyView.swift:1435`、`:1449`、`:1462`；`CompanionPlaceSheet.swift:270`、`:273`，`CompanionMapPanel.swift:19`、`:43`。
- **建议：**辅助字号下改为标签在上、值在下；标题简化，资料限制保留一次明确说明。筛选收为摘要，结果优先，Ask/已有下一站放到结果之后或另一个可达入口。主行动可参考本项目 web 的固定 Directions 区域（`apps/web/src/components/ExperienceSheet.tsx:305`），用原生 safe-area 方式实现。
- **工作量 / 验收：M。** 最大字号首屏至少出现第一条结果的开头；时间卡无需横向视线往返即可读取，主行动可达；加实际 VoiceOver 顺序听读。

### I04 · P2 · 中文落地页到执行工具时切成英文 · 本轮复现

- **症状与影响：**点击“打开网页地图”实际到英语 `/app`，标题、样例提示、详情和错误全是英文；bot 起点/键盘也固定英文。用户在理解产品后，恰在执行阶段遇到语言门槛。
- **证据：**`web/zh-hero.png` → `web/zh-to-app.png` → `web/experience-detail.png`；`apps/web/src/components/marketing/sections.tsx:136` 固定 `/app`，`apps/web/src/components/NearbySheet.tsx:118` 固定英文；`apps/bot/src/lib/guide.ts:13`、`:29`、`:35`。
- **建议：**CTA 传递 locale，`/app` 的卡片/状态/错误共享 en/zh 字典；bot 按 Telegram language_code 默认并允许切换。先补“找 → 详情 → 导航/失败”主流程，暂不扩张营销内容。
- **工作量 / 验收：M。** `/zh → app → 详情 → 离线/保存失败 → 返回` 全程中文，刷新保留语言。Bot 部分需真实 Telegram 验收。

### I05 · P2 · 访客登录阻塞在重启后退化为普通重试 · 本轮复现

- **症状与影响：**对已有访客消息点重试后出现“登录后可以提问”；冷启动后同条消息变为“旅伴暂时没能回复 / 重试”。输入区域也未提前解释需要登录，容易反复重试同一个无法完成的动作。
- **证据：**`13_guest_chat_voice_denied.png` → `14_chat_after_relaunch.png`；`apps/ios/SoloCompass/Services/CompanionHomeStore.swift:149` 的 Snapshot 不保存 notice，`:2101` 区分 authenticationRequired；`CompanionHomeView.swift:646` 为登录恢复入口。
- **建议：**给消息持久化结构化阻塞原因，重启重建“登录继续”；访客发问前提供短说明，保留草稿和已发测试内容。改 `CompanionHomeStore.swift`、消息状态模型和 `CompanionHomeView.swift`。
- **工作量 / 验收：M。** 访客发送/重试 → 登录阻塞 → 杀进程重开，仍是登录恢复，不是无效重试；认证后的继续动作需要真实账号测试。

### I07 · P2 · 离线改请求清空旧列表，却声称正在展示旧内容 · 本轮复现

- **症状与影响：**已有 5 条样例，离线把 quiet coffee 改为 short walk 后列表为空，提示仍为“Showing what already loaded”。网络差时用户失去刚才可看的备选，状态说明也不准确；联网后恢复。
- **证据：**`web/ask-result.png`、`web/offline.png`、`logs/web-states.json`；`apps/web/src/lib/use-nearby.ts:47` 的 queryKey 随 intent 变化，`apps/web/src/components/NearbySheet.tsx:116` 无条件显示该文案。
- **建议：**保留上一组及原请求，标注“新请求等待联网”；无缓存时明确本次无离线结果，并提供回上一组。改 `use-nearby.ts`、`apps/web/src/app/app/page.tsx`、`NearbySheet.tsx`，不要将旧结果伪装成新请求响应。
- **工作量 / 验收：S–M。** 离线改请求、返回旧请求、恢复网络均保留正确归属和明确下一步。

### I08 · P2 · Web 详情样例声明已修复，列表仍用真实健康状态外观 · 部分修复

- **症状与影响：**评分、Confidence、Sources 已无此前误导；列表的所有样例仍显示“may be gone”，看起来像对真实营业状况的负面判定，不能帮助比较示例，还与详情“无实时核验”混在一起。
- **证据：**`web/app-1280.png`、`web/zh-to-app.png` 对照 `web/sample-trust-390.png`；`apps/web/src/components/NearbySheet.tsx:272` 直接使用 healthLabel；已修部分 `ExperienceSheet.tsx:223`、`:238`、`:277`。
- **建议：**把 sampleMode 传到列表卡片，在样例中显示“Unverified sample / 示例未核验”，不根据 fixture 年龄推导真实健康结论；可同步把列表评分注明 sample。修改 `NearbySheet.tsx` 及卡片参数。
- **工作量 / 验收：S。** 任意单卡截图能识别样例，不出现捏造的真实到访数或实际营业推断；真实数据模式的健康状态仍正常。

### I09 · P2 · Bot 的完成/举报是分析事件，回执早于业务确认 · 当前源码复核，非现场

- **症状与影响：**Did it / Report an issue 给感谢提示，之后仅 track analytics；没有可读回的到访记录、原因采集或处理状态。用户可能将反馈当作已保存到访/已受理举报，跨端也无一致语义。关闭分析时有“No feedback was sent”提示，这是边界说明，但未补成业务闭环。
- **证据：**`apps/bot/src/lib/guide.ts:141`，`apps/bot/src/conversation.ts:220`、`:226`、`:243`；`apps/bot/src/lib/analytics.ts:62` 无 key 只 stdout，`:68` fetch 未检查响应状态。
- **建议：**先区分“发送 demo 反馈”和“保存我的到访”。如果承诺保存，使用业务写入并在成功后回执；举报先收原因、再返回受理状态。无后端时明确仅此 demo 反馈，不假装跨端同步。
- **工作量 / 验收：M。** 成功有读回，失败可重试；与网页 footprint 的关系写清。需要真实 Telegram + 后端端到端复核。

### I10 · P2 · Bot 退出分析偏好随重启失效 · 当前源码复核，非现场

- **症状与影响：**隐私文案诚实写了直到 bot restart，但用户无法知道何时重启；一次退出不应取决于部署周期。这里是偏好持久性问题，不是本轮已观测到真实账户被重新跟踪。
- **证据：**`apps/bot/src/lib/analytics.ts:33`、`:39` 用进程内 Set；`apps/bot/src/conversation.ts:98`、`:105` 的 privacy/optout 文案。
- **建议：**最小化持久保存 opt-out，存储故障时不要悄悄恢复跟踪；`/privacy` 可查询当前状态。修改 `analytics.ts` 与偏好存储，不需要持久化原始位置来实现。
- **工作量 / 验收：M。** opt-out → 进程重启 → 再使用仍保持退出，增加重启级测试，再以 Telegram 实测确认。

## Top 3 highest-leverage moves

1. **把原生首屏改成可发现的“看看附近 / 选城市”，复用已有地图结果。** 解决 I01；这是首次理解和 25% 权重核心链路共同的阻塞。验收关注首次游客是否能直接找到一个体验，不是增加新首页动画。
2. **让每个出发入口使用同一套可信资料展示。** 补 placePeek 样例标识，清理首批体验的地理字段冲突，补中文关键限制，并把 visitFit 在辅助字号下改成上下布局。覆盖 I03、I02、I06、I08；新增卡片已经有效，下一步应把它变成各入口、各语言都能依赖的信息。
3. **优先修复执行中断后的继续路径。** locale 延续、离线旧结果、访客登录阻塞持久化一起处理 I04、I07、I05。下一轮提供可用测试后端和一条经核验体验，真实验证从发现到完成；Bot 的业务回执另用真实 Telegram 验收。

下一轮仍需补：真实新安装状态、登录后 AI 成功与失败、真实语音、VoiceOver 听读、可用底图/后端的完整出行记录。另为新增格式化逻辑增加 focused tests：空时间/时长、中文无译文、多个时段、`dayOfWeek`/`season` 限制（目前 `CompanionPlaceSheet.swift:313` 只格式化小时和 note，不能据本轮无这些限制的样例声称全面语义正确）。这些未验证项不伪装为通过，也不额外制造已复现故障。

SCORE: 71
