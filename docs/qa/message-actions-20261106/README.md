# GET-415 验收记录

本机代码与交互验收通过；PR 尚未合并，GitHub Actions 被账户预算阻止启动。

## 已实现

- 语音原件先保存到聊天，再自动转写并内联显示。新语音识别成功后 AI 才回应；失败保留录音和重试入口，原件预览/分享入口保留。
- 每个可见气泡独立长按、复制、引用和表情回应；不再将同一轮的全部气泡一起浮起。
- 原生菜单含快捷表情和完整表情选择，选中表情可再次撤销；按气泡持久化。
- 左滑露出引用按钮，滑足距离直接引用；短滑、右滑和失活复位，播放/图片/文件/地图按钮保留操作。

## 最终验证

| 范围                                                          | 结果                                                                                   |
| ------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| 全 App build-for-testing，Debug / 占位配置                    | 通过，未安装或发布正式 App                                                             |
| Primary iPhone：iPhone 17 Pro / iOS Simulator 26.5            | **16/16 XCUITest 通过，0 失败、0 跳过**                                                |
| 生产 Store/runtime/timeline/持久化宿主                        | **175 项通过**                                                                         |
| 生产音频控制器 + 惰性框架边界                                 | **25 项通过**                                                                          |
| iOS 17 arm64 Simulator 目标类型检查                           | 通过；不代表 iOS 17 运行时验收                                                         |
| 本地化、硬编码英文、中文标点、strings 格式、Swift parse、diff | 通过                                                                                   |
| 独立审查                                                      | 已修复确认的取消/晚到结果/重试竞争、菜单关闭、原件入口及短气泡布局问题；无待处理 P0/P1 |

原生 UI 使用独立 bundle，不登录、不读真实聊天。语音成功文字为预置样本，失败/取消由注入的识别边界验证；静音 WAV 只验证真实音频按钮到 AudioSession 的路径。不能据此宣称真实麦克风/Speech 成功。

生产源码对应 `4fc7f6e9`；验收 fixture 对应 `00bebeb7`。后续仅更新文档与截图，11 个生产输入文件的 SHA-256 已核对一致，见 [verification.json](verification.json)。完整 xcresult、构建日志、宿主记录与源码指纹已保存到 `/Users/cubxxw/.local/share/roamorrow/verification/get-415-20261106-TVLzns`。

## 截图

- [仅第二条气泡浮起的原生菜单](screenshots/single-message-menu.png)
- [更多表情](screenshots/emoji-picker.png)
- [左滑引用](screenshots/swipe-reply.png)
- [实际深色外观下的语音文字](screenshots/voice-dark.png)

复现工程和边界说明见 [fixture-notes.md](fixture-notes.md)；本地分支排查见 [local-branch-audit.md](local-branch-audit.md)。原生 palette 单项尺寸由系统控制；自定义按钮为 44pt，完整表情面板为 56pt。

## 仍未验收

真实录音与 Speech 权限/识别成功、实体设备、VoiceOver 实际朗读、系统 Reduce Motion、iOS 17 运行时布局，以及 TestFlight/生产发布均未在本轮证明。

当前 PR704 / PR705 的 GitHub 作业均因 Actions 预算没有启动。恢复预算并重跑最新提交的适用 CI 后才能合并；GET-414、GET-415 保持 In Progress / need human，没有提前关闭。
