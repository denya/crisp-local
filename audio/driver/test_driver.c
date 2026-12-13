// SPDX-License-Identifier: MIT
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudio/AudioHardware.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define OK(x) CHECK((x) == noErr)
#define GLOBAL kAudioObjectPropertyScopeGlobal
#define IN kAudioObjectPropertyScopeInput
#define OUT kAudioObjectPropertyScopeOutput
#define READ kAudioServerPlugInIOOperationReadInput
#define WRITE kAudioServerPlugInIOOperationWriteMix
#define API (*driver)
typedef AudioObjectID ID;
typedef AudioObjectPropertyAddress Address;
static AudioServerPlugInDriverRef driver;
static ID mic, sink, speaker, tap, volume, mute;
static unsigned notifications, requests;
static bool deferChange;
static OSStatus changed(AudioServerPlugInHostRef h, ID id, UInt32 n, const Address *a) {
    CHECK(h && id && n && a);
    notifications++;
    return noErr;
}
static OSStatus request(AudioServerPlugInHostRef h, ID id, UInt64 action, void *info) {
    CHECK(h && id);
    requests++;
    return deferChange ? noErr : API->PerformDeviceConfigurationChange(driver, id, action, info);
}
static const AudioServerPlugInHostInterface host = {
    .PropertiesChanged = changed, .RequestDeviceConfigurationChange = request
};
static UInt32 fetch(ID id, UInt32 sel, UInt32 scope, void *data, UInt32 expected) {
    Address a = {sel, scope, 0};
    UInt32 sz, actual;
    CHECK(API->HasProperty(driver, id, 0, &a));
    OK(API->GetPropertyDataSize(driver, id, 0, &a, 0, NULL, &sz));
    CHECK(sz == expected);
    OK(API->GetPropertyData(driver, id, 0, &a, 0, NULL, sz, &actual, data));
    CHECK(actual == sz);
    return actual;
}
#define GET(id, sel, val) fetch(id, sel, GLOBAL, &(val), sizeof(val))
static UInt32 number(ID id, UInt32 sel) {
    UInt32 value;
    GET(id, sel, value);
    return value;
}
static OSStatus put(ID id, UInt32 sel, const void *value, UInt32 sz) {
    Address a = {sel, GLOBAL, 0};
    Boolean writable;
    OK(API->IsPropertySettable(driver, id, 0, &a, &writable));
    CHECK(writable);
    return API->SetPropertyData(driver, id, 0, &a, 0, NULL, sz, value);
}
#define SET(id, sel, val) put(id, sel, &(val), sizeof(val))
static ID lookup(CFStringRef uid) {
    ID id;
    UInt32 sz;
    Address a = {kAudioPlugInPropertyTranslateUIDToDevice, GLOBAL, 0};
    OK(API->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &a, sizeof(uid), &uid, sizeof(id), &sz, &id));
    CHECK(sz == sizeof(id));
    return id;
}
static ID stream(ID device) {
    return number(device, kAudioDevicePropertyStreams);
}
static void topology(void) {
    ID plugin = kAudioObjectPlugInObject;
    CHECK(number(plugin, kAudioObjectPropertyClass) == kAudioPlugInClassID);
    ID list[4], owned[4];
    GET(plugin, kAudioPlugInPropertyDeviceList, list);
    GET(plugin, kAudioObjectPropertyOwnedObjects, owned);
    CHECK(!memcmp(list, owned, sizeof(list)));
    mic = lookup(CFSTR("app.crisp-local.driver.mic"));
    sink = lookup(CFSTR("app.crisp-local.driver.mic-sink"));
    speaker = lookup(CFSTR("app.crisp-local.driver.speaker"));
    tap = lookup(CFSTR("app.crisp-local.driver.speaker-tap"));
    CHECK(sink && sink == list[1] && tap && tap == list[3]);
    CHECK(!lookup(CFSTR("no-such-device")));
    ID ids[] = {mic, sink, speaker, tap};
    CFStringRef names[] = {CFSTR("Crisp Microphone"), CFSTR("Crisp Mic Sink"),
                           CFSTR("Crisp Speaker"), CFSTR("Crisp Speaker Tap")};
    for (int i = 0; i < 4; ++i) {
        ID d = ids[i], st = stream(d);
        CHECK(d && list[i] == d);
        CFStringRef name, uid;
        GET(d, kAudioObjectPropertyName, name);
        GET(d, kAudioDevicePropertyDeviceUID, uid);
        CHECK(CFEqual(name, names[i]) && lookup(uid) == d);
        CFRelease(name);
        CFRelease(uid);
        CHECK(number(d, kAudioObjectPropertyOwner) == plugin);
        CHECK(number(d, kAudioObjectPropertyClass) == kAudioDeviceClassID);
        CHECK(number(d, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual);
        bool hidden = d == sink || d == tap;
        CHECK(number(d, kAudioDevicePropertyIsHidden) == hidden);
        CHECK(number(d, kAudioDevicePropertyDeviceCanBeDefaultDevice) == !hidden);
        CHECK(!number(d, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice));
        CHECK(number(d, kAudioDevicePropertySafetyOffset) == 64 && !number(d, kAudioDevicePropertyLatency));
        CHECK(number(d, kAudioDevicePropertyZeroTimeStampPeriod) >= 10923);
        bool input = d == mic || d == tap;
        ID value;
        fetch(d, kAudioDevicePropertyDeviceCanBeDefaultDevice, input ? IN : OUT, &value, sizeof(value));
        CHECK(value == !hidden);
        fetch(d, kAudioDevicePropertyDeviceCanBeDefaultDevice, input ? OUT : IN, &value, sizeof(value));
        CHECK(!value);
        fetch(d, kAudioDevicePropertyStreams, input ? OUT : IN, &value, 0);
        fetch(d, kAudioDevicePropertyStreams, input ? IN : OUT, &value, sizeof(value));
        CHECK(value == st && number(st, kAudioObjectPropertyOwner) == d);
        CHECK(number(st, kAudioObjectPropertyClass) == kAudioStreamClassID);
        CHECK(number(st, kAudioStreamPropertyDirection) == input);
        CHECK(number(st, kAudioStreamPropertyIsActive));
        AudioStreamBasicDescription fmt;
        GET(st, kAudioStreamPropertyVirtualFormat, fmt);
        CHECK(fmt.mSampleRate == 48000 && fmt.mChannelsPerFrame == 2 && fmt.mBytesPerFrame == 8);
        CHECK(fmt.mFormatID == kAudioFormatLinearPCM && fmt.mBitsPerChannel == 32);
        CHECK(fmt.mFormatFlags == (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked));
        AudioValueRange range, rates[5];
        AudioStreamRangedDescription formats[5];
        GET(d, kAudioDevicePropertyBufferFrameSizeRange, range);
        GET(d, kAudioDevicePropertyAvailableNominalSampleRates, rates);
        GET(st, kAudioStreamPropertyAvailablePhysicalFormats, formats);
        for (int j = 0; j < 5; ++j) CHECK(formats[j].mFormat.mSampleRate == rates[j].mMinimum);
        CHECK(range.mMinimum <= 256 && range.mMaximum >= 512);
        Boolean yes, inPlace;
        OK(API->WillDoIOOperation(driver, d, 0, input ? READ : WRITE, &yes, &inPlace));
        CHECK(yes && inPlace);
        OK(API->WillDoIOOperation(driver, d, 0, input ? WRITE : READ, &yes, &inPlace));
        CHECK(!yes);
    }
    ID controls[2];
    GET(speaker, kAudioObjectPropertyControlList, controls);
    Address children = {kAudioObjectPropertyOwnedObjects, OUT, 0};
    AudioClassID filter = kAudioControlClassID;
    UInt32 bytes;
    OK(API->GetPropertyDataSize(driver, speaker, 0, &children, sizeof(filter), &filter, &bytes));
    CHECK(bytes == sizeof(controls));
    OK(API->GetPropertyData(driver, speaker, 0, &children, sizeof(filter), &filter, bytes, &bytes, owned));
    CHECK(!memcmp(controls, owned, sizeof(controls)));
    volume = controls[0]; mute = controls[1];
    CHECK(number(volume, kAudioObjectPropertyClass) == kAudioVolumeControlClassID);
    CHECK(number(mute, kAudioObjectPropertyClass) == kAudioMuteControlClassID);
    CHECK(number(volume, kAudioControlPropertyScope) == OUT && !number(mute, kAudioControlPropertyElement));
    Address invalid = {0, GLOBAL, 0};
    CHECK(!API->HasProperty(driver, mic, 0, &invalid));
    UInt32 sz, small;
    Address rate = {kAudioDevicePropertyNominalSampleRate, GLOBAL, 0};
    CHECK(API->GetPropertyData(driver, mic, 0, &rate, 0, NULL, 4, &sz, &small) == kAudioHardwareBadPropertySizeError);
    puts("PASS factory, COM, plug-in, 4 one-way devices, streams, format lists, volume + mute, invalid properties");
}

enum { Block = 257 };
static Float32 src[Block * 2], dst[Block * 2];
static void io(ID d, UInt32 op, SInt64 frame, Float32 *buf) {
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mInputTime.mSampleTime = op == READ ? frame : -1;
    cycle.mOutputTime.mSampleTime = op == WRITE ? frame : -1;
    OK(API->BeginIOOperation(driver, d, 1, op, Block, &cycle));
    OK(API->DoIOOperation(driver, d, stream(d), 1, op, Block, &cycle, buf, NULL));
    OK(API->EndIOOperation(driver, d, 1, op, Block, &cycle));
}
static void silence(ID d, SInt64 frame) {
    memset(dst, 0x7f, sizeof(dst));
    io(d, READ, frame, dst);
    for (int i = 0; i < 2 * Block; ++i) CHECK(dst[i] == 0);
}
static void loopback(ID writer, ID reader, ID other) {
    double xy = 0, xx = 0, yy = 0;
    for (int k = 0; k < 600; ++k) {
        int start = k * Block;
        for (int i = 0; i < Block; ++i) {
            src[2*i] = sin(2 * M_PI * 997 * (start+i) / 48000);
            src[2*i+1] = cos(2 * M_PI * 331 * (start+i) / 48000);
        }
        io(writer, WRITE, start, src);
        io(reader, READ, start, dst);
        for (int i = 0; i < Block * 2; ++i) {
            CHECK(isfinite(dst[i]) && src[i] == dst[i]);
            xy += (double)src[i]*dst[i]; xx += (double)src[i]*src[i]; yy += (double)dst[i]*dst[i];
        }
        silence(other, start);
    }
    double corr = xy / sqrt(xx * yy);
    CHECK(corr > 0.9999);
    printf("PASS %s: %d frames, 2 wraps, corr %.9f, 0 differing samples/NaNs, opposite bus -inf dB\n",
           reader == mic ? "mic" : "speaker", 600 * Block, corr);
}
// Two independent writers at the same timestamps. Both endpoints already
// have a client, so an extra start/stop must preserve the timeline and samples.
static void *duplex(void *context) {
    ID writer = *(ID *)context, reader = writer == speaker ? tap : mic;
    Float32 sent[Block * 2], received[Block * 2];
    for (int k = 0; k < 700; ++k) {
        for (int i = 0; i < Block * 2; ++i)
            sent[i] = (writer == speaker ? -1.f : 1.f) * (1 + k + i) / 2048;
        io(writer, WRITE, k * Block, sent);
        OK(API->StartIO(driver, reader, 3));
        OK(API->StartIO(driver, writer, 3));
        io(reader, READ, k * Block, received);
        CHECK(!memcmp(sent, received, sizeof(sent)));
        OK(API->StopIO(driver, writer, 3));
        OK(API->StopIO(driver, reader, 3));
    }
    return NULL;
}
static void volumeCurve(void) {
    AudioValueRange range;
    GET(volume, kAudioLevelControlPropertyDecibelRange, range);
    CHECK(range.mMinimum == -80 && range.mMaximum == 0);
    const struct { Float32 scalar, db, gain; } cases[] = {
        {0, -80, 0}, {0.0001f, -79.992f, 0}, {0.25f, -60, 0.001f},
        {0.5f, -40, 0.01f}, {0.75f, -20, 0.1f}, {1, 0, 1}
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(*cases); ++i) {
        Float32 x = cases[i].scalar;
        GET(volume, kAudioLevelControlPropertyConvertScalarToDecibels, x);
        CHECK(fabsf(x - cases[i].db) < 1e-5f);
        GET(volume, kAudioLevelControlPropertyConvertDecibelsToScalar, x);
        CHECK(fabsf(x - cases[i].scalar) < 1e-6f);
        for (int byDB = 0; byDB < 2; ++byDB) {
            if (byDB) OK(SET(volume, kAudioLevelControlPropertyDecibelValue, cases[i].db));
            else OK(SET(volume, kAudioLevelControlPropertyScalarValue, cases[i].scalar));
            GET(volume, kAudioLevelControlPropertyScalarValue, x);
            CHECK(fabsf(x - cases[i].scalar) < 1e-6f);
            GET(volume, kAudioLevelControlPropertyDecibelValue, x);
            CHECK(fabsf(x - cases[i].db) < 1e-5f);
            io(speaker, WRITE, 0, src);
            io(tap, READ, 0, dst);
            for (int j = 0; j < Block * 2; ++j)
                CHECK(fabsf(dst[j] - src[j] * cases[i].gain) < 1e-6f);
        }
    }
    puts("PASS perceptual scalar/dB round trips and stereo gain (-80 to 0 dB)");
}
static void routing(void) {
    ID ids[] = {mic, sink, speaker, tap};
    for (int i = 0; i < 4; ++i) OK(API->StartIO(driver, ids[i], 1));
    OK(API->StartIO(driver, sink, 2));
    OK(API->StartIO(driver, mic, 2));
    OK(API->StopIO(driver, sink, 1));
    OK(API->StopIO(driver, mic, 1));
    loopback(sink, mic, tap);
    OK(API->StopIO(driver, sink, 2));
    silence(mic, Block * 599);
    OK(API->StartIO(driver, sink, 1));
    silence(mic, Block * 599);
    // A restarted writer can revisit old sample times without stopping IO.
    io(sink, WRITE, 3 * Block, src);
    io(sink, WRITE, 0, src);
    silence(mic, 3 * Block);
    io(sink, WRITE, 5 * Block, src);
    silence(mic, 3 * Block);
    src[0] = NAN; src[1] = INFINITY;
    io(sink, WRITE, 6 * Block, src);
    io(mic, READ, 6 * Block, dst);
    CHECK(dst[0] == 0 && dst[1] == 0 && dst[2] == src[2]);
    puts("PASS discontinuous clocks, stale tags and non-finite stereo input");
    OK(API->StopIO(driver, sink, 1));
    OK(API->StartIO(driver, sink, 1));
    loopback(speaker, tap, mic);
    volumeCurve();
    unsigned before = notifications;
    Float32 level = 0.5;
    OK(SET(volume, kAudioLevelControlPropertyScalarValue, level));
    io(speaker, WRITE, 0, src);
    io(tap, READ, 0, dst);
    for (int i = 0; i < Block * 2; ++i) CHECK(fabsf(dst[i] - src[i] * 0.01f) < 1e-6f);
    UInt32 flag = 1;
    OK(SET(mute, kAudioBooleanControlPropertyValue, flag));
    io(speaker, WRITE, Block, src);
    silence(tap, Block);
    flag = 0; level = 1;
    OK(SET(mute, kAudioBooleanControlPropertyValue, flag));
    OK(SET(volume, kAudioLevelControlPropertyScalarValue, level));
    CHECK(notifications - before == 4);
    pthread_t threads[2];
    CHECK(!pthread_create(&threads[0], NULL, duplex, &sink));
    CHECK(!pthread_create(&threads[1], NULL, duplex, &speaker));
    CHECK(!pthread_join(threads[0], NULL) && !pthread_join(threads[1], NULL));
    puts("PASS simultaneous buses, 700 blocks per writer, concurrent client start/stop");
    io(sink, WRITE, 0, src);
    io(speaker, WRITE, 0, src);
    silence(mic, 65536);
    silence(tap, 65536);
    usleep(120000);
    silence(mic, 0);
    silence(tap, 0);
    OK(API->StopIO(driver, mic, 2));
    for (int i = 1; i < 4; ++i) OK(API->StopIO(driver, ids[i], 1));
    CHECK(API->StopIO(driver, mic, 1) != noErr);
    puts("PASS multi-client, stop/restart, gap, stale 120 ms (same timestamp), volume and mute");
}
static void clocks(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double hz = 1e9 * tb.denom / tb.numer;
    UInt32 frames = 256;
    OK(SET(mic, kAudioDevicePropertyBufferFrameSize, frames));
    CHECK(number(mic, kAudioDevicePropertyBufferFrameSize) == frames);
    Float64 bad = 22050;
    CHECK(SET(mic, kAudioDevicePropertyNominalSampleRate, bad) != noErr);
    Float64 rate = 44100, current;
    deferChange = true;
    OK(SET(mic, kAudioDevicePropertyNominalSampleRate, rate));
    CHECK(requests == 3);
    OK(API->AbortDeviceConfigurationChange(driver, mic, rate, NULL));
    OK(API->AbortDeviceConfigurationChange(driver, sink, rate, NULL));
    GET(mic, kAudioDevicePropertyNominalSampleRate, current);
    CHECK(current == 48000);
    deferChange = false;
    Float64 rates[] = {44100, 16000, 24000, 96000, 48000};
    for (int i = 0; i < 5; ++i) {
        rate = rates[i];
        OK(SET(mic, kAudioDevicePropertyNominalSampleRate, rate));
        GET(sink, kAudioDevicePropertyNominalSampleRate, current);
        CHECK(rate == current);
        GET(tap, kAudioDevicePropertyNominalSampleRate, current);
        CHECK(current == 48000);
        AudioStreamBasicDescription fmt;
        GET(stream(mic), kAudioStreamPropertyPhysicalFormat, fmt);
        CHECK(fmt.mSampleRate == rate);
        OK(API->StartIO(driver, mic, 1));
        UInt32 period = number(mic, kAudioDevicePropertyZeroTimeStampPeriod);
        Float64 first, sample;
        UInt64 anchor, seed, t, nextSeed;
        OK(API->GetZeroTimeStamp(driver, mic, 1, &first, &anchor, &seed));
        double maxJitter = 0;
        Float64 previous = first;
        UInt64 previousTime = anchor;
        for (int k = 0; k < 10; ++k) {
            usleep((useconds_t)(1e6*period/rate/2));
            if (k == 3) OK(API->StartIO(driver, sink, 1));
            ID d = k >= 3 && k % 2 ? sink : mic;
            OK(API->GetZeroTimeStamp(driver, d, 1, &sample, &t, &nextSeed));
            CHECK(t <= mach_absolute_time() && t >= previousTime && sample >= previous);
            CHECK(d != mic || nextSeed == seed);
            CHECK(fmod(sample, period) == 0);
            double jitter = fabs((sample-first)*hz/rate - (t-anchor));
            CHECK(jitter <= 1.01);
            maxJitter = fmax(maxJitter, jitter);
            previous = sample;
            previousTime = t;
        }
        CHECK(previous > first);
        io(sink, WRITE, 0, src);
        io(mic, READ, 0, dst);
        CHECK(!memcmp(src, dst, sizeof(src)));
        OK(API->StopIO(driver, sink, 1));
        OK(API->StopIO(driver, mic, 1));
        printf("PASS %.0f Hz, paired clock monotonic, max timestamp error %.4f host ticks\n", rate, maxJitter);
    }
    AudioStreamBasicDescription f;
    ID st = stream(tap);
    GET(st, kAudioStreamPropertyPhysicalFormat, f);
    f.mSampleRate = 24000;
    OK(SET(st, kAudioStreamPropertyPhysicalFormat, f));
    GET(speaker, kAudioDevicePropertyNominalSampleRate, current);
    CHECK(current == f.mSampleRate);
    f.mChannelsPerFrame = 1;
    CHECK(SET(st, kAudioStreamPropertyVirtualFormat, f) != noErr);
}
int main(int argc, char **argv) {
    CHECK(argc == 3);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[2], strlen(argv[2]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    CHECK(plugin);
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    CHECK(factories && CFArrayGetCount(factories) == 1);
    CFUUIDRef uuid = CFArrayGetValueAtIndex(factories, 0);
    AudioServerPlugInDriverRef instance = CFPlugInInstanceCreate(NULL, uuid, kAudioServerPlugInTypeUUID);
    CHECK(instance && (*instance)->Release(instance) == 0);
    puts("PASS CFPlugIn registration and factory from Info.plist");
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    void *(*factory)(CFAllocatorRef, CFUUIDRef) = dlsym(lib, "CrispVirtualAudio_Create");
    CHECK(factory && !factory(NULL, IUnknownUUID));
    driver = factory(NULL, kAudioServerPlugInTypeUUID);
    CHECK(driver && API);
    void *ptr = NULL;
    CHECK(API->QueryInterface(driver, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &ptr) == S_OK);
    CHECK(ptr == driver && API->AddRef(driver) == 3 && API->Release(driver) == 2);
    CHECK(API->QueryInterface(driver, CFUUIDGetUUIDBytes(kAudioServerPlugInTypeUUID), &ptr) == E_NOINTERFACE);
    CHECK(!ptr);
    OK(API->Initialize(driver, &host));
    topology();
    routing();
    clocks();
    CHECK(API->Release(driver) == 1 && API->Release(driver) == 0);
    CHECK(!dlclose(lib));
    CFRelease(factories);
    CFRelease(plugin);
    CFRelease(url);
    return 0;
}
