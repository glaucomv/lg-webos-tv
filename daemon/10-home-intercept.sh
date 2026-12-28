#!/bin/sh
# /var/lib/webosbrew/init.d/10-home-intercept.sh
# LG webOS Home Interceptor & Power-On App Manager

LOG_FILE="/tmp/home-intercept.log"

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

# Run immediately at daemon startup (closes early-boot race before 62s notification window)
enforce_ota_update_block

# System-level RAM, Swap & Ad/Bloatware optimizations for 1.2GB RAM webOS TV
optimize_tv_system() {
    # 0. Re-verify OTA update block & settingsservice persistence
    enforce_ota_update_block

    # 1. Tune Linux VM: reduce swap aggressiveness (from 100 to 60) and reclaim unused FAT32 dentry cache faster
    sysctl -w vm.swappiness=60 vm.vfs_cache_pressure=120 >/dev/null 2>&1 || true

    # 2. Block LG Ad & Telemetry servers in /tmp/hosts (bound to /etc/hosts by webosbrew)
    if [ -f /tmp/hosts ] && ! grep -q "ad.lgappstv.com" /tmp/hosts 2>/dev/null; then
        echo "127.0.0.1 ad.lgappstv.com ibs.lgappstv.com yumenetworks.com smartclip.net smartclip.com lal.lgappstv.com cdpbeacon.lgtvsdp.com" >> /tmp/hosts
        echo "::1 ad.lgappstv.com ibs.lgappstv.com yumenetworks.com smartclip.net smartclip.com lal.lgappstv.com cdpbeacon.lgtvsdp.com" >> /tmp/hosts
    fi

    # 3. Register Free My TV as the native webOS Default Home App & Keep-Alive app so the Home button never opens LG Home
    luna-send -n 1 luna://com.webos.applicationManager/setDefaultApp '{"category":"home","appId":"io.freemytv"}' >/dev/null 2>&1 || true
    luna-send -n 1 luna://com.webos.service.config/setConfigs '{"configs":{"com.webos.applicationManager.keepAliveApps":["io.freemytv","com.webos.app.livemenu","com.webos.app.voice"]}}' >/dev/null 2>&1 || true

    # 4. Stop LG admanager daemon and close background bloatware web apps & native LG Home if running
    # NOTE: Never kill -9 WebAppMgr renderer processes (e.g. amazon.alexapr), as WAM WEBPROC_CRASH
    # respawns them and calls WebOSPreferenceHost::SetIsFocused(true), stealing Wayland keyboard focus.
    killall -9 admanager 2>/dev/null || true
    for BLOAT_APP in com.webos.app.home com.webos.app.lgchannels com.webos.app.renewupdate yandex.alice amazon.alexapr; do
        luna-send -n 1 luna://com.webos.applicationManager/closeByAppId "{\"id\":\"$BLOAT_APP\"}" >/dev/null 2>&1 || true
    done

    # 5. Sync USB photos manifest once USB storage finishes mounting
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
    # Second pass after late-boot overlay apps (Alexa, Alice, LG Channels) spawn around 45-70s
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
                        enforce_ota_update_block &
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

# 3. Foreground app listener: handles Home button + Cold boot trigger
LAST_HOME_TS=0
while true; do
    luna-send -i luna://com.webos.applicationManager/getForegroundAppInfo '{"subscribe":true}' 2>/dev/null | while read -r line; do
        case "$line" in
            *'"appId":"com.webos.app.home"'*)
                rm -f /tmp/tv_boot_pending
                NOW_TS=$(date +%s 2>/dev/null || echo 0)
                if [ $((NOW_TS - LAST_HOME_TS)) -ge 1 ]; then
                    LAST_HOME_TS=$NOW_TS
                    log_msg "Detected LG Home -> Redirecting to Free My TV"
                    luna-send -n 1 luna://com.webos.applicationManager/setDefaultApp '{"category":"home","appId":"io.freemytv"}' >/dev/null 2>&1 || true
                    luna-send -n 1 luna://com.webos.applicationManager/launch '{"id":"io.freemytv"}' >/dev/null 2>&1
                    (sleep 1; luna-send -n 1 luna://com.webos.applicationManager/closeByAppId '{"id":"com.webos.app.home"}' >/dev/null 2>&1) &
                fi
                ;;
            *'"appId":"com.webos.app.renewupdate"'*)
                NOW_TS=$(date +%s 2>/dev/null || echo 0)
                if [ $((NOW_TS - LAST_HOME_TS)) -ge 1 ]; then
                    LAST_HOME_TS=$NOW_TS
                    log_msg "Blocked webOS Re:New update prompt -> Redirecting to Free My TV"
                    luna-send -n 1 luna://com.webos.applicationManager/launch '{"id":"io.freemytv"}' >/dev/null 2>&1
                    (sleep 1; luna-send -n 1 luna://com.webos.applicationManager/closeByAppId '{"id":"com.webos.app.renewupdate"}' >/dev/null 2>&1) &
                fi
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
    sleep 2
done
