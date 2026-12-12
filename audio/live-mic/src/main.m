#include "bridge.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>
#include <math.h>
#include <signal.h>
#include <unistd.h>

static volatile sig_atomic_t stopped = 0;
static void halt(int signum) {
  (void)signum;
  stopped = 1;
}
static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s,
                                       AudioObjectPropertyScope scope) {
  return (AudioObjectPropertyAddress){s, scope,
                                      kAudioObjectPropertyElementMain};
}
static BOOL getp(AudioObjectID id, AudioObjectPropertySelector sel,
                 AudioObjectPropertyScope scope, void *v, UInt32 n) {
  AudioObjectPropertyAddress a = addr(sel, scope);
  UInt32 actual = n;
  return AudioObjectGetPropertyData(id, &a, 0, NULL, &actual, v) == 0 &&
         actual == n;
}
static NSArray<NSNumber *> *ids(AudioObjectID id,
                                AudioObjectPropertySelector sel,
                                AudioObjectPropertyScope scope) {
  AudioObjectPropertyAddress a = addr(sel, scope);
  UInt32 n = 0;
  if (AudioObjectGetPropertyDataSize(id, &a, 0, NULL, &n) || !n || n % 4 ||
      n > (1 << 20))
    return @[];
  NSMutableData *d = [NSMutableData dataWithLength:n];
  if (AudioObjectGetPropertyData(id, &a, 0, NULL, &n, d.mutableBytes))
    return @[];
  UInt32 *v = d.mutableBytes;
  NSMutableArray *a2 = [NSMutableArray array];
  for (unsigned i = 0; i < n / 4; i++)
    [a2 addObject:@(v[i])];
  return a2;
}
static NSString *text(AudioDeviceID id, AudioObjectPropertySelector s) {
  CFStringRef v = NULL;
  if (!getp(id, s, kAudioObjectPropertyScopeGlobal, &v, sizeof(v)) || !v)
    return @"";
  return CFBridgingRelease(v);
}
static UInt32 number(AudioDeviceID id, AudioObjectPropertySelector sel) {
  UInt32 n = 0;
  getp(id, sel, kAudioObjectPropertyScopeGlobal, &n, sizeof(n));
  return n;
}
static BOOL physical(UInt32 t) {
  switch (t) {
  case kAudioDeviceTransportTypeBuiltIn:
  case kAudioDeviceTransportTypeUSB:
  case kAudioDeviceTransportTypeBluetooth:
  case kAudioDeviceTransportTypeBluetoothLE:
  case kAudioDeviceTransportTypeThunderbolt:
  case kAudioDeviceTransportTypePCI:
  case kAudioDeviceTransportTypeFireWire:
  case kAudioDeviceTransportTypeDisplayPort:
  case kAudioDeviceTransportTypeHDMI:
    return YES;
  default:
    return NO;
  }
}
static NSArray<NSNumber *> *devices(void) {
  return ids(kAudioObjectSystemObject, kAudioHardwarePropertyDevices,
             kAudioObjectPropertyScopeGlobal);
}
static AudioDeviceID find(NSString *uid) {
  for (NSNumber *i in devices())
    if ([text(i.unsignedIntValue, kAudioDevicePropertyDeviceUID) isEqual:uid])
      return i.unsignedIntValue;
  return kAudioObjectUnknown;
}
static BOOL supportedInputRate(double hz) {
  return hz == 8000.0 || hz == 16000.0 || hz == 24000.0 || hz == 32000.0 ||
         hz == 44100.0 || hz == 48000.0 || hz == 88200.0 || hz == 96000.0;
}
static BOOL validInputStreams(AudioDeviceID id,
                              AudioStreamBasicDescription *outFmt) {
  NSArray *ss = ids(id, kAudioDevicePropertyStreams,
                    kAudioDevicePropertyScopeInput);
  if (!ss.count)
    return NO;
  double rate = 0.0;
  for (NSNumber *s in ss) {
    AudioStreamBasicDescription fmt = {0};
    if (!getp(s.unsignedIntValue, kAudioStreamPropertyVirtualFormat,
              kAudioObjectPropertyScopeGlobal, &fmt, sizeof(fmt)))
      return NO;
    BOOL isFloat = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
                   fmt.mBitsPerChannel == 32;
    BOOL isInt = (fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 &&
                 (fmt.mBitsPerChannel == 16 || fmt.mBitsPerChannel == 32);
    UInt32 sampleBytes = fmt.mBitsPerChannel / 8;
    if (fmt.mFormatID != kAudioFormatLinearPCM || (!isFloat && !isInt) ||
        (fmt.mFormatFlags & kAudioFormatFlagIsBigEndian) ||
        !supportedInputRate(fmt.mSampleRate) || fmt.mChannelsPerFrame < 1 ||
        !sampleBytes ||
        fmt.mBytesPerFrame !=
            sampleBytes * ((fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved)
                               ? 1
                               : fmt.mChannelsPerFrame))
      return NO;
    if (rate == 0.0) {
      rate = fmt.mSampleRate;
      if (outFmt)
        *outFmt = fmt;
    } else if (fmt.mSampleRate != rate) {
      return NO;
    }
  }
  return YES;
}
static BOOL validSinkStreams(AudioDeviceID id, BOOL input) {
  NSArray *ss = ids(id, kAudioDevicePropertyStreams,
                    input ? kAudioDevicePropertyScopeInput
                          : kAudioDevicePropertyScopeOutput);
  unsigned channels = 0;
  if (!ss.count)
    return NO;
  for (NSNumber *s in ss) {
    AudioStreamBasicDescription fmt = {0};
    if (!getp(s.unsignedIntValue, kAudioStreamPropertyVirtualFormat,
              kAudioObjectPropertyScopeGlobal, &fmt, sizeof(fmt)))
      return NO;
    if (fmt.mFormatID != kAudioFormatLinearPCM ||
        !(fmt.mFormatFlags & kAudioFormatFlagIsFloat) ||
        (fmt.mFormatFlags & kAudioFormatFlagIsBigEndian) ||
        fmt.mBitsPerChannel != 32 || fmt.mSampleRate != 48000.0 ||
        fmt.mChannelsPerFrame < 1 ||
        fmt.mBytesPerFrame !=
            4 * ((fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved)
                     ? 1
                     : fmt.mChannelsPerFrame))
      return NO;
    channels += fmt.mChannelsPerFrame;
  }
  return channels == 2;
}
static const char *validate(NSString *mic, NSString *sink, AudioDeviceID *m,
                            AudioDeviceID *s,
                            AudioStreamBasicDescription *inFmt) {
  if ([mic isEqual:sink])
    return "Input and sink must be different devices";
  *m = find(mic);
  *s = find(sink);
  if (!*m)
    return "No such microphone UID";
  if (!*s)
    return "No such output UID: install Crisp Audio Driver or BlackHole 2ch";
  if (!physical(number(*m, kAudioDevicePropertyTransportType)))
    return "Input must be a physical microphone, not a "
           "virtual/aggregate/unknown device";
  NSString *name = text(*s, kAudioObjectPropertyName);
  BOOL native = [sink isEqual:@"app.crisp-local.driver.mic-sink"] &&
                [name isEqual:@"Crisp Mic Sink"];
  BOOL legacy = [sink isEqual:@"BlackHole2ch_UID"] && [name isEqual:@"BlackHole 2ch"];
  if ((!native && !legacy) ||
      number(*s, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeVirtual)
    return "Only Crisp Mic Sink or standard BlackHole 2ch is allowed as output";
  for (NSNumber *sel in @[
         @(kAudioHardwarePropertyDefaultOutputDevice),
         @(kAudioHardwarePropertyDefaultSystemOutputDevice)
       ]) {
    AudioDeviceID out = number(kAudioObjectSystemObject, sel.unsignedIntValue);
    if (!out || out == *s ||
        !physical(number(out, kAudioDevicePropertyTransportType)))
      return "Set macOS output and sound-effects output to physical headphones "
             "or speakers (no aggregate, Multi-Output or loopback). Select "
             "headphones as Meet speaker too";
  }
  if (!number(*m, kAudioDevicePropertyDeviceIsAlive) ||
      !number(*s, kAudioDevicePropertyDeviceIsAlive))
    return "Device disconnected";
  if (!validInputStreams(*m, inFmt) || !validSinkStreams(*s, NO) ||
      (legacy && !validSinkStreams(*s, YES)) ||
      (native && ids(*s, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput).count))
    return "Route requires a supported physical input PCM stream (8-96 kHz) "
           "and a 48 kHz stereo virtual sink. Check Audio MIDI Setup "
           "manually; no formats are changed";
  return NULL;
}
static int listing(void) {
  NSMutableArray *all = [NSMutableArray array];
  AudioDeviceID defIn =
      number(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
  for (NSNumber *i in devices()) {
    AudioDeviceID id = i.unsignedIntValue;
    AudioStreamBasicDescription inFmt = {0};
    BOOL inOk = physical(number(id, kAudioDevicePropertyTransportType)) &&
                validInputStreams(id, &inFmt);
    [all addObject:@{
      @"uid" : text(id, kAudioDevicePropertyDeviceUID),
      @"name" : text(id, kAudioObjectPropertyName),
      @"defaultInput" : @(id == defIn),
      @"inputRate" : @(inOk ? (unsigned)inFmt.mSampleRate : 0u),
      @"inputSupported" : @(inOk),
      @"physicalInput48k" : @(inOk),
      @"virtualSinkCandidate" : @(
          [text(id, kAudioDevicePropertyDeviceUID) isEqual:@"BlackHole2ch_UID"] ||
          [text(id, kAudioDevicePropertyDeviceUID) isEqual:@"app.crisp-local.driver.mic-sink"])
    }];
  }
  NSData *j = [NSJSONSerialization dataWithJSONObject:all
                                              options:NSJSONWritingPrettyPrinted
                                                error:nil];
  fwrite(j.bytes, 1, j.length, stdout);
  puts("");
  return 0;
}
static NSString *resolveAutoMic(void) {
  AudioDeviceID defIn =
      number(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
  if (defIn && physical(number(defIn, kAudioDevicePropertyTransportType)) &&
      number(defIn, kAudioDevicePropertyDeviceIsAlive) &&
      validInputStreams(defIn, NULL)) {
    NSString *u = text(defIn, kAudioDevicePropertyDeviceUID);
    if (u.length)
      return u;
  }
  AudioDeviceID builtIn = find(@"BuiltInMicrophoneDevice");
  if (builtIn && physical(number(builtIn, kAudioDevicePropertyTransportType)) &&
      number(builtIn, kAudioDevicePropertyDeviceIsAlive) &&
      validInputStreams(builtIn, NULL))
    return @"BuiltInMicrophoneDevice";
  for (NSNumber *i in devices()) {
    AudioDeviceID id = i.unsignedIntValue;
    if (physical(number(id, kAudioDevicePropertyTransportType)) &&
        number(id, kAudioDevicePropertyDeviceIsAlive) &&
        validInputStreams(id, NULL)) {
      NSString *u = text(id, kAudioDevicePropertyDeviceUID);
      if (u.length)
        return u;
    }
  }
  return nil;
}

#define RS_TAPS 32u
#define RS_PHASES 64u
typedef struct {
  unsigned from, to, write, phase, need;
  float history[RS_TAPS], filter[RS_PHASES][RS_TAPS];
} Resampler;
static void rs_init(Resampler *r, unsigned from, unsigned to) {
  memset(r, 0, sizeof(*r));
  r->from = from;
  r->to = to;
  r->need = 1;
  if (from == to)
    return;
  double cutoff = .92 * fmin(1.0, (double)to / (double)from);
  for (unsigned j = 0; j < RS_PHASES; j++) {
    double sum = 0.0;
    for (unsigned k = 0; k < RS_TAPS; k++) {
      double x = (double)k - (RS_TAPS / 2) + (double)j / RS_PHASES;
      double sinc =
          fabs(x) < 1e-10 ? cutoff : sin(M_PI * cutoff * x) / (M_PI * x);
      double window = .5 + .5 * cos(M_PI * x / (RS_TAPS / 2));
      sum += (r->filter[j][k] = (float)(sinc * window));
    }
    for (unsigned k = 0; k < RS_TAPS; k++)
      r->filter[j][k] /= (float)sum;
  }
}
static inline void rs_accept(Resampler *r, float sample) {
  r->history[r->write++ % RS_TAPS] = sample;
  r->need--;
}
static inline float rs_emit(Resampler *r) {
  unsigned latest = r->write - 1;
  float y = 0.0f;
  if (r->from == r->to)
    y = r->history[latest % RS_TAPS];
  else {
    const float *f = r->filter[(r->phase * RS_PHASES) / r->to];
    for (unsigned k = 0; k < RS_TAPS; k++)
      y += f[k] * r->history[(latest - k) % RS_TAPS];
  }
  r->phase += r->from;
  r->need = r->phase / r->to;
  r->phase %= r->to;
  return y;
}
static inline float clampSample(float v) {
  return isfinite(v) ? fmaxf(-1.0f, fminf(1.0f, v)) : 0.0f;
}

typedef struct {
  Bridge b;
  Resampler rs;
  unsigned inRate, inBits;
  int inIsFloat;
  _Atomic int bad;
  _Atomic uint64_t inCallbacks, outCallbacks;
  _Atomic uint32_t inPeakMilli, outPeakMilli;
} Route;
static inline void updatePeak(_Atomic uint32_t *slot, float peak) {
  if (!(peak > 0.0f))
    return;
  uint32_t milli = peak >= 1.0f ? 1000u : (uint32_t)(peak * 1000.0f);
  uint32_t cur = atomic_load_explicit(slot, memory_order_relaxed);
  while (milli > cur && !atomic_compare_exchange_weak_explicit(
                            slot, &cur, milli, memory_order_relaxed,
                            memory_order_relaxed)) {
  }
}
#define ARGS                                                                   \
  AudioDeviceID id, const AudioTimeStamp *now, const AudioBufferList *in,      \
      const AudioTimeStamp *it, AudioBufferList *out,                          \
      const AudioTimeStamp *ot, void *ctx
static OSStatus capture(ARGS) {
  (void)id;
  (void)now;
  (void)it;
  (void)ot;
  if (out)
    for (UInt32 i = 0; i < out->mNumberBuffers; i++) {
      AudioBuffer *b = &out->mBuffers[i];
      if (b->mData)
        memset(b->mData, 0, b->mDataByteSize);
    }
  Route *r = ctx;
  if (atomic_load_explicit(&r->bad, memory_order_relaxed) || atomic_load(&r->b.failed))
    return noErr;
  if (!in || !in->mNumberBuffers)
    return noErr;
  const AudioBuffer *b = &in->mBuffers[0];
  if (!b->mData || !b->mNumberChannels)
    return noErr;
  size_t stride = b->mNumberChannels;
  size_t sampleBytes = r->inBits / 8;
  if (!sampleBytes)
    return noErr;
  size_t n = b->mDataByteSize / (stride * sampleBytes);
  float peak = 0.0f;
  if (r->inRate == 48000 && r->inIsFloat && r->inBits == 32) {
    const float *samples = b->mData;
    for (size_t i = 0; i < n; i++) {
      float v = fabsf(samples[i * stride]);
      if (v > peak)
        peak = v;
    }
    bridge_feed(&r->b, samples, n, (unsigned)stride);
  } else {
    float block[FRAME];
    unsigned count = 0;
    for (size_t i = 0; i < n; i++) {
      float s = 0.0f;
      size_t idx = i * stride;
      if (r->inIsFloat && r->inBits == 32)
        s = ((const float *)b->mData)[idx];
      else if (!r->inIsFloat && r->inBits == 16)
        s = (float)((const int16_t *)b->mData)[idx] / 32768.0f;
      else if (!r->inIsFloat && r->inBits == 32)
        s = (float)((const int32_t *)b->mData)[idx] / 2147483648.0f;
      s = clampSample(s);
      float v = fabsf(s);
      if (v > peak)
        peak = v;
      rs_accept(&r->rs, s);
      while (!r->rs.need) {
        block[count++] = clampSample(rs_emit(&r->rs));
        if (count == FRAME) {
          bridge_feed(&r->b, block, count, 1);
          count = 0;
        }
      }
    }
    if (count)
      bridge_feed(&r->b, block, count, 1);
  }
  updatePeak(&r->inPeakMilli, peak);
  atomic_fetch_add_explicit(&r->inCallbacks, 1, memory_order_relaxed);
  return noErr;
}
static OSStatus play(ARGS) {
  (void)id;
  (void)now;
  (void)in;
  (void)it;
  (void)ot;
  Route *r = ctx;
  if (!out || !out->mNumberBuffers)
    return noErr;
  size_t n = SIZE_MAX, channels = 0;
  for (UInt32 i = 0; i < out->mNumberBuffers; i++) {
    AudioBuffer *b = &out->mBuffers[i];
    if (b->mData)
      memset(b->mData, 0, b->mDataByteSize);
    if (!b->mData || !b->mNumberChannels) {
      atomic_store(&r->bad, 1);
      continue;
    }
    size_t f = b->mDataByteSize / (b->mNumberChannels * sizeof(float));
    if (n == SIZE_MAX)
      n = f;
    else if (n != f)
      atomic_store(&r->bad, 1);
    channels += b->mNumberChannels;
  }
  if (channels != 2 || n == SIZE_MAX)
    atomic_store(&r->bad, 1);
  if (atomic_load_explicit(&r->bad, memory_order_relaxed))
    return noErr;
  float mono[FRAME];
  float outPeak = 0.0f;
  for (size_t off = 0; off < n;) {
    size_t count = MIN(n - off, FRAME);
    bridge_pull(&r->b, mono, count);
    for (size_t j = 0; j < count; j++) {
      float v = fabsf(mono[j]);
      if (v > outPeak)
        outPeak = v;
    }
    for (UInt32 i = 0; i < out->mNumberBuffers; i++) {
      AudioBuffer *b = &out->mBuffers[i];
      float *dst = b->mData;
      for (size_t j = 0; j < count; j++)
        for (unsigned c = 0; c < b->mNumberChannels; c++)
          dst[(off + j) * b->mNumberChannels + c] = mono[j];
    }
    off += count;
  }
  updatePeak(&r->outPeakMilli, outPeak);
  atomic_fetch_add_explicit(&r->outCallbacks, 1, memory_order_relaxed);
  return noErr;
}
// Stop both IOProcs on device changes rather than following macOS defaults.
static OSStatus change(AudioObjectID id, UInt32 n,
                       const AudioObjectPropertyAddress *ad, void *ctx) {
  (void)id;
  (void)n;
  (void)ad;
  Route *r = ctx;
  atomic_store(&r->bad, 1);
  return noErr;
}
static BOOL permission(void) {
  AVAuthorizationStatus status =
      [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
  if (status == AVAuthorizationStatusAuthorized)
    return YES;
  if (status != AVAuthorizationStatusNotDetermined)
    return NO;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block BOOL granted = NO;
  [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                           completionHandler:^(BOOL ok) {
                             granted = ok;
                             dispatch_semaphore_signal(sem);
                           }];
  while (dispatch_semaphore_wait(
             sem, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC * 50)) != 0) {
    if (stopped)
      return NO;
    [[NSRunLoop currentRunLoop]
        runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.01]];
  }
  return granted;
}
static int start(NSString *mic, NSString *sink, AudioDeviceID m,
                 AudioDeviceID s) {
  static Route r;
  atomic_init(&r.bad, 0);
  atomic_init(&r.inCallbacks, 0);
  atomic_init(&r.outCallbacks, 0);
  atomic_init(&r.inPeakMilli, 0);
  atomic_init(&r.outPeakMilli, 0);
  AudioDeviceIOProcID ci = NULL, co = NULL;
  BOOL runningIn = NO, runningOut = NO;
  int rc = 1;
  OSStatus err = 0;
  signal(SIGINT, halt);
  signal(SIGTERM, halt);
  if (!permission()) {
    fputs("Microphone permission not granted. Check Privacy & Security > "
          "Microphone for the launching Terminal.\n",
          stderr);
    return 1;
  }
  if (!bridge_init(&r.b)) {
    fputs("Cannot initialize " DSP_NAME "\n", stderr);
    return 1;
  }
  NSMutableArray<NSNumber *> *watchIDs = [@[
    @(m), @(s), @(m), @(s), @(kAudioObjectSystemObject),
    @(kAudioObjectSystemObject)
  ] mutableCopy];
  NSMutableArray<NSNumber *> *watched = [@[
    @(kAudioDevicePropertyDeviceIsAlive), @(kAudioDevicePropertyDeviceIsAlive),
    @(kAudioDevicePropertyNominalSampleRate),
    @(kAudioDevicePropertyNominalSampleRate),
    @(kAudioHardwarePropertyDefaultOutputDevice),
    @(kAudioHardwarePropertyDefaultSystemOutputDevice)
  ] mutableCopy];
  for (NSNumber *stream in
       [ids(m, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
           arrayByAddingObjectsFromArray:
               ids(s, kAudioDevicePropertyStreams,
                   kAudioDevicePropertyScopeOutput)]) {
    [watchIDs addObject:stream];
    [watched addObject:@(kAudioStreamPropertyVirtualFormat)];
  }
  size_t listeners = 0, total = watched.count;
  for (size_t i = 0; i < total; i++) {
    AudioObjectPropertyAddress a =
        addr(watched[i].unsignedIntValue, kAudioObjectPropertyScopeGlobal);
    if ((err = AudioObjectAddPropertyListener(watchIDs[i].unsignedIntValue, &a,
                                              change, &r)))
      goto done;
    listeners++;
  }
  AudioDeviceID checkM, checkS;
  AudioStreamBasicDescription inFmt = {0};
  const char *why = validate(mic, sink, &checkM, &checkS, &inFmt);
  if (why || checkM != m || checkS != s) {
    fprintf(stderr, "Route changed: %s\n", why ?: "device IDs changed");
    goto done;
  }
  r.inRate = (unsigned)inFmt.mSampleRate;
  r.inBits = inFmt.mBitsPerChannel;
  r.inIsFloat = (inFmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
  rs_init(&r.rs, r.inRate, 48000u);
  if ((err = AudioDeviceCreateIOProcID(s, play, &r, &co)) ||
      (err = AudioDeviceCreateIOProcID(m, capture, &r, &ci)))
    goto done;
  if ((err = AudioDeviceStart(s, co)))
    goto done;
  runningOut = YES;
  if ((err = AudioDeviceStart(m, ci)))
    goto done;
  runningIn = YES;
  {
    NSString *micName = text(m, kAudioObjectPropertyName);
    const char *envMode = getenv("CRISP_MIC_MODE");
    const char *modeTag = (envMode && !strcmp(envMode, "room-focus"))
                              ? " [room-focus]"
                              : "";
    if (r.inRate == 48000u) {
      fprintf(stderr,
              "LIVE: %s (48 kHz) -> " DSP_NAME
              "%s -> %s. No playback/recording here. Meet mute does "
              "NOT stop this process. Ctrl-C stops.\n",
              micName.UTF8String, modeTag, text(s, kAudioObjectPropertyName).UTF8String);
    } else {
      fprintf(stderr,
              "LIVE: %s (%u Hz -> 48 kHz) -> " DSP_NAME
              "%s -> %s. No playback/recording here. Meet mute does "
              "NOT stop this process. Ctrl-C stops.\n",
              micName.UTF8String, r.inRate, modeTag, text(s, kAudioObjectPropertyName).UTF8String);
    }
  }
  uint64_t beforeIn = 0, beforeOut = 0;
  int tick = 0, silentSecs = 0;
  BOOL tty = isatty(STDERR_FILENO) != 0;
  while (!stopped && !atomic_load(&r.bad) && !atomic_load(&r.b.failed)) {
    usleep(250000);
    ++tick;
    if (tick % 4 == 0) {
      uint32_t inM = atomic_exchange_explicit(&r.inPeakMilli, 0, memory_order_relaxed);
      uint32_t outM = atomic_exchange_explicit(&r.outPeakMilli, 0, memory_order_relaxed);
      if (inM == 0)
        silentSecs++;
      else
        silentSecs = 0;
      double inDb = inM > 0 ? 20.0 * log10((double)inM / 1000.0) : -99.0;
      double outDb = outM > 0 ? 20.0 * log10((double)outM / 1000.0) : -99.0;
      int bars = outM == 0 ? 0 : (int)fmax(0.0, fmin(10.0, (outDb + 60.0) / 6.0));
      char meter[11];
      for (int i = 0; i < 10; i++)
        meter[i] = i < bars ? '#' : '.';
      meter[10] = '\0';
      const char *state = silentSecs >= 5
                              ? "NO INPUT (check mic mute/perm)"
                              : outM >= 10 ? "SIGNAL -> virtual mic" : "quiet";
      if (tty) {
        fprintf(stderr, "\r\033[2KLIVE [%s] in %+5.1f | out %+5.1f dB | %s",
                meter, inDb, outDb, state);
        fflush(stderr);
      } else if (tick % 20 == 0 || silentSecs == 5) {
        fprintf(stderr, "LIVE [%s] in %+5.1f | out %+5.1f dB | %s\n",
                meter, inDb, outDb, state);
      }
    }
    if (tick % 20 == 0) {
      @autoreleasepool {
        AudioStreamBasicDescription checkFmt = {0};
        why = validate(mic, sink, &checkM, &checkS, &checkFmt);
        if (why || checkM != m || checkS != s ||
            (unsigned)checkFmt.mSampleRate != r.inRate ||
            checkFmt.mBitsPerChannel != r.inBits ||
            (((checkFmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0) !=
             r.inIsFloat)) {
          fprintf(stderr, "%sRoute lost: %s\n", tty ? "\n" : "",
                  why ?: "device or format changed");
          break;
        }
        uint64_t ic = atomic_load(&r.inCallbacks),
                 oc = atomic_load(&r.outCallbacks);
        if (ic == beforeIn || oc == beforeOut) {
          fprintf(stderr, "%sNo device callbacks in five seconds; stopping.\n",
                  tty ? "\n" : "");
          break;
        }
        beforeIn = ic;
        beforeOut = oc;
      }
    }
  }
  if (tty)
    fputc('\n', stderr);
  if (atomic_load(&r.b.failed))
    fputs("DSP failure or worker overload; output silenced. No fallback.\n", stderr);
  rc = stopped && !atomic_load(&r.b.failed) ? 0 : 1;
done:
  atomic_store(&r.bad, 1);
  if (runningIn)
    AudioDeviceStop(m, ci);
  if (runningOut)
    AudioDeviceStop(s, co);
  if (ci)
    AudioDeviceDestroyIOProcID(m, ci);
  if (co)
    AudioDeviceDestroyIOProcID(s, co);
  for (size_t i = 0; i < listeners; i++) {
    AudioObjectPropertyAddress a =
        addr(watched[i].unsignedIntValue, kAudioObjectPropertyScopeGlobal);
    AudioObjectRemovePropertyListener(watchIDs[i].unsignedIntValue, &a, change,
                                      &r);
  }
  bridge_free(&r.b);
  fprintf(stderr,
          "Stopped (Core Audio status %d). Frames delivered=%llu, "
          "underrun/silent=%llu, overflow/drift trimmed=%llu.\n",
          (int)err, (unsigned long long)atomic_load(&r.b.delivered),
          (unsigned long long)atomic_load(&r.b.starved),
          (unsigned long long)atomic_load(&r.b.dropped));
  return rc;
}
int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc == 2 && !strcmp(argv[1], "backend")) {
      puts(DSP_NAME); // no device access or microphone permission
      return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "list"))
      return listing();
    BOOL live = NO, check = NO;
    NSString *mic = nil, *sink = nil, *mode = nil;
    BOOL consent = NO;
    if (argc >= 2 && !strcmp(argv[1], "run"))
      live = YES;
    else if (argc >= 2 && !strcmp(argv[1], "check"))
      check = YES;
    for (int i = 2; (live || check) && i < argc; i++) {
      if (!strcmp(argv[i], "--mic") && i + 1 < argc && !mic) {
        mic = @(argv[++i]);
      } else if (!strcmp(argv[i], "--sink") && i + 1 < argc && !sink) {
        sink = @(argv[++i]);
      } else if (!strcmp(argv[i], "--mode") && i + 1 < argc && !mode) {
        mode = @(argv[++i]);
      } else if (live && !strcmp(argv[i], "--consent") && !consent) {
        consent = YES;
      } else {
        live = check = NO;
        break;
      }
    }
    if (mode && ![mode isEqual:@"clean"] && ![mode isEqual:@"room-focus"])
      live = check = NO;
    if (!(live || check) || !mic || !sink || (live && !consent)) {
      fputs("Usage: live-mic backend | list | check --mic PHYSICAL_UID|auto "
            "--sink BlackHole2ch_UID|app.crisp-local.driver.mic-sink [--mode clean|room-focus] | run --mic "
            "PHYSICAL_UID|auto --sink BlackHole2ch_UID|app.crisp-local.driver.mic-sink [--mode "
            "clean|room-focus] --consent\n",
            stderr);
      return 64;
    }
    if (mode)
      setenv("CRISP_MIC_MODE", mode.UTF8String, 1);
    if ([mic isEqual:@"auto"]) {
      mic = resolveAutoMic();
      if (!mic) {
        fputs("Refused: No eligible physical microphone found.\n", stderr);
        return 1;
      }
    }
    AudioDeviceID m, s;
    AudioStreamBasicDescription inFmt = {0};
    const char *reason = validate(mic, sink, &m, &s, &inFmt);
    if (reason) {
      fprintf(stderr, "Refused: %s\n", reason);
      return 1;
    }
    if (check) {
      NSString *micName = text(m, kAudioObjectPropertyName);
      printf("Route passes metadata checks only (%s, %.0f Hz -> 48000 Hz); no "
             "microphone opened. Confirm Meet speaker is physical headphones "
             "and its microphone is %s.\n",
             micName.UTF8String, inFmt.mSampleRate,
             [sink isEqual:@"BlackHole2ch_UID"] ? "BlackHole 2ch" : "Crisp Microphone");
      return 0;
    }
    return start(mic, sink, m, s);
  }
}
