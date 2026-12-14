// dshVoiceFix - runtime patch for the dsh-Go iOS voice-call crash.
//
// Crash chain (Runner-*.ips):
//   -[AVAudioEngine connect:to:format:]
//     -> AVAudioPlayerNodeImpl::SetOutputFormat
//     -> AUInterfaceBaseV3::SetFormat
//     -> AVAE_RaiseException / _AVAE_CheckSuccessAndNoNSError
//     -> main thread NSException -> std::terminate -> abort (SIGABRT)
//
// VoiceChannel.swift open(_:) builds the format straight from the TTS rate
// (e.g. 16 kHz / 1 ch / Int16) and connects the player node to
// mainMixerNode with that format. In call mode the mixer already runs on
// the hardware format (48 kHz), the engine refuses the mismatch and throws.
//
// Patch:
//   1. -[AVAudioEngine connect:to:format:]  remaps a mismatched / invalid
//      format to the mixer's real output format (and never lets the
//      exception escape).
//   2. -[AVAudioPlayerNode scheduleBuffer:...] converts the caller's PCM
//      buffer (16 kHz mono ...) to the player node's actual output format
//      with AVAudioConverter, so scheduling does not assert either.
//
// Link: -framework AVFAudio -framework AVFoundation -framework Foundation

#import <Foundation/Foundation.h>
#import <AVFAudio/AVFAudio.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <unistd.h>
#import <string.h>
#import <ctype.h>

static NSString *const kVFMarkerName = @"dshVoiceFix.log";

static void VFLog(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);

  NSLog(@"[dshVoiceFix] %@", msg);

  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:kVFMarkerName];
  NSDateFormatter *df = [[NSDateFormatter alloc] init];
  df.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
  NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], msg];
  NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!fh) {
    [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
  } else {
    @try {
      [fh seekToEndOfFile];
      [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
      [fh closeFile];
    } @catch (NSException *e) {
      (void)e;
    }
  }
}

#pragma mark - PCM conversion

static NSString *VFDescribeFormat(AVAudioFormat *f) {
  if (!f) return @"(nil)";
  return [NSString stringWithFormat:@"%.0fHz/%uch/%d",
                                    f.sampleRate, (unsigned)f.channelCount, (int)f.commonFormat];
}

// Converts src into dst's format. Returns src untouched when no conversion
// is needed or when the converter fails, so playback degrades instead of
// throwing.
static AVAudioPCMBuffer *VFConvertBuffer(AVAudioPCMBuffer *src, AVAudioFormat *dst) {
  if (!src || !dst || src.frameLength == 0) return src;

  AVAudioFormat *sf = src.format;
  if (!sf) return src;
  if (sf.sampleRate == dst.sampleRate && sf.channelCount == dst.channelCount) return src;

  AVAudioConverter *conv = [[AVAudioConverter alloc] initFromFormat:sf toFormat:dst];
  if (!conv) {
    VFLog(@"no converter %@ -> %@", VFDescribeFormat(sf), VFDescribeFormat(dst));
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
            if (fed) {
              *outStatus = AVAudioConverterInputStatus_EndOfStream;
              return nil;
            }
            fed = YES;
            *outStatus = AVAudioConverterInputStatus_HaveData;
            return src;
          }];

  if ((st == AVAudioConverterOutputStatus_HaveData || st == AVAudioConverterOutputStatus_EndOfStream) &&
      out.frameLength > 0) {
    VFLog(@"converted %u frames %@ -> %u frames %@", (unsigned)src.frameLength, VFDescribeFormat(sf),
          (unsigned)out.frameLength, VFDescribeFormat(dst));
    return out;
  }

  VFLog(@"conversion failed status=%ld error=%@", (long)st, err);
  return src;
}

#pragma mark - AVAudioEngine connect hooks

static void (*gOrigConnect)(id, SEL, AVAudioNode *, AVAudioNode *, AVAudioFormat *);
static void (*gOrigConnectBus)(id, SEL, AVAudioNode *, AVAudioNode *, AVAudioNodeBus, AVAudioNodeBus,
                               AVAudioFormat *);

// Picks a format the engine will accept for this connection.
static AVAudioFormat *VFResolveConnectFormat(AVAudioEngine *engine, AVAudioNode *dest, AVAudioFormat *format) {
  if (!format) return nil;
  if (format.sampleRate <= 0 || format.channelCount == 0) {
    VFLog(@"connect: dropping invalid format %@", VFDescribeFormat(format));
    return nil;
  }

  BOOL intoMixer = (dest == engine.mainMixerNode || dest == engine.outputNode);
  if (!intoMixer) return format;

  AVAudioFormat *hw = [engine.mainMixerNode outputFormatForBus:0];
  if (!hw || hw.sampleRate <= 0 || hw.channelCount == 0) return format;

  if (hw.sampleRate != format.sampleRate || hw.channelCount != format.channelCount) {
    VFLog(@"connect: remap %@ -> mixer hardware %@", VFDescribeFormat(format), VFDescribeFormat(hw));
    return hw;
  }
  return format;
}

static void vf_connect(AVAudioEngine *self, SEL _cmd, AVAudioNode *n1, AVAudioNode *n2,
                       AVAudioFormat *format) {
  AVAudioFormat *use = format;
  @try {
    use = VFResolveConnectFormat(self, n2, format);
  } @catch (NSException *e) {
    VFLog(@"resolve threw: %@", e.reason);
    use = format;
  }

  @try {
    gOrigConnect(self, _cmd, n1, n2, use);
    return;
  } @catch (NSException *e) {
    VFLog(@"connect threw (%@): %@", e.name, e.reason);
  }

  @try {
    gOrigConnect(self, _cmd, n1, n2, nil);
    VFLog(@"connect: recovered with nil format");
  } @catch (NSException *e2) {
    VFLog(@"connect: recovery failed too: %@", e2.reason);
  }
}

static void vf_connectBus(AVAudioEngine *self, SEL _cmd, AVAudioNode *n1, AVAudioNode *n2,
                          AVAudioNodeBus fromBus, AVAudioNodeBus toBus, AVAudioFormat *format) {
  AVAudioFormat *use = format;
  @try {
    use = VFResolveConnectFormat(self, n2, format);
  } @catch (NSException *e) {
    use = format;
  }

  @try {
    gOrigConnectBus(self, _cmd, n1, n2, fromBus, toBus, use);
    return;
  } @catch (NSException *e) {
    VFLog(@"connect bus threw (%@): %@", e.name, e.reason);
  }

  @try {
    gOrigConnectBus(self, _cmd, n1, n2, fromBus, toBus, nil);
  } @catch (NSException *e2) {
    VFLog(@"connect bus recovery failed: %@", e2.reason);
  }
}

#pragma mark - AVAudioPlayerNode scheduleBuffer hooks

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

// The player's output format is fixed by the connection we just remapped,
// so every scheduled buffer has to be expressed in that format.
static AVAudioPCMBuffer *VFFixBuffer(AVAudioPlayerNode *node, AVAudioPCMBuffer *buf) {
  if (!buf || !node) return buf;
  @try {
    AVAudioFormat *dst = [node outputFormatForBus:0];
    if (!dst || dst.sampleRate <= 0 || dst.channelCount == 0) return buf;
    return VFConvertBuffer(buf, dst);
  } @catch (NSException *e) {
    VFLog(@"fix buffer threw: %@", e.reason);
    return buf;
  }
}

static void vf_sched1(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b, VFVoidBlock h) {
  gSched1(self, _cmd, VFFixBuffer(self, b), h);
}

static void vf_sched2(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b,
                      AVAudioPlayerNodeCompletionCallbackType t, VFCallbackBlock h) {
  gSched2(self, _cmd, VFFixBuffer(self, b), t, h);
}

static void vf_sched3(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b, AVAudioTime *when,
                      AVAudioPlayerNodeBufferOptions opts, VFVoidBlock h) {
  gSched3(self, _cmd, VFFixBuffer(self, b), when, opts, h);
}

static void vf_sched4(AVAudioPlayerNode *self, SEL _cmd, AVAudioPCMBuffer *b, AVAudioTime *when,
                      AVAudioPlayerNodeBufferOptions opts,
                      AVAudioPlayerNodeCompletionCallbackType t, VFCallbackBlock h) {
  gSched4(self, _cmd, VFFixBuffer(self, b), when, opts, t, h);
}

#pragma mark - install

static BOOL VFSwizzle(Class cls, SEL sel, IMP replacement, void **outOriginal) {
  Method m = class_getInstanceMethod(cls, sel);
  if (!m) return NO;
  IMP original = method_getImplementation(m);
  if (outOriginal) *outOriginal = (void *)original;
  const char *types = method_getTypeEncoding(m);
  BOOL ok = class_addMethod(cls, sel, replacement, types);
  if (!ok) {
    // Method exists on this class already: swap its implementation.
    class_replaceMethod(cls, sel, replacement, types);
  }
  return YES;
}

__attribute__((constructor)) static void dshVoiceFixInit(void) {
  VFLog(@"loaded, version 1.0.0, pid %d", (int)getpid());

  Class engineCls = objc_getClass("AVAudioEngine");
  if (engineCls) {
    VFSwizzle(engineCls, @selector(connect:to:format:), (IMP)vf_connect, (void **)&gOrigConnect);
    VFSwizzle(engineCls, @selector(connect:to:fromBus:toBus:format:), (IMP)vf_connectBus,
              (void **)&gOrigConnectBus);
  } else {
    VFLog(@"AVAudioEngine missing");
  }

  Class playerCls = objc_getClass("AVAudioPlayerNode");
  if (playerCls) {
    unsigned int count = 0;
    Method *list = class_copyMethodList(playerCls, &count);
    for (unsigned int i = 0; i < count; i++) {
      const char *name = sel_getName(method_getName(list[i]));
      if (strncmp(name, "scheduleBuffer", 14) != 0) continue;
      VFLog(@"found %s (%s)", name, method_getTypeEncoding(list[i]));
    }
    free(list);

    VFSwizzle(playerCls, @selector(scheduleBuffer:completionHandler:), (IMP)vf_sched1,
              (void **)&gSched1);
    VFSwizzle(playerCls, @selector(scheduleBuffer:completionCallbackType:completionHandler:),
              (IMP)vf_sched2, (void **)&gSched2);
    VFSwizzle(playerCls, @selector(scheduleBuffer:atTime:options:completionHandler:), (IMP)vf_sched3,
              (void **)&gSched3);
    VFSwizzle(
        playerCls,
        @selector(scheduleBuffer:atTime:options:completionCallbackType:completionHandler:),
        (IMP)vf_sched4, (void **)&gSched4);
  } else {
    VFLog(@"AVAudioPlayerNode missing");
  }

  VFLog(@"hooks: connect=%p connectBus=%p sched1=%p sched2=%p sched3=%p sched4=%p",
        (void *)gOrigConnect, (void *)gOrigConnectBus, (void *)gSched1, (void *)gSched2,
        (void *)gSched3, (void *)gSched4);
}
