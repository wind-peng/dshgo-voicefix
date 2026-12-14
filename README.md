# dshVoiceFix

dsh-Go（`io.github.ccch1mneyyy.dshgo`）iOS 版「一拨语音就闪退」的运行期补丁，编译成单个 arm64 dylib，用 TrollStore / TrollFools 注入已安装的 App，不需要重编整个 Flutter 工程。

## 崩溃原因

崩溃日志（`Runner-2026-12-13-235046.ips`，iOS 16.1 / dshgo 1.9.0）的 `lastExceptionBacktrace`：

```
-[AVAudioEngine connect:to:format:]
  AVAudioPlayerNodeImpl::SetOutputFormat
  AUInterfaceBaseV3::SetFormat
  AVAE_RaiseException / _AVAE_CheckSuccessAndNoNSError
```

`app/ios/Runner/VoiceChannel.swift` 的 `open(_:)` 直接用 TTS 的源格式（例如 16 kHz / 单声道 / Int16）连接播放节点：

```swift
engine.connect(player, to: engine.mainMixerNode, format: format)
```

通话模式下音频引擎已启用 voice processing，混音器跑在硬件格式（48 kHz）。AVAudioEngine 不会自动重采样，格式不一致时在 `_Connect` 里断言失败抛 NSException，主线程没人捕获 → `std::terminate` → `abort`，所以每次拨号必崩。

## 补丁做了什么

1. **`-[AVAudioEngine connect:to:format:]`**（含多总线版本）：连接目标是 `mainMixerNode` / `outputNode` 且传入格式与混音器输出格式不一致时，改用 `mainMixerNode.outputFormatForBus:0`；格式非法（采样率 0 / 声道 0）时传 `nil`。整个过程包在 `@try` 里，即使仍然抛异常也只用 `nil` 重试，绝不让异常逃出去杀进程。
2. **`-[AVAudioPlayerNode scheduleBuffer:...]`**（4 个重载）：连接格式被改成硬件格式后，调度 16 kHz buffer 同样会断言，所以入队前用 `AVAudioConverter` 把 PCM 转成该节点实际的输出格式。
3. 注入后在 `NSLog` 和 `NSTemporaryDirectory()/dshVoiceFix.log` 里留下记录，可确认补丁是否真的加载、有没有真的触发重采样。

## 编译

仓库自带 GitHub Actions（`macos-14`，公共仓库免费），push 到 `main` 或手动 `workflow_dispatch` 即可，产物为 `TrollVoiceFix` artifact。

本地编译等价命令：

```bash
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=15.0 -O2 -fobjc-arc -fblocks \
  -isysroot "$SDK" -dynamiclib \
  -install_name @executable_path/TrollVoiceFix.dylib \
  -o TrollVoiceFix.dylib VoiceFix.m \
  -framework AVFAudio -framework AVFoundation -framework Foundation
```

## 注入

TrollFools：选中 dsh-Go → 注入 → 选择 `TrollVoiceFix.dylib` → 重启 App。

验证：

```bash
# 设备上（Filza/SSH）
cat $TMPDIR/dshVoiceFix.log
# 或
log stream --predicate 'eventMessage CONTAINS "dshVoiceFix"'
```

`load` 之后每次拨语音应能看到 `connect: remap ... -> mixer hardware ...` 和 `converted ... frames`，App 不再闪退。

## 说明

- 只作用于进程内的系统类，宿主 App 代码一行不改，卸载/取消注入即恢复原状。
- 必须 arm64（iPhone 13 / iOS 16.1 满足），最低 iOS 15。
- 只修复音频图格式问题；如果后续崩溃栈换到别的子系统（权限、CallKit），这个补丁不会掩盖它，日志会照常出现在系统崩溃记录里。
