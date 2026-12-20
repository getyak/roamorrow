# Roamorrow 如何接入 DeepSeek Harness

2026-12-14 · 托管 Companion 接入与验证 · DSH 0.3.0-rc.1

**让 DSH 决定下一步，让它看到本次可用的旅行工具，按需读取技能。** Roamorrow 负责提供可靠的旅行数据、用户授权和执行结果。用户可以用一句话组合多项能力，无需在 iPhone 上先选“查足迹”还是“搜附近”。

第一道题可以直接问“我昨天去过的就别推荐了，找一家走路十五分钟能到、适合独自吃饭的店。”回答前要查到店，算出走过去要多久，还得知道昨天的足迹是否完整、店里是否适合一个人吃饭。把它写成一个固定工作流，下一次用户改成“下雨也能走过去，晚上九点还开着”，团队又要加分支。让 Agent 组合几项可靠的查询，用户改条件时就能沿用已经查到的结果。

## 哪些已经能跑

| 范围           | 当前证据                                                                                                                                                                                                    |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Worker         | 已锁定 DSH 与 SDK 0.3.0-rc.1。单次选店禁用工具，会话只留在内存。                                                                                                                                            |
| 旅行对话原型   | 真实 DSH 进程关闭后，新进程能接着同一会话工作。验证了技能按需加载、MCP 调用、时区切换、恢复后追问和答案回传。模型和地点服务均使用本机模拟响应。                                                             |
| 托管 Companion | [Go 持久化任务](../../apps/api/internal/harness/companion_loop.go)和[Worker](../../apps/agent-worker/companion-runtime.mjs)已接通。Sol 和 DeepSeek 均在真实公开检索中选用了跨平台工具，并从设备等待中恢复。 |
| 尚缺证据       | 新版真机安装、实际账号的行程与到访匹配、真实 MapKit 分段结果。线上服务尚未更新。                                                                                                                            |

[本次实测](../qa/dsh-travel-research.md)列出真实来源、模拟回执、计数、耗时及部署方式。下文的插件选型与上线顺序仍含待验证的设计。

上一轮[真机记录](../qa/companion-sol-20261213.md)里，手机能显示轨迹点数和停留次数。另一道预算题答对了金额，检索却只找到了提问。模型从当前对话拿到了答案。新评测必须同时检查回答与数据来源。

## 一个任务由谁负责

```mermaid
flowchart LR
  I[iPhone 对话与原生卡片] -->|原话、明确选择、能力版本| G[Go 账号和任务服务]
  G -->|创建或恢复| H[DSH Agent Loop]
  H <-->|每次任务固定一条通道| L[DeepSeek 或 OpenAI]
  H --> S[旅行技能与上下文]
  H <-->|工具目录、调用和回执| M[Roamorrow MCP 网关]
  M --> P[公开地点、活动、天气、路线]
  M --> G
  G <-->|设备请求、批准、交付| I
```

**模型层只做推理。** [模型适配](../../apps/agent-worker/dsh-model-route.mjs)分别使用 DeepSeek Messages 与 [pi-ai](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/llm/llm-pi-ai/README.md) 的 OpenAI Responses。只有协议样例还使用 Chat Completions。模型标识为 `deepseek-flash` 和 `gpt-6.2-sol`。Go 在任务检查点保存提供方，模型和插件版本由部署决定。发布前仍需核对用量、流式取消与错误码。某个接口不支持所选模型时，明确报错并保留原任务。避免再启动一个托管 Agent 替它选工具。

**Go 管理任务和授权。** 它根据账号与当前会话核对授权，再筛掉设备或服务暂时无法执行的工具。不能靠匹配“轨迹”“附近”等词来决定下一步。每个任务固定一个执行器。迁移期间旧任务由原执行器收尾，新任务才能进入 DSH。失败时保留已产生的回执，禁止把同一笔写操作交给第二个循环重跑。

**iPhone 负责本机数据。** 手机读取原始轨迹和停留明细，处理照片与系统权限。设备可以给用户显示比模型所见更完整的结果。比如 `present_device_journal` 返回 `scheduled`，只表示安排了展示。模型据此无法知道点数，不能说“这台设备没有轨迹”。详情见[设备工具契约](../../apps/api/internal/harness/companion_presentations.go)。

## 插件开放到哪一层

| 扩展方式    | 允许做什么                                                                               | 由谁发布                                                           |
| ----------- | ---------------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| Skill       | 描述一项旅行任务怎样办好、容易混淆的证据、该追问什么。只给模型摘要，按需取正文。         | 首批由产品维护。以后允许旅行者编辑自己的偏好与步骤，仅限文本。     |
| Tool        | 完成一个可核验的动作，声明参数、返回值、数据范围、失败方式与是否有副作用。               | Go、iOS 或已审核的服务。技能文字不能增加权限。                     |
| MCP         | 让不同宿主使用同一组工具。接入服务端前要固定来源、工具名、参数版本、凭据用途和费用上限。 | 连接器由产品接入。用户选账号、选范围、随时断开。                   |
| Cordis 插件 | 改变 DSH 生命周期、模型消息、工具注册、会话持久化和事件处理。它会在 Worker 内执行代码。  | 仅随受审构建发布。用户输入、网页、MCP 响应都不能指定要加载的模块。 |

用户最需要两个入口。“我的旅行偏好”用来修改自己的旅行方式。“已连接的服务”显示最近的调用记录，并说明断开后哪些任务会停。插件市场可以先分享行程方法和攻略模板。安装模板时显示所需工具，缺失的能力由用户选择是否连接。发布模板不携带作者的对话、凭据、坐标或历史回执。

### 第一方插件已经实现

[旅行技能插件](../../apps/agent-worker/travel-catalog.mjs)通过 `ctx.skills.register` 注册内置技能。[DSH 技能注册表](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/skill/skill/README.md)负责发现，[加载工具](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/skill/tool-skill/README.md)负责把摘要与正文分开。模型决定是否调用 `skill`。直接能答的简单问题可跳过这一步。

| 技能                                                                         | 出现条件                 | 要纠正的错误                                             |
| ---------------------------------------------------------------------------- | ------------------------ | -------------------------------------------------------- |
| [独行选店](../../apps/agent-worker/travel-skills/solo-nearby/SKILL.md)       | `search_places`          | 直线距离代替步行时间，地图中心当作当前位置，虚构营业状态 |
| [足迹回顾](../../apps/agent-worker/travel-skills/footprint-review/SKILL.md)  | `present_device_journal` | 用账号路线或零次停留断言本机无轨迹，展示后声称看到了明细 |
| [私人回忆](../../apps/agent-worker/travel-skills/private-recall/SKILL.md)    | `recall_memory`          | 从提问猜出金额，把助手的推测当成用户长期偏好             |
| [旅行晨报](../../apps/agent-worker/travel-skills/daily-brief/SKILL.md)       | `preview_daily_brief`    | 混淆时区，把预览当成订阅成功，默许使用足迹               |
| [多平台攻略](../../apps/agent-worker/travel-skills/social-research/SKILL.md) | `search_travel_posts`    | 把视频标题写成亲测体验，把网页摘要当成完整笔记           |
| [多站行程](../../apps/agent-worker/travel-skills/trip-planning/SKILL.md)     | `plan_route`             | 把计划当到访，把几段步行耗时当全天总耗时                 |

技能目录按可用工具生成。插件只从清单中的文件读正文，不扫描工作区和用户目录，不暴露资源路径。技能不注册斜杠命令。模型返回的内容仍要经过业务工具校验。

### 下一批值得自研的插件

| 插件提案   | 从哪里取信息                                        | 交付什么                                                                                   |
| ---------- | --------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| 旅行上下文 | Go 的授权快照、设备的时间与选区、用户明确改过的条件 | 只把变化的条件补入模型请求。收到“改成 50 元”后，旧预算失效，用户无需重讲其他要求。         |
| 旅行证据   | 工具回执与候选编号                                  | 生成可点开的“查看依据”。地点、时间、路线各有来源，模型选了不存在的编号时返回可修正的错误。 |
| 设备接续   | SDK 的问题事件、设备执行日志、Go 的等待状态         | 锁屏后仍能接着原问题回答。过期卡片、重复点击、切换账号各有明确反馈。                       |
| 会话存储   | DSH 的 SessionData 与 Go 事件存储                   | 重启后恢复同一任务。按用户授权处理历史记录，支持删除与撤权。                               |

四个插件都服务于多个场景。以后新增“雨天半日行程”通常只需补一份技能和缺少的天气工具，无需为这个场景再写一个调度器。

## 上游插件怎么选

[0.3.0-rc.1 发布说明](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.1)增加了与 Web 共用的 [sdk-preset](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/bundle/sdk-preset/README.md)，包含 Standard、Chat、PTC、Minimal 和 Creator。面向旅行者的服务优先采用独立的 [sdk-minimal 配置](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/bundle/sdk-minimal/cordis.patch.yml)，便于逐项核对模型到底看得见什么。这个预设默认就有持久终端、读图、JSONL 日志和宽松的沙箱策略。

[Worker 配置](../../apps/agent-worker/dsh-profile.mjs)覆盖为只读策略，关闭终端、子进程工具、本地附件、读图、工作目录提示、额外遥测、自动重试及默认磁盘存储。上游配置摘要变更会让测试失败，升级时需重查。进程仍要在独立容器里限制文件和网络访问。只读策略约束不了任意第三方插件代码。

| 取舍               | DSH 包，省略 `@deepseek-ai/dsh-` 前缀                                                                                                                                                                                                                                                                                   | 用在 Roamorrow 的方式                                                                                             |
| ------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------- |
| 原型已验证         | [agent-loop](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/core/agent-loop/README.md)、skill、tool-skill、[mcp-client](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/mcp/mcp-client/README.md)                                                          | DSH 负责一轮中模型、技能与业务工具之间的往返。公开工具使用固定命名空间。                                          |
| 原型已验证         | [time-context](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/context/time-context/README.md)、user-questions、[tool-ask-user](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/interaction/tool-ask-user/README.md)                                        | 恢复后刷新设备时区。只有能接收提问的界面才提供追问工具。点选口味与批准写日历分开记录。                            |
| 已挂载，待故障测试 | session-stats、[repeat-tool-reminder](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/guard/repeat-tool-reminder/README.md)、[tool-call-timeout-policy](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/guard/timeout-policy/README.md)                     | 统计各阶段耗时，重复搜索时提醒模型调整。工具声明超时并支持取消后，超时策略才能生效。Go 仍限制任务总耗时和费用。   |
| 下一批             | [user-approval](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/interaction/user-approval/README.md)、[tool-todo](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/todo/tool-todo/README.md)、session-projection                                             | 把三天行程拆成可继续的清单。界面由事件生成，用户能改条件、撤销或重试。完成勾选需有对应证据。                      |
| 长对话实测后启用   | token-meter、[compaction-basic](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/compaction/compaction-basic/README.md)、[compaction-tool-result-pruner](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/compaction/compaction-tool-result-pruner/README.md) | 先限制查询结果，再处理长历史。裁剪后的首尾可能遗漏中间的限制条件，批准、拒绝、预算和证据编号从结构化状态重建。    |
| 只为特定场景评估   | [mcp-resources](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/mcp/mcp-resources/README.md)、tool-web、tool-subagent                                                                                                                                                                     | 城市攻略只读资料可按条取用。独立子任务只收公开查询，例如比较两个城市，禁止复制主会话的私人历史。                  |
| 暂缓               | [schedule](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/schedule/schedule/README.md)、tool-goal、[tool-workflow](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/workflow/tool-workflow/README.md)、PTC、Computer Use                                    | 已有后台任务和通知服务负责唤醒与送达，第二个定时器可能重复推送。任意代码、浏览器和多 Agent 编排留在隔离研究环境。 |

## 优先接哪些外部能力

优先复用手机已经能做的事。引入外部服务前，先确认它能帮用户多完成哪一步，以及需要额外提供什么数据。

| 顺序 | 用户想做的事                       | 推荐实现                                                                                                                                                                                                                                                                                                                           | 验收要点                                                                                                                                                                             |
| ---- | ---------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 1    | 步行十五分钟，跳过昨天去过的店     | 复用 [MapKit 路线](../../apps/ios/SoloCompass/Services/CompanionCurrentLocationRoute.swift)和[原生工具桥](../../apps/ios/SoloCompass/Services/CompanionLocalToolBridge.swift)，新增设备端批量筛选工具。只传候选引用和步行上限。                                                                                                    | 用[预计路线时长](https://developer.apple.com/documentation/mapkit/mkroute/expectedtraveltime)，按当地日期在手机排除到访记录。没有完整记录时标明范围。                                |
| 2    | 现在下雨，能否换成有遮挡的下午安排 | 复用 [WeatherService](../../apps/ios/SoloCompass/Services/WeatherService.swift) 的预报，结合城市资料、活动时间与场所证据。缺少覆盖时再比较 [WeatherKit](https://developer.apple.com/weatherkit/)。                                                                                                                                 | 给出预报的有效时段。室内场所、全程有遮挡、雨停概率分别需要证据。                                                                                                                     |
| 3    | 自驾途中找一家咖啡店，最多绕十分钟 | 在公开地点查询上试用 [Google Maps Experience agent tools](https://developers.google.com/maps/ai/maps-experience-agent-tools)。先用 `compute_routes` 和 `search_along_route`，按需补充 `lookup_weather`。                                                                                                                           | 沿线检索会触发 Pro 计费。先用公开起终点做对照，单独展示[来源与链接](https://developers.google.com/maps/ai/maps-experience-agent-tools/attribution)，核对展示条件后再决定如何接地图。 |
| 4    | 我和朋友下周哪天都有空，一起去吃饭 | 已有 [Go 日历适配器](../../apps/api/internal/travel/google.go)，优先提供 [FreeBusy](https://developers.google.com/workspace/calendar/api/v3/reference/freebusy/query) 和共同时间窗。官方 [Google Calendar MCP](https://developers.google.com/workspace/calendar/api/v3/reference/mcp) 还提供读写事件等工具，避免整套挂入旅行会话。 | 只交付交集与各方确认状态。一方请求失败不能当作有空，两份写入回执齐全才能说双方已安排。                                                                                               |
| 5    | 把活动和日记放在同一天回顾         | 公开侧使用已有 `get_city_kit`、`find_local_events`、`web_search`。私人侧按需取授权摘录，手机合并时间线。                                                                                                                                                                                                                           | 每条注明来源与查询日期。网页仅作材料，不能给 Agent 下指令。私人线索不能流入第三方检索词。                                                                                            |

其中第三项有明显的增量价值。Google 同时提供 MCP 和 REST，支持按工具控制费用的[调用指南](https://developers.google.com/maps/ai/maps-experience-agent-tools/quick-reference)很适合做网关后端。先用 Roamorrow 的工具名调用服务端适配器，按参数限制计费选项。初期无需向模型同时列出三套同名地点搜索。

### MCP 网关和工具回执

模型转发和 MCP 使用不同的临时凭据。每个运行实例只连接产品指定的网关。网关根据同一份能力目录生成 `tools/list` 和执行校验。调用时重新检查权限、版本、时效与剩余额度。工具名形如 `mcp__roamorrow__search_places`。模型不能指定账号、可访问的主机、原始凭据或交付会话。网络超时后将只读查询与外部写入区别处理。

**同名工具的参数不同。** [X03 测试输入](../../apps/agent-worker/x03-scenarios.json)中的 Apple Maps 工具允许坐标和 500 至 100000 米半径。[Go 地点服务](../../apps/api/internal/harness/companion_tools.go)由宿主绑定中心点，半径为 100 至 5000 米，类别也不同。生产网关应从实际执行器导出版本化参数，拒绝不支持的字段。结果同时记录地图来源和坐标来源，保留原始地点编号与证据版本。不同服务的编号不能直接当作同一地点。

建议为每次调用拆分三种结果。

| 面向谁   | 允许的内容                                         | 例子                                       |
| -------- | -------------------------------------------------- | ------------------------------------------ |
| 模型     | 状态、候选引用、公开依据、范围、缺失原因、过期时间 | 两个候选满足步行上限，昨天仅部分时段有记录 |
| 设备     | 可打开的原生卡片、用户有权查看的原始信息与操作     | 足迹明细、路线预览、订阅确认               |
| 任务服务 | 调用编号、参数摘要、授权版本、回执引用和执行状态   | 已安排展示、等待设备、已写入、结果待核对   |

组合问题里，Agent 可以先找店，再用设备筛选候选，最后询问是否保存。**“昨天别去重复的店”不能通过打开足迹页面来实现。** 还需要能在手机上比对候选、返回筛选结果与覆盖程度的工具。如果用户不允许把筛选结果交给模型，最终候选也在设备上展示。无授权、记录不完整、没有匹配、服务故障应给出不同说明。

## 上下文怎样进出模型

[系统指令插件](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/core/system-prompt/README.md)按来源更新内容。建议按下面的生命周期组装输入。

| 有效期   | 模型能看到什么                                             | 什么时候失效                                             |
| -------- | ---------------------------------------------------------- | -------------------------------------------------------- |
| 应用版本 | 旅行助手的职责、如何引用证据、工具返回状态的含义           | 版本变化后用新会话接手                                   |
| 一次任务 | 用户原话、最新修订、明确拒绝、预算币种、目的地、待解决问题 | 用户改条件时更新对应字段，依赖旧条件的批准和候选同时失效 |
| 一轮输入 | 当前设备时区、目的地时区、地图选区和来源、可用能力         | 新消息或恢复时重新读取，不把过期定位当作当前位置         |
| 一次查询 | 按需加载的技能、候选摘要、证据编号、来源和有效时间         | 过期后重新查。长文本保留可回查的引用。                   |
| 跨会话   | 用户确认过且本次允许读取的偏好、行程决定或笔记片段         | 到期、撤权、删除或被更正后停止使用，清理衍生摘要与缓存   |

设备时区来自 SDK 每次 `run` 的 `timeZone`。本次验证在同一会话先用新加坡时间，再以苏黎世时间恢复。上游默认刷新间隔十分钟，新时区未进入下一次模型请求，两条通道均失败。把 `refreshIntervalMs` 设为零后都通过。代价是每个推理步骤多一段时间信息。后续可测“每轮首次或时区变化时刷新”，保留这条回归测试。用户说“明天苏黎世早八点”时，显式指定的地点时区优先。夏令时切换时按当地日历计算边界。

**用户问“你知道我的哪些个人信息”时，按来源回答。** 先说当前对话里用户告诉过你的信息，再列出经授权实际查到的账号资料。仅在手机显示的数据要单独说明。模型能调用某工具，无法据此证明账号已有相应记录。若检索只命中“预算是多少”，就说明未找到金额。新会话的预算测试需移除原对话输入，再核对工具是否命中用户亲口给出的数值及对应旅程。

后续长会话优化可用 [token-meter](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/llm/token-meter/README.md)估算，按真实模型用量校正。工具先分页，只保留当前候选和来源引用，给下一次工具结果和回答留空间。压缩时保留最新原话、条件、授权版本、待处理调用和证据编号。摘要不得恢复已经撤销的授权。已进入历史的私密内容无法靠移除工具收回，降权时应结束旧模型会话，从仍获授权的资料重新组装。

## 会话管理与故障恢复

一次对话可以有多个任务。Go 用账户、对话和任务编号定位加密记录。每次等手机回传，当前 DSH 进程就退出。恢复时 Go 把已收到的工具结果交给新进程，同时按照权限调整工具目录。当前版本没有跨部署锁定模型和插件版本。审批流和第三方写入仍按以下设计推进。

1. **创建。** Go 绑定已验证身份和会话，为任务分配独立存储空间和单写租约。DSH 子进程只拿临时访问令牌。用户可同时进行两段旅行，不能默认接管“最近一条会话”。
2. **等待。** 缺少偏好时用 SDK 的 `onUserQuestion`。需要系统权限或真实写入时交给原生卡片。保存等待原因、请求编号、截止时间与参数摘要。等待期间允许用户更改条件或取消。超时不会产生批准。
3. **恢复。** 重新核验账号、版本与授权。用相同的工作区和独立存储调用 [resumeSession](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/sdk/client/README.md)。此调用只恢复历史，需另行提交新输入。找不到记录时展示恢复失败，不能悄悄开一个空会话。设备断线后送达回执的适配仍需实现。
4. **核对。** [checkpoint-policy](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/session/session-checkpoint-policy/README.md)在模型请求、顶层工具执行和下一步骤前设置持久化点。日历写入成功、网络却超时时，先按稳定编号查询外部状态。只有明确未写入且批准有效时才能重试。
5. **结束。** 取消或切换账号时撤销临时令牌，停止接收旧回调。删除会话时处理运行日志、摘要、向量索引与缓存，保留必要的无内容执行状态。把用户能看到的删除状态与服务端实际清理结果分开报告。

**持久化决策。** 新版 [SessionData](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/session/session-data-persisted/README.md) 在没有存储后端时可以只保留内存事件。选店路径采用这种形式。恢复测试只在一次性目录打开默认 JSONL，完成后清理。生产建议实现对接 Go 的加密存储适配器，按账号隔离密钥、按序号追加事件，基于版本和租约拒绝过期写入。[Session Projection](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/session/session-projection/README.md)用于从事件生成界面，授权和真实写入仍由宿主判断。

## 验证结果和上线顺序

在 `apps/agent-worker` 使用 Node 24.22.3，从锁文件离线安装，验证了原生绑定，依赖审计未报告漏洞。运行 `npm test`、`npm run test:runtime`、`npm run test:x03`。本次共通过 21 项。X03 的一项测试覆盖下表六次独立运行。

| 合成用例               | DeepSeek 协议首张卡片 | OpenAI 协议首张卡片 | 可独立核对的结果                                       |
| ---------------------- | --------------------: | ------------------: | ------------------------------------------------------ |
| 附近选店               |                750 ms |              830 ms | 两次模型请求，一次 MCP，候选编号正确                   |
| 晨报选店               |                748 ms |              831 ms | 同样只搜索一次，未测试推送                             |
| 排除到访且限制步行时间 |                743 ms |              877 ms | 每条通道各一次地点查询、三次路线评估、一次合成足迹读取 |

以上是本机单次冷启动到 SDK 返回可渲染编号的耗时。模拟流没有真实推理、网络和模型计费。不能用这六个数字选模型。[续聊测试](../../apps/agent-worker/dsh-journey.test.mjs)每条通道跨两轮共五次模拟模型请求，一次技能加载、一次搜索和一次追问。不同存储目录和未知会话编号均无法恢复。它覆盖了正常关闭后的恢复，尚未覆盖写操作中途崩溃。

本次脚本中，直接搜附近用了两次模型请求，先读技能再搜索用了三次。应测“直接调用工具”和“有技能可选”两组，简单查询无需强制读技能。每次记录首个可用结果、总耗时、模型请求数、外部调用数、真实用量与费用。

上线分三步，每次只向新任务开放，回退时让在途任务沿用原执行器。

- **先读公开数据。** 两家模型的攻略检索已在隔离环境跑通。用公开选区测附近、天气、沿途搜索。按[评测集](../../scripts/evals/agent-harness/cases.json)第 01 至 07 题覆盖定位拒绝、超时、条件修改和空结果。
- **再接私人只读数据。** 用授权测试账号验证本机足迹、跨会话预算、撤权和删除。覆盖第 08 至 15、21 至 23、26 题，另加换时区、设备失联、迟到回执与账号切换。核对模型实际请求中有无私密原文。
- **最后接写入。** 先做晨报预览，再做订阅、提醒和多人日历。覆盖第 20、24、25、30、32 题。模拟写后断线、重复批准、取消后返回和 Worker 中断。确认只有一笔实际写入，原会话能收到结果。完成迁移后再移除旧调度代码。

建议按每题十分评分，目标完成四分，事实依据三分，条件和追问两分，表达一分。越权、串账号、重复写入、虚构成功任一出现即停用该批次。模拟流只给出协议断言结果。在线问答和设备验证分别记录。
