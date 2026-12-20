# 旅伴何时开口

如果用户只想在九点收到一次提醒，iPhone 会预约本机通知。如果用户说“到时看看我需不需要出门”，服务端会唤起 DSH。旅伴可以先不说话，选个更合适的时间复查。有用的建议可以只写进聊天，值得打扰时再通知。用户可以随时改时间、暂停或删除任务。旅伴自己选的复查时间不会改掉用户设的每日时间。

## 从上海到东京

假设设备在上海记录到疑似飞行，三小时后在东京记录到步行。每条观测都注明来源和设备时区，旅伴能区分活动开始时间和最近一次观测时间。切换时区本身无法证明跨国，飞行阶段结束也无法证明航班已落地。

在合成行程的真实模型测试里，旅伴把地铁出口建议写进聊天。给上条消息加上“刚下飞机想安静一小时”的反馈后，同样的行程在东京时间 19:00 没有新消息，旅伴选了 20:00 复查。到点后如果观测过期，服务端会等到有新证据。模拟测试另外验证了复查时仍能看到原来的出发地和计时起点。

## iPhone 提供哪些线索

在旅伴调度里新建旅途任务，单独打开城市和时区感知。足迹继续管理定位权限，沿用现有的步行分类、[到访监测](https://developer.apple.com/documentation/corelocation/cllocationmanager/startmonitoringvisits%28%29)和显著位置变化。始终定位允许后台接收系统事件。iOS 决定何时给出观测，无法保证整点采样。

受保护位置跳过地理查询。其他位置先在本机把经纬度取到小数点后两位，再请 Apple 解析城市和国家或地区。发给旅伴的事件不含坐标。附近的公开体验名称、日历忙碌时段和保存的路线各有独立开关。漫步分类和系统到访都只能提供线索，无法证明用户坐了多久。

## 反馈和通知

用户可以在调度页点开最近的消息，选择反馈，补充一句自己的习惯，之后还能修改或撤回。同一对话以后的检查会看到明确反馈、当时的活动类型和时间。忽略通知不会生成偏好。删除任务也会删除关联反馈，已经写入聊天的消息仍按聊天记录管理。

要在应用关闭时提醒用户，服务端需要配置 [APNs](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns)。用户需要允许系统通知，开启本机远程提醒，并授权对应的任务。同一账号优先选最近登记的设备，注册有效期为 48 小时，回到应用时续期。锁屏隐藏正文，可用[通知操作](https://developer.apple.com/documentation/usernotifications/declaring-your-actionable-notification-types)反馈。推送只在五分钟内有效。苹果返回成功表示接受请求，无法证明手机已显示。发送结果不确定时不重复投递。

## 运维与验证

服务端依次应用 `0026_companion_checks.sql`、`0027_companion_check_context.sql`，启用 DSH 运行时和对应 Worker。推送复用已有签名配置 `HARNESS_DAILY_BRIEF_APNS_TEAM`、`HARNESS_DAILY_BRIEF_APNS_KEY_ID`、`HARNESS_DAILY_BRIEF_APNS_TOPIC`、`HARNESS_DAILY_BRIEF_APNS_KEY_BASE64`。设备授权与日报分开。开发签名使用 development，商店构建使用 production。缺少签名配置时，远程注册返回 503，聊天仍能同步。

在隔离数据库中运行 `go test ./internal/harness -run '^TestCompanionCheck' -count=1 -v`。真实模型用例需要测试 Worker 的 `ROAMORROW_LIVE_CHECK_URL` 和 `ROAMORROW_LIVE_CHECK_TOKEN`。设置 `ROAMORROW_LIVE_CHECK_WALL=1` 可验证真实时钟。在真机上还要确认锁屏能收到通知，点按能打开调度页。撤回反馈后，下一次检查应看不到它。退出账号并成功注销设备后，新的消息不应再投递到这台设备。

[OpenClaw Heartbeat](https://docs.openclaw.ai/automation/heartbeat) 给了旅伴选择沉默的思路。移动端按证据变化或已约定的时间唤醒，避免持续轮询模型。[Home Assistant](https://companion.home-assistant.io/docs/notifications/actionable-notifications/) 把通知操作和原事件关联。这里用消息编号定位反馈，由服务端再核对归属。
