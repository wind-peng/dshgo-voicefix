# TrollVoiceFix — dsh-Go iOS 语音通话闪退修复（dylib，TrollStore 注入）

不重编整个 App，只做一个运行时 dylib，用 **TrollFools / TrollStore 注入**到已安装的 dsh-Go（Runner）里，修掉一拨语音就闪退的问题。

## 崩溃原因

崩溃栈（`Runner-*.ips`）：

```
-[AVAudioEngine connect:to:format:]
  → AVAudioPlayerNodeImpl::SetOutputFormat
  → AUInterfaceBaseV3::SetFormat
  → AVAE_RaiseException / _AVAE_CheckSuccessAndNoNSError
  → 主线程 NSException 未捕获 → std::terminate → abort (SIGABRT)
```

`app/ios/Runner/VoiceChannel.swift` 的 `open(_:)`（约 691 行）：

```swift
let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                           channels: 1, interleaved: true)   // TTS 源格式，16 kHz 单声道 Int16
engine.connect(player, to: engine.mainMixerNode, format: format)
```

通话模式下引擎开了 voice processing，混音器跑在硬件格式（48 kHz），TTS 的 16 kHz 单声道格式直接拿去连接，`AUInterfaceBaseV3::SetFormat` 断言失败抛 NSException，没人接就 abort。所以是**每次必崩**，跟麦克风权限无关。

## 修法

`VoiceFix.m` 在运行时做四件事：

1. **`-[AVAudioEngine connect:to:format:]` / `connect:to:fromBus:toBus:format:`**
   目标节点是 `mainMixerNode` 时，把传入格式换成 `mainMixerNode.outputFormatForBus:0`；格式无效就传 `nil` 让引擎自取；所有异常用 `@try/@catch` 拦截，绝不让 NSException 跑到顶层。
2. **`-[AVAudioPlayerNode scheduleBuffer…]`（4 个重载）**
   入队前用 `AVAudioConverter` 把 16 kHz 单声道 Int16 PCM 转成节点实际输出格式（48 kHz Float32），再 `scheduleBuffer`；异常同样拦截并回退。
3. **`-[AVAudioEngine startAndReturnError:]`**
   拦截 AVAE 在 start 阶段抛的异常，转成 NSError 返回，避免二次闪退。
4. **日志** 写入 App 沙盒 `tmp/dshVoiceFix.log`，用 Filza 打开
   `/var/mobile/Containers/Data/Application/<dsh-Go 的 UUID>/tmp/dshVoiceFix.log` 可以看每一步命中情况。

## 编译

GitHub Actions `macos-15-intel` runner，iPhoneOS SDK，`clang -arch arm64 -dynamiclib`，不需要 Theos、不需要签名证书。产物：`TrollVoiceFix.dylib`（arm64，ad-hoc 签名，约几十 KB）。

## 用法（TrollStore）

1. 下载 Actions 产物 `TrollVoiceFix.zip`，解出 `TrollVoiceFix.dylib`。
2. 打开 **TrollFools**（或 TrollStore 的注入功能），选择已安装的 **dsh-Go / Runner**。
3. 点「注入」，选 `TrollVoiceFix.dylib`，确认。
4. 重新打开 dsh-Go，拨一次语音通话。

确认生效：App 沙盒 `tmp/dshVoiceFix.log` 里出现
`TrollVoiceFix 1.2.0 已加载` 和 `connect 混音器: 入参 24000Hz/1ch/fmt1i -> 采用 48000Hz/1ch/fmt3p`（具体数值以实际为准）。

## 1.2.0（适配 dsh-Go 2.1）

App 侧语音相关源码（`VoiceChannel.swift`、`speech_audio.dart` 等）与 1.9.2 一致，
但 2.1 上出现「不崩也没声音」。1.2.0 修掉 1.1.1 的一个判据缺陷：`VFFixBuffer`
原先只比较采样率和声道数，当 TTS 格式与节点格式同为 48 kHz 单声道、仅公共格式
不同（Int16 对 Float32）时被误判为「无需转换」，原样 `scheduleBuffer` 抛异常后
被吞掉，表现就是静音；现在四项全比（采样率、声道、公共格式、是否交织）。同时
补充 connect / schedule / play 各环节日志，便于从 `tmp/dshVoiceFix.log` 判断
插件是否加载、缓冲是否转换、播放是否被调用。

## 1.3.0（修复 2.1 静音根因）

实测日志（2.1.0）显示：每次通话只入队了第一句的 8640 帧（0.36 s），之后不再有
缓冲，`play()` 也不完成，播放永远是静音。根因与 issue #3888 里第 3 条一致：
通话启动时 `VoiceChannel.startCall` 只装了麦克风 tap 就 `engine.start()`，第一句
回复才调用 `engine.connect(player, to: mainMixerNode, ...)`；已运行的引擎不会给
后挂的 player 分配 IO 周期，`play()` 抛 `_player_did_not_see_an_IO_cycle` 或干脆
不渲染（完成回调不触发，Dart 侧 `pending` 不减少，后续音频不再写入）。

1.3.0 的修法：hook `-[AVAudioEngine startAndReturnError:]`，在 engine start **之前**
扫描 `attachedNodes`，把已 attach 的 `AVAudioPlayerNode` 先连到 `mainMixerNode`
（格式取混音器当前输出格式）；之后 App 在 `open()` 里再做 connect 时直接跳过，
不改动运行中的音频图。这样 player 从一开始就在引擎图里，能拿到 IO 周期正常出声。

卸载：TrollFools 里点「移除」对应 dylib，或重装 App。

## 说明

- 只 hook 系统 `AVFAudio` 的公开 ObjC 方法，不依赖 dsh-Go 的 Swift 符号名，App 小版本更新后一般仍然有效。
- 有语音处理需求的其它场景（比如朗读）也会走同一套 hook，格式一致时原样放行，不做多余转换。

## 1.4.0（通话中继续用外部 / 系统语音模型）

dsh-Go 2.1 的 `IOSCompanionVoice` 在通话中申请 `.companion` 共享音频租约时，
会被 `IOSAudioSessionCoordinator` 因 `.call` 角色挡住（上游 issue #3888），
所以把朗读音源设成外部 TTS（OpenAI 兼容 / 预设 / 自定义）或系统语音时，
通话里模型回复永远播不出来，只会听到 0.36 秒的「思考提示音」。

1.4.0 在通话进行中（audio session 为 `playAndRecord` + `voiceChat`）挂接
`-[FlutterMethodChannel setMethodCallHandler:]`，把 `dsh/companion_voice` 通道的
`ready / play / speak / stop` 直接接管：
- `play`：用 `AVAudioPlayer` 播放 Dart 已下载到沙盒的外部 TTS 音频文件（WAV/MP3）；
- `speak`：用 `AVSpeechSynthesizer` 读系统语音（外部音源失败回退时也用这条）；
- 按 Dart 侧协议回发 `start / range / done / stopped / error` 事件；
- 非通话时原样交回 App 自带的原生实现，不影响伙伴小屋与普通朗读。
