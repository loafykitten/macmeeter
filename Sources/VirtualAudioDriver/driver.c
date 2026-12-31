#include "VirtualAudioDriver.h"
#include <dispatch/dispatch.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/log.h>
#include <pwd.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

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
#define USER_LIMIT 4
#define SLOT_COUNT (MM_ENDPOINT_LIMIT * USER_LIMIT)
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
    /// Times it has started the microphone and not stopped it yet. Guarded by `lock`.
    uint32_t starts;
} Client;

typedef struct {
    /// First object ID, or 0 while unpublished. IDs are never reused, so a late call can't reach a new endpoint.
    _Atomic AudioObjectID base;
    /// The same ID, kept after removal so clients that are still stopping can be counted out.
    AudioObjectID last_base;
    uint32_t owner;
    /// Audio callbacks using this slot right now. A removed endpoint's slot is not reused until there are none, and
    /// none can start once `base` has changed. That holds even for clients that vanished without stopping.
    _Atomic uint32_t visitors;
    /// Whether a feed is running, and callbacks writing for one right now. A new feed starts only after the last
    /// one's writes are over.
    _Atomic bool feeding;
    _Atomic uint32_t writers;
    CFStringRef identifier;
    CFStringRef name;
    /// What other apps see. Everyone sees every device, so a name two users share gets the owner's name added.
    CFStringRef shown_name;
    /// Only those who may use it, or others could fill it up.
    Client clients[CLIENT_LIMIT];

    /// Clients running on each device. Guarded by `lock`.
    uint32_t microphone_running;
    uint32_t feed_running;
    _Atomic uint32_t feed_client;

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
    /// Both channels of each frame packed together. Atomic, because a reader that is held up can still be copying a
    /// frame when the writer comes round to replace it. It then finds out from `reserved` and hears silence.
    _Atomic uint64_t *ring;
} Endpoint;

static AudioServerPlugInHostRef host;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static Endpoint endpoints[SLOT_COUNT];
/// Each user's endpoints, by user ID as a string.
static CFMutableDictionaryRef configuration;
/// Goes up whenever an endpoint is added or removed.
static uint64_t list_revision = 1;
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
    return CFStringCreateWithFormat(NULL, NULL, CFSTR("%s%u.%@"),
                                    microphone ? MM_MICROPHONE_UID_PREFIX : MM_FEED_UID_PREFIX, endpoint->owner,
                                    endpoint->identifier);
}

static uint32_t user_of(pid_t process) {
    // The server asks in its own name as process 0. That would pass for the kernel, which is root's.
    if (process <= 0) return UNKNOWN_USER;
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
    os_log_error(OS_LOG_DEFAULT, "MacMeeter: could not tell who owns process %d, so it can't use a microphone", process);
    return UNKNOWN_USER;
}

static int64_t sample_now(const Endpoint *endpoint) {
    int64_t elapsed = (int64_t)(mach_absolute_time() - atomic_load(&endpoint->anchor));
    return elapsed <= 0 ? 0 : (int64_t)((double)elapsed / ticks_per_frame);
}

/// Begin again at sample time zero, with nothing to hear.
static void start_timeline(Endpoint *endpoint) {
    atomic_store(&endpoint->begin, INT64_MAX);
    atomic_store(&endpoint->end, 0);
    atomic_store(&endpoint->reserved, 0);
    atomic_store(&endpoint->anchor, mach_absolute_time());
    atomic_fetch_add(&endpoint->seed, 1);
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

static CFStringRef copy_user_key(uint32_t user) { return CFStringCreateWithFormat(NULL, NULL, CFSTR("%u"), user); }

static Endpoint *find_published(uint32_t owner, CFStringRef identifier) {
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        Endpoint *endpoint = &endpoints[i];
        if (atomic_load(&endpoint->base) != 0 && endpoint->owner == owner && CFEqual(endpoint->identifier, identifier)) {
            return endpoint;
        }
    }
    return NULL;
}

/// The removed endpoint nobody has been using for longest, or one never used.
static Endpoint *find_free_slot(void) {
    Endpoint *best = NULL;
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        Endpoint *endpoint = &endpoints[i];
        if (atomic_load(&endpoint->base) != 0 || atomic_load_explicit(&endpoint->visitors, memory_order_seq_cst) != 0) {
            continue;
        }
        if (!best || endpoint->last_base < best->last_base) best = endpoint;
    }
    return best;
}

static void add_endpoint(uint32_t owner, CFStringRef identifier, CFStringRef name) {
    Endpoint *endpoint = find_free_slot();
    if (endpoint && !endpoint->ring) endpoint->ring = calloc(RING_FRAMES, sizeof *endpoint->ring);
    if (!endpoint || !endpoint->ring) {
        os_log_error(OS_LOG_DEFAULT, "MacMeeter: no room for another virtual microphone");
        return;
    }
    for (int i = 0; i < CLIENT_LIMIT; i++) atomic_store(&endpoint->clients[i].client, 0);
    endpoint->owner = owner;
    endpoint->identifier = CFRetain(identifier);
    endpoint->name = CFRetain(name);
    endpoint->shown_name = CFRetain(name);
    endpoint->microphone_running = endpoint->feed_running = 0;
    atomic_store(&endpoint->feeding, false);
    atomic_store(&endpoint->feed_client, 0);
    atomic_store(&endpoint->feed_user, UNKNOWN_USER);
    start_timeline(endpoint);
    endpoint->last_base = next_object;
    atomic_store_explicit(&endpoint->base, next_object, memory_order_seq_cst);
    next_object += OBJECTS_PER_ENDPOINT;
    list_revision++;
}

/// Match one user's published endpoints to `entries`. Call with `lock` held.
static void publish(uint32_t owner, CFArrayRef entries) {
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        Endpoint *endpoint = &endpoints[i];
        AudioObjectID base = atomic_load(&endpoint->base);
        if (base == 0 || endpoint->owner != owner) continue;
        CFDictionaryRef entry = entry_for(entries, endpoint->identifier);
        if (!entry) {
            atomic_store_explicit(&endpoint->base, 0, memory_order_seq_cst);
            CFRelease(endpoint->identifier);
            CFRelease(endpoint->name);
            CFRelease(endpoint->shown_name);
            endpoint->identifier = endpoint->name = endpoint->shown_name = NULL;
            list_revision++;
            continue;
        }
        CFStringRef name = CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_NAME_KEY));
        if (!CFEqual(name, endpoint->name)) {
            CFRelease(endpoint->name);
            endpoint->name = CFRetain(name);
        }
    }
    for (CFIndex i = 0; i < CFArrayGetCount(entries); i++) {
        CFDictionaryRef entry = CFArrayGetValueAtIndex(entries, i);
        CFStringRef identifier = CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_ID_KEY));
        if (find_published(owner, identifier)) continue;
        add_endpoint(owner, identifier, CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_NAME_KEY)));
    }
}

static CFStringRef copy_owner_name(uint32_t owner) {
    struct passwd entry, *found = NULL;
    char buffer[1024];
    CFStringRef name = NULL;
    if (getpwuid_r(owner, &entry, buffer, sizeof buffer, &found) == 0 && found) {
        name = CFStringCreateWithCString(NULL, found->pw_name, kCFStringEncodingUTF8);
    }
    return name ? name : copy_user_key(owner);
}

/// Work out what other apps should see, and list the first object ID of each endpoint for which it changed.
static void show_names(AudioObjectID renamed[SLOT_COUNT], uint32_t *renamed_count) {
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        Endpoint *endpoint = &endpoints[i];
        AudioObjectID base = atomic_load(&endpoint->base);
        if (base == 0) continue;
        bool is_shared = false;
        for (uint32_t k = 0; k < SLOT_COUNT; k++) {
            is_shared |= atomic_load(&endpoints[k].base) != 0 && endpoints[k].owner != endpoint->owner &&
                CFEqual(endpoints[k].name, endpoint->name);
        }
        CFStringRef shown = CFRetain(endpoint->name);
        if (is_shared) {
            CFStringRef owner = copy_owner_name(endpoint->owner);
            CFRelease(shown);
            shown = CFStringCreateWithFormat(NULL, NULL, CFSTR("%@ (%@)"), endpoint->name, owner);
            CFRelease(owner);
        }
        if (!CFEqual(shown, endpoint->shown_name)) renamed[(*renamed_count)++] = base;
        CFRelease(endpoint->shown_name);
        endpoint->shown_name = shown;
    }
}

/// Publish whatever every user has asked for. Call with `lock` held.
static void publish_all(AudioObjectID renamed[SLOT_COUNT], uint32_t *renamed_count) {
    const void *keys[USER_LIMIT], *values[USER_LIMIT];
    CFIndex count = CFDictionaryGetCount(configuration);
    CFDictionaryGetKeysAndValues(configuration, keys, values);
    *renamed_count = 0;
    for (CFIndex i = 0; i < count; i++) {
        publish((uint32_t)CFStringGetIntValue(keys[i]), values[i]);
    }
    show_names(renamed, renamed_count);
}

/// The endpoints one user really has, which may be fewer than asked for. Call with `lock` held.
static CFArrayRef copy_published(uint32_t owner) {
    CFMutableArrayRef result = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    CFStringRef key = copy_user_key(owner);
    CFArrayRef entries = CFDictionaryGetValue(configuration, key);
    CFRelease(key);
    for (CFIndex i = 0; entries && i < CFArrayGetCount(entries); i++) {
        CFDictionaryRef entry = CFArrayGetValueAtIndex(entries, i);
        const Endpoint *endpoint = find_published(owner, CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_ID_KEY)));
        if (endpoint && CFEqual(endpoint->name, CFDictionaryGetValue(entry, CFSTR(MM_ENDPOINT_NAME_KEY)))) {
            CFArrayAppendValue(result, entry);
        }
    }
    return result;
}

static const AudioObjectPropertyAddress device_list_changes[] = {
    { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    { kMacMeeterPropertyEndpoints, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
};

/// Runs on `host_queue`.
static void apply_configuration(void *context) {
    (void)context;
    AudioObjectID renamed[SLOT_COUNT];
    uint32_t renamed_count;
    pthread_mutex_lock(&lock);
    // Forgetting a user changes the list before this runs, so compare with what was last announced.
    publish_all(renamed, &renamed_count);
    static uint64_t announced;
    uint64_t revision = list_revision;
    bool changed = revision != announced;
    announced = revision;
    CFDictionaryRef stored = CFDictionaryCreateCopy(NULL, configuration);
    pthread_mutex_unlock(&lock);
    if (host) {
        host->WriteToStorage(host, storage_key, stored);
        host->PropertiesChanged(host, kAudioObjectPlugInObject, changed ? 3 : 1,
                                changed ? device_list_changes : &device_list_changes[2]);
        AudioObjectPropertyAddress name = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain };
        for (uint32_t i = 0; i < renamed_count; i++) {
            host->PropertiesChanged(host, renamed[i] + MICROPHONE, 1, &name);
            host->PropertiesChanged(host, renamed[i] + FEED, 1, &name);
        }
    }
    CFRelease(stored);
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

static OSStatus plug_in_property(pid_t client, const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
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
    case kMacMeeterPropertyEndpoints: RETURN_VALUE(CFPropertyListRef, copy_published(user_of(client)));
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
    case kAudioObjectPropertyName: RETURN_VALUE(CFStringRef, CFRetain(endpoint->shown_name));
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

static OSStatus read_property(AudioObjectID object, pid_t client, const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                              const void *qualifier, UInt32 in_size, UInt32 *out_size, void *out) {
    OSStatus status = kAudioHardwareBadObjectError;
    pthread_mutex_lock(&lock);
    uint32_t part;
    if (object == kAudioObjectPlugInObject) {
        status = plug_in_property(client, address, qualifier_size, qualifier, in_size, out_size, out);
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
    (void)driver;
    UInt32 size;
    return address && read_property(object, client, address, 0, NULL, 0, &size, NULL) == noErr;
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
    (void)driver;
    if (!address || !size) return kAudioHardwareIllegalOperationError;
    return read_property(object, client, address, qualifier_size, qualifier, 0, size, NULL);
}

static OSStatus get_property_data(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                  const AudioObjectPropertyAddress *address, UInt32 qualifier_size,
                                  const void *qualifier, UInt32 size, UInt32 *out_size, void *out) {
    (void)driver;
    if (!address || !out_size || !out) return kAudioHardwareIllegalOperationError;
    return read_property(object, client, address, qualifier_size, qualifier, size, out_size, out);
}

/// Forget a user none of whose endpoints are in use, to make room for another. Call with `lock` held.
static void forget_idle_user(void) {
    const void *keys[USER_LIMIT], *values[USER_LIMIT];
    CFIndex count = CFDictionaryGetCount(configuration);
    CFDictionaryGetKeysAndValues(configuration, keys, values);
    for (CFIndex i = 0; i < count; i++) {
        uint32_t user = (uint32_t)CFStringGetIntValue(keys[i]);
        bool in_use = false;
        for (uint32_t slot = 0; slot < SLOT_COUNT; slot++) {
            const Endpoint *endpoint = &endpoints[slot];
            in_use |= atomic_load(&endpoint->base) != 0 && endpoint->owner == user &&
                endpoint->microphone_running + endpoint->feed_running > 0;
        }
        if (in_use) continue;
        // Keep the entry until the endpoints are taken down with it.
        CFArrayRef none = CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
        publish(user, none);
        CFRelease(none);
        CFDictionaryRemoveValue(configuration, keys[i]);
        return;
    }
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
    uint32_t user = user_of(client);
    CFStringRef key = copy_user_key(user);
    pthread_mutex_lock(&lock);
    bool is_known = CFDictionaryContainsKey(configuration, key);
    if (user != UNKNOWN_USER && !is_known && CFDictionaryGetCount(configuration) == USER_LIMIT) forget_idle_user();
    bool has_room = is_known || CFDictionaryGetCount(configuration) < USER_LIMIT;
    if (user == UNKNOWN_USER || !has_room) {
        status = kAudioHardwareIllegalOperationError;
    } else {
        CFDictionarySetValue(configuration, key, entries);
        // Queued inside the lock, so the last value set is also the last one applied.
        dispatch_async_f(host_queue, NULL, apply_configuration);
    }
    pthread_mutex_unlock(&lock);
    CFRelease(key);
    CFRelease(entries);
    return status;
}

// MARK: Clients

/// Where a client is in the table, or -1. Safe on the audio thread.
static int find_client(const Endpoint *endpoint, AudioObjectID device, uint32_t client) {
    for (int i = 0; client != 0 && i < CLIENT_LIMIT; i++) {
        const Client *candidate = &endpoint->clients[i];
        if (atomic_load_explicit(&candidate->client, memory_order_acquire) == client &&
            atomic_load_explicit(&candidate->device, memory_order_relaxed) == device) {
            return i;
        }
    }
    return -1;
}

/// Call with `lock` held.
static OSStatus remember_client(Endpoint *endpoint, AudioObjectID device, uint32_t client_id, uint32_t user,
                                bool trusted) {
    int index = find_client(endpoint, device, client_id);
    for (int i = 0; index < 0 && i < CLIENT_LIMIT; i++) {
        if (atomic_load(&endpoint->clients[i].client) != 0) continue;
        index = i;
        endpoint->clients[i].starts = 0;
    }
    if (index < 0) return kAudioHardwareIllegalOperationError;
    Client *client = &endpoint->clients[index];
    client->trusted = trusted;
    atomic_store(&client->device, device);
    atomic_store(&client->user, user);
    atomic_store_explicit(&client->client, client_id, memory_order_release);
    return noErr;
}

static OSStatus add_device_client(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                  const AudioServerPlugInClientInfo *info) {
    (void)driver;
    if (!info) return kAudioHardwareIllegalOperationError;
    uint32_t user = user_of(info->mProcessID);
    bool trusted = info->mBundleID && CFEqual(info->mBundleID, CFSTR(MM_APP_BUNDLE_ID));
    OSStatus status = noErr;
    pthread_mutex_lock(&lock);
    uint32_t part;
    Endpoint *endpoint = find(device, &part);
    if (!endpoint) {
        status = kAudioHardwareBadObjectError;
    } else if (info->mClientID != 0 && user != UNKNOWN_USER && user == endpoint->owner &&
               (part == MICROPHONE || trusted)) {
        status = remember_client(endpoint, device, info->mClientID, user, trusted);
    }
    // Anyone else may look at the device, as many apps do with every one, but can't start it without being known.
    pthread_mutex_unlock(&lock);
    return status;
}

static void stop_feed(Endpoint *endpoint, uint32_t client_id);

static OSStatus remove_device_client(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                     const AudioServerPlugInClientInfo *info) {
    (void)driver;
    if (!info) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&lock);
    uint32_t part;
    Endpoint *endpoint = find_even_removed(device, &part);
    int index = endpoint ? find_client(endpoint, device, info->mClientID) : -1;
    if (index >= 0) {
        // One that crashed may never have stopped.
        Client *client = &endpoint->clients[index];
        endpoint->microphone_running -= client->starts;
        client->starts = 0;
        if (part == FEED) stop_feed(endpoint, info->mClientID);
        atomic_store_explicit(&client->client, 0, memory_order_release);
    }
    pthread_mutex_unlock(&lock);
    return noErr;
}

// MARK: IO

/// Wait for writes that are under way to finish. None that start after `feeding` is cleared do anything.
static bool wait_for_writers(const Endpoint *endpoint) {
    for (int i = 0; i < 1000; i++) {
        if (atomic_load_explicit(&endpoint->writers, memory_order_seq_cst) == 0) return true;
        usleep(100);
    }
    return false;
}

static OSStatus start_io(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client_id) {
    (void)driver;
    OSStatus status = noErr;
    pthread_mutex_lock(&lock);
    uint32_t part;
    int index = -1;
    Endpoint *endpoint = find(device, &part);
    if (!endpoint || (part != MICROPHONE && part != FEED)) {
        status = kAudioHardwareBadObjectError;
    } else {
        // Only the apps of the user who published an endpoint are known here. Refuse everyone else, because the server
        // may read the microphone once for all who have started it.
        index = find_client(endpoint, device, client_id);
        if (index < 0) status = kAudioHardwareIllegalOperationError;
        // One MacMeeter at a time may feed an endpoint.
        if (index >= 0 && part == FEED && (endpoint->feed_running > 0 || !wait_for_writers(endpoint))) {
            status = kAudioHardwareIllegalOperationError;
        }
    }
    if (status == noErr) {
        if (endpoint->microphone_running == 0 && endpoint->feed_running == 0) {
            // Nobody is on the old timeline, so start a new one with nothing in it.
            start_timeline(endpoint);
        }
        if (part == FEED) {
            endpoint->feed_running = 1;
            atomic_store(&endpoint->feed_client, client_id);
            // Close the endpoint to everyone, move past what the last feed left, then admit this feed's user.
            atomic_store(&endpoint->feed_user, UNKNOWN_USER);
            int64_t now = sample_now(endpoint);
            int64_t end = atomic_load(&endpoint->end);
            atomic_store(&endpoint->begin, now > end ? now : end);
            atomic_store(&endpoint->feed_user, endpoint->owner);
            atomic_store(&endpoint->feeding, true);
        } else {
            endpoint->microphone_running++;
            endpoint->clients[index].starts++;
        }
    }
    pthread_mutex_unlock(&lock);
    return status;
}

/// Does nothing unless this client is the one feeding. Call with `lock` held.
static void stop_feed(Endpoint *endpoint, uint32_t client_id) {
    if (endpoint->feed_running == 0 || atomic_load(&endpoint->feed_client) != client_id) return;
    // Admit no more writes, and let one that is part way through finish, so it can't land in the next feed.
    atomic_store_explicit(&endpoint->feeding, false, memory_order_seq_cst);
    wait_for_writers(endpoint);
    endpoint->feed_running = 0;
    atomic_store(&endpoint->feed_client, 0);
    // Drop what was queued to play later, so nobody hears a mix that has been stopped.
    int64_t now = sample_now(endpoint);
    if (now < atomic_load(&endpoint->end)) atomic_store(&endpoint->end, now);
}

static OSStatus stop_io(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client_id) {
    (void)driver;
    pthread_mutex_lock(&lock);
    uint32_t part;
    Endpoint *endpoint = find_even_removed(device, &part);
    int index = endpoint ? find_client(endpoint, device, client_id) : -1;
    if (endpoint && part == FEED) {
        stop_feed(endpoint, client_id);
    } else if (index >= 0 && endpoint->clients[index].starts > 0) {
        // Whoever was refused, or has stopped already, doesn't count.
        endpoint->clients[index].starts--;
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

static void write_ring(_Atomic uint64_t *ring, int64_t start, const float *buffer, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        uint64_t frame;
        memcpy(&frame, buffer + i * 2, sizeof frame);
        atomic_store_explicit(&ring[(start + i) & RING_MASK], frame, memory_order_relaxed);
    }
}

static void read_ring(const _Atomic uint64_t *ring, int64_t start, float *buffer, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        uint64_t frame = atomic_load_explicit(&ring[(start + i) & RING_MASK], memory_order_relaxed);
        memcpy(buffer + i * 2, &frame, sizeof frame);
    }
}

static void clear_ring(_Atomic uint64_t *ring, int64_t start, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        atomic_store_explicit(&ring[(start + i) & RING_MASK], 0, memory_order_relaxed);
    }
}

static void write_feed(Endpoint *endpoint, int64_t start, const float *buffer, uint32_t frames) {
    int64_t end = atomic_load_explicit(&endpoint->end, memory_order_relaxed);
    if (start < 0 || frames > RING_FRAMES / 4) return;
    if (start < end) {
        // Readers may already have these frames, so what was published first stands.
        int64_t repeated = end - start;
        if (repeated >= frames) return;
        start += repeated;
        buffer += repeated * 2;
        frames -= (uint32_t)repeated;
    }
    int64_t new_end = start + frames;
    // Say what is about to be replaced before replacing it. A feed that stopped early may have reached further.
    if (new_end > atomic_load_explicit(&endpoint->reserved, memory_order_relaxed)) {
        atomic_store_explicit(&endpoint->reserved, new_end, memory_order_relaxed);
    }
    atomic_thread_fence(memory_order_release);
    if (start > end) {
        // Clear what was skipped, or readers would hear whatever the ring held a lap ago.
        int64_t skipped = start - end < RING_FRAMES ? start - end : RING_FRAMES;
        clear_ring(endpoint->ring, start - skipped, (uint32_t)skipped);
    }
    write_ring(endpoint->ring, start, buffer, frames);
    atomic_store_explicit(&endpoint->end, new_end, memory_order_release);
}

/// Write only for the feed that is running. A finished mix may come from the server itself and name no client. Any
/// other name has to be the current feed's, or this is a late write from one that has stopped.
static void write_if_feeding(Endpoint *endpoint, uint32_t client_id, int64_t start, const float *buffer,
                             uint32_t frames) {
    atomic_fetch_add_explicit(&endpoint->writers, 1, memory_order_seq_cst);
    bool is_named_right = client_id == kAudioServerPlugInHostClientID ||
        client_id == atomic_load_explicit(&endpoint->feed_client, memory_order_seq_cst);
    if (atomic_load_explicit(&endpoint->feeding, memory_order_seq_cst) && is_named_right) {
        write_feed(endpoint, start, buffer, frames);
    }
    atomic_fetch_sub_explicit(&endpoint->writers, 1, memory_order_release);
}

/// With two people logged in, one must not hear the other. If it isn't certain who is asking, the answer is no. The
/// server may also read for everyone at once and name no client. Only the owner's clients can have started then.
static bool may_listen(const Endpoint *endpoint, AudioObjectID device, uint32_t client_id) {
    uint32_t user = endpoint->owner;
    if (client_id != kAudioServerPlugInHostClientID) {
        int index = find_client(endpoint, device, client_id);
        user = index < 0 ? UNKNOWN_USER
                         : atomic_load_explicit(&endpoint->clients[index].user, memory_order_relaxed);
    }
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
    read_ring(endpoint->ring, from, buffer + (from - start) * 2, (uint32_t)(to - from));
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
        write_if_feeding(endpoint, client, llround(cycle->mOutputTime.mSampleTime), main, frames);
    } else if (main && cycle && part == MICROPHONE && operation == kAudioServerPlugInIOOperationReadInput) {
        read_microphone(endpoint, device, client, llround(cycle->mInputTime.mSampleTime), main, frames);
    }
    leave(endpoint);
    return noErr;
}

// MARK: Plug-in

/// Copy the usable parts of what was stored.
static void restore(CFPropertyListRef stored, CFMutableDictionaryRef into) {
    if (CFGetTypeID(stored) != CFDictionaryGetTypeID() || CFDictionaryGetCount(stored) > USER_LIMIT) return;
    const void *keys[USER_LIMIT], *values[USER_LIMIT];
    CFIndex count = CFDictionaryGetCount(stored);
    CFDictionaryGetKeysAndValues(stored, keys, values);
    for (CFIndex i = 0; i < count; i++) {
        CFArrayRef entries = usable_string(keys[i], 10) ? copy_configuration(values[i]) : NULL;
        if (!entries) continue;
        CFDictionarySetValue(into, keys[i], entries);
        CFRelease(entries);
    }
}

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef new_host) {
    (void)driver;
    host = new_host;
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    ticks_per_frame = 1e9 * base.denom / base.numer / MM_ENDPOINT_RATE;
    if (!host_queue) {
        host_queue = dispatch_queue_create(MM_DRIVER_BUNDLE_ID ".host", DISPATCH_QUEUE_SERIAL);
    }
    CFMutableDictionaryRef restored = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                                &kCFTypeDictionaryValueCallBacks);
    CFPropertyListRef stored = NULL;
    if (host->CopyFromStorage(host, storage_key, &stored) == noErr && stored) {
        restore(stored, restored);
        CFRelease(stored);
    }
    AudioObjectID renamed[SLOT_COUNT];
    uint32_t renamed_count;
    pthread_mutex_lock(&lock);
    if (configuration) CFRelease(configuration);
    configuration = restored;
    // Only a test starts the driver twice. Take down whatever the first start had.
    for (uint32_t i = 0; i < SLOT_COUNT; i++) {
        CFStringRef key = copy_user_key(endpoints[i].owner);
        if (atomic_load(&endpoints[i].base) != 0 && !CFDictionaryContainsKey(configuration, key)) {
            CFArrayRef none = CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
            publish(endpoints[i].owner, none);
            CFRelease(none);
        }
        CFRelease(key);
    }
    publish_all(renamed, &renamed_count);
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
