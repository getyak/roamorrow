# GET-415 隔离 UI 验收说明

本目录的 fixture 使用真实 `CompanionMessageRow`、`CompanionMessageActionsView`、`CompanionAudioMessage`、`CompanionMediaViews` 与 `CompanionMediaService`。它有独立 bundle ID，不登录、不调用模型，也不读取真实聊天文件。

地图服务只提供一个固定名称，网页研究卡为空边界。音频测试向生产 AudioMessage 注入固定失败的识别闭包，只记录调用次数，不触发 Speech 权限，不证明真实识别成功。照片是隔离生成的绿色 PNG，音频是隔离生成的有效 8 秒静音 PCM WAV。测试播放按钮到真实 AudioSession 的路径；结果若是 error，只能证明按钮动作到达服务。

`MessageActionsFixtureApp.swift` 是隔离 app 的入口；正式 app 不能编译这个 `@main` 或 `MessageActionsFixtureBoundaries.swift`。`MessageActionsUITests.swift` 面向 bundle `com.solocompass.message-actions-fixture`。独立工程需要生产的 Home/Media models、ReplyLayout、HomeStyle，以及上述真实 UI/MediaService；不可同时加入原 App 入口或真实 ExperienceService。

16 个验收用例覆盖：

1. 第二段菜单仅预览和引用第二段，保留 part index。
2. 复制只取所按段落。
3. 快捷表情只落到所按段落，再次点击撤销。
4. 扩展表情保留段落身份。
5. 短滑复位、足够距离左滑直接引用。
6. 部分左滑露出至少 44pt 的引用按钮。
7. 已展开后右滑关闭，不引用。
8. 纵向滚动与真实文件按钮保留交互。
9. 引用草稿可取消，原消息仍保留。
10. 语音首次自动尝试一次；显式重试一次；失活恢复不自动增加次数。
11. 既有语音转写直接内联，不启动该条的识别，通过 fixture 的 preferredColorScheme(.dark) 和环境断言保存实际深色截图。
12. 真实照片与地图按钮保留动作。
13. 真实播放按钮动作到达 AudioSession。
14. 气泡展开后失活再恢复，引用按钮复位。
15. 辅助功能大字号下表情选择仍可达。
16. 语音原件入口仍能打开既有预览/分享路径。

关键状态通过 `XCTAttachment(.keepAlways)` 保存：单段长按原生菜单、扩展表情面板、左滑引用按钮、深色内联转写。所有测试也保留结束截图。

已完成的静态验证：iOS 17 arm64 Simulator 目标的 `swiftc -typecheck` 通过；Swift 源 parse 与 `git diff --check` 通过。AttributedString.link 的 Swift 6 Sendable 诊断来自原格式化代码；最终全 App 原生构建及 16/16 XCUITest 已通过，详见 README.md 与 verification.json。类型检查不能替代 Simulator 手势、VoiceOver 或真机验收。

仍需人工/设备检查：VoiceOver 实际朗读与自定义操作、Reduce Motion 的系统设置、iOS 17 运行时菜单布局、真实录音/Speech 权限及识别成功、真机播放与停止。

## 复现

工程定义见同目录 `project.yml`。先创建登记产物目录，再生成工程到该目录，测试通过共享 `dev-ios-session`，不安装或覆盖正式 App 的 bundle：

```bash
QA_OUT="$(dev-storage-guard new-artifact get-415-message-actions)"
export MESSAGE_ACTIONS_SOURCE_ROOT="$PWD"
xcodegen generate --spec docs/qa/message-actions-20261106/project.yml --project "$QA_OUT" --project-root "$QA_OUT"
export MESSAGE_ACTIONS_QA_OUT="$QA_OUT"
dev-ios-session run --timeout 1800 -- bash -c 'xcodebuild test \
  -project "$MESSAGE_ACTIONS_QA_OUT/MessageActionsQA.xcodeproj" -scheme MessageActionsQA \
  -destination "platform=iOS Simulator,id=$IOS_SIMULATOR_ID" \
  -derivedDataPath "$MESSAGE_ACTIONS_QA_OUT/DerivedData" \
  -resultBundlePath "$MESSAGE_ACTIONS_QA_OUT/Tests.xcresult" \
  -parallel-testing-enabled NO -jobs 2 CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO'
```

测试前按仓库要求检查 pause、resources 和 audit。保留 xcresult、截图和源码 revision 后，仅回收本任务无活动引用的可重建产物。

原生快捷 palette 的单项宽度由 UIKit 固定（本轮约 39pt，纵向约 54pt）；SwiftUI frame 不会放大其原生点击布局。44pt 要求针对自定义引用/选中反应/原件按钮，完整表情面板使用 56pt 目标。保留系统原生菜单，不将静态 frame 声称为已验证的更大触区。
