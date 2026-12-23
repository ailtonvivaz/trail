// Trail Microphone: a virtual audio input for simulators. Two devices share one ring: Trail writes
// to the hidden, output-only feed, and what it writes comes back on the Trail Microphone input
// after a fixed delay, so Trail can play a file or speech into the input an app in a simulator
// records from. Writing to a device without input never counts as using a microphone, so playing
// into it never brings up the Mac's microphone prompt. The input is offered as one, which the iOS
// Simulator requires; the feed never becomes the Mac's output or system sound device.
//
// A third device, Trail No Sound, is an output that discards what it gets: a simulator routed to it
// is silent on the Mac while the app keeps playing. It shares nothing with the other two, so playing
// into it never makes Trail Microphone look in use. It keeps no audio, only how loud each process
// that plays into it is, so Trail can tell which silent simulator makes a sound. Core Audio loads the
// driver from /Library/Audio/Plug-Ins/HAL.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>

typedef AudioServerPlugInDriverRef Driver;
typedef AudioObjectPropertyAddress Address;
typedef AudioServerPlugInClientInfo Client;
typedef AudioServerPlugInIOCycleInfo Cycle;
enum { Plugin = kAudioObjectPlugInObject, Device, Input, Feed, Output, Silent, SilentOutput };
// What `copyLevels` returns, on Trail No Sound.
enum { LevelsProperty = 'tlvl' };
enum { Rate = 48000, Delay = 2880, Capacity = 32768, Period = 512 };
#define UID CFSTR("app.vivaz.trail.microphone")
#define FEED_UID CFSTR("app.vivaz.trail.microphone.feed")
#define SILENT_UID CFSTR("app.vivaz.trail.no-sound")
static bool isDevice(AudioObjectID id) { return id == Device || id == Feed || id == Silent; }
static const AudioStreamBasicDescription format = {
    .mSampleRate = Rate, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8,
    .mChannelsPerFrame = 2, .mBitsPerChannel = 32
};

typedef struct { _Atomic uint64_t tag, stereo; } Slot;
static Slot ring[Capacity];
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Requires lock-free 64-bit atomics");
typedef struct { _Atomic uint32_t clients; _Atomic uint64_t epoch, seed; } Clock;
static Clock microphoneClock, silentClock;
static Clock *clockOf(AudioObjectID device) { return device == Silent ? &silentClock : &microphoneClock; }
static pthread_mutex_t lifecycle = PTHREAD_MUTEX_INITIALIZER;
static double ticksPerFrame;

// One entry per client of the silent output. Core Audio's IO thread writes the levels and any thread
// reads them, without a lock: a window's number and its peak travel in one 64-bit value. Entries come
// and go under `lifecycle`; a client past the last one plays the same and is not measured.
enum { Meters = 256, WindowFrames = Rate / 10 };
#define AUDIBLE 0.001f
typedef struct {
    _Atomic uint64_t client; // The client's ID plus one; 0 when free.
    _Atomic int32_t pid;
    _Atomic uint64_t current, previous, heard; // `heard`: host time of the last audible sample, or 0.
} Meter;
static Meter meters[Meters];
static uint64_t windowAt(uint64_t host) { return (uint64_t)(host / (ticksPerFrame * WindowFrames)) & UINT32_MAX; }
static uint64_t packed(uint64_t window, float peak) {
    uint32_t bits;
    memcpy(&bits, &peak, sizeof bits);
    return window << 32 | bits;
}
static float peakIn(uint64_t value) {
    uint32_t bits = (uint32_t)value;
    float peak;
    memcpy(&peak, &bits, sizeof peak);
    return peak;
}

static Meter *meterOf(UInt32 client) {
    for (size_t i = 0; i < Meters; ++i) if (meters[i].client == (uint64_t)client + 1) return &meters[i];
    return NULL;
}

static void measure(UInt32 client, UInt32 frames, const float *samples) {
    Meter *meter = meterOf(client);
    if (!meter) return;
    float peak = 0;
    for (size_t i = 0; i < 2 * (size_t)frames; ++i) peak = fmaxf(peak, fabsf(samples[i]));
    uint64_t now = mach_absolute_time(), window = windowAt(now), current = meter->current;
    if (current >> 32 == window) {
        if (peak > peakIn(current)) meter->current = packed(window, peak);
    } else {
        meter->previous = current;
        meter->current = packed(window, peak);
    }
    if (peak >= AUDIBLE) meter->heard = now;
}

// [{pid, peak, heard}]: `peak` over the last 100 to 200 ms, `heard` in seconds since the last audible
// sample, absent when there was none.
static CFPropertyListRef copyLevels(void) {
    CFMutableArrayRef levels = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    pthread_mutex_lock(&lifecycle);
    for (size_t i = 0; i < Meters; ++i) {
        Meter *meter = &meters[i];
        if (!meter->client) continue;
        uint64_t now = mach_absolute_time(), window = windowAt(now), heard = meter->heard;
        uint64_t values[] = { meter->current, meter->previous };
        double peak = 0;
        for (size_t v = 0; v < 2; ++v)
            if (((window - (values[v] >> 32)) & UINT32_MAX) <= 1) peak = fmax(peak, peakIn(values[v]));
        int32_t pid = meter->pid;
        double ago = heard && now > heard ? (now - heard) / (ticksPerFrame * Rate) : 0;
        CFMutableDictionaryRef level = CFDictionaryCreateMutable(
            NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFNumberRef numbers[] = {
            CFNumberCreate(NULL, kCFNumberSInt32Type, &pid), CFNumberCreate(NULL, kCFNumberDoubleType, &peak),
            CFNumberCreate(NULL, kCFNumberDoubleType, &ago),
        };
        CFDictionarySetValue(level, CFSTR("pid"), numbers[0]);
        CFDictionarySetValue(level, CFSTR("peak"), numbers[1]);
        if (heard) CFDictionarySetValue(level, CFSTR("heard"), numbers[2]);
        for (size_t n = 0; n < 3; ++n) CFRelease(numbers[n]);
        CFArrayAppendValue(levels, level);
        CFRelease(level);
    }
    pthread_mutex_unlock(&lifecycle);
    return levels;
}

static OSStatus initialize(Driver driver, AudioServerPlugInHostRef host) {
    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    ticksPerFrame = (1e9 / Rate) * info.denom / info.numer;
    return noErr;
}

// The feed and the input run on one clock: the first client of either starts it, so the feed's
// output time and the input's time count the same samples. The silent output has its own.
static OSStatus start(Driver driver, AudioObjectID device, UInt32 client) {
    if (!isDevice(device)) return kAudioHardwareBadDeviceError;
    Clock *clock = clockOf(device);
    pthread_mutex_lock(&lifecycle);
    if (!clock->clients) {
        if (device != Silent) for (size_t i = 0; i < Capacity; ++i) ring[i].tag = 0;
        clock->epoch = mach_absolute_time();
        ++clock->seed;
    }
    ++clock->clients;
    pthread_mutex_unlock(&lifecycle);
    return noErr;
}

static OSStatus stop(Driver driver, AudioObjectID device, UInt32 client) {
    if (!isDevice(device)) return kAudioHardwareBadDeviceError;
    Clock *clock = clockOf(device);
    pthread_mutex_lock(&lifecycle);
    OSStatus result = clock->clients ? noErr : kAudioHardwareIllegalOperationError;
    if (clock->clients) --clock->clients;
    pthread_mutex_unlock(&lifecycle);
    return result;
}

static OSStatus timestamp(Driver driver, AudioObjectID device, UInt32 client,
                          Float64 *sample, UInt64 *host, UInt64 *generation) {
    Clock *clock = clockOf(device);
    if (!isDevice(device) || !clock->clients) return kAudioHardwareIllegalOperationError;
    uint64_t anchor = clock->epoch;
    *sample = floor((mach_absolute_time() - anchor) / (ticksPerFrame * Period)) * Period;
    *host = anchor + (UInt64)(*sample * ticksPerFrame);
    *generation = clock->seed;
    return noErr;
}

static OSStatus supports(Driver driver, AudioObjectID device, UInt32 client,
                         UInt32 op, Boolean *yes, Boolean *inPlace) {
    *yes = op == (device == Device ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix)
        // Each client's own sound, before Core Audio mixes them.
        || (device == Silent && op == kAudioServerPlugInIOOperationProcessOutput);
    *inPlace = true;
    return isDevice(device) ? noErr : kAudioHardwareBadDeviceError;
}

static OSStatus boundary(Driver driver, AudioObjectID device, UInt32 client, UInt32 op,
                         UInt32 frames, const Cycle *cycle) {
    return isDevice(device) ? noErr : kAudioHardwareBadDeviceError;
}

static OSStatus process(Driver driver, AudioObjectID device, AudioObjectID stream, UInt32 client,
                        UInt32 op, UInt32 frames, const Cycle *cycle, void *primary, void *secondary) {
    if (!isDevice(device) || !primary || !clockOf(device)->clients) return kAudioHardwareIllegalOperationError;
    if (device == Silent) {
        if (stream != SilentOutput) return kAudioHardwareUnsupportedOperationError;
        if (op == kAudioServerPlugInIOOperationProcessOutput) measure(client, frames, primary);
        else if (op != kAudioServerPlugInIOOperationWriteMix) return kAudioHardwareUnsupportedOperationError;
        return noErr;
    }
    bool write = device == Feed && op == kAudioServerPlugInIOOperationWriteMix && stream == Output;
    if (!write && (device != Device || op != kAudioServerPlugInIOOperationReadInput || stream != Input))
        return kAudioHardwareUnsupportedOperationError;
    double time = write ? cycle->mOutputTime.mSampleTime : cycle->mInputTime.mSampleTime - Delay;
    if (!isfinite(time) || fabs(time) >= 0x1p53) return kAudioHardwareIllegalOperationError;
    unsigned char *bytes = primary;
    for (int64_t i = 0; i < frames; ++i) {
        int64_t sample = (int64_t)time + i;
        Slot *slot = &ring[(uint64_t)sample % Capacity];
        uint64_t tag = (uint64_t)sample + 1;
        uint64_t pair = 0;
        if (write) {
            if (sample < 0) continue;
            memcpy(&pair, bytes + 8*i, sizeof pair);
            slot->tag = 0;
            slot->stereo = pair;
            slot->tag = tag;
        } else {
            // A producer can lap the reader. Reject samples overwritten during the load too.
            if (sample >= 0 && slot->tag == tag) {
                pair = slot->stereo;
                if (slot->tag != tag) pair = 0;
            }
            memcpy(bytes + 8*i, &pair, sizeof pair);
        }
    }
    return noErr;
}

static OSStatus copyValue(const void *value, UInt32 bytes, UInt32 capacity, UInt32 *used, void *out) {
    *used = bytes;
    if (!out || !bytes) return noErr;
    if (capacity < bytes) return kAudioHardwareBadPropertySizeError;
    memcpy(out, value, bytes);
    return noErr;
}

// Use the same property table for discovery, size and data.
static OSStatus property(AudioObjectID id, const Address *a, UInt32 qsize, const void *q,
                         UInt32 capacity, UInt32 *used, void *out) {
    if (id < Plugin || id > SilentOutput) return kAudioHardwareBadObjectError;
    if (a->mElement != kAudioObjectPropertyElementMain) return kAudioHardwareUnknownPropertyError;
    UInt32 devices[] = { Device, Feed, Silent };
    UInt32 channels[] = { 1, 2 };
    Float64 rate = Rate;
    AudioValueRange rates = { Rate, Rate };
    AudioStreamRangedDescription formats = { format, rates };
    CFStringRef name = id == Silent || id == SilentOutput ? CFSTR("Trail No Sound")
        : id == Feed || id == Output ? CFSTR("Trail Microphone Feed") : CFSTR("Trail Microphone");
    CFStringRef vendor = CFSTR("Trail");
    CFStringRef uid = id == Silent ? SILENT_UID : id == Feed ? FEED_UID : UID;
    CFStringRef bundle = CFSTR("app.vivaz.trail.microphone-driver");
    #define GIVE(x) return copyValue(&(x),sizeof(x),capacity,used,out)
    #define NUMBER(x) return copyValue(&(UInt32){(x)},sizeof(UInt32),capacity,used,out)
    #define EMPTY return copyValue(NULL,0,capacity,used,out)
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: NUMBER(kAudioObjectClassID);
        case kAudioObjectPropertyClass: NUMBER(id==Plugin ? kAudioPlugInClassID : isDevice(id) ? kAudioDeviceClassID : kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            NUMBER(id==Plugin ? kAudioObjectUnknown : isDevice(id) ? Plugin : id==Input ? Device : id==Output ? Feed : Silent);
        case kAudioObjectPropertyManufacturer: GIVE(vendor);
        case kAudioObjectPropertyName: GIVE(name);
        case kAudioObjectPropertyOwnedObjects:
            if (id==Plugin) GIVE(devices);
            if (!isDevice(id)) EMPTY;
            break;
    }
    if (id==Plugin) {
        switch (a->mSelector) {
            case kAudioPlugInPropertyBundleID: GIVE(bundle);
            case kAudioPlugInPropertyDeviceList: GIVE(devices);
            case kAudioPlugInPropertyTranslateUIDToDevice:
                if (!out) NUMBER(0);
                if (!q || qsize != sizeof(uid)) return kAudioHardwareBadPropertySizeError;
                CFStringRef wanted = *(CFStringRef *)q;
                NUMBER(CFEqual(wanted, UID) ? Device : CFEqual(wanted, FEED_UID) ? Feed
                       : CFEqual(wanted, SILENT_UID) ? Silent : kAudioObjectUnknown);
            case kAudioPlugInPropertyClockDeviceList:
            case kAudioPlugInPropertyBoxList: EMPTY;
            case kAudioPlugInPropertyTranslateUIDToClockDevice:
            case kAudioPlugInPropertyTranslateUIDToBox: NUMBER(kAudioObjectUnknown);
        }
    } else if (isDevice(id)) {
        if (id == Silent) {
            AudioServerPlugInCustomPropertyInfo custom = {
                LevelsProperty, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone
            };
            if (a->mSelector == kAudioObjectPropertyCustomPropertyInfoList) GIVE(custom);
            if (a->mSelector == LevelsProperty) {
                *used = sizeof(CFPropertyListRef);
                if (!out) return noErr;
                if (capacity < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                *(CFPropertyListRef *)out = copyLevels();
                return noErr;
            }
        }
        // The input device has only an input stream, and the other two only an output stream.
        AudioObjectPropertyScope own = id == Device ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
        switch (a->mSelector) {
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                if (a->mScope != kAudioObjectPropertyScopeGlobal && a->mScope != own) EMPTY;
                NUMBER(id == Device ? Input : id == Feed ? Output : SilentOutput);
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID: GIVE(uid);
            case kAudioDevicePropertyRelatedDevices: NUMBER(id);
            case kAudioDevicePropertyTransportType: NUMBER(kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyClockIsStable: NUMBER(1);
            case kAudioDevicePropertyDeviceIsRunning: NUMBER(clockOf(id)->clients != 0);
            // The iOS Simulator offers only devices that can be a default in their scope, so the input
            // and the silent output say yes. The feed never becomes the Mac's speaker, and none
            // becomes the system sound device.
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                NUMBER(id != Feed && a->mScope == own);
            // The feed is Trail's own: it never shows in the Mac's sound settings. The silent output
            // has to: a simulator routed to a hidden device plays on the Mac's speakers instead.
            case kAudioDevicePropertyIsHidden: NUMBER(id == Feed);
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertySafetyOffset: NUMBER(0);
            case kAudioDevicePropertyLatency: NUMBER(a->mScope == kAudioObjectPropertyScopeInput ? Delay : 0);
            case kAudioDevicePropertyPreferredChannelsForStereo: GIVE(channels);
            case kAudioObjectPropertyControlList: EMPTY;
            case kAudioDevicePropertyNominalSampleRate: GIVE(rate);
            case kAudioDevicePropertyAvailableNominalSampleRates: GIVE(rates);
            case kAudioDevicePropertyZeroTimeStampPeriod: NUMBER(Period);
        }
    } else {
        switch (a->mSelector) {
            case kAudioStreamPropertyDirection: NUMBER(id == Input);
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyIsActive: NUMBER(1);
            case kAudioStreamPropertyLatency: NUMBER(0);
            case kAudioStreamPropertyTerminalType: NUMBER(id == Input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
            case kAudioStreamPropertyPhysicalFormat:
            case kAudioStreamPropertyVirtualFormat: GIVE(format);
            case kAudioStreamPropertyAvailablePhysicalFormats:
            case kAudioStreamPropertyAvailableVirtualFormats: GIVE(formats);
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static Boolean has(Driver d, AudioObjectID id, pid_t pid, const Address *a) {
    UInt32 size;
    return property(id,a,0,NULL,0,&size,NULL) == noErr;
}

static OSStatus settable(Driver d, AudioObjectID id, pid_t pid, const Address *a, Boolean *result) {
    *result = false;
    return has(d,id,pid,a) ? noErr : kAudioHardwareUnknownPropertyError;
}

static OSStatus sizeOf(Driver d, AudioObjectID id, pid_t pid, const Address *a,
                       UInt32 size, const void *q, UInt32 *result) {
    return property(id,a,size,q,0,result,NULL);
}

static OSStatus get(Driver d, AudioObjectID id, pid_t pid, const Address *a, UInt32 size,
                    const void *q, UInt32 space, UInt32 *used, void *data) {
    return property(id,a,size,q,space,used,data);
}

static OSStatus set(Driver d, AudioObjectID id, pid_t pid, const Address *a, UInt32 size,
                    const void *q, UInt32 bytes, const void *data) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus create(Driver d, CFDictionaryRef props, const Client *info, AudioObjectID *id) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroy(Driver d, AudioObjectID id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus addClient(Driver d, AudioObjectID id, const Client *info) {
    if (!isDevice(id)) return kAudioHardwareBadDeviceError;
    if (id != Silent) return noErr;
    pthread_mutex_lock(&lifecycle);
    for (size_t i = 0; i < Meters; ++i) {
        Meter *meter = &meters[i];
        if (meter->client) continue;
        meter->pid = info->mProcessID;
        meter->current = meter->previous = meter->heard = 0;
        // Last: from here on the IO thread finds it.
        meter->client = (uint64_t)info->mClientID + 1;
        break;
    }
    pthread_mutex_unlock(&lifecycle);
    return noErr;
}
static OSStatus removeClient(Driver d, AudioObjectID id, const Client *info) {
    if (!isDevice(id)) return kAudioHardwareBadDeviceError;
    if (id != Silent) return noErr;
    pthread_mutex_lock(&lifecycle);
    Meter *meter = meterOf(info->mClientID);
    if (meter) meter->client = 0;
    pthread_mutex_unlock(&lifecycle);
    return noErr;
}
static OSStatus change(Driver d, AudioObjectID id, UInt64 action, void *info) {
    return kAudioHardwareUnsupportedOperationError;
}

static _Atomic UInt32 references;
static ULONG addRef(void *d) { return ++references; }
static ULONG releaseRef(void *d) { return --references; }
static HRESULT query(void *d, REFIID iid, LPVOID *out) {
    if (!out) return E_POINTER;
    *out = NULL;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(NULL, iid);
    bool valid = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    if (!valid) return E_NOINTERFACE;
    *out = d;
    addRef(d);
    return S_OK;
}

static AudioServerPlugInDriverInterface table = {
    .QueryInterface = query, .AddRef = addRef, .Release = releaseRef,
    .Initialize = initialize, .CreateDevice = create, .DestroyDevice = destroy,
    .AddDeviceClient = addClient, .RemoveDeviceClient = removeClient,
    .PerformDeviceConfigurationChange = change, .AbortDeviceConfigurationChange = change,
    .HasProperty = has, .IsPropertySettable = settable, .GetPropertyDataSize = sizeOf,
    .GetPropertyData = get, .SetPropertyData = set, .StartIO = start, .StopIO = stop,
    .GetZeroTimeStamp = timestamp, .WillDoIOOperation = supports,
    .BeginIOOperation = boundary, .DoIOOperation = process, .EndIOOperation = boundary
};

__attribute__((visibility("default")))
void *TrailMicrophoneFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    static AudioServerPlugInDriverInterface *interface = &table;
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    addRef(&interface);
    return &interface;
}
