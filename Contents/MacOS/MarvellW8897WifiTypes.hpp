// SPDX-License-Identifier: GPL-2.0
// Shared ABI structures between MarvellW8897 kext and user-space tools.
#ifndef MARVELL_W8897_WIFI_TYPES_HPP
#define MARVELL_W8897_WIFI_TYPES_HPP

#include <stdint.h>

namespace MarvellW8897Wifi {

enum SecurityType : uint8_t {
    kSecurityOpen = 0,
    kSecurityWep = 1,
    kSecurityWpa = 2,
    kSecurityWpa2 = 3,
    kSecurityWpaWpa2 = 4
};

enum BandFlags : uint8_t {
    kBand24GHz = 1U << 0,
    kBand5GHz = 1U << 1
};

constexpr uint32_t kMaxScanResultEntries = 64;

struct ScanResultEntry {
    uint8_t  ssidLength;
    uint8_t  channel;
    int8_t   rssi;
    uint8_t  security;
    uint8_t  bssid[6];
    uint8_t  bandFlags;
    uint8_t  reserved;
    uint8_t  ssid[32];
    uint32_t ageInSecs;
};
static_assert(sizeof(ScanResultEntry) == 48, "ScanResultEntry ABI must stay fixed");

struct ScanResultList {
    uint32_t count;
    uint32_t totalBssCount;
    uint32_t scanPhase;
    uint32_t resultPhase;
    ScanResultEntry entries[kMaxScanResultEntries];
};
static_assert(sizeof(ScanResultList) == 16 + 64 * 48, "ScanResultList ABI must stay fixed");
static_assert(sizeof(ScanResultList) <= 4096, "ScanResultList must fit in inline IOKit struct output");

struct ConnectionInfo {
    uint32_t associated;
    uint32_t connectPhase;
    uint32_t disconnectPending;
    uint32_t mlanStatus;
    uint8_t  ssidLength;
    uint8_t  channel;
    int8_t   rssi;
    uint8_t  security;
    uint8_t  bssid[6];
    uint8_t  reserved[2];
    uint8_t  ssid[32];
    uint32_t reservedTail;
};
static_assert(sizeof(ConnectionInfo) == 64, "ConnectionInfo ABI must stay fixed");

} // namespace MarvellW8897Wifi

#endif
