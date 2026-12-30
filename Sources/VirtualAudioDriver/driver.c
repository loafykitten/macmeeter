#include "VirtualAudioDriver.h"
#include <dispatch/dispatch.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

// A Core Audio server plug-in that publishes MacMeeter's virtual microphones.
//
// Audio written to an endpoint's hidden feed at a sample time is read back from its microphone at the same
// sample time. Readers never see anything the feed did not write, so a missing or late feed is silence.
//
// Property setters run while the audio server holds its own locks. Calling the host from one can hang all
// audio on the Mac, so every host call is made later, from `host_queue`.

#define RING_FRAMES 32768u
#define RING_MASK (RING_FRAMES - 1)
#define PERIOD_FRAMES 16384u
#define SLOT_COUNT (MM_ENDPOINT_LIMIT * 4)
#define CLIENT_LIMIT 256
#define UNKNOWN_USER UINT32_MAX

// Offsets from an endpoint's first object ID.
enum { MICROPHONE, MICROPHONE_STREAM, FEED, FEED_STREAM, OBJECTS_PER_ENDPOINT };

typedef struct {
    /// 0 while unused.
    _Atomic uint32_t client;
    _Atomic uint32_t user;
    _Atomic AudioObjectID device;
    bool trusted;
} Client;

typedef struct {
    /// First object ID, or 0 while unpublished. IDs are never reused, so a late call can't reach a new endpoint.
    _Atomic AudioObjectID base;
    /// The same ID, kept after removal so clients that are still stopping can be counted out.
    AudioObjectID last_base;
    /// Audio callbacks using this slot right now. A removed endpoint's slot is not reused until there are none.
    _Atomic uint32_t visitors;
    CFStringRef identifier;
    CFStringRef name;
    Client clients[CLIENT_LIMIT];

    /// Clients running on each device. Guarded by `lock`.
    uint32_t microphone_running;
    uint32_t feed_running;
    uint32_t feed_client;

    _Atomic uint64_t anchor;
    _Atomic uint64_t seed;
    /// Who may listen. Unknown until someone feeds this endpoint, and then nobody else may.
    _Atomic uint32_t feed_user;
    /// Sample time of the current feed's first frame. Whatever a previous feed left is off limits.
    _Atomic int64_t begin;
    /// Sample time after the last frame written, and after the write in progress. The ring may be changing
    /// before `reserved - RING_FRAMES`, so readers check it again after they copy.
    _Atomic int64_t end;
    _Atomic int64_t reserved;
    float *ring;
} Endpoint;

static AudioServerPlugInHostRef host;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static Endpoint endpoints[SLOT_COUNT];
static CFArrayRef configuration;
static AudioObjectID next_object = kAudioObjectPlugInObject + 1;
static dispatch_queue_t host_queue;
static double ticks_per_frame;

static CFStringRef const storage_key = CFSTR("endpoints");

// MARK: Lookup

/// Safe on the audio thread.
static Endpoint *find(AudioObjectID object, uint32_t *part) {
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        AudioObjectID base = atomic_load_explicit(&endpoints[i].base, memory_order_acquire);
        if (base != 0 && object >= base && object < base + OBJECTS_PER_ENDPOINT) {
            *part = object - base;
            return &endpoints[i];
        }
    }
    return NULL;
}

/// Find an endpoint and keep its slot from being reused until `leave`. For audio callbacks.
static Endpoint *visit(AudioObjectID object, uint32_t *part) {
    Endpoint *endpoint = find(object, part);
    if (!endpoint) return NULL;
    AudioObjectID base = object - *part;
    atomic_fetch_add_explicit(&endpoint->visitors, 1, memory_order_seq_cst);
    if (atomic_load_explicit(&endpoint->base, memory_order_seq_cst) == base) return endpoint;
    atomic_fetch_sub_explicit(&endpoint->visitors, 1, memory_order_release);
    return NULL;
}

static void leave(Endpoint *endpoint) { atomic_fetch_sub_explicit(&endpoint->visitors, 1, memory_order_release); }

/// Also finds an endpoint that has been removed. Call with `lock` held.
static Endpoint *find_even_removed(AudioObjectID object, uint32_t *part) {
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        AudioObjectID base = endpoints[i].last_base;
        if (base != 0 && object >= base && object < base + OBJECTS_PER_ENDPOINT) {
            *part = object - base;
            return &endpoints[i];
        }
    }
    return NULL;
}

static CFStringRef copy_uid(const Endpoint *endpoint, bool microphone) {
    return CFStringCreateWithFormat(NULL, NULL, CFSTR("%s%@"),
                                    microphone ? MM_MICROPHONE_UID_PREFIX : MM_FEED_UID_PREFIX, endpoint->identifier);
}

// MARK: Configuration

static bool usable_string(CFTypeRef value, CFIndex limit) {
    return value && CFGetTypeID(value) == CFStringGetTypeID() && CFStringGetLength(value) > 0 &&
        CFStringGetLength(value) <= limit;
}

/// A checked deep copy, or NULL. Anything on this Mac can set the property, so trust none of it.
static CFArrayRef copy_configuration(CFTypeRef value) {
    if (!value || CFGetTypeID(value) != CFArrayGetTypeID() || CFArrayGetCount(value) > MM_ENDPOINT_LIMIT) return NULL;
    CFMutableArrayRef result = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    CFMutableSetRef seen = CFSetCreateMutable(NULL, 0, &kCFTypeSetCallBacks);
    bool valid = true;
    for (CFIndex i = 0; valid && i < CFArrayGetCount(value); i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(value, i);
        valid = item && CFGetTypeID(item) == CFDictionaryGetTypeID();
        if (!valid) break;
        CFTypeRef identifier = CFDictionaryGetValue(item, CFSTR(MM_ENDPOINT_ID_KEY));
        CFTypeRef name = CFDictionaryGetValue(item, CFSTR(MM_ENDPOINT_NAME_KEY));
        valid = usable_string(identifier, MM_ENDPOINT_NAME_LIMIT) && usable_string(name, MM_ENDPOINT_NAME_LIMIT) &&
            !CFSetContainsValue(seen, identifier);
        if (!valid) break;
        CFSetAddValue(seen, identifier);
        const void *keys[] = { CFSTR(MM_ENDPOINT_ID_KEY), CFSTR(MM_ENDPOINT_NAME_KEY) };
        CFStringRef copies[] = { CFStringCreateCopy(NULL, identifier), CFStringCreateCopy(NULL, name) };
        CFDictionaryRef entry = CFDictionaryCreate(NULL, keys, (const void **)copies, 2,
                                                   &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFArrayAppendValue(result, entry);
        CFRelease(entry);
        CFRelease(copies[0]);
        CFRelease(copies[1]);
    }
    CFRelease(seen);
    if (valid) return result;
    CFRelease(result);
    return NULL;
}

static CFDictionaryRef entry_for(CFArrayRef entries, CFStringRef identifier) {
    for (CFIndex i = 0; i < CFArrayGetCount(entries); i++) {
        CFDictionaryRef entry = CFArrayGetValueAtIndex(entries, i);
        if (CFEqual(CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_ID_KEY)), identifier)) return entry;
    }
    return NULL;
}

/// Match the published endpoints to `entries`. Call with `lock` held.
/// Returns whether the list changed, and the first object ID of each endpoint that was only renamed.
static bool publish(CFArrayRef entries, AudioObjectID renamed[SLOT_COUNT], uint32_t *renamed_count) {
    bool changed = false;
    *renamed_count = 0;
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        Endpoint *endpoint = &endpoints[i];
        AudioObjectID base = atomic_load(&endpoint->base);
        if (base == 0) continue;
        CFDictionaryRef entry = entry_for(entries, endpoint->identifier);
        if (!entry) {
            atomic_store_explicit(&endpoint->base, 0, memory_order_seq_cst);
            CFRelease(endpoint->identifier);
            CFRelease(endpoint->name);
            endpoint->identifier = endpoint->name = NULL;
            changed = true;
            continue;
        }
        CFStringRef name = CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_NAME_KEY));
        if (!CFEqual(name, endpoint->name)) {
            CFRelease(endpoint->name);
            endpoint->name = CFRetain(name);
            renamed[(*renamed_count)++] = base;
        }
    }
    for (CFIndex i = 0; i < CFArrayGetCount(entries); i++) {
        CFDictionaryRef entry = CFArrayGetValueAtIndex(entries, i);
        CFStringRef identifier = CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_ID_KEY));
        Endpoint *empty = NULL;
        bool exists = false;
        for (uint32_t slot = 0; slot < SLOT_COUNT && !exists; slot++) {
            Endpoint *endpoint = &endpoints[slot];
            if (atomic_load(&endpoint->base) != 0) {
                exists = CFEqual(endpoint->identifier, identifier);
                continue;
            }
            // The server may still be stopping a removed endpoint. Its slot stays untouched until every client has
            // stopped and no callback is inside it. There are four slots for each endpoint allowed.
            bool idle = endpoint->microphone_running == 0 && endpoint->feed_running == 0 &&
                atomic_load_explicit(&endpoint->visitors, memory_order_seq_cst) == 0;
            if (idle && !empty) empty = endpoint;
        }
        if (!exists && !empty) os_log_error(OS_LOG_DEFAULT, "MacMeeter: no free slot for a virtual microphone");
        if (exists || !empty) continue;
        if (!empty->ring) empty->ring = malloc(RING_FRAMES * 2 * sizeof(float));
        if (!empty->ring) continue;
        memset(empty->ring, 0, RING_FRAMES * 2 * sizeof(float));
        memset(empty->clients, 0, sizeof empty->clients);
        empty->identifier = CFRetain(identifier);
        empty->name = CFRetain(CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_NAME_KEY)));
        empty->feed_client = 0;
        atomic_store(&empty->feed_user, UNKNOWN_USER);
        atomic_store(&empty->begin, INT64_MAX);
        atomic_store(&empty->end, 0);
        atomic_store(&empty->reserved, 0);
        atomic_store(&empty->anchor, mach_absolute_time());
        atomic_fetch_add(&empty->seed, 1);
        empty->last_base = next_object;
        atomic_store_explicit(&empty->base, next_object, memory_order_release);
        next_object += OBJECTS_PER_ENDPOINT;
        changed = true;
    }
    return changed;
}

static const AudioObjectPropertyAddress device_list_changes[] = {
    { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    { kMacMeeterPropertyEndpoints, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
};

/// Runs on `host_queue`.
static void apply_configuration(void *context) {
    CFArrayRef entries = context;
    AudioObjectID renamed[SLOT_COUNT];
    uint32_t renamed_count;
    pthread_mutex_lock(&lock);
    bool changed = publish(entries, renamed, &renamed_count);
    pthread_mutex_unlock(&lock);
    if (host) {
        host->WriteToStorage(host, storage_key, entries);
        host->PropertiesChanged(host, kAudioObjectPlugInObject, changed ? 3 : 1,
                                changed ? device_list_changes : &device_list_changes[2]);
        AudioObjectPropertyAddress name = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain };
        for (uint32_t i = 0; i < renamed_count; i++) {
            host->PropertiesChanged(host, renamed[i] + MICROPHONE, 1, &name);
            host->PropertiesChanged(host, renamed[i] + FEED, 1, &name);
        }
    }
    CFRelease(entries);
}

// MARK: Properties

#define REQUIRE(size) \
    do { \
        *out_size = (size); \
        if (!out) return noErr; \
        if (in_size < (size)) return kAudioHardwareBadPropertySizeError; \
    } while (0)

#define RETURN_VALUE(type, value) \
    do { \
        REQUIRE((UInt32)sizeof(type)); \
        *(type *)out = (value); \
        return noErr; \
    } while (0)

/// Copy as many whole items as fit, which is how the server expects lists to be read.
static OSStatus return_list(const void *items, UInt32 count, UInt32 item_size, UInt32 in_size, UInt32 *out_size,
                            void *out) {
    *out_size = count * item_size;
    if (!out) return noErr;
    if (in_size / item_size < count) *out_size = in_size / item_size * item_size;
    memcpy(out, items, *out_size);
    return noErr;
}

#define RETURN_LIST(items, count) return return_list(items, count, (UInt32)sizeof *(items), in_size, out_size, out)

static const AudioStreamBasicDescription stream_format = {
    .mSampleRate = MM_ENDPOINT_RATE,
    .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
    .mBytesPerPacket = 8,
    .mFramesPerPacket = 1,
    .mBytesPerFrame = 8,
    .mChannelsPerFrame = 2,
    .mBitsPerChannel = 32,
};

// The property functions run with `lock` held. With no `out`, they only report the size.

static OSStatus plug_in_property(const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                                 const void *qualifier, UInt32 in_size, UInt32 *out_size, void *out) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, CFRetain(CFSTR("MacMeeter")));
    case kAudioPlugInPropertyResourceBundle: RETURN_VALUE(CFStringRef, CFRetain(CFSTR("")));
    case kAudioPlugInPropertyBoxList: *out_size = 0; return noErr;
    case kAudioPlugInPropertyTranslateUIDToBox: RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        AudioObjectID devices[SLOT_COUNT * 2];
        UInt32 count = 0;
        for (uint32_t i = 0; i < SLOT_COUNT; i++) {
            AudioObjectID base = atomic_load(&endpoints[i].base);
            if (base == 0) continue;
            devices[count++] = base + MICROPHONE;
            devices[count++] = base + FEED;
        }
        RETURN_LIST(devices, count);
    }
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        REQUIRE((UInt32)sizeof(AudioObjectID));
        if (qualifier_size != sizeof(CFStringRef) || !qualifier || !*(const CFStringRef *)qualifier) {
            return kAudioHardwareBadPropertySizeError;
        }
        CFStringRef wanted = *(const CFStringRef *)qualifier;
        *(AudioObjectID *)out = kAudioObjectUnknown;
        for (uint32_t i = 0; i < SLOT_COUNT; i++) {
            AudioObjectID base = atomic_load(&endpoints[i].base);
            for (int microphone = 0; base != 0 && microphone < 2; microphone++) {
                CFStringRef uid = copy_uid(&endpoints[i], microphone);
                if (CFEqual(uid, wanted)) *(AudioObjectID *)out = base + (microphone ? MICROPHONE : FEED);
                CFRelease(uid);
            }
        }
        return noErr;
    }
    case kAudioObjectPropertyCustomPropertyInfoList: {
        const AudioServerPlugInCustomPropertyInfo custom[] = {
            { kMacMeeterPropertyEndpoints, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
              kAudioServerPlugInCustomPropertyDataTypeNone },
            { kMacMeeterPropertyVersion, kAudioServerPlugInCustomPropertyDataTypeCFString,
              kAudioServerPlugInCustomPropertyDataTypeNone },
        };
        RETURN_LIST(custom, 2);
    }
    case kMacMeeterPropertyEndpoints: RETURN_VALUE(CFPropertyListRef, CFRetain(configuration));
    case kMacMeeterPropertyVersion: RETURN_VALUE(CFStringRef, CFRetain(CFSTR(MM_DRIVER_VERSION)));
    default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus device_property(const Endpoint *endpoint, bool microphone, const AudioObjectPropertyAddress *address,
                                UInt32 in_size, UInt32 *out_size, void *out) {
    AudioObjectID base = atomic_load(&endpoint->base);
    AudioObjectID device = base + (microphone ? MICROPHONE : FEED);
    AudioObjectID stream = device + 1;
    AudioObjectPropertyScope own_scope = microphone ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
    bool has_stream = address->mScope == kAudioObjectPropertyScopeGlobal || address->mScope == own_scope;
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kAudioObjectPlugInObject);
    case kAudioObjectPropertyName: RETURN_VALUE(CFStringRef, CFRetain(endpoint->name));
    case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, CFRetain(CFSTR("MacMeeter")));
    case kAudioObjectPropertyOwnedObjects:
    case kAudioDevicePropertyStreams: RETURN_LIST(&stream, has_stream ? 1 : 0);
    case kAudioObjectPropertyControlList: *out_size = 0; return noErr;
    case kAudioDevicePropertyDeviceUID: RETURN_VALUE(CFStringRef, copy_uid(endpoint, microphone));
    case kAudioDevicePropertyModelUID:
        RETURN_VALUE(CFStringRef, CFRetain(microphone ? CFSTR("MacMeeter.microphone") : CFSTR("MacMeeter.feed")));
    case kAudioDevicePropertyTransportType: RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
    case kAudioDevicePropertyRelatedDevices: RETURN_LIST(&device, 1);
    // Both devices of an endpoint run on one clock, and no other endpoint shares it.
    case kAudioDevicePropertyClockDomain: RETURN_VALUE(UInt32, base);
    case kAudioDevicePropertyDeviceIsAlive: RETURN_VALUE(UInt32, 1);
    case kAudioDevicePropertyDeviceIsRunning:
        RETURN_VALUE(UInt32, (microphone ? endpoint->microphone_running : endpoint->feed_running) > 0);
    case kAudioDevicePropertyDeviceCanBeDefaultDevice: RETURN_VALUE(UInt32, microphone && has_stream);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyIsHidden: RETURN_VALUE(UInt32, !microphone);
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset: RETURN_VALUE(UInt32, 0);
    case kAudioDevicePropertyNominalSampleRate: RETURN_VALUE(Float64, MM_ENDPOINT_RATE);
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        const AudioValueRange range = { MM_ENDPOINT_RATE, MM_ENDPOINT_RATE };
        RETURN_LIST(&range, 1);
    }
    case kAudioDevicePropertyZeroTimeStampPeriod: RETURN_VALUE(UInt32, PERIOD_FRAMES);
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        const UInt32 channels[] = { 1, 2 };
        REQUIRE((UInt32)sizeof channels);
        memcpy(out, channels, sizeof channels);
        return noErr;
    }
    case kAudioDevicePropertyPreferredChannelLayout: {
        AudioChannelLayout layout = { .mChannelLayoutTag = kAudioChannelLayoutTag_Stereo };
        const UInt32 size = offsetof(AudioChannelLayout, mChannelDescriptions);
        REQUIRE(size);
        memcpy(out, &layout, size);
        return noErr;
    }
    default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus stream_property(const Endpoint *endpoint, bool microphone, const AudioObjectPropertyAddress *address,
                                UInt32 in_size, UInt32 *out_size, void *out) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioStreamClassID);
    case kAudioObjectPropertyOwner:
        RETURN_VALUE(AudioObjectID, atomic_load(&endpoint->base) + (microphone ? MICROPHONE : FEED));
    case kAudioObjectPropertyOwnedObjects: *out_size = 0; return noErr;
    case kAudioStreamPropertyIsActive: RETURN_VALUE(UInt32, 1);
    case kAudioStreamPropertyDirection: RETURN_VALUE(UInt32, microphone);
    case kAudioStreamPropertyTerminalType:
        RETURN_VALUE(UInt32, microphone ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
    case kAudioStreamPropertyStartingChannel: RETURN_VALUE(UInt32, 1);
    case kAudioStreamPropertyLatency: RETURN_VALUE(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: RETURN_VALUE(AudioStreamBasicDescription, stream_format);
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        const AudioStreamRangedDescription format = { stream_format, { MM_ENDPOINT_RATE, MM_ENDPOINT_RATE } };
        RETURN_LIST(&format, 1);
    }
    default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus read_property(AudioObjectID object, const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                              const void *qualifier, UInt32 in_size, UInt32 *out_size, void *out) {
    OSStatus status = kAudioHardwareBadObjectError;
    pthread_mutex_lock(&lock);
    uint32_t part;
    if (object == kAudioObjectPlugInObject) {
        status = plug_in_property(address, qualifier_size, qualifier, in_size, out_size, out);
    } else {
        Endpoint *endpoint = find(object, &part);
        if (endpoint && (part == MICROPHONE || part == FEED)) {
            status = device_property(endpoint, part == MICROPHONE, address, in_size, out_size, out);
        } else if (endpoint) {
            status = stream_property(endpoint, part == MICROPHONE_STREAM, address, in_size, out_size, out);
        }
    }
    pthread_mutex_unlock(&lock);
    return status;
}

static Boolean has_property(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                            const AudioObjectPropertyAddress *address) {
    (void)driver, (void)client;
    UInt32 size;
    return address && read_property(object, address, 0, NULL, 0, &size, NULL) == noErr;
}

static OSStatus is_property_settable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                     const AudioObjectPropertyAddress *address, Boolean *settable) {
    if (!address || !settable) return kAudioHardwareIllegalOperationError;
    if (!has_property(driver, object, client, address)) return kAudioHardwareUnknownPropertyError;
    *settable = object == kAudioObjectPlugInObject && address->mSelector == kMacMeeterPropertyEndpoints;
    return noErr;
}

static OSStatus get_property_data_size(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                       const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                                       const void *qualifier, UInt32 *size) {
    (void)driver, (void)client;
    if (!address || !size) return kAudioHardwareIllegalOperationError;
    return read_property(object, address, qualifier_size, qualifier, 0, size, NULL);
}

static OSStatus get_property_data(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                  const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                                  const void *qualifier, UInt32 size, UInt32 *out_size, void *out) {
    (void)driver, (void)client;
    if (!address || !out_size || !out) return kAudioHardwareIllegalOperationError;
    return read_property(object, address, qualifier_size, qualifier, size, out_size, out);
}

static OSStatus set_property_data(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                  const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                                  const void *qualifier, UInt32 size, const void *data) {
    (void)qualifier_size, (void)qualifier;
    Boolean settable;
    OSStatus status = is_property_settable(driver, object, client, address, &settable);
    if (status != noErr) return status;
    if (!settable) return kAudioHardwareUnsupportedOperationError;
    if (size != sizeof(CFPropertyListRef) || !data) return kAudioHardwareBadPropertySizeError;
    CFArrayRef entries = copy_configuration(*(const CFPropertyListRef *)data);
    if (!entries) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&lock);
    CFRelease(configuration);
    configuration = CFRetain(entries);
    // Queued inside the lock, so the last value set is also the last one applied.
    dispatch_async_f(host_queue, (void *)entries, apply_configuration);
    pthread_mutex_unlock(&lock);
    return noErr;
}

// MARK: Clients

static uint32_t user_of(pid_t process) {
    struct proc_bsdshortinfo info;
    int size = proc_pidinfo(process, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof info);
    if (size == (int)sizeof info) return info.pbsi_uid;
    // The driver runs in a sandbox that may refuse the first way of asking.
    struct kinfo_proc kernel_info;
    size_t length = sizeof kernel_info;
    int query[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, process };
    if (sysctl(query, 4, &kernel_info, &length, NULL, 0) == 0 && length == sizeof kernel_info) {
        return kernel_info.kp_eproc.e_ucred.cr_uid;
    }
    os_log_error(OS_LOG_DEFAULT, "MacMeeter: could not tell who owns process %d, so it will hear silence", process);
    return UNKNOWN_USER;
}

static OSStatus add_device_client(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                  const AudioServerPlugInClientInfo *info) {
    (void)driver;
    if (!info) return kAudioHardwareIllegalOperationError;
    uint32_t user = user_of(info->mProcessID);
    pthread_mutex_lock(&lock);
    uint32_t part;
    Endpoint *endpoint = find(device, &part);
    OSStatus status = endpoint ? kAudioHardwareIllegalOperationError : kAudioHardwareBadObjectError;
    for (int i = 0; endpoint && i < CLIENT_LIMIT; i++) {
        Client *client = &endpoint->clients[i];
        if (atomic_load(&client->client) != 0) continue;
        client->trusted = info->mBundleID && CFEqual(info->mBundleID, CFSTR(MM_APP_BUNDLE_ID));
        atomic_store(&client->device, device);
        atomic_store(&client->user, user);
        atomic_store_explicit(&client->client, info->mClientID, memory_order_release);
        status = noErr;
        break;
    }
    pthread_mutex_unlock(&lock);
    return status;
}

static OSStatus remove_device_client(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                     const AudioServerPlugInClientInfo *info) {
    (void)driver;
    if (!info) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&lock);
    uint32_t part;
    Endpoint *endpoint = find_even_removed(device, &part);
    for (int i = 0; endpoint && i < CLIENT_LIMIT; i++) {
        Client *client = &endpoint->clients[i];
        if (atomic_load(&client->client) == info->mClientID && atomic_load(&client->device) == device) {
            atomic_store_explicit(&client->client, 0, memory_order_release);
        }
    }
    pthread_mutex_unlock(&lock);
    return noErr;
}

static const Client *find_client(const Endpoint *endpoint, AudioObjectID device, uint32_t client) {
    for (int i = 0; client != 0 && i < CLIENT_LIMIT; i++) {
        const Client *candidate = &endpoint->clients[i];
        if (atomic_load_explicit(&candidate->client, memory_order_acquire) == client &&
            atomic_load_explicit(&candidate->device, memory_order_relaxed) == device) {
            return candidate;
        }
    }
    return NULL;
}

// MARK: IO

static int64_t sample_now(const Endpoint *endpoint) {
    int64_t elapsed = (int64_t)(mach_absolute_time() - atomic_load(&endpoint->anchor));
    return elapsed <= 0 ? 0 : (int64_t)((double)elapsed / ticks_per_frame);
}

static OSStatus start_io(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client_id) {
    (void)driver;
    OSStatus status = noErr;
    pthread_mutex_lock(&lock);
    uint32_t part;
    Endpoint *endpoint = find(device, &part);
    if (!endpoint || (part != MICROPHONE && part != FEED)) {
        status = kAudioHardwareBadObjectError;
    } else if (part == FEED) {
        // One MacMeeter at a time may feed an endpoint, and nothing else may.
        const Client *client = find_client(endpoint, device, client_id);
        if (!client || !client->trusted || endpoint->feed_running > 0) status = kAudioHardwareIllegalOperationError;
    }
    if (status == noErr) {
        if (endpoint->microphone_running == 0 && endpoint->feed_running == 0) {
            // Nobody is on the old timeline, so start a new one with nothing in it.
            atomic_store(&endpoint->begin, INT64_MAX);
            atomic_store(&endpoint->end, 0);
            atomic_store(&endpoint->reserved, 0);
            atomic_store(&endpoint->anchor, mach_absolute_time());
            atomic_fetch_add(&endpoint->seed, 1);
        }
        if (part == FEED) {
            endpoint->feed_running = 1;
            endpoint->feed_client = client_id;
            // Close the endpoint to everyone, move past what the last feed left, then admit this feed's user.
            atomic_store(&endpoint->feed_user, UNKNOWN_USER);
            int64_t now = sample_now(endpoint);
            int64_t end = atomic_load(&endpoint->end);
            atomic_store(&endpoint->begin, now > end ? now : end);
            atomic_store(&endpoint->feed_user, atomic_load(&find_client(endpoint, device, client_id)->user));
        } else {
            endpoint->microphone_running++;
        }
    }
    pthread_mutex_unlock(&lock);
    return status;
}

static OSStatus stop_io(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client_id) {
    (void)driver;
    pthread_mutex_lock(&lock);
    uint32_t part;
    Endpoint *endpoint = find_even_removed(device, &part);
    if (endpoint && part == FEED && endpoint->feed_running > 0 && endpoint->feed_client == client_id) {
        endpoint->feed_running = 0;
        endpoint->feed_client = 0;
        // Drop what was queued to play later, so nobody hears a mix that has been stopped.
        int64_t now = sample_now(endpoint);
        if (now < atomic_load(&endpoint->end)) atomic_store(&endpoint->end, now);
    } else if (endpoint && part == MICROPHONE && endpoint->microphone_running > 0) {
        endpoint->microphone_running--;
    }
    pthread_mutex_unlock(&lock);
    return endpoint ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus get_zero_time_stamp(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client,
                                    Float64 *sample_time, UInt64 *host_time, UInt64 *seed) {
    (void)driver, (void)client;
    uint32_t part;
    Endpoint *endpoint = visit(device, &part);
    if (!endpoint) return kAudioHardwareBadObjectError;
    uint64_t anchor = atomic_load_explicit(&endpoint->anchor, memory_order_acquire);
    double period = ticks_per_frame * PERIOD_FRAMES;
    int64_t elapsed = (int64_t)(mach_absolute_time() - anchor);
    uint64_t periods = elapsed <= 0 ? 0 : (uint64_t)((double)elapsed / period);
    *sample_time = (Float64)(periods * PERIOD_FRAMES);
    *host_time = anchor + (uint64_t)((double)periods * period);
    *seed = atomic_load_explicit(&endpoint->seed, memory_order_acquire);
    leave(endpoint);
    return noErr;
}

static OSStatus will_do_io_operation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client,
                                     UInt32 operation, Boolean *will_do, Boolean *in_place) {
    (void)driver, (void)client;
    uint32_t part;
    if (!find(device, &part)) return kAudioHardwareBadObjectError;
    if (will_do) {
        *will_do = (part == MICROPHONE && operation == kAudioServerPlugInIOOperationReadInput) ||
            (part == FEED && operation == kAudioServerPlugInIOOperationWriteMix);
    }
    if (in_place) *in_place = true;
    return noErr;
}

static OSStatus begin_or_end_io_operation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client,
                                          UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    (void)driver, (void)device, (void)client, (void)operation, (void)frames, (void)cycle;
    return noErr;
}

/// Copy between the ring and a buffer, or clear the ring when there is no buffer.
static void copy_ring(float *ring, int64_t start, float *buffer, uint32_t frames, bool writing) {
    while (frames > 0) {
        uint32_t index = (uint32_t)start & RING_MASK;
        uint32_t run = frames < RING_FRAMES - index ? frames : RING_FRAMES - index;
        size_t bytes = run * 2 * sizeof(float);
        if (!buffer) memset(ring + index * 2, 0, bytes);
        else if (writing) memcpy(ring + index * 2, buffer, bytes);
        else memcpy(buffer, ring + index * 2, bytes);
        if (buffer) buffer += run * 2;
        start += run;
        frames -= run;
    }
}

static void write_feed(Endpoint *endpoint, int64_t start, float *buffer, uint32_t frames) {
    int64_t end = atomic_load_explicit(&endpoint->end, memory_order_relaxed);
    if (start < 0 || frames > RING_FRAMES / 4) return;
    int64_t new_end = start + frames > end ? start + frames : end;
    // Say what is about to be replaced before replacing it.
    atomic_store_explicit(&endpoint->reserved, new_end, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    if (start > end) {
        // Clear what was skipped, or readers would hear whatever the ring held a lap ago.
        int64_t skipped = start - end;
        if (skipped > RING_FRAMES) skipped = RING_FRAMES;
        copy_ring(endpoint->ring, start - skipped, NULL, (uint32_t)skipped, true);
    }
    copy_ring(endpoint->ring, start, buffer, frames, true);
    atomic_store_explicit(&endpoint->end, new_end, memory_order_release);
}

/// With two people logged in, one must not hear the other. If it isn't certain who is asking, the answer is no.
static bool may_listen(const Endpoint *endpoint, AudioObjectID device, uint32_t client_id) {
    const Client *client = find_client(endpoint, device, client_id);
    uint32_t user = client ? atomic_load_explicit(&client->user, memory_order_relaxed) : UNKNOWN_USER;
    return user != UNKNOWN_USER && user == atomic_load_explicit(&endpoint->feed_user, memory_order_seq_cst);
}

static void read_microphone(const Endpoint *endpoint, AudioObjectID device, uint32_t client_id, int64_t start,
                            float *buffer, uint32_t frames) {
    memset(buffer, 0, frames * 2 * sizeof(float));
    if (!may_listen(endpoint, device, client_id)) return;
    int64_t end = atomic_load_explicit(&endpoint->end, memory_order_acquire);
    int64_t begin = atomic_load_explicit(&endpoint->begin, memory_order_seq_cst);
    int64_t oldest = end - RING_FRAMES / 2;
    if (oldest < begin) oldest = begin;
    int64_t from = start > oldest ? start : oldest;
    int64_t to = start + frames < end ? start + frames : end;
    if (from >= to) return;
    copy_ring(endpoint->ring, from, buffer + (from - start) * 2, (uint32_t)(to - from), false);
    // The feed may have changed hands, or lapped a reader that was held up. Then none of it can be trusted.
    atomic_thread_fence(memory_order_acquire);
    bool kept = atomic_load_explicit(&endpoint->reserved, memory_order_relaxed) - from <= RING_FRAMES;
    if (!kept || begin != atomic_load(&endpoint->begin) || !may_listen(endpoint, device, client_id)) {
        memset(buffer, 0, frames * 2 * sizeof(float));
    }
}

static OSStatus do_io_operation(AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID stream,
                                UInt32 client, UInt32 operation, UInt32 frames,
                                const AudioServerPlugInIOCycleInfo *cycle, void *main, void *secondary) {
    (void)driver, (void)stream, (void)secondary;
    uint32_t part;
    Endpoint *endpoint = visit(device, &part);
    if (!endpoint) {
        // Removed a moment ago. Don't leave whatever was in the buffer to be heard.
        if (main && operation == kAudioServerPlugInIOOperationReadInput) memset(main, 0, frames * 2 * sizeof(float));
        return kAudioHardwareBadObjectError;
    }
    if (main && cycle && part == FEED && operation == kAudioServerPlugInIOOperationWriteMix) {
        write_feed(endpoint, llround(cycle->mOutputTime.mSampleTime), main, frames);
    } else if (main && cycle && part == MICROPHONE && operation == kAudioServerPlugInIOOperationReadInput) {
        read_microphone(endpoint, device, client, llround(cycle->mInputTime.mSampleTime), main, frames);
    }
    leave(endpoint);
    return noErr;
}

// MARK: Plug-in

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef new_host) {
    (void)driver;
    host = new_host;
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    ticks_per_frame = 1e9 * base.denom / base.numer / MM_ENDPOINT_RATE;
    if (!host_queue) {
        host_queue = dispatch_queue_create(MM_DRIVER_BUNDLE_ID ".host", DISPATCH_QUEUE_SERIAL);
    }
    CFPropertyListRef stored = NULL;
    CFArrayRef entries = NULL;
    if (host->CopyFromStorage(host, storage_key, &stored) == noErr && stored) {
        entries = copy_configuration(stored);
        CFRelease(stored);
    }
    if (!entries) entries = CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
    AudioObjectID renamed[SLOT_COUNT];
    uint32_t renamed_count;
    pthread_mutex_lock(&lock);
    if (configuration) CFRelease(configuration);
    configuration = entries;
    publish(entries, renamed, &renamed_count);
    pthread_mutex_unlock(&lock);
    return noErr;
}

static OSStatus create_device(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                              const AudioServerPlugInClientInfo *client, AudioObjectID *device) {
    (void)driver, (void)description, (void)client, (void)device;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroy_device(AudioServerPlugInDriverRef driver, AudioObjectID device) {
    (void)driver, (void)device;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus change_configuration(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt64 action,
                                     void *info) {
    (void)driver, (void)device, (void)action, (void)info;
    return noErr;
}

static HRESULT query_interface(void *driver, REFIID requested, LPVOID *interface);

// The driver lives as long as its host process, so there is nothing to count.
static ULONG add_reference(void *driver) {
    (void)driver;
    return 1;
}

static AudioServerPlugInDriverInterface driver_interface = {
    .QueryInterface = query_interface,
    .AddRef = add_reference,
    .Release = add_reference,
    .Initialize = initialize,
    .CreateDevice = create_device,
    .DestroyDevice = destroy_device,
    .AddDeviceClient = add_device_client,
    .RemoveDeviceClient = remove_device_client,
    .PerformDeviceConfigurationChange = change_configuration,
    .AbortDeviceConfigurationChange = change_configuration,
    .HasProperty = has_property,
    .IsPropertySettable = is_property_settable,
    .GetPropertyDataSize = get_property_data_size,
    .GetPropertyData = get_property_data,
    .SetPropertyData = set_property_data,
    .StartIO = start_io,
    .StopIO = stop_io,
    .GetZeroTimeStamp = get_zero_time_stamp,
    .WillDoIOOperation = will_do_io_operation,
    .BeginIOOperation = begin_or_end_io_operation,
    .DoIOOperation = do_io_operation,
    .EndIOOperation = begin_or_end_io_operation,
};
static AudioServerPlugInDriverInterface *interface_pointer = &driver_interface;

static HRESULT query_interface(void *driver, REFIID requested, LPVOID *interface) {
    (void)driver;
    if (!interface) return E_POINTER;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(NULL, requested);
    bool known = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    *interface = known ? &interface_pointer : NULL;
    return known ? S_OK : E_NOINTERFACE;
}

void *MacMeeterDriverFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    (void)allocator;
    return type && CFEqual(type, kAudioServerPlugInTypeUUID) ? &interface_pointer : NULL;
}
