# 链接研究与行程：实现与验收记录

2026-11-02，用户已授权设计、实现，并按 eval 验收。最初实现位于独立分支
`codex/link-research-itinerary-design`；基线为 `6dd904ed`。用户随后明确要求发布
TestFlight beta，发布准备继续于 `codex/get-364-link-to-trip`，由
[GET-364](https://linear.app/getyak/issue/GET-364/build-travel-plans-from-shared-links-and-ship-the-beta)
跟踪。本记录分别列出源码实现、后端运行、CI、上传和账号/真机验收；各项状态互不替代。

用户在聊天发送链接后，立即保留研究卡，再读取正文、结合当前消息和已有上下文研究。
明确目的地优先于地图城市；已授权定位只提供附近公共城市中心，不另行请求定位权限。
资料与草稿自动保存，日期未知可保持未定，未定位的候选保留在列表里而不生成地图 pin。

```mermaid
flowchart TD
  input[聊天中的链接或明确继续研究] --> retain[持久化研究卡与输入身份]
  retain --> source[安全读取公开正文与嵌入页]
  source --> research[搜索地点和公开资料 核实字段 保存依据与未知项]
  research --> draft[同一份可修改草稿 列表与地图]
  draft --> edit[用户修改日期 时间 名称和锁定字段]
  edit --> draft
  draft --> preview[展示精确变更与版本]
  preview -->|用户明确确认| apply[正式行程 CAS 或日历系统编辑器/API]
  apply --> receipt[保存逐项回执 不确定结果先核对]
  preview -->|拒绝| draft
  research -->|后台 断网 取消或预算到限| pause[保留检查点与部分成果]
  pause -->|用户继续| research
```

## 工具与写入边界

完整字段见 [tools 契约](2026-11-02-link-to-trip-tools.md)。模型能调用 14 个领域工具：

| 用途         | tools                                                                | 权限                                     |
| ------------ | -------------------------------------------------------------------- | ---------------------------------------- |
| 上下文、资料 | `get_travel_context`, `read_source`, `web_search`                    | 只读；公开请求不带账号凭据               |
| 地点与路线   | `search_places`, `get_place_evidence`, `estimate_route`              | 只读；不移动地图、不制造 Experience      |
| 研究         | `save_research`, `get_research`                                      | 当前归属的独立研究可自动保存             |
| 行程草稿     | `get_itinerary`, `save_itinerary_draft`, `preview_itinerary_changes` | 草稿可自动保存；正式行程只生成预览       |
| 日历与回执   | `list_calendar_events`, `preview_calendar_changes`, `get_operation`  | 单独授权读取；写入只生成预览或核对原操作 |

确认、实际写入、用户解锁以及更新基准版本属于可信原生界面，不能由模型传入
`approved=true` 获取。预览绑定账号、草稿版本、目标版本和上下文，15 分钟过期。
账号正式行程由 PostgreSQL 校验 owner 与版本；设备正式行程使用本地 CAS。
确认响应丢失时按 proposal 找回原回执，外部写入状态未知时只读核对，不重新创建。
读取私人日历后，新的 `read_source` 请求及网页/地点搜索被禁用；来源读取只能复用缓存。
路线估算只接受任务中已有的公开地点引用，不接收日历原文或任意坐标。

## 实现与检查点

- Go 网关限制公共地址、重定向、DNS、正文体积、嵌入深度、总读取数与输出大小；
  保留来源 block/hash、覆盖范围和失败状态。分享签名不进入展示 URL。
- 原生研究按账号/设备隔离并加密保存；保存与 tool 回执一起提交。
  输入版本、运行身份和文件 CAS 防止旧任务、退出账号和删除后的迟到结果写回。
- 6 次模型响应、24 tools、8 次正文读取（含嵌入）、4 个搜索 query、90 秒活动时间。
  退后台即暂停；重新打开保留部分结果，不宣称离开 App 后继续监控。
- 草稿编辑、日期与时区、锁定、来源范围、未知项、采用前后对比及逐项操作回执已有界面。
  Apple 仅单事件系统编辑器；保存只能记录系统报告，不能宣称最终字段已读回。
- Google API 适配器实现稳定事件身份、ETag、单独写权限、部分失败和对账。
  拒绝参与人、邀请、重复事件和未知归属事件写入。删除草稿不会自动删除外部日历。

## Eval 及发现的故障

[52 个验收场景](2026-11-02-link-to-trip-acceptance.md) 的可执行清单和证据工具位于
[`scripts/evals/link-to-trip`](../../../scripts/evals/link-to-trip/README.md)。报告逐项区分
contract、native、real_source、live_model、postgres 与 provider。缺少证据不能算通过。
最终执行报告包含代码 revision、源码指纹、实际命令、退出码与原始证据位置。

最初的 34 通过、0 失败、18 未验证报告绑定提交 `0f4cb6fb`，不能直接沿用为后续发布
提交的结果。发布回合已补充占位资料卡的重试恢复修复、迟到模型/provider 回执回归，
以及生产 `AIService` 4096 token 请求额度和钳位的 XCTest；后者仍需完整 App CI 执行。
A42 现在还要求 native 证据：已通过的目的地时区断言不能代替 DST 不存在/二义本地时间
消歧验收。当前提交的计数以重新生成的分层报告为准。

本轮曾真实复现并修复：旧实例覆盖删除标记、旧请求覆盖新输入、删除过程中失败导致崩溃、
日期无变化保存清空时间、日历旧回执复活已删除绑定、确认响应丢失后无查询入口、
以及真实模型因时间窗口缺时区连续保存失败、把设备时区当作目的地时区。地点 provider 的 IANA 时区现已进入草稿/服务端校验；已知目的地时区不能被设备时钟替换。失败日志与后续回归分别保留，重跑本身不算修复。

## 2026-11-03 发布准备记录

用户已将 `getyak/roamorrow` 设为私有，并明确选择后续后端和 TestFlight 均在本机发布。
旅行数据使用 Mac 上专属常驻 PostgreSQL；Supabase 继续提供原项目的账号身份验证，
不因此创建替代账号或迁移历史。操作入口见[本地发布 runbook](../../operations/local-publishing.md)
与[后端 runbook](../../operations/travel-beta-backend.md)。`scripts/release` 已实现本地发布流程，
main push 自动上传已移除，原 hosted 上传只保留手动恢复路径；本记录尚未确认 merge 或上传。

用户已启用独占 Funnel `10000` HTTPS 入口，本机通过该 origin 验证了来源网关读取，
原有 Serve handlers 未改动。该证据只说明本机 HTTPS/runtime 路径可读，不能替代外网视角、
账号端到端、最终 archive 配置或实际 TestFlight 手机验收。

`73a4450b` 的一次新 eval 为 29 通过、1 失败、22 未验证。独立复核确认 A14 的失败来自
grader 对字段别名及“来源明确说明未知”表述的误判：地点 `place.openingHours` 为 unknown，
有依据的来源 claim 只支持“来源没有给出/明确未知”，不支持“场馆已开放”。`378469e8` 已修正
[判定器](../../../scripts/evals/link-to-trip/availability.py)，
加入[捕获 fixture](../../../scripts/evals/link-to-trip/fixtures/a14-captured-uncertainty.json)
与 5 项[negative/alias 回归](../../../scripts/evals/link-to-trip/test_availability.py)。这没有放宽产品的
事实、来源或 unknown 边界；新的完整 eval 尚待生成，不能把旧失败报告改写成当前全通过。

早期 `03c2c087` 候选已完成完整 App 编译；该轮单元记录有 2176 项测试、14 项跳过，
并暴露一个旧 catalog 断言失败，后续已修复。仓库改为私有前后，`73a4450b` 原生 CI 在排队时
取消，不能记作当前完整原生门禁通过。初轮 Sentry 下载超时、早期编译结果、后续修复和当前
提交的 CI 结果须分别保留。

默认测试账号两次登录均返回 HTTP `400`。已核对公钥的 anon role 与项目引用匹配，
Auth settings 返回 `200`；这些只证明配置读取，不能宣称登录、profile 或账号行程读回已通过。

## 当前限制与发布门槛

1. 原 Muse 分享实测返回访问受限。保留 blocked 卡和补充材料入口，不声称读到了正文。
2. 旧 `ItineraryStore` 的 v1 owner/同步迁移、旧 itinerary 绑定后原位修改尚未实现；
   A46/A47 保持未验证。v2 正式行程独立保存，不进入旧 LWW 同步，不自动迁移历史记录。
3. 原生组件测试与早期完整 App 编译不能代替当前提交的完整原生门禁。初轮曾受
   Sentry 8.58.2 下载超时阻塞；后续编译、单元修复和排队取消记录见上文，当前尚无完整原生通过结果。
4. Apple 实际保存与系统中改时间、Google 真实账号读写/ETag/回执故障场景、
   compact/VoiceOver 和物理设备体验仍需各自证据；本轮没有写入真实用户日历。
5. 初轮实现时 Linear 工具不可用，因此当时未创建无关联 PR。发布回合已建立 GET-364；
   PR、当前提交 CI、合并、上传和 Apple 处理结果仍须分别读回，不能由 issue 的存在推定。
6. 本机专属数据库和 Funnel 来源网关已有运行证据；最终 Release/TestFlight archive 的
   配置、账号端到端和物理设备仍未验收。后端可读与本地发布脚本存在不等于已经上传或 Apple 已处理完成。

以上限制均阻止宣称“52 项全部通过”或“已上线”。已有实现和回归可以继续评审，
迁移与真实 provider 验收需要补齐后才能开放对应能力。
