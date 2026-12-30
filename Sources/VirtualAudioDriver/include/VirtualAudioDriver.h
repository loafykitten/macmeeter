#ifndef VIRTUAL_AUDIO_DRIVER_H
#define VIRTUAL_AUDIO_DRIVER_H

#include <CoreFoundation/CoreFoundation.h>
#include <CoreAudio/AudioServerPlugIn.h>

// Shared by the app and the driver.

#define MM_APP_BUNDLE_ID "io.github.loafykitten.MacMeeter"
#define MM_DRIVER_BUNDLE_ID "io.github.loafykitten.MacMeeter.driver"
#define MM_DRIVER_VERSION "1.0"

/// Each endpoint is two devices on one clock: a microphone any app can pick, and a hidden output only
/// MacMeeter may play into. Their UIDs are these prefixes plus the endpoint's identifier.
#define MM_MICROPHONE_UID_PREFIX "MacMeeter.microphone."
#define MM_FEED_UID_PREFIX "MacMeeter.feed."

#define MM_ENDPOINT_LIMIT 32
#define MM_ENDPOINT_RATE 48000.0
/// The longest identifier or name, in UTF-16 units. One longer makes the driver refuse the whole list.
#define MM_ENDPOINT_NAME_LIMIT 128

CF_ENUM(AudioObjectPropertySelector) {
    /// On the plug-in object. A CFArray of { "id": CFString, "name": CFString }. Set it to publish those endpoints.
    kMacMeeterPropertyEndpoints = 'mmep',
    /// On the plug-in object. The driver's version, a CFString.
    kMacMeeterPropertyVersion = 'mmvr'
};

#define MM_ENDPOINT_ID_KEY "id"
#define MM_ENDPOINT_NAME_KEY "name"

#ifdef __cplusplus
extern "C" {
#endif

/// The CFPlugIn factory named in the driver's Info.plist.
void *_Nullable MacMeeterDriverFactory(CFAllocatorRef _Nullable allocator, CFUUIDRef _Nonnull type);

#ifdef __cplusplus
}
#endif

#endif
