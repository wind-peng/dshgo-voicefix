// TrollVoiceFix — dsh-Go (Runner) iOS 语音通话闪退运行时修复
//
// 崩溃链（Runner-*.ips）:
//   -[AVAudioEngine connect:to:format:]
//     -> AVAudioPlayerNodeImpl::SetOutputFormat
//     -> AUInterfaceBaseV3::SetFormat
//     -> AVAE_RaiseException (_AVAE_CheckSuccessAndNoNSError)
//     -> 主线程 NSException 未捕获 -> std::terminate -> abort (SIGABRT)
//
// VoiceChannel.open(_:) 用 TTS 自己的格式直接连混音器:
//   AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)
//   engine.connect(player, to: engine.mainMixerNode, format: format)
// 通话模式下引擎带 voice processing，混音器跑在硬件格式（48 kHz 立体声），
// 两边采样率/声道对不上，AVAE 断言失败抛 NSException。
//
// 本 dylib 做四件事:
//   1. -[AVAudioEngine connect:to:format:] / connect:to:fromBus:toBus:format:
//      连混音器时把格式换成混音器真实输出格式；异常一律拦截，绝不外抛。
//   2. -[AVAudioPlayerNode scheduleBuffer...] 四个重载：用 AVAudioConverter
//      把 16 kHz Int16 单声道 PCM 转成节点实际输出格式再入队，异常拦截。
//   3. -[AVAudioEngine startAndReturnError:] 拦截 AVAE 抛出的 NSException，
//      转成 NSError 返回，避免二次闪退。
//   4. 全过程写日志到沙盒 tmp/dshVoiceFix.log，方便定位。
//
// 链接: -framework AVFAudio -framework AVFoundation -framework Foundation

#import <Foundation/Foundation.h>
#import <AVFAudio/AVFAudio.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <dlfcn.h>
#import <unistd.h>
#import <string.h>

static NSString *const kVFMarkerName = @"dshVoiceFix.log";
static const char *kVFVersion = "1.4.1";

static int gVFConvertLogs = 0;
static int gVFPlayLogs = 0;

// 记录 player 是否已经连到某个 engine 的混音器，避免重复 connect。
static const void *kVFConnectedEngineKey = &kVFConnectedEngineKey;

static BOOL VFIsPlayerConnectedTo(AVAudioNode *player, AVAudioEngine *engine) {
  if (!player || !engine) return NO;
  return objc_getAssociatedObject(player, kVFConnectedEngineKey) == engine;
}

static void VFSetPlayerConnectedTo(AVAudioNode *player, AVAudioEngine *engine) {
  if (!player) return;
  objc_setAssociatedObject(player, kVFConnectedEngineKey, engine,
                           OBJC_ASSOCIATION_ASSIGN);
}

static void VFLog(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);

  NSLog(@"[TrollVoiceFix] %@", msg);

  @try {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:kVFMarkerName];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
      [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
      [fh seekToEndOfFile];
      [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
      [fh closeFile];
    }
  } @catch (__unused NSException *e) {
  }
}

#pragma mark - 格式描述与 PCM 转换

static NSString *VFDescribeFormat(AVAudioFormat *f) {
  if (!f) return @"(nil)";
  return [NSString stringWithFormat:@"%.0fHz/%uch/fmt%ld%@", f.sampleRate,
                                    (unsigned)f.channelCount, (long)f.commonFormat,
                                    f.isInterleaved ? @"i" : @"p"];
}

static BOOL VFFormatUsable(AVAudioFormat *f) {
  return f != nil && f.sampleRate > 0 && f.channelCount > 0;
}

// 采样率、声道数、公共格式、是否交织，四项全同才能直接入队；
// 只看采样率和声道会漏掉 Int16 vs Float32 的差别（同样 48k/1ch 也放不出声）。
static BOOL VFFormatsEqual(AVAudioFormat *a, AVAudioFormat *b) {
  if (!a || !b) return NO;
  return a.sampleRate == b.sampleRate && a.channelCount == b.channelCount &&
         a.commonFormat == b.commonFormat && a.isInterleaved == b.isInterleaved;
}

// 把 src 转成 dst 的格式；不需要转或转换失败时原样返回，让上层继续降级而不是崩溃。
static AVAudioPCMBuffer *VFConvertBuffer(AVAudioPCMBuffer *src, AVAudioFormat *dst) {
  if (!src || !VFFormatUsable(dst) || src.frameLength == 0) return src;

  AVAudioFormat *sf = src.format;
  if (!VFFormatUsable(sf)) return src;
  if (VFFormatsEqual(sf, dst)) return src;

  @try {
    AVAudioConverter *conv = [[AVAudioConverter alloc] initFromFormat:sf toFormat:dst];
    if (!conv) {
      VFLog(@"converter 建不出来 %@ -> %@", VFDescribeFormat(sf), VFDescribeFormat(dst));
      return src;
    }

    double ratio = dst.sampleRate / sf.sampleRate;
    AVAudioFrameCount cap = (AVAudioFrameCount)ceil((double)src.frameLength * ratio) + 64;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:dst frameCapacity:cap];
    if (!out) return src;

    __block BOOL fed = NO;
    NSError *err = nil;
    AVAudioConverterOutputStatus st =
        [conv convertToBuffer:out
                        error:&err
            withInputFromBlock:^AVAudioBuffer *_Nullable(AVAudioPacketCount inNumberOfPackets,
                                                        AVAudioConverterInputStatus *_Nonnull outStatus) {
              (void)inNumberOfPackets;
              if (fed) {
                *outStatus = AVAudioConverterInputStatus_EndOfStream;
                return nil;
              }
              fed = YES;
              *outStatus = AVAudioConverterInputStatus_HaveData;
              return src;
            }];

    if ((st == AVAudioConverterOutputStatus_HaveData ||
         st == AVAudioConverterOutputStatus_EndOfStream) &&
        out.frameLength > 0) {
      return out;
    }
    VFLog(@"转换失败 status=%ld err=%@", (long)st, err.localizedDescription);
  } @catch (NSException *e) {
    VFLog(@"转换抛异常: %@", e.reason);
  }
  return src;
}

#pragma mark - AVAudioEngine connect 拦截

static void (*gOrigConnect)(id, SEL, AVAudioNode *, AVAudioNode *, AVAudioFormat *);
static void (*gOrigConnectBus)(id, SEL, AVAudioNode *, AVAudioNode *, AVAudioNodeBus, AVAudioNodeBus,
                               AVAudioFormat *);

// 最近一次给播放节点连接时实际用的格式，节点自己报不出格式时拿它兜底。
static AVAudioFormat *gLastPlayerFormat = nil;

// 给这次连接挑一个引擎能接受的格式。
static AVAudioFormat *VFResolveConnectFormat(AVAudioEngine *engine, AVAudioNode *dest,
                                             AVAudioFormat *format) {
  BOOL intoMixer = (dest == engine.mainMixerNode);
  if (!intoMixer) return format;
  if (!VFFormatUsable(format)) {
    VFLog(@"connect 目标混音器，格式无效 %@，改为 nil", VFDescribeFormat(format));
    return nil;
  }

  AVAudioFormat *hw = nil;
  @try {
    hw = [engine.mainMixerNode outputFormatForBus:0];
  } @catch (NSException *e) {
    VFLog(@"取混音器输出格式失败: %@", e.reason);
  }
  if (!VFFormatUsable(hw)) {
    VFLog(@"混音器输出格式不可用 %@，保留原格式 %@", VFDescribeFormat(hw),
          VFDescribeFormat(format));
    return format;
  }

  VFLog(@"connect 混音器: 入参 %@ -> 采用 %@", VFDescribeFormat(format), VFDescribeFormat(hw));
  return hw;
}

static void vf_connect(AVAudioEngine *self, SEL _cmd, AVAudioNode *n1, AVAudioNode *n2,
                       AVAudioFormat *format) {
  BOOL isPlayer = [n1 isKindOfClass:objc_getClass("AVAudioPlayerNode")];
  BOOL intoMixer = (n2 == self.mainMixerNode);
  if (isPlayer && intoMixer && VFIsPlayerConnectedTo(n1, self)) {
    VFLog(@"player 已在 engine start 前连到混音器，跳过重复 connect（入参 %@）",
          VFDescribeFormat(format));
    return;
  }

  AVAudioFormat *use = format;
  @try {
    use = VFResolveConnectFormat(self, n2, format);
  } @catch (__unused NSException *e) {
    use = format;
  }

  @try {
    gOrigConnect(self, _cmd, n1, n2, use);
    if (isPlayer && intoMixer) {
      gLastPlayerFormat = use;
      VFSetPlayerConnectedTo(n1, self);
    }
    return;
  } @catch (NSException *e) {
    VFLog(@"connect 抛异常 %@: %@", e.name, e.reason);
  }

  if (use != nil) {
    @try {
      gOrigConnect(self, _cmd, n1, n2, nil);
      VFLog(@"connect 用 nil 格式重试成功");
      if (isPlayer && intoMixer) {
        VFSetPlayerConnectedTo(n1, self);
        @try {
          gLastPlayerFormat = [n1 outputFormatForBus:0];
        } @catch (__unused NSException *e2) {
        }
      }
      return;
    } @catch (NSException *e2) {
      VFLog(@"connect nil 重试失败: %@", e2.reason);
    }
  }

  @try {
    gOrigConnect(self, _cmd, n1, n2, format);
  } @catch (__unused NSException *e3) {
    VFLog(@"connect 全部失败，已拦截，不让它 abort");
  }
}

static void vf_connectBus(AVAudioEngine *self, SEL _cmd, AVAudioNode *n1, AVAudioNode *n2,
                          AVAudioNodeBus fromBus, AVAudioNodeBus toBus, AVAudioFormat *format) {
  BOOL isPlayer = [n1 isKindOfClass:objc_getClass("AVAudioPlayerNode")];
  BOOL intoMixer = (n2 == self.mainMixerNode);
  if (isPlayer && intoMixer && VFIsPlayerConnectedTo(n1, self)) {
    VFLog(@"player 已预连，跳过重复 connectBus（入参 %@）", VFDescribeFormat(format));
    return;
  }

  AVAudioFormat *use = format;
  @try {
    use = VFResolveConnectFormat(self, n2, format);
  } @catch (__unused NSException *e) {
    use = format;
  }

  @try {
    gOrigConnectBus(self, _cmd, n1, n2, fromBus, toBus, use);
    if (isPlayer && intoMixer) {
      gLastPlayerFormat = use;
      VFSetPlayerConnectedTo(n1, self);
    }
    return;
  } @catch (NSException *e) {
    VFLog(@"connectBus 抛异常: %@", e.reason);
  }

  @try {
    gOrigConnectBus(self, _cmd, n1, n2, fromBus, toBus, nil);
    VFLog(@"connectBus 用 nil 格式重试成功");
    if (isPlayer && intoMixer) {
      VFSetPlayerConnectedTo(n1, self);
    }
    return;
  } @catch (NSException *e2) {
    VFLog(@"connectBus nil 重试失败: %@", e2.reason);
  }

  @try {
    gOrigConnectBus(self, _cmd, n1, n2, fromBus, toBus, format);
  } @catch (__unused NSException *e3) {
    VFLog(@"connectBus 全部失败，已拦截");
  }
}

#pragma mark - AVAudioEngine start 拦截

static BOOL (*gOrigStart)(id, SEL, NSError **);

// 通话流程里 engine 先带着麦克风 tap 启动，第一句回复才去 connect player；
// 已运行的引擎不会给后挂的 player 分配 IO 周期，play() 要么抛
// _player_did_not_see_an_IO_cycle，要么不渲染、完成回调永不触发，听不到声音。
// 解决：engine start 之前，把已 attach 的 AVAudioPlayerNode 先连到 mainMixerNode。
static void VFPreparePlayersBeforeStart(AVAudioEngine *engine) {
  Class playerCls = objc_getClass("AVAudioPlayerNode");
  if (!playerCls || !gOrigConnect) return;

  NSSet *nodes = nil;
  @try {
    SEL sel = NSSelectorFromString(@"attachedNodes");
    if ([engine respondsToSelector:sel]) {
      nodes = ((NSSet * (*)(id, SEL))objc_msgSend)(engine, sel);
    }
  } @catch (NSException *e) {
    VFLog(@"取 attachedNodes 失败: %@", e.reason);
  }
  if (![nodes isKindOfClass:[NSSet class]] && ![nodes isKindOfClass:[NSArray class]]) return;

  for (id node in nodes) {
    if (![node isKindOfClass:playerCls]) continue;

    AVAudioFormat *hw = nil;
    @try {
      hw = [engine.mainMixerNode outputFormatForBus:0];
    } @catch (__unused NSException *e) {
    }
    if (!VFFormatUsable(hw)) {
      @try {
        hw = [engine.outputNode inputFormatForBus:0];
      } @catch (__unused NSException *e) {
      }
    }
    if (!VFFormatUsable(hw)) {
      hw = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:1];
    }

    if (VFIsPlayerConnectedTo(node, engine)) {
      @try {
        [engine disconnectNodeOutput:node];
      } @catch (NSException *e) {
        VFLog(@"预连前断开 player 失败: %@", e.reason);
      }
    }
    @try {
      gOrigConnect(engine, @selector(connect:to:format:), node, engine.mainMixerNode, hw);
      VFSetPlayerConnectedTo(node, engine);
      gLastPlayerFormat = hw;
      VFLog(@"engine start 前预连 player -> 混音器 %@", VFDescribeFormat(hw));
    } @catch (NSException *e) {
      VFLog(@"engine start 前预连 player 失败: %@ / %@", e.name, e.reason);
    }
  }
}

static BOOL vf_start(AVAudioEngine *self, SEL _cmd, NSError **error) {
  @try {
    if (![self isRunning]) VFPreparePlayersBeforeStart(self);
  } @catch (NSException *e) {
    VFLog(@"start 前预连流程抛异常: %@", e.reason);
  }
  @try {
    BOOL ok = gOrigStart(self, _cmd, error);
    VFLog(@"engine start %@%@", ok ? @"成功" : @"返回NO",
          (error && *error) ? [NSString stringWithFormat:@" err=%@", (*error).localizedDescription]
                            : @"");
    return ok;
  } @catch (NSException *e) {
    VFLog(@"engine start 抛异常: %@", e.reason);
    if (error) {
      *error = [NSError errorWithDomain:@"TrollVoiceFix"
                                   code:-1
                               userInfo:@{NSLocalizedDescriptionKey: e.reason ?: @"AVAudioEngine start failed"}];
    }
    return NO;
  }
}

#pragma mark - AVAudioPlayerNode scheduleBuffer 拦截

typedef void (^VFVoidBlock)(void);
typedef void (^VFCallbackBlock)(AVAudioPlayerNodeCompletionCallbackType);

typedef void (*VFSched1)(id, SEL, AVAudioPCMBuffer *, VFVoidBlock);
typedef void (*VFSched2)(id, SEL, AVAudioPCMBuffer *, AVAudioPlayerNodeCompletionCallbackType,
                         VFCallbackBlock);
typedef void (*VFSched3)(id, SEL, AVAudioPCMBuffer *, AVAudioTime *, AVAudioPlayerNodeBufferOptions,
                         VFVoidBlock);
typedef void (*VFSched4)(id, SEL, AVAudioPCMBuffer *, AVAudioTime *, AVAudioPlayerNodeBufferOptions,
                         AVAudioPlayerNodeCompletionCallbackType, VFCallbackBlock);

static VFSched1 gSched1;
static VFSched2 gSched2;
static VFSched3 gSched3;
static VFSched4 gSched4;

// 入队缓冲必须和连接时用的格式一致，否则 scheduleBuffer 里也会断言。
static AVAudioPCMBuffer *VFFixBuffer(AVAudioPlayerNode *node, AVAudioPCMBuffer *buf) {
  if (!buf || !node) return buf;
  @try {
    AVAudioFormat *dst = [node outputFormatForBus:0];
    if (!VFFormatUsable(dst)) dst = gLastPlayerFormat;
    if (!VFFormatUsable(dst)) {
      if (gVFConvertLogs < 40) {
        gVFConvertLogs++;
        VFLog(@"节点输出格式不可用，buffer 原样入队 %@", VFDescribeFormat(buf.format));
      }
      return buf;
    }
    if (VFFormatsEqual(dst, buf.format)) {
      if (gVFConvertLogs < 40) {
        gVFConvertLogs++;
        VFLog(@"buffer 与节点格式一致 %@ (%u 帧)，直接入队", VFDescribeFormat(buf.format),
              (unsigned)buf.frameLength);
      }
      return buf;
    }
    AVAudioPCMBuffer *converted = VFConvertBuffer(buf, dst);
    if (gVFConvertLogs < 60) {
      gVFConvertLogs++;
      if (converted != buf) {
        VFLog(@"buffer 转换 %@ -> %@ (%u -> %u 帧)", VFDescribeFormat(buf.format),
              VFDescribeFormat(dst), (unsigned)buf.frameLength, (unsigned)converted.frameLength);
      } else {
        VFLog(@"buffer 转换失败，只能原样入队 %@（节点要 %@）", VFDescribeFormat(buf.format),
              VFDescribeFormat(dst));
      }
    }
    return converted;
  } @catch (NSException *e) {
    VFLog(@"取节点格式失败: %@", e.reason);
    return buf;
  }
}

static void vf_sched1(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b, VFVoidBlock h) {
  AVAudioPCMBuffer *fixed = VFFixBuffer(self, b);
  @try {
    gSched1(self, _cmd, fixed, h);
    return;
  } @catch (NSException *e) {
    VFLog(@"scheduleBuffer1 抛异常: %@", e.reason);
  }
  if (fixed != b) {
    @try {
      gSched1(self, _cmd, b, h);
      VFLog(@"scheduleBuffer1 回退原始 buffer 成功");
    } @catch (NSException *e2) {
      VFLog(@"scheduleBuffer1 回退也失败: %@", e2.reason);
    }
  }
}

static void vf_sched2(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b,
                      AVAudioPlayerNodeCompletionCallbackType t, VFCallbackBlock h) {
  AVAudioPCMBuffer *fixed = VFFixBuffer(self, b);
  @try {
    gSched2(self, _cmd, fixed, t, h);
    return;
  } @catch (NSException *e) {
    VFLog(@"scheduleBuffer2 抛异常: %@", e.reason);
  }
  if (fixed != b) {
    @try {
      gSched2(self, _cmd, b, t, h);
      VFLog(@"scheduleBuffer2 回退原始 buffer 成功");
    } @catch (NSException *e2) {
      VFLog(@"scheduleBuffer2 回退也失败: %@", e2.reason);
    }
  }
}

static void vf_sched3(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b, AVAudioTime *when,
                      AVAudioPlayerNodeBufferOptions opts, VFVoidBlock h) {
  AVAudioPCMBuffer *fixed = VFFixBuffer(self, b);
  @try {
    gSched3(self, _cmd, fixed, when, opts, h);
    return;
  } @catch (NSException *e) {
    VFLog(@"scheduleBuffer3 抛异常: %@", e.reason);
  }
  if (fixed != b) {
    @try {
      gSched3(self, _cmd, b, when, opts, h);
      VFLog(@"scheduleBuffer3 回退原始 buffer 成功");
    } @catch (NSException *e2) {
      VFLog(@"scheduleBuffer3 回退也失败: %@", e2.reason);
    }
  }
}

static void vf_sched4(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b, AVAudioTime *when,
                      AVAudioPlayerNodeBufferOptions opts, AVAudioPlayerNodeCompletionCallbackType t,
                      VFCallbackBlock h) {
  AVAudioPCMBuffer *fixed = VFFixBuffer(self, b);
  @try {
    gSched4(self, _cmd, fixed, when, opts, t, h);
    return;
  } @catch (NSException *e) {
    VFLog(@"scheduleBuffer4 抛异常: %@", e.reason);
  }
  if (fixed != b) {
    @try {
      gSched4(self, _cmd, b, when, opts, t, h);
      VFLog(@"scheduleBuffer4 回退原始 buffer 成功");
    } @catch (NSException *e2) {
      VFLog(@"scheduleBuffer4 回退也失败: %@", e2.reason);
    }
  }
}


#pragma mark - 外部语音（dsh/companion_voice）通话旁路

static BOOL VFSwizzle(Class cls, SEL sel, IMP replacement, void **outOriginal);

// 2.1 的 IOSCompanionVoice 在通话中会被 IOSAudioSessionCoordinator 以 .companion
// 角色被 .call 组挡住（issue #3888），外部 TTS 永远报 audio/busy，听不到回复。
// 这里在通话进行中直接接手 Flutter 的 dsh/companion_voice 方法调用：
//   play  -> 用 AVAudioPlayer 播放 Dart 已下载好的音频文件
//   speak -> 用 AVSpeechSynthesizer 读出系统语音（回退/系统音源）
//   ready/stop -> 直接答复并管理状态
// 并通过同一个 channel 回发 start/range/done/stopped/error 事件给 Dart。

#import <AVFAudio/AVFAudio.h>

typedef void (^VFFlutterResult)(id _Nullable result);
typedef void (^VFFlutterHandler)(id _Nullable call, VFFlutterResult _Nullable result);

@interface VFCompanionBridge : NSObject <AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate>
@property (nonatomic, weak) id channel;
@property (nonatomic, strong) AVAudioPlayer *player;
@property (nonatomic, copy) NSString *playerID;
@property (nonatomic, strong) AVSpeechSynthesizer *synth;
@property (nonatomic, copy) NSString *speechID;
@property (nonatomic, copy) NSString *language;
+ (instancetype)shared;
- (BOOL)handleCall:(id)call result:(VFFlutterResult)result;
- (void)stopAllQuiet;
@end

static BOOL VFCallIsActive(void) {
  @try {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    return s.category == AVAudioSessionCategoryPlayAndRecord &&
           s.mode == AVAudioSessionModeVoiceChat;
  } @catch (__unused NSException *e) {
    return NO;
  }
}

static id VFChannelName(id channel) {
  @try {
    return [channel valueForKey:@"name"];
  } @catch (__unused NSException *e) {
    return nil;
  }
}


// 把外部 TTS 音频解码成 Float32，乘增益 + tanh 软限幅后写成 16-bit WAV。
// 通话的 voiceChat 音频会话会把普通媒体播放压得很小，这里做一次响度提升。
static NSData *VFBoostedWavFromURL(NSURL *url) {
  @try {
    NSError *err = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:url
                                               commonFormat:AVAudioPCMFormatFloat32
                                                  interleaved:NO
                                                        error:&err];
    if (!file) return nil;
    AVAudioFormat *fmt = file.processingFormat;
    double sr = fmt.sampleRate;
    AVAudioChannelCount ch = fmt.channelCount;
    if (sr <= 0 || ch == 0 || ch > 2) return nil;
    const NSUInteger maxFrames = (NSUInteger)(sr * 90.0);
    const float gain = 3.0f;
    AVAudioFrameCount cap = 4096;
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:cap];
    if (!buf || !buf.floatChannelData) return nil;
    NSMutableData *pcm = [NSMutableData data];
    NSUInteger totalFrames = 0;
    for (;;) {
      buf.frameLength = 0;
      NSError *re = nil;
      BOOL ok = [file readIntoBuffer:buf error:&re];
      AVAudioFrameCount n = buf.frameLength;
      if (!ok || n == 0) break;
      if (totalFrames + n > maxFrames) return nil;
      totalFrames += n;
      NSMutableData *chunk = [NSMutableData dataWithLength:(NSUInteger)n * ch * sizeof(int16_t)];
      int16_t *out = (int16_t *)chunk.mutableBytes;
      for (AVAudioChannelCount c = 0; c < ch; c++) {
        const float *src = buf.floatChannelData[c];
        if (!src) return nil;
        for (AVAudioFrameCount i = 0; i < n; i++) {
          float v = tanhf(src[i] * gain);
          if (v > 0.999f) v = 0.999f;
          if (v < -0.999f) v = -0.999f;
          out[i * ch + c] = (int16_t)lrintf(v * 32767.0f);
        }
      }
      [pcm appendData:chunk];
    }
    if (totalFrames == 0 || pcm.length == 0) return nil;

    uint32_t sampleRate = (uint32_t)lrint(sr);
    uint16_t channels = (uint16_t)ch;
    uint16_t bits = 16;
    uint32_t byteRate = sampleRate * channels * bits / 8;
    uint16_t blockAlign = channels * bits / 8;
    uint32_t dataSize = (uint32_t)pcm.length;
    uint32_t riffSize = 36 + dataSize;
    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + pcm.length];
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&riffSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    uint32_t fmtSize = 16;
    uint16_t audioFormat = 1;
    [wav appendBytes:&fmtSize length:4];
    [wav appendBytes:&audioFormat length:2];
    [wav appendBytes:&channels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bits length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataSize length:4];
    [wav appendData:pcm];
    return wav;
  } @catch (NSException *e) {
    VFLog(@"外部语音响度处理异常: %@", e.reason);
    return nil;
  }
}

static NSString *VFRouteDescription(void) {
  @try {
    NSArray<AVAudioSessionPortDescription *> *outs =
        [AVAudioSession sharedInstance].currentRoute.outputs;
    NSMutableArray *names = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in outs) {
      [names addObject:p.portType ?: @"?"];
    }
    return [names componentsJoinedByString:@","];
  } @catch (__unused NSException *e) {
    return @"?";
  }
}

@implementation VFCompanionBridge

+ (instancetype)shared {
  static VFCompanionBridge *one;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ one = [[VFCompanionBridge alloc] init]; });
  return one;
}

- (id)valueOfCall:(id)call selector:(SEL)sel {
  if (!call) return nil;
  @try {
    return ((id (*)(id, SEL))objc_msgSend)(call, sel);
  } @catch (__unused NSException *e) {
    return nil;
  }
}

- (void)emit:(NSString *)type id:(NSString *)pid extra:(NSDictionary *)extra {
  if (pid.length == 0) return;
  void (^send)(void) = ^{
    id channel = self.channel;
    if (!channel) return;
    NSMutableDictionary *ev = [NSMutableDictionary dictionaryWithDictionary:extra ?: @{}];
    ev[@"type"] = type;
    ev[@"id"] = pid;
    ((void (*)(id, SEL, NSString *, id))objc_msgSend)(
        channel, sel_registerName("invokeMethod:arguments:"), @"event", ev);
  };
  if ([NSThread isMainThread]) {
    send();
  } else {
    dispatch_async(dispatch_get_main_queue(), send);
  }
}

- (void)stopPlayerEmitting:(BOOL)emitting {
  AVAudioPlayer *p = self.player;
  NSString *pid = self.playerID;
  self.player = nil;
  self.playerID = nil;
  if (p) {
    p.delegate = nil;
    [p stop];
  }
  if (emitting && pid.length) [self emit:@"stopped" id:pid extra:nil];
}

- (void)stopSynthEmitting:(BOOL)emitting {
  AVSpeechSynthesizer *sy = self.synth;
  NSString *sid = self.speechID;
  self.speechID = nil;
  if (sy) {
    sy.delegate = nil;
    if (sy.isSpeaking) [sy stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    sy.delegate = self;
  }
  if (emitting && sid.length) [self emit:@"stopped" id:sid extra:nil];
}

- (void)stopAllQuiet {
  [self stopPlayerEmitting:NO];
  [self stopSynthEmitting:NO];
}

- (BOOL)handlePlay:(NSDictionary *)args result:(VFFlutterResult)result {
  NSString *pid = [args[@"id"] isKindOfClass:[NSString class]] ? args[@"id"] : nil;
  NSString *path = [args[@"path"] isKindOfClass:[NSString class]] ? args[@"path"] : nil;
  if (pid.length == 0 || path.length == 0) {
    result(@NO);
    return YES;
  }
  [self stopPlayerEmitting:YES];
  [self stopSynthEmitting:YES];

  NSError *err = nil;
  AVAudioPlayer *p = nil;
  BOOL boosted = NO;
  @try {
    NSURL *url = [NSURL fileURLWithPath:path];
    NSData *wav = VFBoostedWavFromURL(url);
    if (wav.length > 44) {
      p = [[AVAudioPlayer alloc] initWithData:wav error:&err];
      boosted = (p != nil);
    }
    if (!p) {
      err = nil;
      p = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&err];
    }
  } @catch (NSException *e) {
    VFLog(@"外部语音 AVAudioPlayer 初始化异常: %@", e.reason);
  }
  if (!p) {
    VFLog(@"外部语音打不开文件 %@ err=%@", path.lastPathComponent, err.localizedDescription);
    result(@NO);
    return YES;
  }
  VFLog(@"外部语音 route=%@ boosted=%d", VFRouteDescription(), boosted ? 1 : 0);
  p.delegate = self;
  p.volume = 1.0;
  [p prepareToPlay];
  BOOL started = NO;
  @try {
    started = [p play];
  } @catch (NSException *e) {
    VFLog(@"外部语音 AVAudioPlayer play 异常: %@", e.reason);
  }
  if (!started) {
    VFLog(@"外部语音 AVAudioPlayer play 返回 NO: %@", path.lastPathComponent);
    result(@NO);
    return YES;
  }
  self.player = p;
  self.playerID = pid;
  VFLog(@"外部语音 play 接手 id=%@ 时长=%.2fs", pid, p.duration);
  result(@YES);
  [self emit:@"start" id:pid extra:nil];
  return YES;
}

- (BOOL)handleSpeak:(NSDictionary *)args result:(VFFlutterResult)result {
  NSString *sid = [args[@"id"] isKindOfClass:[NSString class]] ? args[@"id"] : nil;
  NSString *text = [args[@"text"] isKindOfClass:[NSString class]] ? args[@"text"] : nil;
  if (sid.length == 0 || text.length == 0) {
    result(@NO);
    return YES;
  }
  BOOL flush = [args[@"flush"] isKindOfClass:[NSNumber class]] ? [args[@"flush"] boolValue] : NO;
  double rateMul = [args[@"rate"] isKindOfClass:[NSNumber class]] ? [args[@"rate"] doubleValue] : 1.0;
  double pitch = [args[@"pitch"] isKindOfClass:[NSNumber class]] ? [args[@"pitch"] doubleValue] : 1.0;

  if (flush || (self.synth && self.synth.isSpeaking)) {
    [self stopSynthEmitting:YES];
  }
  AVSpeechUtterance *utt = [AVSpeechUtterance speechUtteranceWithString:text];
  @try {
    NSString *lang = self.language.length ? self.language : @"zh-CN";
    utt.voice = [AVSpeechSynthesisVoice voiceWithLanguage:lang];
    float rate = AVSpeechUtteranceDefaultSpeechRate * (float)rateMul;
    if (rate < AVSpeechUtteranceMinimumSpeechRate) rate = AVSpeechUtteranceMinimumSpeechRate;
    if (rate > AVSpeechUtteranceMaximumSpeechRate) rate = AVSpeechUtteranceMaximumSpeechRate;
    utt.rate = rate;
    utt.pitchMultiplier = (float)pitch;
  } @catch (__unused NSException *e) {
  }

  if (!self.synth) {
    self.synth = [[AVSpeechSynthesizer alloc] init];
    self.synth.delegate = self;
    if (@available(iOS 13.0, *)) {
      self.synth.usesApplicationAudioSession = YES;
    }
  }
  self.speechID = sid;
  VFLog(@"外部语音 speak 接手 id=%@ 字数=%lu", sid, (unsigned long)text.length);
  result(@YES);
  @try {
    [self.synth speakUtterance:utt];
  } @catch (NSException *e) {
    VFLog(@"外部语音 speak 异常: %@", e.reason);
    self.speechID = nil;
    [self emit:@"error" id:sid extra:nil];
  }
  return YES;
}

- (BOOL)handleCall:(id)call result:(VFFlutterResult)result {
  if (!call) return NO;
  NSString *method = [self valueOfCall:call selector:sel_registerName("method")];
  id args = [self valueOfCall:call selector:sel_registerName("arguments")];
  if (![method isKindOfClass:[NSString class]]) return NO;
  if (![args isKindOfClass:[NSDictionary class]]) args = @{};

  if ([method isEqualToString:@"ready"]) {
    NSString *lang = [args[@"language"] isKindOfClass:[NSString class]] ? args[@"language"] : @"zh-CN";
    self.language = lang;
    VFLog(@"外部语音 ready 接手 language=%@", lang);
    result(@YES);
    return YES;
  }
  if ([method isEqualToString:@"play"]) return [self handlePlay:args result:result];
  if ([method isEqualToString:@"speak"]) return [self handleSpeak:args result:result];
  if ([method isEqualToString:@"stop"]) {
    [self stopPlayerEmitting:YES];
    [self stopSynthEmitting:YES];
    result(nil);
    return YES;
  }
  return NO;
}

#pragma mark AVAudioPlayerDelegate

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
  if (player != self.player) return;
  NSString *pid = self.playerID;
  self.player = nil;
  self.playerID = nil;
  player.delegate = nil;
  VFLog(@"外部语音 %@ 播放结束 successful=%d", pid, flag ? 1 : 0);
  [self emit:flag ? @"done" : @"error" id:pid extra:nil];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
  if (player != self.player) return;
  NSString *pid = self.playerID;
  self.player = nil;
  self.playerID = nil;
  player.delegate = nil;
  VFLog(@"外部语音解码错误: %@", error.localizedDescription);
  [self emit:@"error" id:pid extra:@{@"code": @"decoder"}];
}

#pragma mark AVSpeechSynthesizerDelegate

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer
    didStartSpeechUtterance:(AVSpeechUtterance *)utterance {
  if (synthesizer != self.synth || self.speechID.length == 0) return;
  [self emit:@"start" id:self.speechID extra:nil];
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer
 willSpeakRangeOfSpeechString:(NSRange)characterRange
                    utterance:(AVSpeechUtterance *)utterance {
  if (synthesizer != self.synth || self.speechID.length == 0) return;
  [self emit:@"range" id:self.speechID
        extra:@{@"start": @(characterRange.location),
                @"end": @(characterRange.location + characterRange.length)}];
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer
    didFinishSpeechUtterance:(AVSpeechUtterance *)utterance {
  if (synthesizer != self.synth) return;
  NSString *sid = self.speechID;
  self.speechID = nil;
  VFLog(@"外部语音 speak 结束 id=%@", sid);
  [self emit:@"done" id:sid extra:nil];
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer
    didCancelSpeechUtterance:(AVSpeechUtterance *)utterance {
  if (synthesizer != self.synth) return;
  NSString *sid = self.speechID;
  if (sid.length == 0) return;
  self.speechID = nil;
  [self emit:@"stopped" id:sid extra:nil];
}

@end

static void (*gOrigSetMethodCallHandler)(id, SEL, VFFlutterHandler);

static void vf_setMethodCallHandler(id self, SEL _cmd, VFFlutterHandler handler) {
  NSString *name = VFChannelName(self);
  if ([name isEqualToString:@"dsh/companion_voice"] && handler) {
    VFCompanionBridge *bridge = [VFCompanionBridge shared];
    bridge.channel = self;
    VFFlutterHandler orig = handler;
    VFFlutterHandler wrapped = ^(id call, VFFlutterResult result) {
      @try {
        if (VFCallIsActive()) {
          if ([bridge handleCall:call result:result]) return;
        } else {
          [bridge stopAllQuiet];
        }
      } @catch (NSException *e) {
        VFLog(@"外部语音旁路抛异常: %@", e.reason);
      }
      @try {
        orig(call, result);
      } @catch (NSException *e) {
        VFLog(@"原始 companion_voice handler 抛异常: %@", e.reason);
        if (result) result(nil);
      }
    };
    gOrigSetMethodCallHandler(self, _cmd, wrapped);
    VFLog(@"已挂接 dsh/companion_voice 通话旁路");
    return;
  }
  gOrigSetMethodCallHandler(self, _cmd, handler);
}

static BOOL gFlutterHookTried = NO;

static void VFInstallFlutterHook(void) {
  if (gFlutterHookTried) return;
  Class mc = objc_getClass("FlutterMethodChannel");
  if (!mc) return;
  gFlutterHookTried = YES;
  BOOL ok = VFSwizzle(mc, @selector(setMethodCallHandler:), (IMP)vf_setMethodCallHandler,
                      (void **)&gOrigSetMethodCallHandler);
  VFLog(@"FlutterMethodChannel hook setMethodCallHandler=%d", ok);
}

static void VFFlutterHookRetry(int attempt) {
  VFInstallFlutterHook();
  if (gFlutterHookTried || attempt >= 20) return;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   VFFlutterHookRetry(attempt + 1);
                 });
}

#pragma mark - 安装

static void (*gOrigPlay)(id, SEL);
static void (*gOrigPlayAt)(id, SEL, AVAudioTime *);

static void vf_play(AVAudioPlayerNode *self, SEL _cmd) {
  @try {
    gOrigPlay(self, _cmd);
    if (gVFPlayLogs < 30) {
      gVFPlayLogs++;
      VFLog(@"player play 节点格式 %@", VFDescribeFormat([self outputFormatForBus:0]));
    }
  } @catch (NSException *e) {
    VFLog(@"player play 抛异常: %@", e.reason);
  }
}

static void vf_playAt(AVAudioPlayerNode *self, SEL _cmd, AVAudioTime *when) {
  @try {
    gOrigPlayAt(self, _cmd, when);
    if (gVFPlayLogs < 30) {
      gVFPlayLogs++;
      VFLog(@"player playAtTime 节点格式 %@", VFDescribeFormat([self outputFormatForBus:0]));
    }
  } @catch (NSException *e) {
    VFLog(@"player playAtTime 抛异常: %@", e.reason);
  }
}

static BOOL VFSwizzle(Class cls, SEL sel, IMP replacement, void **outOriginal) {
  if (!cls || !sel) return NO;
  Method m = class_getInstanceMethod(cls, sel);
  if (!m) return NO;
  if (outOriginal) *outOriginal = (void *)method_getImplementation(m);
  method_setImplementation(m, replacement);
  return YES;
}

static BOOL VFInstall(void) {
  BOOL ok = YES;

  Class engineCls = objc_getClass("AVAudioEngine");
  if (engineCls) {
    BOOL a = VFSwizzle(engineCls, @selector(connect:to:format:), (IMP)vf_connect,
                       (void **)&gOrigConnect);
    BOOL b = VFSwizzle(engineCls, @selector(connect:to:fromBus:toBus:format:), (IMP)vf_connectBus,
                       (void **)&gOrigConnectBus);
    BOOL c = VFSwizzle(engineCls, @selector(startAndReturnError:), (IMP)vf_start,
                       (void **)&gOrigStart);
    VFLog(@"AVAudioEngine hook connect=%d connectBus=%d start=%d", a, b, c);
    ok = ok && a && c;
  } else {
    VFLog(@"找不到 AVAudioEngine");
    ok = NO;
  }

  Class playerCls = objc_getClass("AVAudioPlayerNode");
  if (playerCls) {
    BOOL s1 = VFSwizzle(playerCls, @selector(scheduleBuffer:completionHandler:), (IMP)vf_sched1,
                        (void **)&gSched1);
    BOOL s2 = VFSwizzle(playerCls, @selector(scheduleBuffer:completionCallbackType:completionHandler:),
                        (IMP)vf_sched2, (void **)&gSched2);
    BOOL s3 = VFSwizzle(playerCls, @selector(scheduleBuffer:atTime:options:completionHandler:),
                        (IMP)vf_sched3, (void **)&gSched3);
    BOOL s4 = VFSwizzle(playerCls,
                        @selector(scheduleBuffer:atTime:options:completionCallbackType:completionHandler:),
                        (IMP)vf_sched4, (void **)&gSched4);
    VFLog(@"AVAudioPlayerNode hook sched1=%d sched2=%d sched3=%d sched4=%d", s1, s2, s3, s4);
    BOOL p1 = VFSwizzle(playerCls, @selector(play), (IMP)vf_play, (void **)&gOrigPlay);
    BOOL p2 = VFSwizzle(playerCls, @selector(playAtTime:), (IMP)vf_playAt,
                        (void **)&gOrigPlayAt);
    VFLog(@"AVAudioPlayerNode hook play=%d playAtTime=%d", p1, p2);
    ok = ok && s2;
  } else {
    VFLog(@"找不到 AVAudioPlayerNode");
    ok = NO;
  }

  return ok;
}

static void VFRetry(int attempt) {
  if (VFInstall()) return;
  if (attempt >= 8) {
    VFLog(@"放弃安装 hook");
    return;
  }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   VFRetry(attempt + 1);
                 });
}

__attribute__((constructor)) static void TrollVoiceFixInit(void) {
  VFLog(@"TrollVoiceFix %s 已加载 pid=%d", kVFVersion, (int)getpid());

  // 框架还没被加载时先把 AVFAudio 拉起来，保证类已就位。
  void *h = dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_NOW);
  VFLog(@"dlopen AVFAudio %s", h ? "ok" : "failed");

  if (!VFInstall()) VFRetry(0);
  VFFlutterHookRetry(0);
}
