// SPDX-License-Identifier: MIT
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudio/AudioHardware.h> // buffer size selectors only, no client HAL calls
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stddef.h>
#include <string.h>

typedef AudioServerPlugInDriverRef Driver;
typedef AudioObjectID ID;
typedef AudioObjectPropertyAddress Address;
typedef AudioServerPlugInIOCycleInfo Cycle;
#define UNUSED __attribute__((unused))
#define BAD kAudioHardwareIllegalOperationError
#define UNKNOWN kAudioHardwareUnknownPropertyError
#define SIZE_ERROR kAudioHardwareBadPropertySizeError

enum {
    Plugin = kAudioObjectPlugInObject, Mic, Sink, Speaker, Tap,
    MicStream, SinkStream, SpeakerStream, TapStream, Volume, Mute,
    RingFrames = 65536, Period = 16384, DefaultFrames = 512, SafetyFrames = 64, RateCount = 5
};
static const UInt32 rates[RateCount] = {16000, 24000, 44100, 48000, 96000};
static const ID devices[] = {Mic, Sink, Speaker, Tap};
static const CFStringRef names[] = {
    [Plugin] = CFSTR("Crisp Virtual Audio"), [Mic] = CFSTR("Crisp Microphone"),
    [Sink] = CFSTR("Crisp Mic Sink"), [Speaker] = CFSTR("Crisp Speaker"),
    [Tap] = CFSTR("Crisp Speaker Tap"), [Volume] = CFSTR("Volume"), [Mute] = CFSTR("Mute")
};
static const CFStringRef uids[] = {
    [Mic] = CFSTR("app.crisp-local.driver.mic"), [Sink] = CFSTR("app.crisp-local.driver.mic-sink"),
    [Speaker] = CFSTR("app.crisp-local.driver.speaker"), [Tap] = CFSTR("app.crisp-local.driver.speaker-tap")
};

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2 &&
               __atomic_always_lock_free(sizeof(float), 0), "Audio callbacks require lock-free atomics");
typedef struct {
    _Atomic UInt64 tag;
    _Atomic UInt64 stereo;
} Frame;
typedef struct {
    Frame ring[RingFrames];
    _Atomic UInt64 anchor;
    _Atomic UInt64 lastWriteTicks;
    _Atomic SInt64 lastWriteSampleTime, validFrom;
} Bus;
typedef struct {
    _Atomic UInt32 users, rate, active, frames;
    _Atomic UInt64 seed;
} Endpoint;
static Bus micBus, speakerBus;
static Endpoint endpoints[Tap + 1];
static os_unfair_lock config = OS_UNFAIR_LOCK_INIT;
static Float64 ticksPerSecond;
// Publish both values together. The IO thread only loads the precomputed gain.
typedef struct { Float32 scalar, gain; } VolumeState;
_Static_assert(__atomic_always_lock_free(sizeof(VolumeState), 0), "Volume must be lock-free");
static _Atomic(VolumeState) volumeState = (VolumeState){1, 1};
static _Atomic UInt32 muted;
static AudioServerPlugInHostRef host;
static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *table = &interface;
static Driver const driver = &table;
static _Atomic ULONG refs;

static bool isDevice(ID id) { return id >= Mic && id <= Tap; }
static bool isStream(ID id) { return id >= MicStream && id <= TapStream; }
static bool input(ID d) { return d == Mic || d == Tap; }
static ID peer(ID d) { return d == Mic || d == Speaker ? d + 1 : d - 1; }
static Bus *bus(ID d) { return d <= Sink ? &micBus : &speakerBus; }
static bool supported(Float64 rate) {
    for (int i = 0; i < RateCount; ++i) if (rate == rates[i]) return true;
    return false;
}
static AudioStreamBasicDescription format(Float64 rate) {
    return (AudioStreamBasicDescription){
        .mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2, .mBitsPerChannel = 32
    };
}

static ULONG addRef(void *self) {
    return self == driver ? atomic_fetch_add(&refs, 1) + 1 : 0;
}
static ULONG release(void *self) {
    if (self != driver) return 0;
    ULONG n = refs;
    while (n && !atomic_compare_exchange_weak(&refs, &n, n - 1)) {}
    return n ? n - 1 : 0;
}
static HRESULT query(void *self, REFIID iid, LPVOID *out) {
    if (!out || self != driver) return E_POINTER;
    *out = NULL;
    CFUUIDRef type = CFUUIDCreateFromUUIDBytes(NULL, iid);
    bool ok = CFEqual(type, IUnknownUUID) || CFEqual(type, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(type);
    if (!ok) return E_NOINTERFACE;
    addRef(self);
    *out = self;
    return S_OK;
}
__attribute__((visibility("default")))
void *CrispVirtualAudio_Create(CFAllocatorRef allocator UNUSED, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    addRef(driver);
    return driver;
}
static OSStatus initialize(Driver self, AudioServerPlugInHostRef h) {
    if (self != driver || !h) return BAD;
    host = h;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    ticksPerSecond = 1e9 * tb.denom / tb.numer;
    for (ID d = Mic; d <= Tap; ++d) {
        endpoints[d].active = 1;
        endpoints[d].rate = 48000;
        endpoints[d].frames = DefaultFrames;
        endpoints[d].seed = 1;
    }
    return noErr;
}
static OSStatus create(Driver s UNUSED, CFDictionaryRef desc UNUSED,
                       const AudioServerPlugInClientInfo *c UNUSED, ID *id UNUSED) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroy(Driver s UNUSED, ID id UNUSED) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus client(Driver s, ID d, const AudioServerPlugInClientInfo *c UNUSED) {
    return s == driver && isDevice(d) ? noErr : kAudioHardwareBadDeviceError;
}

// A single property implementation serves Has, GetSize and Get. HAL can supply
// a shorter buffer for an array. Never split an element or truncate a scalar.
static OSStatus emit(UInt32 capacity, UInt32 *size, void *out, const void *value,
                     UInt32 length, UInt32 item) {
    if (out && capacity < length) {
        if (!item) return SIZE_ERROR;
        length = capacity - capacity % item;
    }
    *size = length;
    if (out && length) memcpy(out, value, length);
    return noErr;
}
#define VALUE(type, expr) do { type v = (expr); return emit(cap, size, out, &v, sizeof(v), 0); } while (0)
#define UINT(expr) VALUE(UInt32, expr)
#define LIST(array, n) return emit(cap, size, out, array, (n) * sizeof(*(array)), sizeof(*(array)))

static Float32 clampScalar(Float32 v) { return fminf(1, fmaxf(0, v)); }
static Float32 toDB(Float32 scalar) { return -80 + 80 * clampScalar(scalar); }
static Float32 toScalar(Float32 db) { return clampScalar((db + 80) / 80); }

static AudioClassID objectClass(ID id) {
    if (id == Plugin) return kAudioPlugInClassID;
    if (isDevice(id)) return kAudioDeviceClassID;
    if (isStream(id)) return kAudioStreamClassID;
    return id == Volume ? kAudioVolumeControlClassID : kAudioMuteControlClassID;
}
static AudioClassID baseClass(ID id) {
    if (id == Volume) return kAudioLevelControlClassID;
    if (id == Mute) return kAudioBooleanControlClassID;
    return kAudioObjectClassID;
}
static bool matches(ID id, const AudioClassID *classes, UInt32 count) {
    for (UInt32 i = 0; i < count; ++i) {
        AudioClassID c = classes[i];
        if (c == kAudioObjectClassID || c == objectClass(id) || c == baseClass(id) ||
            (c == kAudioControlClassID && (id == Volume || id == Mute))) return true;
    }
    return count == 0;
}

static OSStatus property(Driver self, ID id, const Address *a, UInt32 qsize, const void *q,
                         UInt32 cap, UInt32 *size, void *out) {
    if (self != driver || id < Plugin || id > Mute) return kAudioHardwareBadObjectError;
    if (!a || !size) return BAD;
    if (a->mElement != kAudioObjectPropertyElementMain) return UNKNOWN;
    ID d = isStream(id) ? id - 4 : id;
    UInt32 scope = a->mScope;
    bool global = scope == kAudioObjectPropertyScopeGlobal;
    bool direction = scope == (input(d) ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
    if (!global && (!isDevice(id) || (scope != kAudioObjectPropertyScopeInput &&
                                      scope != kAudioObjectPropertyScopeOutput))) return UNKNOWN;
    UInt32 sel = a->mSelector;
    switch (sel) {
        case kAudioObjectPropertyBaseClass: UINT(baseClass(id));
        case kAudioObjectPropertyClass: UINT(objectClass(id));
        case kAudioObjectPropertyOwner:
            UINT(id == Plugin ? kAudioObjectUnknown : isDevice(id) ? Plugin : isStream(id) ? d : Speaker);
        case kAudioObjectPropertyName: VALUE(CFStringRef, names[d]);
        case kAudioObjectPropertyManufacturer: VALUE(CFStringRef, CFSTR("Crisp Local"));
        case kAudioObjectPropertyOwnedObjects: {
            if (qsize && (!q || qsize % sizeof(AudioClassID))) return SIZE_ERROR;
            ID children[] = {d + 4, Volume, Mute};
            const ID *list = id == Plugin ? devices : children;
            UInt32 count = id == Plugin ? 4 : isDevice(id) && (global || direction) ? (d == Speaker ? 3 : 1) : 0;
            ID owned[4];
            UInt32 n = 0;
            for (UInt32 i = 0; i < count; ++i)
                if (matches(list[i], q, qsize / sizeof(AudioClassID))) owned[n++] = list[i];
            LIST(owned, n);
        }
    }
    if (id == Plugin) {
        switch (sel) {
            case kAudioPlugInPropertyDeviceList: LIST(devices, 4);
            case kAudioPlugInPropertyResourceBundle: VALUE(CFStringRef, CFSTR(""));
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                ID found = kAudioObjectUnknown;
                if (out) {
                    if (!q || qsize != sizeof(CFStringRef)) return SIZE_ERROR;
                    CFStringRef uid = *(const CFStringRef *)q;
                    if (uid) for (ID i = Mic; i <= Tap; ++i) if (CFEqual(uid, uids[i])) found = i;
                }
                UINT(found);
            }
        }
    } else if (isDevice(id)) {
        ID stream[] = {d + 4}, controls[] = {Volume, Mute};
        switch (sel) {
            case kAudioDevicePropertyDeviceUID: VALUE(CFStringRef, uids[d]);
            case kAudioDevicePropertyModelUID: VALUE(CFStringRef, uids[d]);
            case kAudioDevicePropertyTransportType: UINT(kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyDeviceIsAlive: UINT(1);
            case kAudioDevicePropertyDeviceIsRunning: UINT(endpoints[d].users != 0);
            case kAudioDevicePropertyClockDomain: UINT(d <= Sink ? 0x436C6D31 : 0x436C6D32);
            case kAudioDevicePropertyClockAlgorithm: UINT(kAudioDeviceClockAlgorithmRaw);
            case kAudioDevicePropertyClockIsStable: UINT(1);
            // Hidden devices are omitted from kAudioHardwarePropertyDevices.
            case kAudioDevicePropertyIsHidden: UINT(d == Sink || d == Tap ? 1 : 0);
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: UINT((d == Mic || d == Speaker) && (global || direction));
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: UINT(0);
            case kAudioDevicePropertySafetyOffset: UINT(SafetyFrames);
            case kAudioDevicePropertyLatency: UINT(0);
            case kAudioDevicePropertyZeroTimeStampPeriod: UINT(Period);
            case kAudioDevicePropertyBufferFrameSize: UINT(endpoints[d].frames);
            case kAudioDevicePropertyBufferFrameSizeRange: VALUE(AudioValueRange, ((AudioValueRange){32, 4096}));
            case kAudioDevicePropertyStreams: LIST(stream, global || direction ? 1 : 0);
            case kAudioObjectPropertyControlList: LIST(controls, d == Speaker && (global || direction) ? 2 : 0);
            case kAudioDevicePropertyPreferredChannelLayout: {
                if (!global && !direction) return UNKNOWN;
                AudioChannelLayout stereo = {.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo};
                return emit(cap, size, out, &stereo, offsetof(AudioChannelLayout, mChannelDescriptions), 0);
            }
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                if (!global && !direction) return UNKNOWN;
                UInt32 channels[] = {1, 2};
                LIST(channels, 2);
            }
            case kAudioDevicePropertyNominalSampleRate: VALUE(Float64, endpoints[d].rate);
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                AudioValueRange values[RateCount];
                for (int i = 0; i < RateCount; ++i) values[i] = (AudioValueRange){rates[i], rates[i]};
                LIST(values, RateCount);
            }
        }
    } else if (isStream(id)) {
        switch (sel) {
            case kAudioStreamPropertyIsActive: UINT(endpoints[d].active);
            case kAudioStreamPropertyDirection: UINT(input(d));
            case kAudioStreamPropertyTerminalType: UINT(input(d) ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
            case kAudioStreamPropertyStartingChannel: UINT(1);
            case kAudioStreamPropertyLatency: UINT(0);
            case kAudioStreamPropertyPhysicalFormat:
            case kAudioStreamPropertyVirtualFormat: VALUE(AudioStreamBasicDescription, format(endpoints[d].rate));
            case kAudioStreamPropertyAvailablePhysicalFormats:
            case kAudioStreamPropertyAvailableVirtualFormats: {
                AudioStreamRangedDescription values[RateCount];
                for (int i = 0; i < RateCount; ++i)
                    values[i] = (AudioStreamRangedDescription){format(rates[i]), {rates[i], rates[i]}};
                LIST(values, RateCount);
            }
        }
    } else {
        if (sel == kAudioControlPropertyScope) UINT(kAudioObjectPropertyScopeOutput);
        if (sel == kAudioControlPropertyElement) UINT(kAudioObjectPropertyElementMain);
        if (id == Mute) {
            if (sel == kAudioBooleanControlPropertyValue) UINT(muted);
            return UNKNOWN;
        }
        switch (sel) {
            case kAudioLevelControlPropertyScalarValue: VALUE(Float32, atomic_load(&volumeState).scalar);
            case kAudioLevelControlPropertyDecibelValue: VALUE(Float32, toDB(atomic_load(&volumeState).scalar));
            case kAudioLevelControlPropertyDecibelRange: VALUE(AudioValueRange, ((AudioValueRange){-80, 0}));
            case kAudioLevelControlPropertyConvertScalarToDecibels:
            case kAudioLevelControlPropertyConvertDecibelsToScalar: {
                if (out && cap < sizeof(Float32)) return SIZE_ERROR;
                Float32 x = out ? *(Float32 *)out : 0;
                VALUE(Float32, sel == kAudioLevelControlPropertyConvertScalarToDecibels ? toDB(x) : toScalar(x));
            }
        }
    }
    return UNKNOWN;
}

static Boolean has(Driver s, ID id, pid_t pid UNUSED, const Address *a) {
    UInt32 size;
    return property(s, id, a, 0, NULL, 0, &size, NULL) == noErr;
}
static OSStatus dataSize(Driver s, ID id, pid_t pid UNUSED, const Address *a,
                         UInt32 n, const void *q, UInt32 *size) {
    return property(s, id, a, n, q, 0, size, NULL);
}
static OSStatus get(Driver s, ID id, pid_t pid UNUSED, const Address *a,
                    UInt32 n, const void *q, UInt32 cap, UInt32 *size, void *out) {
    if (!out) return BAD;
    return property(s, id, a, n, q, cap, size, out);
}
static OSStatus settable(Driver s, ID id, pid_t pid, const Address *a, Boolean *result) {
    if (!result) return BAD;
    UInt32 size;
    OSStatus err = dataSize(s, id, pid, a, 0, NULL, &size);
    if (err) return err;
    UInt32 sel = a->mSelector;
    *result = sel == kAudioDevicePropertyNominalSampleRate || sel == kAudioDevicePropertyBufferFrameSize ||
              sel == kAudioStreamPropertyPhysicalFormat || sel == kAudioStreamPropertyVirtualFormat ||
              sel == kAudioStreamPropertyIsActive || sel == kAudioBooleanControlPropertyValue ||
              sel == kAudioLevelControlPropertyScalarValue || sel == kAudioLevelControlPropertyDecibelValue;
    return noErr;
}

// Only the host may stop and reconfigure an endpoint. Request both halves
// separately; callbacks return silence while the two rates disagree.
#define FRAME_ACTION (1ULL << 32)
static OSStatus perform(Driver s, ID d, UInt64 action, void *info UNUSED) {
    if (s != driver || !isDevice(d)) return kAudioHardwareBadDeviceError;
    bool frames = (action & FRAME_ACTION) != 0;
    UInt64 value = action & ~FRAME_ACTION;
    if (frames ? value < 32 || value > 4096 : !supported(value)) return BAD;
    os_unfair_lock_lock(&config);
    if (endpoints[d].users) {
        os_unfair_lock_unlock(&config);
        return BAD;
    }
    // The host discovers IO-affecting changes after Perform returns. Calling
    // PropertiesChanged for these would violate the AudioServerPlugIn contract.
    if (frames) endpoints[d].frames = (UInt32)value;
    else {
        endpoints[d].rate = (UInt32)value;
        endpoints[d].seed++;
    }
    os_unfair_lock_unlock(&config);
    return noErr;
}
static OSStatus abortChange(Driver s, ID d, UInt64 action UNUSED, void *info UNUSED) {
    return s == driver && isDevice(d) ? noErr : kAudioHardwareBadDeviceError;
}
static OSStatus set(Driver s, ID id, pid_t pid, const Address *a, UInt32 n UNUSED,
                    const void *q UNUSED, UInt32 size, const void *data) {
    if (!data || !host) return BAD;
    Boolean writable;
    OSStatus err = settable(s, id, pid, a, &writable);
    if (err || !writable) return err ? err : BAD;
    UInt32 sel = a->mSelector;
    ID d = isStream(id) ? id - 4 : id;
    if (sel == kAudioDevicePropertyNominalSampleRate || sel == kAudioStreamPropertyPhysicalFormat ||
        sel == kAudioStreamPropertyVirtualFormat) {
        Float64 rate;
        if (isStream(id)) {
            if (size != sizeof(AudioStreamBasicDescription)) return SIZE_ERROR;
            const AudioStreamBasicDescription *f = data;
            rate = f->mSampleRate;
            AudioStreamBasicDescription expected = format(rate);
            if (memcmp(f, &expected, sizeof(expected))) return kAudioDeviceUnsupportedFormatError;
        } else {
            if (size != sizeof(rate)) return SIZE_ERROR;
            rate = *(const Float64 *)data;
        }
        if (!supported(rate)) return kAudioDeviceUnsupportedFormatError;
        if (endpoints[d].rate != rate) {
            err = host->RequestDeviceConfigurationChange(host, d, (UInt64)rate, NULL);
            if (err) return err;
        }
        if (endpoints[peer(d)].rate != rate)
            return host->RequestDeviceConfigurationChange(host, peer(d), (UInt64)rate, NULL);
        return noErr;
    }
    if (size != sizeof(UInt32)) return SIZE_ERROR;
    if (sel == kAudioDevicePropertyBufferFrameSize) {
        UInt32 frames = *(const UInt32 *)data;
        if (frames < 32 || frames > 4096) return BAD;
        if (frames == endpoints[d].frames) return noErr;
        return host->RequestDeviceConfigurationChange(host, d, FRAME_ACTION | frames, NULL);
    }
    if (id == Volume) {
        Float32 v = *(const Float32 *)data;
        if (!isfinite(v)) return BAD;
        Float32 scalar = sel == kAudioLevelControlPropertyScalarValue ? clampScalar(v) : toScalar(v);
        // Compare in dB so the Float32 round trip preserves the mute boundary.
        Float32 db = toDB(scalar);
        Float32 gain = db <= toDB(0.0001f) ? 0 : powf(10.0f, db / 20.0f);
        atomic_store(&volumeState, ((VolumeState){scalar, gain}));
        Address changed[] = {
            {kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, 0},
            {kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, 0}
        };
        return host->PropertiesChanged(host, id, 2, changed);
    }
    if (id == Mute) muted = *(const UInt32 *)data != 0;
    else endpoints[d].active = *(const UInt32 *)data != 0;
    return host->PropertiesChanged(host, id, 1, a);
}

static OSStatus start(Driver s, ID d, UInt32 clientID UNUSED) {
    if (s != driver || !isDevice(d)) return kAudioHardwareBadDeviceError;
    Bus *b = bus(d);
    os_unfair_lock_lock(&config);
    Endpoint *e = &endpoints[d];
    if (!e->users) {
        if (!endpoints[peer(d)].users) b->anchor = mach_absolute_time();
        e->seed++;
        if (!input(d)) {
            b->lastWriteTicks = 0;
            for (int i = 0; i < RingFrames; ++i) atomic_store_explicit(&b->ring[i].tag, 0, memory_order_relaxed);
        }
    }
    e->users++;
    os_unfair_lock_unlock(&config);
    return noErr;
}
static OSStatus stop(Driver s, ID d, UInt32 clientID UNUSED) {
    if (s != driver || !isDevice(d)) return kAudioHardwareBadDeviceError;
    os_unfair_lock_lock(&config);
    OSStatus err = noErr;
    if (!endpoints[d].users) err = BAD;
    else endpoints[d].users--;
    os_unfair_lock_unlock(&config);
    return err;
}
static OSStatus timestamp(Driver s, ID d, UInt32 clientID UNUSED, Float64 *sample, UInt64 *time, UInt64 *seed) {
    if (s != driver || !isDevice(d) || !sample || !time || !seed) return BAD;
    UInt64 anchor = bus(d)->anchor;
    Float64 ticksPerFrame = ticksPerSecond / endpoints[d].rate;
    UInt64 now = mach_absolute_time();
    if (!anchor || now < anchor) anchor = now;
    *sample = floor((now - anchor) / (Period * ticksPerFrame)) * Period;
    *time = anchor + (UInt64)(*sample * ticksPerFrame + 0.5);
    *seed = endpoints[d].seed;
    return noErr;
}
static UInt32 operation(ID d) {
    return input(d) ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix;
}
static OSStatus will(Driver s, ID d, UInt32 clientID UNUSED, UInt32 op, Boolean *yes, Boolean *inPlace) {
    if (s != driver || !isDevice(d) || !yes || !inPlace) return BAD;
    *yes = op == operation(d);
    *inPlace = true;
    return noErr;
}
static OSStatus boundary(Driver s, ID d, UInt32 clientID UNUSED, UInt32 op UNUSED,
                         UInt32 count UNUSED, const Cycle *cycle UNUSED) {
    return s == driver && isDevice(d) ? noErr : kAudioHardwareBadDeviceError;
}

// HAL mixes all producers into one WriteMix. A slot contains a whole atomic
// stereo pair and an absolute frame tag. Invalidate before replacing and check
// twice on read: a racing wrap, hole or missed callback becomes silence.
static OSStatus process(Driver s, ID d, ID stream, UInt32 clientID UNUSED, UInt32 op,
                        UInt32 count, const Cycle *cycle, void *main, void *extra UNUSED) {
    if (s != driver || !isDevice(d) || stream != d + 4 || op != operation(d) ||
        !cycle || !main || count > RingFrames) return BAD;
    Bus *b = bus(d);
    Float32 *samples = main;
    bool read = input(d);
    Float64 t = read ? cycle->mInputTime.mSampleTime : cycle->mOutputTime.mSampleTime;
    if (read) memset(main, 0, count * 8);
    if (!isfinite(t) || t < -0x1p52 || t > 0x1p52) return BAD;
    SInt64 first = (SInt64)t;
    if (!endpoints[d].users || !endpoints[d].active) return noErr;
    if (!count) return noErr;
    if (!read) {
        // After a discontinuity (including a backwards jump), tags from the
        // previous timeline must never be readable, even after fresh writes.
        if (!b->lastWriteTicks || first != b->lastWriteSampleTime) {
            b->lastWriteTicks = 0;
            b->validFrom = first;
        }
        Float32 scale = d == Speaker ? (muted ? 0 : atomic_load(&volumeState).gain) : 1;
        for (UInt32 i = 0; i < count; ++i) {
            UInt64 index = (UInt64)(first + i);
            Frame *slot = &b->ring[index % RingFrames];
            Float32 pair[2] = {0, 0};
            if (scale) {
                pair[0] = isfinite(samples[2*i]) ? samples[2*i] * scale : 0;
                pair[1] = isfinite(samples[2*i+1]) ? samples[2*i+1] * scale : 0;
            }
            UInt64 bits;
            memcpy(&bits, pair, sizeof(bits));
            slot->tag = 0;
            slot->stereo = bits;
            slot->tag = index ^ (1ULL << 63);
        }
        b->lastWriteSampleTime = first + count;
        b->lastWriteTicks = mach_absolute_time();
    } else {
        Endpoint *writer = &endpoints[peer(d)];
        UInt64 last = b->lastWriteTicks;
        SInt64 end = b->lastWriteSampleTime;
        SInt64 begin = b->validFrom;
        UInt32 wrRate = writer->rate;
        UInt32 wrFrames = writer->frames;
        Float64 minStale = ticksPerSecond / 10.0;
        Float64 scaledStale = wrRate ? ((Float64)wrFrames * 4.0 / (Float64)wrRate) * ticksPerSecond : minStale;
        UInt64 staleTicks = (UInt64)(scaledStale > minStale ? scaledStale : minStale);
        if (!writer->users || !writer->active || wrRate != endpoints[d].rate ||
            !last || mach_absolute_time() - last > staleTicks ||
            first - end > RingFrames / 2 || end - first > RingFrames / 2) return noErr;
        for (UInt32 i = 0; i < count; ++i) {
            UInt64 index = (UInt64)(first + i);
            Frame *slot = &b->ring[index % RingFrames];
            if (first + i < begin || first + i >= end) continue;
            UInt64 tag = index ^ (1ULL << 63);
            if (slot->tag != tag) continue;
            UInt64 bits = slot->stereo;
            if (slot->tag == tag) memcpy(&samples[2*i], &bits, sizeof(bits));
        }
    }
    return noErr;
}

static AudioServerPlugInDriverInterface interface = {
    .QueryInterface = query, .AddRef = addRef, .Release = release,
    .Initialize = initialize, .CreateDevice = create, .DestroyDevice = destroy,
    .AddDeviceClient = client, .RemoveDeviceClient = client,
    .PerformDeviceConfigurationChange = perform, .AbortDeviceConfigurationChange = abortChange,
    .HasProperty = has, .IsPropertySettable = settable, .GetPropertyDataSize = dataSize,
    .GetPropertyData = get, .SetPropertyData = set,
    .StartIO = start, .StopIO = stop, .GetZeroTimeStamp = timestamp,
    .WillDoIOOperation = will, .BeginIOOperation = boundary, .DoIOOperation = process, .EndIOOperation = boundary
};
