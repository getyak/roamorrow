# Roamorrow 部署与 API Key

在 Mac 上第一次打开 [Roamorrow Host](../../apps/mac-host/README.md)，准备**一家模型服务商的 API Key、HTTPS 基础地址和模型 ID**，再设一个服务器密码。Host 会生成数据库密码、加密密钥和内部通信令牌。连接这台 Mac 的 iPhone 无需再填模型密钥。使用已有托管账号的人也无需自行申请模型密钥。

查身边的吃喝可用设备自带的地图服务。要显示附近地点卡、搜索手动输入的街区或给晨报添加咖啡馆，给 **Go API** 填一个 **Overpass 服务地址**。这项查询无需另填地图 Key，也用不到 Tavily、TikHub 或 Google Routes 的密钥。

| 想做什么                               | 在基础对话之外还要准备什么                        | Mac Host 入口             |
| -------------------------------------- | ------------------------------------------------- | ------------------------- |
| 看地图、用当前位置、记录足迹           | 原生地图与系统授权，按需开启同步                  | 在 App 授权               |
| 查询自己身边的餐饮                     | 2133 或更新的客户端和 API、系统地图覆盖和定位授权 | 在 App 授权               |
| 附近地点卡、查指定区域、给晨报加咖啡馆 | 允许这类查询的 HTTPS Overpass 地址                | 工具 → 附近地点           |
| 查实时网页、城市实用信息和活动         | Tavily API Key                                    | 工具 → 网页、城市和活动   |
| 搜小红书、X、B 站旅行内容              | TikHub API Key，小红书网页补查可另配 Tavily       | 工具 → 旅行帖子           |
| 核实多个公开站点之间的步行或驾车路线   | Google Routes API Key，当前工具排除中国大陆       | 工具 → 公开路线           |
| 用豆包转写录音                         | 豆包语音应用 ID、访问令牌，Host 自动绑定账号      | 工具 → 语音转写           |
| 从文件提取行程                         | 独立的 DeepSeek API Key                           | 工具 → 行程文件           |
| 在 App 里查看定时晨报                  | 保持服务器在线，在 App 确认时间和目的地           | 默认开启生成，推送另配    |
| 向 iPhone 推送晨报                     | Apple 推送签名材料、带推送权限的 App 和用户授权   | 工具 → 晨报推送，另需签名 |

## 在客户端管理旅伴定位

在聊天框问「我现在在哪里？」。客户端和 Host 升到 2135 后，首次使用时会说明分享范围。允许后，系统地图查到的地名、街道和地标会发给当前服务器和模型。定位精度不足时只提供大致区域。

系统没返回地名时，客户端用定位点对照内置的城市中心。只有定位精度覆盖的范围都在中心 10 公里内，才会提示「东京附近」这样的估计。否则只显示定位点。定位失败时可重试，旅伴不会拿正在浏览的城市当作当前位置。

在聊天里查位置，需要先连上模型服务。DSH 调用 `get_current_location` 后，设备才检查授权和定位。只问自己在哪时，设备调用系统地图服务查地名，无需 Overpass 或额外的地理编码 Key。这个工具的 display 回执不含经纬度。回答中的地名会保留在聊天记录里，方便接着问。离开前台会收起实时地图。

同时问「我在哪，附近有什么吃的」时，聊天里会显示位置和搜索结果。切到后台会隐藏地图上的定位点，文字回答仍在。旧版已经存成提示的消息无法自动恢复。

查附近商户时，服务器和获准的地点服务会收到查询中心。比如 Overpass 没查到餐馆，旅伴还能用系统地图查一次。地图服务收到查询中心和餐饮类别，模型能读到店名、类别、地点标识和直线距离。步行时间要用路线工具核实。

查足迹不需要重新定位。问「我最近去了哪里」时，App 默认显示包含今天在内的七天停留记录。它只读当前账号的本机足迹，模型收不到这份清单。私有账号和托管账号的足迹分开。

如果第一次问的是「我附近有什么」，点「允许旅伴使用位置」，旅伴就会接着查。地图已有可用定位时会直接沿用。没拿到定位或位置已过期时，旅伴会重新定位。系统定位权限关闭时，可以去系统设置恢复，也可以手动输入地标，或点「暂不提供」取消查询。

**排查参数错误。** 打开消息来源查看工具记录。例如 `present_device_journal · error · $.days · minimum` 表示天数过小，这一步没有读足迹。模型收到字段和修正建议，可以在原对话里改正。随后出现 `scheduled` 表示设备已接到展示请求。要确认具体停留，还要看设备上的展示结果。

**允许一次即可，随时可以撤销。** 精确定位的采样点可用 15 秒，大致位置最长可用 15 分钟。查询时如果坐标已经过时，2132 及以上版本的 API 会请设备重新取点，沿用原查询参数。这个过程无需再次授权或重发消息。撤销授权、离开前台或定位服务不可用时，设备会停止提供定位。

打开 **Roamorrow → 设置 → 数据与隐私**，随时可以关闭「允许旅伴使用位置」。关闭后旅伴停止使用设备定位，已经发给服务商的请求无法收回。地图定位、后台足迹和 Mac 上的外部助手各自管理权限。

这个选择只保存在本机。切到后台、重启或换对话都不会清除授权。换账号或连接另一台私有服务器时要单独授权。

验证时，授权后新开对话问「附近有咖啡馆吗」，应直接搜索。关掉授权，再问「我附近有什么」，应看到授权选项。改问「京都站附近有什么」时可以直接按地名查。

## 请求经过哪些组件

[SwiftUI 客户端](../../apps/ios/SoloCompass)在 iPhone 和 Mac Catalyst 上运行。[MapKit](https://developer.apple.com/documentation/mapkit) 显示地图，[Core Location](https://developer.apple.com/documentation/corelocation) 在授权后提供位置。地图上的 Nearby 数字统计当前可见的体验，不能据此判断周围有没有店。

[Go API](../../apps/api/README.md) 用 Gin 提供账号和任务接口，在 PostgreSQL 中保存对话、任务进度和同步数据。它决定本轮允许哪些工具、执行服务端查询并校验结果。设备上的操作由 App 执行。[Node.js Worker](../../apps/agent-worker/README.md) 运行 DeepSeek Harness（DSH），把模型提出的工具请求交给 Go，并把回执送回模型。DSH 也能使用 OpenAI 或兼容模型。

选定街区后问「附近有哪些咖啡馆」，模型可以请求 `search_places`。Go 根据本轮授权的位置或选定区域生成 OpenStreetMap 查询，向 Overpass 发送查询中心、半径和类别等信息。Go 把核实过的地点交给 App 生成卡片，模型根据查询结果作答。能看到底图、能收到文字回复，都不能证明这一次地点查询成功。

**私有部署仍会向所选服务商发送请求。** 模型会收到本轮推理所需的内容。Overpass 能看到查询中心，检索词会发给搜索服务。Google Routes 使用公开站名，豆包转写需要上传音频。请选用允许处理这些数据的服务，核对费用与使用范围。跨实例复用服务商凭据前需获得授权。测试时使用独立数据库和公开地点。

## 升级到工具目录 v2

托管和私有部署都使用 DSH 0.3.0-rc.1。请保留数据库卷、原有加密密钥和账号绑定，确认数据库迁移已应用。先升级 Worker，再升级 Go API，最后更新 iPhone 或 Mac 客户端。新任务只接受 `dsh_openai` 或 `dsh_deepseek`。旧任务继续按已有检查点恢复。若手动配置中还有 `legacy`，先改为与 Worker 相符的运行时。

客户端用 `X-Roamorrow-Device-Tools` 声明已实现的能力。新版客户端还用 `X-Roamorrow-Device-Dining: 1` 声明支持 `search_device_dining`。服务端返回的完整目录不代表本次已授权。只更新客户端时，旧 API 可能忽略这个请求头，仍出现一次性定位卡。先用登录后的能力接口核对版本，再检查实际调用的工具和回执。详见[架构与兼容范围](../architecture/agent-orchestration.md)和[验收记录](../qa/companion-dsh-2131.md)。

## 模型密钥填在哪里

在 Mac Host 里选择一家服务商，填写该账号有权调用的模型 ID。

| 服务                                                        | Host 预填的 Base URL           | 要用的密钥和协议                                     |
| ----------------------------------------------------------- | ------------------------------ | ---------------------------------------------------- |
| [OpenAI](https://developers.openai.com/api/docs/quickstart) | `https://api.openai.com/v1`    | OpenAI API Key，使用 Responses                       |
| [DeepSeek](https://api-docs.deepseek.com/)                  | `https://api.deepseek.com/v1`  | DeepSeek API Key，使用 Chat Completions              |
| [OpenRouter](https://openrouter.ai/docs/quickstart)         | `https://openrouter.ai/api/v1` | OpenRouter API Key，使用 Chat Completions            |
| 其他兼容服务                                                | 服务商提供的 HTTPS 基础地址    | 该服务的 Key，需支持流式 Chat Completions 和工具调用 |

地址填到版本路径即可。请省略用户名、密码和查询参数，Host 会自动追加 `/responses` 或 `/chat/completions`。Host 用 `GET /models` 获取列表，服务商不支持时可以手填 ID。只有标准 OpenAI 地址走 Responses。私有 Host 选择与托管端相同的 OpenAI 模型时，旅伴主对话沿用相同的推理强度。改用代理前，先确认代理支持的协议和密钥归属。

**手动部署 Worker** 时，按所选协议配置。

- 沿用 Host 的兼容模式时，Go 用 `HARNESS_MODEL_PROVIDER=openai_agents` 和 `HARNESS_COMPANION_RUNTIME=dsh_openai`。Worker 用 `ROAMORROW_BRIEF_PROVIDER=openai`，同时设置 `ROAMORROW_MODEL_BASE_URL`、`ROAMORROW_MODEL_NAME`、`OPENAI_API_KEY`。最后这个变量存放所选服务商的 Key。即使 Host 选的是 DeepSeek，也只填 DeepSeek 的 Key。
- 使用 Worker 内置适配器时，完全省略基础地址和模型名这两个变量。OpenAI 沿用上一行的 Go 设置和 Worker 的 OpenAI Key。原生 DeepSeek 则在 Go 设置 `HARNESS_MODEL_PROVIDER=deepseek` 和 `HARNESS_COMPANION_RUNTIME=dsh_deepseek`，在 Worker 设置 `ROAMORROW_BRIEF_PROVIDER=deepseek` 和 `DEEPSEEK_API_KEY`。这条路径的 Companion 走 DeepSeek Messages。Go 直接调用 DeepSeek 的旧入口和文件读取仍需单独给 Go 配置凭据。

详见 [Worker 启动逻辑](../../apps/agent-worker/main.mjs)、[协议选择](../../apps/agent-worker/compatible-model.mjs)和 [Worker 配置样例](../../deploy/travel-agent.runtime-env.example)。

## 服务端工具按需开通

以下变量交给 **Go API 容器**。未使用的选项直接省略。Host 自带的 [Compose 文件](../../apps/mac-host/compose.yaml)不会读取仓库根目录的 `.env`。在终端里导出这些变量也不会让已安装的 Host 自动加载。

### 附近地点和晨报

给 `HARNESS_DAILY_BRIEF_OVERPASS_URL` 填入自建或获准使用的 [Overpass API](https://wiki.openstreetmap.org/wiki/Overpass_API) 地址，例如 `https://overpass.example.org/api/interpreter`。这是地址格式示例，不能直接查询。服务要接受 HTTPS POST 请求并返回 Overpass JSON。地址不能含凭据、查询串或片段。数据采集任务的 `OVERPASS_URL` 不会填充此项。

这个变量名保留了晨报的历史命名。[主对话的地点查询](../../apps/api/internal/harness/companion_tools.go)直接读取它，不要求打开晨报。新版 API 在地址缺失或格式无效时，会从工具目录和模型可选工具中移除 `search_places`。旧版仍可能列出工具，在调用时返回 `search_unavailable`。

主服务超时、报错或返回无效数据时，Go 可以改查一个备用站。正常返回空列表时不会触发切换。备用服务均需主动配置，并且要使用与主站不同的 HTTPS 地址。

| 备用方式 | 配置                                                                                                | 何时会收到查询                                                                                     |
| -------- | --------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| 按城市   | `HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL` 和 `HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS` | 晨报目的地或手选区域名称与逗号分隔的城市名完全匹配，忽略大小写。只有设备坐标时不会发给城市备用站。 |
| 按坐标   | `HARNESS_COMPANION_OVERPASS_REGION_URL` 和 `HARNESS_COMPANION_OVERPASS_BOUNDS`                      | 仅用于旅伴附近搜索。没有匹配的城市备用站，且手选区域中心或本轮获准的设备位置落在矩形内时才使用。   |

坐标范围依次为西经度、南纬度、东经度、北纬度，西经和南纬用负数。Host 的 [Dresel 亚洲站](https://ovp.dresel.systems/)预设是 `https://ovp.dresel.systems/api-as/interpreter`，转发范围设为 `67,0,146,49`，即东经 67° 至 146°、北纬 0° 至 49°。它只覆盖亚洲的一部分。启用后该站可收到查询中心、半径和类别。使用其他服务前，请核对[覆盖范围和使用条件](https://wiki.openstreetmap.org/wiki/Overpass_API#Public_Overpass_API_instances)。

`HARNESS_DAILY_BRIEF_ENABLED=true` 开启[晨报](daily-brief.md)生成。无地点源时晨报仍可生成，但会缺少咖啡馆。要发送 [Apple 推送](https://developer.apple.com/help/account/keys/create-a-private-key/)，另给 API 配置 `HARNESS_DAILY_BRIEF_APNS_TEAM`、`HARNESS_DAILY_BRIEF_APNS_KEY_ID`、`HARNESS_DAILY_BRIEF_APNS_TOPIC`（App 的 Bundle ID）和 `HARNESS_DAILY_BRIEF_APNS_KEY_BASE64`（将 .p8 私钥内容编码为单行 Base64）。还需检查签名授权、设备令牌注册与通知权限。

### 检索、路线、语音和导入

| 功能与实现                                                                                    | 配置和使用条件                                                                                                                                                                                                                                          |
| --------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [Tavily](https://docs.tavily.com/documentation/api-reference/endpoint/search) 网页搜索        | `TAVILY_API_KEY` 配合 Roamorrow 账号服务，供 `web_search`、`get_city_kit`、`find_local_events` 使用。                                                                                                                                                   |
| [TikHub](https://docs.tikhub.io/) 旅行帖子                                                    | `TIKHUB_API_KEY` 启用 `search_travel_posts`。小红书首屏查询可用 Tavily 补查已被网页索引的笔记。只有 Tavily 时不会启用这个工具。                                                                                                                         |
| [Google Routes](https://developers.google.com/maps/documentation/routes/get-api-key) 公开路线 | 启用 Routes API 并配置 `GOOGLE_ROUTES_API_KEY`。私有实例必须同时设置 `HARNESS_GOOGLE_ROUTES_ACCOUNT`，Host 自动填入本机私有账号 UUID。托管端可按账号限制。`plan_public_route` 使用用户点名的公开站点，不接收 `CN`。设备端的 `plan_route` 是另一个工具。 |
| [豆包录音文件识别](https://docs.volcengine.com/docs/doubao-voice/access-must-read-1?lang=zh)  | `DOUBAO_ASR_APP_ID`、`DOUBAO_ASR_ACCESS_TOKEN`、`HARNESS_DOUBAO_ACCOUNT` 必须同时提供，最后一项是获准使用的 Roamorrow 账号 UUID。先向服务商确认该应用有极速版 `volc.bigasr.auc_turbo` 权限。                                                            |
| [行程文件读取](../../apps/api/internal/harness/itinerary_import.go)                           | 文本整理可以复用模型转发服务。后端读取文件的 `/v1/travel/itinerary-import/read` 还依赖 Go 进程的 `DEEPSEEK_API_KEY`，不会继承 Worker 的 Key。                                                                                                           |

### 私有 Mac 怎么加工具

1. 启动服务器，打开 **Roamorrow Host → 工具**。从旧版升级时，保留本机钥匙串和 Docker 数据卷，使用原来的服务器密码。已经在运行的实例可以直接打开工具设置。
2. 要解决「我附近有什么」查不到地点的问题，在「附近地点」填写获准使用的 HTTPS 地址，或选择界面提供的公共服务。查询时该服务能看到搜索中心。点「测试连接」可以发起不含位置的测试查询。备用站按城市或坐标范围另配，也可全部留空。
3. 按需填写其他组。路线和语音由 Host 从本机数据库读取私有账号并绑定，无需手填 UUID。空白凭据沿用已保存的值。要停用某项服务，点「移除」。
4. 点「应用」。Host 会更新本机 API 和 Worker，确认 API 就绪后将工具设置保存到钥匙串。运行中的任务可能短暂中断。已有配对、账号和数据库继续使用。请按下文逐项验证服务商权限与返回内容。

安装包不附带服务商密钥。Host 将工具配置保存在 `com.roamorrow.host` 的 `private-tools-v1` 项。只有 Go API 容器接收这些工具凭据。手动运维时可参考[工具变量样例](../../deploy/companion-tools.env.example)。Host 的 Compose 用 `RM_TOOL_` 前缀区分输入，例如 `RM_TOOL_TAVILY_API_KEY` 在 API 容器中映射为 `TAVILY_API_KEY`。直接部署 Go 时使用容器内变量名。

### 怎样核对 Agent 能力

托管和私有实例共用同一个[对话循环](../../apps/api/internal/harness/companion_loop.go)、工具定义和设备回执协议。相同模型、权限、客户端版本与服务配置下，可以核对以下目录。

| 类别     | 完整目录 | 什么时候可以使用                                                                                                                           |
| -------- | -------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| 服务端   | 8 项     | 基础的 `get_recent_routes` 和 `get_traveler_profile`，加上附近、网页、城市信息、活动、旅行帖子和公开路线。实际可用项取决于凭据和账号授权。 |
| 设备操作 | 20 项    | 设备定位、地图餐饮查询、地图视野、地名解析、地图列表与筛选、详情、收藏、路线、行程、足迹比对、私人记录和提醒等。                           |
| 界面展示 | 5 项     | 本机足迹、晨报、日历协调、旅行研究和记忆修改预览。展示草稿不会自动保存。                                                                   |

完整目录是能力清单。具体对话里，读取私有证据后，服务端会收回本轮的公开检索工具。读取旅行偏好需要用户先同意将个人资料用于 AI 上下文。位置授权、地区限制和设备权限仍然生效。更换模型后，工具调用质量还取决于模型与协议支持。私有配对使用本机独立账号，托管账号的历史、外部授权和数据不会自动迁入。

## 账号、数据库和内部密钥

[Host](../../apps/mac-host/Host.swift) 生成以下值并保存在 macOS 登录钥匙串。手动部署时由运维人员生成并保管。服务器登录密码、模型 API Key 和下表中的内部凭据用途各异。

| Host 变量                                       | 容器中的名称                                                                       | 用途和恢复要求                                                                                      |
| ----------------------------------------------- | ---------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| `RM_DATABASE`                                   | PostgreSQL 的 `POSTGRES_PASSWORD` 和 Go 的 `HARNESS_DATABASE_URL`                  | 使用同一数据库密码。Host 内部地址是 `db:5432`，数据库和用户名均为 `roamorrow`。                     |
| `RM_TOKEN`                                      | Go 的 `HARNESS_TOKEN_KEY`                                                          | 加密对话、任务进度和连接器令牌。缺失时 Companion 任务不可用。                                       |
| `RM_SYNC`                                       | Go 的 `HARNESS_PERSONAL_SYNC_KEY`                                                  | 加密个人同步记录。与上一项各自用独立的 32 字节随机值，编码为标准 Base64。                           |
| `RM_PEER`                                       | Go 的 `HARNESS_DAILY_BRIEF_WORKER_TOKEN` 与 Worker 的 `ROAMORROW_BRIEF_PEER_TOKEN` | 两边必须完全相同。Go 用 `HARNESS_DAILY_BRIEF_WORKER_URL=http://agent-worker:4368` 访问私网 Worker。 |
| `RM_MODEL_KEY`、`RM_MODEL_URL`、`RM_MODEL_NAME` | Worker 的 `OPENAI_API_KEY`、`ROAMORROW_MODEL_BASE_URL`、`ROAMORROW_MODEL_NAME`     | 用户在 Host 输入，按所选服务商使用。                                                                |

Go 使用 `HARNESS_FIRST_PARTY_AUTH=true`。Host 还会设 `HARNESS_PRIVATE_SERVER=true` 以支持私有配对。服务器密码以 bcrypt 摘要入库。备份数据库时单独保管加密密钥，恢复旧库必须使用原值。Docker 管理员可以读取容器环境。排障只分享配置项名称及是否启用。请隐去令牌、配对码和具体坐标。

## 部署后怎么验证

先在运行 Host 的 Mac 上检查。这三条命令不需要令牌。

```sh
curl -fsS http://127.0.0.1:4487/readyz
curl -fsS http://127.0.0.1:4487/auth/v1/settings
curl -fsS http://127.0.0.1:4487/v1/harness/capabilities
```

预期依次看到 `status=ready`、`private_server=true` 且 `protocol=1`、`database=true` 和 `email_auth=true`。Host 的 `model_provider=openai_agents` 表示已配置转发通道，实际模型以 Host 的选择为准。

| 验收项目       | 怎么判断                                                                                                                                                                                                  |
| -------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 模型           | 发一条无需工具的问题。拿到有效回答后，再测一次需要工具的请求。模型列表能打开只说明列举模型的接口可用。                                                                                                    |
| 附近搜索       | 手动选择熟悉的公共街区，问「这片区域有什么咖啡馆？」。确认收到有名称、距离和位置的地点卡。再单独验证授权定位。空结果、`no_origin`（没有可用起点）、`search_unavailable`（服务缺失或请求失败）应分别排查。 |
| 联网与社交检索 | 分别问近期公开活动和指定平台的旅行内容，打开来源核对日期、目的地与原文。                                                                                                                                  |
| 路线           | 用获准账号指定两个境外公共地标，核对每段距离与用时。                                                                                                                                                      |
| 转写           | 用获准账号提交一段无隐私的短录音，对照原话检查文字。                                                                                                                                                      |
| 晨报           | 手动生成报告，核对目的地和咖啡馆。启用推送后另验设备是否收到通知。                                                                                                                                        |

已登录的诊断客户端还可以读取以下接口，确认服务配置和账号资格。

| GET 路径                                  | 检查字段                                                                                                               |
| ----------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| `/v1/harness/companion-runs/capabilities` | `available=true`、`catalog_version=2`、`runtime` 和 `tools.server`、`tools.device`、`tools.presentation`。再实测调用。 |
| `/v1/agent/daily-brief/capabilities`      | `available` 对应晨报生成，`cafes` 对应地点源，`worker` 对应模型服务，`push` 对应推送。                                 |
| `/v1/harness/voice`                       | `doubao` 表示当前账号能否使用豆包转写。                                                                                |

## 其他模块

- 原生构建读取仓库根目录 `.env` 的 `SOLO_HARNESS_BASE_URL` 作为托管 HTTPS 地址，私有登录另存所选服务器。[构建脚本](../../scripts/generate_secrets.sh)还可写入 `FOURSQUARE_API_KEY`、`OPENWEATHER_API_KEY` 和 `SENTRY_DSN`。这些值会进入客户端，只使用允许分发的配置。[发布脚本](../../scripts/release/publish.py)另外清空 Foursquare、OpenWeather、Sentry 和模型凭据。
- [网站](local-web.md)另用 Next.js、Mapbox 和 Supabase。变量见 [Web 模板](../../deploy/web.runtime-env.example)。`SUPABASE_SERVICE_ROLE_KEY` 只能留在服务端。原生账号服务使用自己的 PostgreSQL，不要给它同时配置 Supabase 认证。
- [Telegram Bot](../../apps/bot/src/index.ts) 的分析退出偏好保存在 `BOT_DATA_DIR`（默认 `.bot-data/`）或 `BOT_OPT_OUT_FILE` 指定的文件；部署时请指向持久可写目录，并保持单进程写入（多实例并发写整份集合会互相覆盖）。
- [Telegram Bot](../../apps/bot/src/index.ts) 启动时需要 `TELEGRAM_BOT_TOKEN`、语音转写用的 `OPENAI_API_KEY` 和文本模型配置。开发时文本模型可用 `DEEPSEEK_API_KEY`，也可设置 `ROAMORROW_MODEL_ORIGIN`、`ROAMORROW_MODEL_SERVICE=bot`、`ROAMORROW_MODEL_TOKEN`，与 API 的 `HARNESS_MODEL_BOT_TOKEN` 匹配。Web、Bot 和城市任务使用[各自的服务令牌](openai-harness-capabilities.md)。
- [托管账号登录](../architecture/ADR-single-backend.md)可选 Apple 的 `HARNESS_APPLE_CLIENT_ID`。Google 登录使用 `GOOGLE_CLIENT_ID`、`GOOGLE_CLIENT_SECRET`、`HARNESS_TOKEN_KEY` 和 `HARNESS_GOOGLE_LOGIN_REDIRECT`，回调路径为 `/auth/v1/google/callback`。私有配对不需要这些凭据。
- [Google 日历和邮件连接器](../../apps/api/internal/harness/config.go)还需单独的 `GOOGLE_REDIRECT_URI`（回调路径 `/v1/harness/google/callback`）和用户授权。托管模板的校验器不接收 Google OAuth 配置，需通过部署环境单独提供给 Go。
