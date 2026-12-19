#!/usr/bin/env bash
#
# 腳本用途：掃描本機 NVMe 磁碟，讓使用者逐顆選擇清除目標。
# 輸出詳細 SMART 記錄，並在結束時產出所選磁碟的總結報告。
#

set -euo pipefail

# 顏色定義
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# 1. 檢查 Root 權限
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}[錯誤] 此腳本必須以 root 權限執行！${NC}" 
   exit 1
fi

# 2. 檢查必要工具
if ! command -v nvme &> /dev/null; then
    echo -e "${RED}[錯誤] 找不到 'nvme-cli'，請先安裝 (例如: apt install nvme-cli)${NC}"
    exit 1
fi

# 依系統套件管理工具安裝 gum；發行版官方套件庫沒有時，改用 Charm 官方套件庫。
install_gum() {
    if command -v apt-get &> /dev/null; then
        apt-get update && apt-get install -y gum && return 0
        if ! command -v curl &> /dev/null || ! command -v gpg &> /dev/null; then
            apt-get install -y curl gpg || return 1
        fi
        mkdir -p /etc/apt/keyrings &&
            curl -fsSL https://repo.charm.sh/apt/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/charm.gpg &&
            echo 'deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *' \
                > /etc/apt/sources.list.d/charm.list &&
            apt-get update && apt-get install -y gum
    elif command -v dnf &> /dev/null || command -v yum &> /dev/null; then
        local pm
        pm=$(command -v dnf || command -v yum)
        "$pm" install -y gum && return 0
        printf '%s\n' '[charm]' 'name=Charm' 'baseurl=https://repo.charm.sh/yum/' \
            'enabled=1' 'gpgcheck=1' 'gpgkey=https://repo.charm.sh/yum/gpg.key' \
            > /etc/yum.repos.d/charm.repo &&
            rpm --import https://repo.charm.sh/yum/gpg.key &&
            "$pm" install -y gum
    elif command -v pacman &> /dev/null; then
        pacman -S --noconfirm --needed gum
    elif command -v zypper &> /dev/null; then
        zypper --non-interactive install gum
    elif command -v apk &> /dev/null; then
        apk add gum
    else
        echo -e "${RED}[錯誤] 無法辨識此系統的套件管理工具。${NC}"
        return 1
    fi
}

if ! command -v gum &> /dev/null; then
    echo -e "${YELLOW}[提示] 找不到 'gum' (https://github.com/charmbracelet/gum)。${NC}"
    if [[ ! -t 0 ]]; then
        echo -e "${RED}[錯誤] 非互動式終端機，無法詢問是否安裝，請先手動安裝 gum。${NC}"
        exit 1
    fi
    read -rp "是否自動安裝 gum？[y/N]: " INSTALL_GUM || INSTALL_GUM=""
    case "$INSTALL_GUM" in
        y|Y|yes|YES) ;;
        *)
            echo -e "${YELLOW}未安裝 gum，程式結束。請手動安裝後再執行。${NC}"
            exit 1 ;;
    esac
    if ! install_gum || ! command -v gum &> /dev/null; then
        echo -e "${RED}[錯誤] gum 安裝失敗，請手動安裝後再執行。${NC}"
        exit 1
    fi
    echo -e "${GREEN}✓ gum 安裝完成。${NC}"
fi

if ! command -v udevadm &> /dev/null; then
    echo -e "${RED}[錯誤] 找不到 'udevadm' 工具！${NC}"
    exit 1
fi

if ! command -v lsblk &> /dev/null || ! command -v findmnt &> /dev/null; then
    echo -e "${RED}[錯誤] 找不到 lsblk 或 findmnt（util-linux），請先安裝。${NC}"
    exit 1
fi

# 3. 判斷是否為 USB 裝置
is_usb_device() {
    local dev_path="$1"
    
    local bus_type
    bus_type=$(udevadm info --query=property --name="$dev_path" 2>/dev/null | grep "^ID_BUS=" | cut -d'=' -f2 || true)
    if [[ "$bus_type" == "usb" ]]; then
        return 0
    fi

    local sys_path
    sys_path=$(udevadm info --query=path --name="$dev_path" 2>/dev/null || true)
    if [[ "$sys_path" =~ /usb[0-9]+/ || "$sys_path" =~ /usb/ ]]; then
        return 0
    fi

    return 1
}

# 輔助函式：解析 SMART 數值
get_smart_val() {
    local dev="$1"
    local field="$2"
    nvme smart-log "$dev" 2>/dev/null | grep -E "^${field}\s*:" | awk -F: '{print $2}' | xargs || echo "N/A"
}

get_mountpoints() {
    local mounts
    mounts=$(lsblk -nrpo MOUNTPOINT "$1" 2>/dev/null | awk 'NF' | sort -u | paste -sd ', ' -)
    if [[ -n "$mounts" ]]; then
        printf '%s' "$mounts"
    else
        printf '（未掛載）'
    fi
}

# 以 gum choose 多選清除目標；選單項目以「NVME <編號>」開頭，用來對回 TARGET_* 陣列。
select_targets() {
    local count=${#TARGET_NAMESPACES[@]} i line selection
    local item_re='^NVME +([0-9]+) '
    local -a options=()
    SELECTED_NAMESPACES=()

    for ((i = 0; i < count; i++)); do
        options+=("$(printf 'NVME %-2d %-24s %s (%s)' \
            "$((i + 1))" "${TARGET_MOUNTS[i]}" \
            "${TARGET_NAMESPACES[i]}" "${TARGET_MODELS[i]}")")
    done

    if ! selection=$(gum choose --no-limit \
        --header "選擇要清除的 NVMe 磁碟（↑/↓ 移動，空白鍵 選取/取消，Enter 確認，Esc 離開）" \
        -- "${options[@]}"); then
        gum style --foreground 214 "操作已取消。"
        exit 0
    fi

    while IFS= read -r line; do
        [[ "$line" =~ $item_re ]] || continue
        SELECTED_NAMESPACES+=("${TARGET_NAMESPACES[BASH_REMATCH[1] - 1]}")
    done <<< "$selection"

    if [[ ${#SELECTED_NAMESPACES[@]} -eq 0 ]]; then
        gum style --foreground 214 "[提示] 沒有選取任何磁碟，未執行清除。"
        exit 0
    fi
}

gum style --border rounded --border-foreground 51 --foreground 51 \
    --padding "0 4" --bold "NVMe 磁碟掃描與過濾程序"

# 4. 掃描 NVMe 命名空間 (排除分割區與 USB)
TARGET_NAMESPACES=()
TARGET_MODELS=()
TARGET_SERIALS=()
TARGET_MOUNTS=()
SKIPPED_DEVICES=()

for dev in /dev/nvme[0-9]*n[0-9]*; do
    [[ -e "$dev" ]] || continue

    # 過濾分割區 (如 nvme0n1p1)
    if [[ "$dev" =~ p[0-9]+$ ]]; then
        continue
    fi

    if is_usb_device "$dev"; then
        SKIPPED_DEVICES+=("$dev (USB 外接裝置)")
    else
        TARGET_NAMESPACES+=("$dev")
        TARGET_MODELS+=("$(nvme id-ctrl "$dev" 2>/dev/null | grep -E '^mn\s*:' | awk -F: '{print $2}' | xargs || echo '未知型號')")
        TARGET_SERIALS+=("$(nvme id-ctrl "$dev" 2>/dev/null | grep -E '^sn\s*:' | awk -F: '{print $2}' | xargs || echo '未知序號')")
        TARGET_MOUNTS+=("$(get_mountpoints "$dev")")
    fi
done

# 顯示忽略的外接裝置
if [[ ${#SKIPPED_DEVICES[@]} -gt 0 ]]; then
    echo -e "${YELLOW}[注意] 已忽略以下 USB/外接裝置：${NC}"
    for skipped in "${SKIPPED_DEVICES[@]}"; do
        echo -e "  - $skipped"
    done
    echo ""
fi

# 檢查是否有找到硬碟
if [[ ${#TARGET_NAMESPACES[@]} -eq 0 ]]; then
    echo -e "${YELLOW}[提示] 未發現任何本機原生 NVMe 硬碟。程式結束。${NC}"
    exit 0
fi

echo -e "${GREEN}[發現磁碟] 請在選單中逐顆選擇，未選取的磁碟不會清除。${NC}"
if [[ ! -t 0 || ! -t 1 ]]; then
    echo -e "${RED}[錯誤] NVMe 磁碟選單需要互動式終端機。${NC}"
    exit 1
fi
select_targets

# 不允許清除目前承載根檔案系統的磁碟。
ROOT_SOURCE=$(findmnt -n -o SOURCE / 2>/dev/null || true)
if [[ -n "$ROOT_SOURCE" ]]; then
    ROOT_DISKS=$(lsblk -s -nrpo NAME "$ROOT_SOURCE" 2>/dev/null || true)
    for target in "${SELECTED_NAMESPACES[@]}"; do
        if grep -Fxq "$target" <<< "$ROOT_DISKS"; then
            echo -e "${RED}[錯誤] $target 承載目前的根檔案系統，不能在此系統執行清除。${NC}"
            exit 1
        fi
    done
fi

# 5. 防呆警示與確認
WARNING_LINES=(
    "!!! 警告 !!!"
    "即將永久清除「已選取」磁碟內的所有資料！"
    "包括所有分區、系統與檔案，抹除後無法復原。"
    ""
)
for target in "${SELECTED_NAMESPACES[@]}"; do
    index=0
    for candidate in "${TARGET_NAMESPACES[@]}"; do
        [[ "$candidate" = "$target" ]] && break
        index=$((index + 1))
    done
    WARNING_LINES+=("- NVME $((index + 1)) $target (${TARGET_MODELS[index]}, 序號: ${TARGET_SERIALS[index]}, 掛載點: ${TARGET_MOUNTS[index]})")
done
echo ""
gum style --border double --border-foreground 196 --foreground 196 \
    --padding "0 2" -- "${WARNING_LINES[@]}"

gum style --bold "只清除以上選取的磁碟。確定請輸入 'YES' (大寫)："
CONFIRM=$(gum input --prompt "> " --placeholder "YES") || CONFIRM=""

if [[ "$CONFIRM" != "YES" ]]; then
    gum style --foreground 214 "操作已取消。"
    exit 0
fi

LOG_DIR="./nvme_erase_logs_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$LOG_DIR"
echo -e "\n日誌輸出目錄：${CYAN}${LOG_DIR}${NC}\n"

# 6. 開始執行清除與輸出 SMART
for dev in "${SELECTED_NAMESPACES[@]}"; do
    dev_name=$(basename "$dev")
    echo -e "\n${CYAN}--------------------------------------------------${NC}"
    echo -e "${CYAN}處理目標：${dev}${NC}"
    echo -e "${CYAN}--------------------------------------------------${NC}"

    # A. 抹除前 SMART 資訊
    echo -e "${YELLOW}>>> [1/3] 讀取抹除前 SMART 記錄...${NC}"
    pre_log="${LOG_DIR}/${dev_name}_smart_PRE.txt"
    nvme smart-log "$dev" | tee "$pre_log"

    # 卸載所選 namespace 上已掛載的分割區；有任何掛載點卸載失敗就跳過清除。
    mounted_nodes=()
    while read -r node mountpoint _; do
        [[ -n "${node:-}" && -n "${mountpoint:-}" ]] && mounted_nodes+=("$node")
    done < <(lsblk -nrpo NAME,MOUNTPOINT "$dev")
    disk_ready=1
    for ((i = ${#mounted_nodes[@]} - 1; i >= 0; i--)); do
        if ! umount -- "${mounted_nodes[i]}"; then
            echo -e "${RED}[錯誤] 無法卸載 ${mounted_nodes[i]}，跳過此磁碟。${NC}"
            disk_ready=0
        fi
    done
    remaining_mounts=$(lsblk -nrpo MOUNTPOINT "$dev" | awk 'NF')
    if [[ "$disk_ready" -ne 1 || -n "$remaining_mounts" ]]; then
        echo -e "${RED}[錯誤] $dev 仍有掛載點，未執行清除。${NC}"
        continue
    fi

    # B. 執行 NVMe Secure Erase / Format
    echo -e "\n${YELLOW}>>> [2/3] 執行 NVMe 底層清除作業 (nvme format)...${NC}"
    
    echo -e "嘗試執行 Cryptographic Erase (加密抹除)..."
    if nvme format "$dev" --ses=2 --force 2>/dev/null; then
        echo -e "${GREEN}✓ Cryptographic Erase 成功完成！${NC}"
    else
        echo -e "${YELLOW}硬碟不支援 Crypto Erase，降級執行 User Data Erase...${NC}"
        if nvme format "$dev" --ses=1 --force; then
            echo -e "${GREEN}✓ User Data Erase 成功完成！${NC}"
        else
            echo -e "${RED}✗ 清除失敗，請檢查硬碟狀態。${NC}"
            continue
        fi
    fi

    # C. 抹除後 SMART 資訊
    echo -e "\n${YELLOW}>>> [3/3] 讀取抹除後 SMART 記錄...${NC}"
    post_log="${LOG_DIR}/${dev_name}_smart_POST.txt"
    nvme smart-log "$dev" | tee "$post_log"

    echo -e "${GREEN}✓ ${dev} 處理完畢。${NC}"
done

# 7. 彙整並總結所有 SMART 資訊
SUMMARY_FILE="${LOG_DIR}/SMART_SUMMARY.txt"
{
    echo "========================================================================================================================"
    echo "                                              NVMe 抹除後 SMART 總結報告                                                "
    echo "產生日時: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "========================================================================================================================"
    printf "%-15s %-16s %-16s %-8s %-8s %-10s %-10s %-10s %-10s %-10s\n" \
        "裝置路徑" "型號" "序號" "溫度" "耗損率" "備用空間" "通電時數" "異常斷電" "媒體錯誤" "致命警告"
    echo "------------------------------------------------------------------------------------------------------------------------"

    for dev in "${SELECTED_NAMESPACES[@]}"; do
        model=$(nvme id-ctrl "$dev" 2>/dev/null | grep -E "^mn\s*:" | awk -F: '{print $2}' | xargs || echo "未知")
        sn=$(nvme id-ctrl "$dev" 2>/dev/null | grep -E "^sn\s*:" | awk -F: '{print $2}' | xargs || echo "未知")
        temp=$(get_smart_val "$dev" "temperature" | awk '{print $1}')
        used=$(get_smart_val "$dev" "percentage_used")
        spare=$(get_smart_val "$dev" "available_spare")
        poh=$(get_smart_val "$dev" "power_on_hours")
        unsafe=$(get_smart_val "$dev" "unsafe_shutdowns")
        media_err=$(get_smart_val "$dev" "media_errors")
        crit_warn=$(get_smart_val "$dev" "critical_warning")

        printf "%-15s %-16s %-16s %-8s %-8s %-10s %-10s %-10s %-10s %-10s\n" \
            "$dev" "$model" "$sn" "${temp}C" "$used" "$spare" "${poh}h" "$unsafe" "$media_err" "$crit_warn"
    done
    echo "========================================================================================================================"
    echo "指標判讀說明："
    echo "  - 耗損率 (percentage_used): 顆粒預估壽命損耗百分比 (0% 代表全新，100% 代表達到原廠表定壽命)"
    echo "  - 備用空間 (available_spare): 剩餘備用區塊 (通常為 100%)"
    echo "  - 媒體錯誤 (media_errors): 讀寫不可復原的資料錯誤次數 (正常應為 0)"
    echo "  - 致命警告 (critical_warning): 硬體異常狀態旗標 (正常應為 0)"
    echo "========================================================================================================================"
} | tee "$SUMMARY_FILE"

echo -e "\n${GREEN}✓ 已完成所選 NVMe 磁碟的清除與 SMART 擷取作業。${NC}"
echo -e "總結報告已保存至：${CYAN}${SUMMARY_FILE}${NC}"
