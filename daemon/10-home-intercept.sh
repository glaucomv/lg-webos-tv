#!/bin/sh
# /var/lib/webosbrew/init.d/10-home-intercept.sh
# LG webOS Home Interceptor, Keep-Alive & Power-On App Manager

LOG_FILE="/tmp/home-intercept.log"
INTERCEPT_TS_FILE="/tmp/home_intercept_last_cs"
RENEW_TS_FILE="/tmp/renew_intercept_last_cs"

log_msg() {
    # Rotate log in /tmp (RAM) if it exceeds 32 KB
    if [ -f "$LOG_FILE" ]; then
        LOG_SIZE=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
        if [ "$LOG_SIZE" -gt 32768 ]; then
            tail -n 50 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv "$LOG_FILE.tmp" "$LOG_FILE"
        fi
    fi
    echo "[$(date)] $1" >> "$LOG_FILE"
}

# Monotonic centiseconds from /proc/uptime with zero external forks (octal-safe)
now_cs() {
    IFS='. ' read -r _s _cs _rest < /proc/uptime 2>/dev/null || { echo 0; return; }
    _s=${_s:-0}
    _cs=${_cs:-00}
    if [ "$_s" = "0" ]; then
        _cs=${_cs#0}
        echo "${_cs:-0}"
    else
        echo "${_s}${_cs}"
    fi
}

read_power_on_target() {
    if [ ! -f /var/lib/webosbrew/power_on_app ]; then
        return 1
    fi
    TARGET=$(tr -d '\r\n ' < /var/lib/webosbrew/power_on_app 2>/dev/null)
    case "$TARGET" in
        ""|"com.webos.app.livetv"|*[!a-zA-Z0-9._-]*)
            return 1
            ;;
    esac
    echo "$TARGET"
    return 0
}

if [ "$1" != "daemon" ]; then
    nohup /bin/sh "$0" daemon >/dev/null 2>&1 &
    exit 0
fi

log_msg "Interceptor & Power-on daemon started"

# Multi-layer OTA & webOS Re:New firmware update blocker (protects root & custom launcher)
enforce_ota_update_block() {
    # 1. Persist webosbrew & native NSU pre-boot sinkhole flags on flash (active at 0s on cold boot,
    #    before update.service starts at ~38s and before webosbrew mounts /etc/hosts at ~60s)
    if [ ! -f /var/luna/preferences/webosbrew_block_updates ]; then
        echo 1 > /var/luna/preferences/webosbrew_block_updates 2>/dev/null || true
    fi
    mkdir -p /mnt/lg/cmn_data/update 2>/dev/null || true
    if [ ! -f /mnt/lg/cmn_data/update/.disagreeAutoUpdate ]; then
        touch /mnt/lg/cmn_data/update/.disagreeAutoUpdate 2>/dev/null || true
    fi
    if [ ! -f /mnt/lg/cmn_data/update/.nsuServerTypeNetwork ] || [ -f /mnt/lg/cmn_data/update/.nsuServerTypeSDP ] || [ -f /mnt/lg/cmn_data/update/.nsuServerTypeOrigin ] || [ -f /mnt/lg/cmn_data/update/.nsuServerTypeTest ]; then
        rm -f /mnt/lg/cmn_data/update/.nsuServerTypeSDP /mnt/lg/cmn_data/update/.nsuServerTypeOrigin /mnt/lg/cmn_data/update/.nsuServerTypeTest 2>/dev/null || true
        touch /mnt/lg/cmn_data/update/.nsuServerTypeNetwork 2>/dev/null || true
        luna-send -n 1 luna://com.webos.service.update/setServerType '{"type":"networkupdate"}' >/dev/null 2>&1 || true
    fi

    # 2. Ensure /etc/hosts is bind-mounted and blocks all LG OTA/NSU/FOTA update domains immediately
    if [ ! -f /tmp/hosts ]; then
        cp /etc/hosts /tmp/hosts 2>/dev/null || true
    fi
    if ! mount | grep -q " on /etc/hosts " 2>/dev/null; then
        mount --bind /tmp/hosts /etc/hosts 2>/dev/null || true
    fi
    if [ -f /tmp/hosts ] && ! grep -q "snu-ssl.lge.com" /tmp/hosts 2>/dev/null; then
        echo "127.0.0.1 snu.lge.com snu-dev.lge.com snu-ssl.lge.com su.lge.com su-dev.lge.com su-ssl.lge.com nsu.lge.com" >> /tmp/hosts
        echo "::1 snu.lge.com snu-dev.lge.com snu-ssl.lge.com su.lge.com su-dev.lge.com su-ssl.lge.com nsu.lge.com" >> /tmp/hosts
    fi

    # 3. Clean any stray downloaded EPK / staging files
    rm -rf /mnt/lg/cmn_data/swupdate/* /mnt/lg/appstore/.update /mnt/lg/appstore/swupdatefile.epk /mnt/lg/cmn_data/swupdatefile.epk /mnt/lg/cmn_data/usbupdatefile.epk 2>/dev/null || true

    # 4. Purge any cached NSU update state & close update alerts immediately, then enforce settingsservice opt-out
    UPD_STATUS=$(luna-send -n 1 luna://com.webos.service.update/getStatus '{}' 2>/dev/null || true)
    if echo "$UPD_STATUS" | grep -qE '"platformUpgrade":[[:space:]]*true|"nsuImageSize":[[:space:]]*[1-9]'; then
        log_msg "Purging cached OTA/Re:New update metadata from com.webos.service.update"
        luna-send -n 1 luna://com.webos.service.update/cancelUpdate '{}' >/dev/null 2>&1 || true
        luna-send -n 1 luna://com.webos.service.update/deleteUpdateInfo '{}' >/dev/null 2>&1 || true
        luna-send -n 1 luna://com.webos.notification/closeAllAlerts '{}' >/dev/null 2>&1 || true
        killall update 2>/dev/null || true
    fi
    luna-send -n 1 luna://com.webos.settingsservice/setSystemSettings '{"category":"support","settings":{"automaticUpdate":"off","softwareUpdateEnable":"false","launchPUGuideApp":false}}' >/dev/null 2>&1 || true
}

# Bind native Home key directly to Free My TV, keep it resident in RAM (HomeGroup/KeepOnLaunchEx),
# and prevent LG Home / LG Channels from preloading and wasting memory.
enforce_home_default() {
    # 1. Native webOS Home key target (surface-manager -> launchDefaultApp category "home")
    luna-send -n 1 luna://com.webos.applicationManager/setDefaultApp '{"category":"home","appId":"io.freemytv"}' >/dev/null 2>&1 || true

    # 2. Keep Free My TV resident across app switches (replaces com.webos.app.home in memchute)
    #    and block periodic preload of LG Home / LG Channels / Voice bloat
    luna-send -n 1 luna://com.webos.service.config/setConfigs '{"configs":{"com.webos.applicationManager.keepAliveApps":["io.freemytv","com.webos.app.livemenu","com.webos.app.voice"],"com.webos.memorymanager.HomeGroup":["io.freemytv"],"com.webos.memorymanager.KeepOnLaunchEx":["io.freemytv","com.webos.app.familycare"],"com.webos.memorymanager.BlockPreloadTarget":["com.webos.app.home","com.webos.app.tnativehome","com.webos.app.seniorhome","com.webos.app.lgchannels","yandex.alice","amazon.alexapr"],"com.webos.memorymanager.KeepAppHib":[]}}' >/dev/null 2>&1 || true

    # 3. Disable periodic preload of LG Home & LG Channels in webos-preload-manager (expects singular "application")
    for PRELOAD_BLOAT in com.webos.app.home com.webos.app.tnativehome com.webos.app.lgchannels; do
        luna-send -n 1 luna://com.webos.service.preloadmanager/setPreloadPolicy "{\"application\":{\"id\":\"$PRELOAD_BLOAT\",\"isEnabled\":false}}" >/dev/null 2>&1 || true
    done
}

# Instant non-blocking interception: launches Free My TV and closes LG Home in parallel
intercept_to_home() {
    TARGET_APP="$1"
    REASON="$2"
    TS_FILE="$INTERCEPT_TS_FILE"
    if [ "$TARGET_APP" = "com.webos.app.renewupdate" ]; then
        TS_FILE="$RENEW_TS_FILE"
    fi

    NOW_CS=$(now_cs)
    LAST_CS=0
    if [ -f "$TS_FILE" ]; then
        read -r LAST_CS < "$TS_FILE" 2>/dev/null || LAST_CS=0
    fi
    # 1.2s deduplication window coordinating getAppLifeEvents + getForegroundAppInfo
    # prevents duplicate overlapping launch calls while io.freemytv is mid-transition
    if [ $((NOW_CS - LAST_CS)) -lt 120 ] && [ "$NOW_CS" -ge "$LAST_CS" ]; then
        return 0
    fi
    echo "$NOW_CS" > "$TS_FILE" 2>/dev/null || true

    log_msg "Intercepted $TARGET_APP ($REASON) -> Launching Free My TV"

    (
        luna-send -n 1 luna://com.webos.applicationManager/launch '{"id":"io.freemytv","params":{"launchType":"homeKey","activateType":"home"}}' >/dev/null 2>&1 &
        luna-send -n 1 luna://com.webos.applicationManager/closeByAppId "{\"id\":\"$TARGET_APP\"}" >/dev/null 2>&1 &
        if [ "$TARGET_APP" != "com.webos.app.renewupdate" ]; then
            luna-send -n 1 luna://com.webos.applicationManager/setDefaultApp '{"category":"home","appId":"io.freemytv"}' >/dev/null 2>&1 &
        fi
        # Second close pass after transition settles to catch any late surface
        sleep 0.4 2>/dev/null || sleep 1
        luna-send -n 1 luna://com.webos.applicationManager/closeByAppId "{\"id\":\"$TARGET_APP\"}" >/dev/null 2>&1 || true
    ) &
}

# Run immediately at daemon startup (closes early-boot race before notifications & Home presses)
enforce_ota_update_block
enforce_home_default

# System-level RAM, Swap & Ad/Bloatware optimizations for 1.2GB RAM webOS TV
optimize_tv_system() {
    # 0. Re-verify OTA update block & Home default/memory persistence
    enforce_ota_update_block
    enforce_home_default

    # 1. Tune Linux VM: reduce swap aggressiveness (from 100 to 60) and reclaim unused FAT32 dentry cache faster
    sysctl -w vm.swappiness=60 vm.vfs_cache_pressure=120 >/dev/null 2>&1 || true

    # 2. Block LG Ad & Telemetry servers in /tmp/hosts (bound to /etc/hosts by webosbrew)
    if [ -f /tmp/hosts ] && ! grep -q "ad.lgappstv.com" /tmp/hosts 2>/dev/null; then
        echo "127.0.0.1 ad.lgappstv.com ibs.lgappstv.com yumenetworks.com smartclip.net smartclip.com lal.lgappstv.com cdpbeacon.lgtvsdp.com" >> /tmp/hosts
        echo "::1 ad.lgappstv.com ibs.lgappstv.com yumenetworks.com smartclip.net smartclip.com lal.lgappstv.com cdpbeacon.lgtvsdp.com" >> /tmp/hosts
    fi

    # 3. Stop LG admanager daemon and close background bloatware web apps & native LG Home if running
    # NOTE: Never kill -9 WebAppMgr renderer processes (e.g. amazon.alexapr), as WAM WEBPROC_CRASH
    # respawns them and calls WebOSPreferenceHost::SetIsFocused(true), stealing Wayland keyboard focus.
    killall -9 admanager 2>/dev/null || true
    for BLOAT_APP in com.webos.app.home com.webos.app.tnativehome com.webos.app.lgchannels com.webos.app.renewupdate yandex.alice amazon.alexapr; do
        luna-send -n 1 luna://com.webos.applicationManager/closeByAppId "{\"id\":\"$BLOAT_APP\"}" >/dev/null 2>&1 || true
    done

    # 4. Sync USB photos manifest once USB storage finishes mounting
    if [ -f /media/developer/apps/usr/palm/applications/io.freemytv/daemon/15-sync-usb-photos.sh ]; then
        /bin/sh /media/developer/apps/usr/palm/applications/io.freemytv/daemon/15-sync-usb-photos.sh >/dev/null 2>&1 || true
    fi
}

# Self-healing watchdog for webOS Bluetooth/HID race condition (LGE MR23 BLE GATT connected without /dev/hidraw0)
LAST_MRCU_HEAL_TS=0
heal_mrcu_bluetooth_if_stuck() {
    if [ -e /dev/hidraw0 ]; then
        return 0
    fi
    LAST_BT_EVT=$(grep -E "MarkAsConnected Gatt Server|cbGattCConnUpdated|cbGattSConnUpdated|clearGattServerConnInfo|BT_ACL_STATE_DISCONNECTED" /var/log/dbg-log 2>/dev/null | tail -n 1)
    case "$LAST_BT_EVT" in
        *"MarkAsConnected Gatt Server"*|*"cbGattCConnUpdated"*|*"cbGattSConnUpdated"*)
            sleep 3
            if [ -e /dev/hidraw0 ]; then
                return 0
            fi
            LAST_BT_EVT2=$(grep -E "MarkAsConnected Gatt Server|cbGattCConnUpdated|cbGattSConnUpdated|clearGattServerConnInfo|BT_ACL_STATE_DISCONNECTED" /var/log/dbg-log 2>/dev/null | tail -n 1)
            case "$LAST_BT_EVT2" in
                *"MarkAsConnected Gatt Server"*|*"cbGattCConnUpdated"*|*"cbGattSConnUpdated"*)
                    NOW_TS=$(date +%s 2>/dev/null || echo 0)
                    if [ $((NOW_TS - LAST_MRCU_HEAL_TS)) -ge 120 ]; then
                        LAST_MRCU_HEAL_TS=$NOW_TS
                        log_msg "Detected stuck MRCU BLE GATT session without /dev/hidraw0 -> healing Bluetooth & HID"
                        systemctl restart webos-bluetooth-service >/dev/null 2>&1 || true
                        sleep 3
                        systemctl restart bthidmanager lginput2 >/dev/null 2>&1 || true
                    fi
                    ;;
            esac
            ;;
    esac
}

(
    while true; do
        sleep 15
        heal_mrcu_bluetooth_if_stuck
    done
) &

(
    sleep 6
    optimize_tv_system
    # Second pass after late-boot overlay apps (Alexa, Alice, LG Channels, LG Home preload) spawn around 45-70s
    sleep 70
    optimize_tv_system
) &

# Flag for cold boot
touch /tmp/tv_boot_pending

# 1. Fallback timer for cold boot (12s after daemon start)
(
    sleep 12
    if [ -f /tmp/tv_boot_pending ]; then
        rm -f /tmp/tv_boot_pending
        if TARGET=$(read_power_on_target); then
            log_msg "Fallback timer launching power-on app: $TARGET"
            luna-send -n 1 luna://com.webos.applicationManager/launch "{\"id\":\"$TARGET\"}" >/dev/null 2>&1
        fi
    fi
) &

# 2. Standby resume handler (for Quick Start+)
(
    while true; do
        luna-send -i luna://com.webos.service.tvpower/power/getPowerState '{"subscribe":true}' 2>/dev/null | while read -r line; do
            case "$line" in
                *'"state":"Suspend"'*|*'"state":"ActiveStandby"'*|*'"state":"Screen Off"'*|*'"state":"PrepareSuspend"'*)
                    touch /tmp/tv_is_standby
                    ;;
                *'"state":"Active"'*)
                    if [ -f /tmp/tv_is_standby ]; then
                        rm -f /tmp/tv_is_standby
                        log_msg "Standby resume detected"
                        (
                            enforce_ota_update_block
                            enforce_home_default
                            luna-send -n 1 luna://com.webos.applicationManager/closeByAppId '{"id":"com.webos.app.home"}' >/dev/null 2>&1 || true
                        ) &
                        sleep 2
                        if TARGET=$(read_power_on_target); then
                            log_msg "Standby launching: $TARGET"
                            luna-send -n 1 luna://com.webos.applicationManager/launch "{\"id\":\"$TARGET\"}" >/dev/null 2>&1
                        fi
                    fi
                    ;;
            esac
        done
        sleep 2
    done
) &

# 3a. Pre-render lifecycle listener: catches LG Home / Re:New at splash/launch BEFORE first frame paints
(
    while true; do
        luna-send -i luna://com.webos.applicationManager/getAppLifeEvents '{"subscribe":true}' 2>/dev/null | while read -r line; do
            case "$line" in
                *'"appId":"com.webos.app.home"'*|*'"appId":"com.webos.app.tnativehome"'*)
                    TARGET_HOME="com.webos.app.home"
                    case "$line" in
                        *'"appId":"com.webos.app.tnativehome"'*) TARGET_HOME="com.webos.app.tnativehome" ;;
                    esac
                    case "$line" in
                        *'"event":"preload"'*|*'"preload":true'*|*'"preload":"full"'*|*'"preload":"partial"'*|*'"preload":"semi-full"'*|*'"preload":"criu"'*|*'"reason":"preload"'*)
                            # Background preload only: silently terminate LG Home without interrupting foreground media
                            (luna-send -n 1 luna://com.webos.applicationManager/closeByAppId "{\"id\":\"$TARGET_HOME\"}" >/dev/null 2>&1) &
                            ;;
                        *'"event":"splash"'*|*'"event":"launch"'*|*'"event":"relaunch"'*|*'"event":"foreground"'*)
                            rm -f /tmp/tv_boot_pending
                            intercept_to_home "$TARGET_HOME" "lifecycle"
                            ;;
                    esac
                    ;;
                *'"appId":"com.webos.app.renewupdate"'*)
                    case "$line" in
                        *'"event":"splash"'*|*'"event":"launch"'*|*'"event":"relaunch"'*|*'"event":"foreground"'*)
                            intercept_to_home "com.webos.app.renewupdate" "lifecycle"
                            ;;
                    esac
                    ;;
            esac
        done
        sleep 1
    done
) &

# 3b. Foreground app listener: safety net for Home / Re:New + Cold-boot LiveTV power-on trigger
while true; do
    luna-send -i luna://com.webos.applicationManager/getForegroundAppInfo '{"subscribe":true}' 2>/dev/null | while read -r line; do
        case "$line" in
            *'"appId":"com.webos.app.home"'*)
                rm -f /tmp/tv_boot_pending
                intercept_to_home "com.webos.app.home" "foreground"
                ;;
            *'"appId":"com.webos.app.tnativehome"'*)
                rm -f /tmp/tv_boot_pending
                intercept_to_home "com.webos.app.tnativehome" "foreground"
                ;;
            *'"appId":"com.webos.app.renewupdate"'*)
                intercept_to_home "com.webos.app.renewupdate" "foreground"
                ;;
            *'"appId":"com.webos.app.livetv"'*)
                if [ -f /tmp/tv_boot_pending ]; then
                    rm -f /tmp/tv_boot_pending
                    if TARGET=$(read_power_on_target); then
                        log_msg "Cold-boot LiveTV detected -> Launching $TARGET"
                        sleep 1.5
                        luna-send -n 1 luna://com.webos.applicationManager/launch "{\"id\":\"$TARGET\"}" >/dev/null 2>&1
                    fi
                fi
                ;;
        esac
    done
    sleep 1
done
