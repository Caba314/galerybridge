#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export COPYFILE_DISABLE=1

ROOT_DIR="/Volumes/Memoria/Comprimidos/PixelVault-Starter"
IOS_DIR="$ROOT_DIR/ios"
DERIVED_DATA="$IOS_DIR/build/DerivedData"
APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphoneos/PixelVault.app"
APPEX_PATH="$APP_PATH/PlugIns/PixelVaultWidgets.appex"

IPHONE_UDID="${PIXELVAULT_IPHONE_UDID:-00008140-001C19261491801C}"
RENEW_THRESHOLD_HOURS="${PIXELVAULT_RENEW_HOURS:-48}"

FORCE=0
STATUS_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        --status|--dry-run) STATUS_ONLY=1 ;;
        *)
            echo "Uso: $0 [--status|--dry-run] [--force]"
            exit 1
            ;;
    esac
done

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

notify_mac() {
    local title="$1"
    local message="$2"
    if command -v osascript >/dev/null 2>&1; then
        osascript -e "display notification \"${message//\"/\\\"}\" with title \"${title//\"/\\\"}\"" >/dev/null 2>&1 || true
    fi
}

# Ultraligero (~15ms, 0 demonios residentes, sin Python ni archivos temporales)
profile_hours_remaining() {
    local prov_file="$1"
    if [[ ! -f "$prov_file" ]]; then
        echo "-1"
        return 0
    fi
    local exp_iso
    exp_iso="$(security cms -D -i "$prov_file" 2>/dev/null | awk '/<key>ExpirationDate<\/key>/{getline; gsub(/.*<date>|<\/date>.*/,""); print; exit}')"
    if [[ -z "$exp_iso" ]]; then
        echo "-1"
        return 0
    fi
    local exp_epoch now_epoch
    exp_epoch="$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$exp_iso" "+%s" 2>/dev/null || echo 0)"
    if (( exp_epoch <= 0 )); then
        echo "-1"
        return 0
    fi
    now_epoch="$(date "+%s")"
    echo $(( (exp_epoch - now_epoch) / 3600 ))
}

iphone_connected() {
    xcrun devicectl list devices 2>/dev/null | grep -Fq "$IPHONE_UDID"
}

cleanup_xcode_daemons() {
    # Libera cualquier servicio en segundo plano de Xcode tras compilar para dejar 0 MB en RAM
    killall -9 SWBBuildService XCBBuildService SourceKitService com.apple.dt.SKAgent 2>/dev/null || true
}

check_and_renew_iphone() {
    local app_prov="$APP_PATH/embedded.mobileprovision"
    local appex_prov="$APPEX_PATH/embedded.mobileprovision"
    local hours_app hours_appex min_hours

    hours_app="$(profile_hours_remaining "$app_prov")"
    min_hours="$hours_app"
    if [[ -d "$APPEX_PATH" ]]; then
        hours_appex="$(profile_hours_remaining "$appex_prov")"
        if (( hours_appex < min_hours )); then
            min_hours="$hours_appex"
        fi
    fi

    # Camino rápido (0 RAM): si aún faltan >= 48h y no es --status ni --force, salir de inmediato sin despertar xcrun/devicectl
    if (( STATUS_ONLY == 0 && FORCE == 0 && min_hours >= RENEW_THRESHOLD_HOURS )); then
        log "Firma iOS vigente (${min_hours}h restantes >= umbral ${RENEW_THRESHOLD_HOURS}h). Salida inmediata (0 MB RAM)."
        return 0
    fi

    log "=== iPhone ($IPHONE_UDID) | Vigencia actual: ${min_hours}h ==="

    if (( STATUS_ONLY == 1 )); then
        if iphone_connected; then
            log "Estado conexión iPhone: CONECTADO (listo para renovar automáticamente)"
        else
            log "Estado conexión iPhone: NO VISIBLE (conecta por USB o Wi-Fi en Xcode para renovar)"
        fi
        return 0
    fi

    if ! iphone_connected; then
        log "AVISO: iPhone no está conectado (USB o Wi-Fi Xcode) y quedan ${min_hours}h."
        if (( min_hours <= 48 )); then
            notify_mac "PixelVault — Conecta tu iPhone" "Quedan ${min_hours}h de firma iOS. Conecta tu iPhone por cable o Wi-Fi para renovarla automáticamente."
        fi
        return 0
    fi

    trap cleanup_xcode_daemons EXIT
    dot_clean -m "$IOS_DIR" 2>/dev/null || true

    log "Renovando perfiles de aprovisionamiento y compilando PixelVault + WidgetKit..."
    xcodebuild \
        -project "$IOS_DIR/PixelVault.xcodeproj" \
        -scheme PixelVault \
        -configuration Debug \
        -destination "id=$IPHONE_UDID" \
        -derivedDataPath "$DERIVED_DATA" \
        -allowProvisioningUpdates \
        build

    log "Instalando app renovada en iPhone ($IPHONE_UDID)..."
    xcrun devicectl device install app --device "$IPHONE_UDID" "$APP_PATH"

    cleanup_xcode_daemons
    trap - EXIT

    local refreshed_hours
    refreshed_hours="$(profile_hours_remaining "$app_prov")"
    log "iPhone renovado correctamente (${refreshed_hours}h de vigencia) y demonios de compilación liberados de RAM."
    notify_mac "PixelVault — Firma iPhone renovada" "App y Live Activity renovadas por ${refreshed_hours}h más (~7 días)."
}

check_and_renew_iphone
