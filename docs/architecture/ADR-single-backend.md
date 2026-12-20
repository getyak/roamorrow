# Roamorrow 账号与私有部署

2026 年 12 月 15 日。托管服务留在 Mac mini，保留原 iPhone 数据库。暂不迁往新加坡。Mac 与 iPhone 都用 Go 账号接口。每位自部署用户在自己的 Mac 上运行独立实例，数据按实例隔离。

## 从登录页开始

托管账号用邮箱和密码登录。Apple、Google 位于密码框上方，客户端根据服务器返回的可用状态启用按钮。首次使用社交账号前，管理员需要核验归属并绑定提供方唯一标识。不能靠邮箱相同合并账号，也不能把日历授权当作登录凭据。

选择「使用私有服务器」后，Mac 用户可打开 [Roamorrow Host](../../apps/mac-host/README.md)，设置 6 位起的密码，选择模型并填写服务地址与 API Key。Host 检查本机 Docker、Tailscale 和私有 HTTPS，启动服务后显示地址和配对码。iPhone 用户扫码、核对域名、点「连接服务器」，也可以从相册选码或手动输入服务器名和密码。Mac 也能手动连接。退出后可切换实例。模型密钥只在 Host 里填写。

```mermaid
flowchart LR
  I[iPhone] --> S{本次登录选择}
  M[Mac Catalyst] --> S
  S -->|托管| A[Mac mini · Go API]
  S -->|私有 HTTPS| B[用户的 Mac · Go API]
  H[Roamorrow Host] -->|仅在本机部署| B
  A --> C[(托管 PostgreSQL)]
  A --> D[托管 Worker]
  B --> E[(私有 PostgreSQL)]
  B --> F[本机 Worker]
  D --> O[OpenAI]
  F --> P[OpenAI Responses 或兼容 Chat Completions 的自定义服务]
```

私有部署需要 Mac 开机并运行 Docker 和 Tailscale。新版二维码可附带 Mac 的局域网地址，手机通过 Host 转发连接私有 HTTPS。手动连接仍需同一 Tailscale 网络。详见[扫码失败复盘](../qa/private-server-pairing-20261215.md)。私有版的对话、工具和晨报使用同一服务商的模型，托管版保留原有 OpenAI 配置。Mac 睡眠或网络中断时显示连接失败，禁止自动改投托管服务器。托管版 8443 通过 Funnel 提供公网入口，私有版 19487 没有开启 Funnel。

## 协议和数据边界

- [会话](../../apps/ios/SoloCompass/Services/EmailAccountService.swift)包含访问令牌、刷新令牌、过期时间和私有服务器地址，由钥匙串保存。客户端在提交私有密码前检查 HTTPS、账号服务类型、私有标记和协议版本。私有实例按地址和用户 ID 计算本地数据分区，防止不同实例的同名账号读取彼此的缓存。
- [配对](../../apps/api/internal/harness/private_pairing.go)由本机 Docker 管理员发起。首次部署要求账号表为空，更改配置需验证原密码。服务运行时 Host 可以直接在本机数据库签发新码。二维码包含主机名、一次性随机票据和可选的局域网地址，数据库仅保存票据摘要。有效期五分钟，生成新码会撤销旧码，兑换和创建会话在同一事务内完成。
- Apple 校验签名、受众和一次性挑战。Google 登录使用 PKCE、固定回调和一次性状态，申请身份和邮箱权限。托管端需配置 `HARNESS_APPLE_CLIENT_ID`、`GOOGLE_CLIENT_ID`、`GOOGLE_CLIENT_SECRET`、`HARNESS_GOOGLE_LOGIN_REDIRECT`，Google 控制台回调路径为 `/auth/v1/google/callback`。两个提供方分别匹配 `apple_subject`、`google_subject`。目前托管端均未开通。
- [个人同步](../../apps/ios/SoloCompass/Services/PersonalSync.swift)按账号和数据域核对版本。服务端拒绝陈旧写入。服务端版本低于本机基线时暂停同步，保留设备修改。并发编辑同一条记录时客户端现有合并仍以远端为准，保留两份供用户选择的交互还需实现。
- 新登录的 iPhone 默认同步足迹，首次日记页预选收藏照片与步行停留提醒，已保存的同步选择优先。Mac 默认只读取足迹，访客只在本机保存。位置、照片和通知由系统分别授权。旅程草稿经用户确认才进入正式行程，计划目的地不能算作已到访。推送和晨报不能因部署多个实例而重复投递。私有版默认不启用外部定时投递。

## P0 到 P5 的验收记录

| 阶段            | 已实现或验证                                                                                                                                                                                    | 剩余工作                                                                            |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| P0 修复登录     | 原 Mac 临时签名写钥匙串返回 -34018。开发签名的 Catalyst 测试进程用测试账号完成登录、跨进程恢复、刷新和退出                                                                                      | 2122 主版 Wi-Fi 直连返回 200，QA 走 Tailscale 配对成功。纯 Wi-Fi 相机扫码全流程待测 |
| P1 收拢托管服务 | 保留 Mac mini 的 8443 入口与 iPhone 库，API 已升级至 unified-2121。旧 Beta 四个容器、网络和 10000、10001 入口已撤销                                                                             | 监测数据库、Worker 和任务积压，验证机器重启恢复                                     |
| P2 统一身份     | 密码、Apple、Google、私有配对共用一套会话。Apple 验签和 Google 模拟回调已在临时 PostgreSQL 上测试                                                                                               | 开通真实提供方、完成可信绑定及真实设备登录                                          |
| P3 Mac 自部署   | Host 离线镜像包、钥匙串、私有 HTTPS、扫码和手动连接。隔离环境验证了配对票据、六位数字密码、刷新和停止。支持自定义地址和动态模型列表，实测 OpenAI 列出 94 个模型。自定义模型通过模拟流式响应测试 | 真实密钥推理、跨机恢复和对外分发公证                                                |
| P4 同步与任务   | 两个会话完成行程读写、冲突拒绝、API 重启与 Worker 停机下的账号验证                                                                                                                              | 真机双端同一行程、并发冲突选择、任务中断与撤权、回执幂等                            |
| P5 清理与交付   | 旧库加密归档，独立 PostgreSQL 18 恢复后逐表校验行摘要及序列。旧库独有内容未并入主库                                                                                                             | 完成下列依赖迁移和灾备演练后再注销剩余资源                                          |

## 剩余迁移与清理

旧 Beta 记录包含足迹、对话、晨报计划和个人同步数据。恢复只在隔离网络中进行。回滚托管版要保留当前主库及其解密密钥，先停写、核对增量，再恢复同一数据库。禁止重新开放 Beta 或用旧库覆盖主库。数据库就绪只证明连通，模型与设备工具须单独探测。

1. 把原生端剩余的好友、附件、订阅、附近体验从 Supabase 迁入 Go，删除旧会话类型、匿名同步和相应 SDK。当前账号路径已经切断旧认证，其他依赖旧配置的功能可能不可用。
2. 将 [Web 数据访问层](../../apps/web/src/lib/repos.ts)、[数据包](../../packages/data/src)和[刷新任务](../../apps/worker/src/index.ts)的公开体验目录与证据刷新迁入同一 API。保留来源、置信度、采集时间和地理索引。确认没有共享依赖再删除外部资源。
3. 以 TripWorkspace 为正式行程的唯一写入点，消除旧行程写入和重复提醒。把 Companion 工具能力放入同一份声明，移除旧请求头与历史执行循环。以[任务验收用例](../../scripts/evals/agent-harness/README.md)验证重启、撤权、重复确认后再删除旧代码。

## 参考与取舍

[Immich](https://docs.immich.app/install/docker-compose/) 的 Compose 部署便于把数据库、API 和 Worker 一起安装。Roamorrow 让原生 Host 负责引导，减少用户直接编辑环境文件的机会。[Syncthing](https://docs.syncthing.net/intro/getting-started.html) 的设备配对适合借鉴，旅行数据要求用户确认服务器，二维码只传短期票据。[Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) 提供私网 HTTPS，省去路由器端口映射，远程手动连接需要两端在同一私网。[Google 的身份校验指南](https://developers.google.com/identity/sign-in/ios/backend-auth)说明了稳定身份标识的用途。
