#!/usr/bin/env bash
#
# 腳本用途：掃描本機 NVMe 磁碟，讓使用者逐顆選擇清除目標。
# 控制器支援時優先使用 NVMe Sanitize，否則改用 nvme format；清除前後擷取 SMART 記錄，
# 並在結束時產出所選磁碟的健康判定與總結報告。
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

# 從 nvme-cli 文字輸出取出「欄位 : 值」的完整值；找不到時輸出第三個參數。
field_text() {
    local val
    val=$(grep -E "^${2}[[:space:]]*:" <<< "$1" | head -n1 | cut -d: -f2- \
        | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' || true)
    printf '%s' "${val:-$3}"
}

# 取出欄位值的第一個字並去掉 %（例如 "40 °C" → 40、"36%" → 36）；找不到時輸出 N/A。
field_num() {
    local val
    val=$(field_text "$1" "$2" "" | awk '{print $1}' | tr -d '%')
    printf '%s' "${val:-N/A}"
}

is_number() {
    [[ "$1" =~ ^(0x[0-9a-fA-F]+|[0-9]+)$ ]]
}

# 十進位或 0x 十六進位轉成整數（十進位避免前導 0 被當成八進位）。
to_int() {
    if [[ "$1" == 0x* ]]; then
        printf '%d' "$(($1))"
    else
        printf '%d' "$((10#$1))"
    fi
}

# 依真正代表硬體問題的指標判定健康狀態。
# 異常斷電 (unsafe_shutdowns) 多半是直接斷電造成的雜訊，錯誤記錄筆數 (num_err_log_entries)
# 也容易受斷電與主機中止指令影響，兩者都只列出數值，不列入判定。
# 參數：要判定的 SMART 文字、（可省略）清除前的 SMART 文字，用來比較媒體錯誤是否增加。
health_verdict() {
    local smart="$1" pre="${2:-}" cw media spare threshold used pre_media flags
    local -a issues=()

    if [[ -z "$smart" ]]; then
        printf '無法判定：沒有 SMART 記錄'
        return 0
    fi

    cw=$(field_num "$smart" critical_warning)
    if is_number "$cw"; then
        flags=$(to_int "$cw")
        if ((flags & 0x01)); then issues+=("備用空間低於門檻（致命警告）"); fi
        if ((flags & 0x02)); then issues+=("溫度超出範圍"); fi
        if ((flags & 0x04)); then issues+=("可靠度下降"); fi
        if ((flags & 0x08)); then issues+=("已進入唯讀模式"); fi
        if ((flags & 0x10)); then issues+=("揮發性記憶體備援失效"); fi
        if ((flags & 0x20)); then issues+=("PMR 唯讀"); fi
    else
        issues+=("致命警告無法讀取")
    fi

    media=$(field_num "$smart" media_errors)
    if is_number "$media"; then
        if (($(to_int "$media") > 0)); then issues+=("媒體錯誤 ${media} 次"); fi
        if [[ -n "$pre" ]]; then
            pre_media=$(field_num "$pre" media_errors)
            if is_number "$pre_media" && (($(to_int "$media") > $(to_int "$pre_media"))); then
                issues+=("清除期間媒體錯誤增加 $(($(to_int "$media") - $(to_int "$pre_media"))) 次")
            fi
        fi
    else
        issues+=("媒體錯誤無法讀取")
    fi

    spare=$(field_num "$smart" available_spare)
    threshold=$(field_num "$smart" available_spare_threshold)
    if is_number "$spare" && is_number "$threshold" &&
        (($(to_int "$spare") < $(to_int "$threshold"))); then
        issues+=("備用空間 ${spare}% 低於門檻 ${threshold}%")
    fi

    used=$(field_num "$smart" percentage_used)
    if is_number "$used" && (($(to_int "$used") >= 100)); then
        issues+=("已達原廠表定壽命（耗損率 ${used}%）")
    fi

    if [[ ${#issues[@]} -eq 0 ]]; then
        printf '正常'
    else
        # IFS 只會用第一個位元組，中文頓號要手動串接。
        local joined="${issues[0]}" i
        for ((i = 1; i < ${#issues[@]}; i++)); do joined+="、${issues[i]}"; done
        printf '異常：%s' "$joined"
    fi
}

# /dev/nvme0n1 → /dev/nvme0
ctrl_of() {
    printf '%s' "${1%n*}"
}

# 列出控制器底下所有 namespace（不含分割區）。
ctrl_namespaces() {
    local ns
    for ns in "$1"n[0-9]*; do
        if [[ -e "$ns" && ! "$ns" =~ p[0-9]+$ ]]; then
            printf '%s\n' "$ns"
        fi
    done
}

target_index() {
    local i
    for ((i = 0; i < ${#TARGET_NAMESPACES[@]}; i++)); do
        if [[ "${TARGET_NAMESPACES[i]}" = "$1" ]]; then
            printf '%d' "$i"
            return 0
        fi
    done
    printf '%d' -1
}

is_selected() {
    local s
    for s in "${SELECTED_NAMESPACES[@]}"; do
        if [[ "$s" = "$1" ]]; then return 0; fi
    done
    return 1
}

describe_ns() {
    local i
    i=$(target_index "$1")
    if ((i < 0)); then
        printf '%s' "$1"
    else
        printf 'NVME %d %s (%s, 序號: %s, 掛載點: %s)' "$((i + 1))" "$1" \
            "${TARGET_MODELS[i]}" "${TARGET_SERIALS[i]}" "${TARGET_MOUNTS[i]}"
    fi
}

method_label() {
    case "$1" in
        sanitize-crypto) printf 'Sanitize（Crypto Erase，作用於整個控制器）' ;;
        sanitize-block) printf 'Sanitize（Block Erase，作用於整個控制器）' ;;
        format-crypto) printf 'Format（Cryptographic Erase）' ;;
        format-user) printf 'Format（User Data Erase）' ;;
        *) printf '%s' "$1" ;;
    esac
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

# 5. 規劃清除方式
# 依控制器分組：所有 namespace 都已選取且支援 Sanitize 時優先使用 Sanitize；
# 否則改用 nvme format。Sanitize 一定作用於整個控制器；format 是否波及同控制器的
# 其他 namespace 由 id-ctrl 的 fna 決定（bit 0/1），bit 2 表示支援 Cryptographic Erase。
# 任何會波及未選取 namespace 的清除方式都會被拒絕。
JOB_CTRLS=()
JOB_KINDS=()
JOB_DEVS=()
JOB_NS=()
JOB_SANICAP=()
PLAN_ERRORS=()

add_job() {
    JOB_CTRLS+=("$1")
    JOB_KINDS+=("$2")
    JOB_DEVS+=("$3")
    JOB_SANICAP+=("$4")
    shift 4
    JOB_NS+=("$*")
}

plan_erase_jobs() {
    local ctrl ns id fna sanicap fmt
    local -a ctrls=() all_ns=() sel_ns=() missing=()
    local -A seen=()

    for ns in "${SELECTED_NAMESPACES[@]}"; do
        ctrl=$(ctrl_of "$ns")
        if [[ -z "${seen[$ctrl]:-}" ]]; then
            seen[$ctrl]=1
            ctrls+=("$ctrl")
        fi
    done

    for ctrl in "${ctrls[@]}"; do
        mapfile -t all_ns < <(ctrl_namespaces "$ctrl")
        sel_ns=()
        missing=()
        for ns in "${all_ns[@]}"; do
            if is_selected "$ns"; then
                sel_ns+=("$ns")
            else
                missing+=("$ns")
            fi
        done

        id=$(nvme id-ctrl "$ctrl" 2>/dev/null || true)
        fna=$(field_num "$id" fna)
        sanicap=$(field_num "$id" sanicap)
        if is_number "$fna"; then fna=$(to_int "$fna"); else fna=0; fi
        if is_number "$sanicap"; then sanicap=$(to_int "$sanicap"); else sanicap=0; fi

        if [[ ${#missing[@]} -eq 0 ]] && ((sanicap & 0x1)); then
            add_job "$ctrl" sanitize-crypto "$ctrl" "$sanicap" "${all_ns[@]}"
            continue
        fi
        if [[ ${#missing[@]} -eq 0 ]] && ((sanicap & 0x2)); then
            add_job "$ctrl" sanitize-block "$ctrl" "$sanicap" "${all_ns[@]}"
            continue
        fi

        fmt=format-user
        if ((fna & 0x4)); then fmt=format-crypto; fi

        if ((fna & 0x3)); then
            if [[ ${#missing[@]} -eq 0 ]]; then
                add_job "$ctrl" "$fmt" "${sel_ns[0]}" "$sanicap" "${sel_ns[@]}"
            else
                PLAN_ERRORS+=("$ctrl 的 format 會清除同一控制器上的所有 namespace，請一併選取或取消：${missing[*]}")
            fi
        else
            for ns in "${sel_ns[@]}"; do
                add_job "$ctrl" "$fmt" "$ns" "$sanicap" "$ns"
            done
        fi
    done
}

plan_erase_jobs
if [[ ${#PLAN_ERRORS[@]} -gt 0 ]]; then
    for err in "${PLAN_ERRORS[@]}"; do
        echo -e "${RED}[錯誤] ${err}${NC}"
    done
    echo -e "${YELLOW}未執行任何清除。${NC}"
    exit 1
fi

# 6. 防呆警示與確認
WARNING_LINES=(
    "!!! 警告 !!!"
    "即將永久清除下列磁碟內的所有資料！"
    "包括所有分區、系統與檔案，抹除後無法復原。"
)
for ((j = 0; j < ${#JOB_KINDS[@]}; j++)); do
    WARNING_LINES+=("" "[${JOB_CTRLS[j]}] 清除方式：$(method_label "${JOB_KINDS[j]}")")
    read -ra job_ns <<< "${JOB_NS[j]}"
    for ns in "${job_ns[@]}"; do
        WARNING_LINES+=("  - $(describe_ns "$ns")")
    done
done
echo ""
gum style --border double --border-foreground 196 --foreground 196 \
    --padding "0 2" -- "${WARNING_LINES[@]}"

gum style --bold "只清除以上列出的磁碟。確定請輸入 'YES' (大寫)："
CONFIRM=$(gum input --prompt "> " --placeholder "YES") || CONFIRM=""

if [[ "$CONFIRM" != "YES" ]]; then
    gum style --foreground 214 "操作已取消。"
    exit 0
fi

LOG_DIR="./nvme_erase_logs_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$LOG_DIR"
echo -e "\n日誌輸出目錄：${CYAN}${LOG_DIR}${NC}\n"

# 7. 執行清除
declare -A NS_METHOD=()
declare -A NS_RESULT=()

# 擷取 SMART 記錄到檔案並顯示；失敗時不留下檔案。
capture_smart() {
    local ns="$1" file="$2"
    if nvme smart-log "$ns" > "$file" 2>&1; then
        cat "$file"
    else
        echo -e "${YELLOW}[警告] 無法讀取 $ns 的 SMART 記錄。${NC}"
        rm -f "$file"
    fi
}

# 卸載 namespace 上所有掛載點；仍有掛載點時回傳失敗。
unmount_namespace() {
    local ns="$1" node mountpoint i ok=0
    local -a mounted=()
    while read -r node mountpoint _; do
        if [[ -n "${node:-}" && -n "${mountpoint:-}" ]]; then mounted+=("$node"); fi
    done < <(lsblk -nrpo NAME,MOUNTPOINT "$ns")
    for ((i = ${#mounted[@]} - 1; i >= 0; i--)); do
        if ! umount -- "${mounted[i]}"; then
            echo -e "${RED}[錯誤] 無法卸載 ${mounted[i]}。${NC}"
            ok=1
        fi
    done
    if [[ -n "$(lsblk -nrpo MOUNTPOINT "$ns" | awk 'NF')" ]]; then ok=1; fi
    return "$ok"
}

# 執行 Sanitize 並等待完成。參數：控制器、sanact（2 = Block Erase、4 = Crypto Erase）。
run_sanitize() {
    local ctrl="$1" sanact="$2" log sstat sprog state idle=0
    if ! nvme sanitize "$ctrl" --sanact="$sanact"; then
        return 1
    fi
    sleep 1
    while true; do
        log=$(nvme sanitize-log "$ctrl" 2>/dev/null || true)
        sstat=$(grep -i 'sstat' <<< "$log" | head -n1 | awk -F: '{print $NF}' | xargs || true)
        sprog=$(grep -i 'sprog' <<< "$log" | head -n1 | awk -F: '{print $NF}' | xargs || true)
        if ! is_number "$sstat"; then
            echo -e "\n${RED}[錯誤] 無法讀取 Sanitize 狀態。${NC}"
            return 1
        fi
        state=$(($(to_int "$sstat") & 0x7))
        case "$state" in
            1|4)
                printf '\r  進度：100%%\n'
                return 0 ;;
            2)
                if is_number "$sprog"; then
                    printf '\r  進度：%3d%%' "$(($(to_int "$sprog") * 100 / 65536))"
                fi ;;
            3)
                echo -e "\n${RED}[錯誤] Sanitize 回報失敗。${NC}"
                return 1 ;;
            *)
                idle=$((idle + 1))
                if ((idle > 30)); then
                    echo -e "\n${RED}[錯誤] Sanitize 沒有開始執行。${NC}"
                    return 1
                fi ;;
        esac
        sleep 2
    done
}

for ((j = 0; j < ${#JOB_KINDS[@]}; j++)); do
    ctrl=${JOB_CTRLS[j]}
    kind=${JOB_KINDS[j]}
    dev=${JOB_DEVS[j]}
    sanicap=${JOB_SANICAP[j]}
    read -ra job_ns <<< "${JOB_NS[j]}"

    echo -e "\n${CYAN}--------------------------------------------------${NC}"
    echo -e "${CYAN}處理目標：${job_ns[*]}${NC}"
    echo -e "${CYAN}清除方式：$(method_label "$kind")${NC}"
    echo -e "${CYAN}--------------------------------------------------${NC}"

    # A. 抹除前 SMART 資訊
    echo -e "${YELLOW}>>> [1/3] 讀取抹除前 SMART 記錄...${NC}"
    for ns in "${job_ns[@]}"; do
        capture_smart "$ns" "${LOG_DIR}/$(basename "$ns")_smart_PRE.txt"
    done

    # 卸載這次會清除的所有 namespace；有任何掛載點卸載失敗就跳過。
    ready=1
    for ns in "${job_ns[@]}"; do
        if ! unmount_namespace "$ns"; then ready=0; fi
    done
    if [[ "$ready" -ne 1 ]]; then
        echo -e "${RED}[錯誤] 仍有掛載點，未執行清除。${NC}"
        for ns in "${job_ns[@]}"; do NS_RESULT[$ns]="未清除：仍有掛載點"; done
        continue
    fi

    # B. 執行清除
    echo -e "\n${YELLOW}>>> [2/3] 執行 NVMe 底層清除作業...${NC}"
    used=""
    case "$kind" in
        sanitize-crypto|sanitize-block)
            if [[ "$kind" = sanitize-crypto ]]; then
                echo "執行 Sanitize Crypto Erase..."
                if run_sanitize "$ctrl" 4; then used=sanitize-crypto; fi
            fi
            if [[ -z "$used" ]] && ((sanicap & 0x2)); then
                echo "執行 Sanitize Block Erase..."
                if run_sanitize "$ctrl" 2; then used=sanitize-block; fi
            fi ;;
        format-crypto|format-user)
            if [[ "$kind" = format-crypto ]]; then
                echo "執行 Format Cryptographic Erase..."
                if nvme format "$dev" --ses=2 --force; then
                    used=format-crypto
                else
                    echo -e "${YELLOW}Cryptographic Erase 失敗，改用 User Data Erase...${NC}"
                fi
            fi
            if [[ -z "$used" ]]; then
                echo "執行 Format User Data Erase..."
                if nvme format "$dev" --ses=1 --force; then used=format-user; fi
            fi ;;
    esac

    if [[ -z "$used" ]]; then
        echo -e "${RED}✗ 清除失敗，請檢查硬碟狀態。${NC}"
        for ns in "${job_ns[@]}"; do
            NS_METHOD[$ns]=$(method_label "$kind")
            NS_RESULT[$ns]="失敗"
        done
        continue
    fi
    echo -e "${GREEN}✓ $(method_label "$used") 成功完成！${NC}"
    for ns in "${job_ns[@]}"; do
        NS_METHOD[$ns]=$(method_label "$used")
        NS_RESULT[$ns]="成功"
    done

    # C. 抹除後 SMART 資訊
    echo -e "\n${YELLOW}>>> [3/3] 讀取抹除後 SMART 記錄...${NC}"
    for ns in "${job_ns[@]}"; do
        capture_smart "$ns" "${LOG_DIR}/$(basename "$ns")_smart_POST.txt"
    done

    echo -e "${GREEN}✓ ${job_ns[*]} 處理完畢。${NC}"
done

# 8. 彙整並總結所有 SMART 資訊（每顆磁碟一個區塊，避免中文寬度造成欄位錯位）
SUMMARY_FILE="${LOG_DIR}/SMART_SUMMARY.txt"
LINE="================================================================"
{
    echo "$LINE"
    echo "NVMe 抹除後 SMART 總結報告"
    echo "產生日時: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "$LINE"

    healthy=0
    unhealthy=0
    for ns in "${SELECTED_NAMESPACES[@]}"; do
        name=$(basename "$ns")
        pre=$(cat "${LOG_DIR}/${name}_smart_PRE.txt" 2>/dev/null || true)
        post=$(cat "${LOG_DIR}/${name}_smart_POST.txt" 2>/dev/null || true)
        if [[ -n "$post" ]]; then
            smart=$post
            source_note="抹除後"
            verdict=$(health_verdict "$post" "$pre")
        else
            smart=$pre
            source_note="抹除前（沒有抹除後記錄）"
            verdict=$(health_verdict "$pre")
        fi
        if [[ "$verdict" = 正常 ]]; then
            healthy=$((healthy + 1))
        else
            unhealthy=$((unhealthy + 1))
        fi

        idx=$(target_index "$ns")
        model=$(field_text "$(nvme id-ctrl "$ns" 2>/dev/null || true)" mn "未知")
        sn=$(field_text "$(nvme id-ctrl "$ns" 2>/dev/null || true)" sn "未知")

        if ((idx >= 0)); then
            echo "NVME $((idx + 1))  $ns"
        else
            echo "$ns"
        fi
        echo "  型號：$model"
        echo "  序號：$sn"
        echo "  清除方式：${NS_METHOD[$ns]:-未執行}"
        echo "  清除結果：${NS_RESULT[$ns]:-未執行}"
        echo "  SMART 來源：$source_note"
        echo "  溫度：$(field_num "$smart" temperature)°C"
        echo "  耗損率：$(field_num "$smart" percentage_used)%"
        echo "  備用空間：$(field_num "$smart" available_spare)%（門檻 $(field_num "$smart" available_spare_threshold)%）"
        echo "  通電時數：$(field_num "$smart" power_on_hours) 小時"
        echo "  媒體錯誤：$(field_num "$smart" media_errors)"
        echo "  致命警告：$(field_num "$smart" critical_warning)"
        echo "  異常斷電：$(field_num "$smart" unsafe_shutdowns) 次（僅供參考，不列入判定）"
        echo "  錯誤記錄筆數：$(field_num "$smart" num_err_log_entries)（僅供參考，不列入判定）"
        echo "  健康判定：$verdict"
        echo "----------------------------------------------------------------"
    done

    echo "健康判定總計：正常 ${healthy} 顆，異常或無法判定 ${unhealthy} 顆"
    echo "$LINE"
    echo "判定依據："
    echo "  - 致命警告 (critical_warning)：任何旗標不為 0 即判定異常，並列出原因"
    echo "  - 媒體錯誤 (media_errors)：讀寫不可復原的資料錯誤次數，大於 0 或清除期間增加即判定異常"
    echo "  - 備用空間 (available_spare)：低於原廠門檻 (available_spare_threshold) 即判定異常"
    echo "  - 耗損率 (percentage_used)：達 100% 代表已達原廠表定壽命，判定異常"
    echo "不列入判定："
    echo "  - 異常斷電 (unsafe_shutdowns)：多為直接斷電造成，不代表硬體故障"
    echo "  - 錯誤記錄筆數 (num_err_log_entries)：容易受斷電與主機中止指令影響"
    echo "$LINE"
} | tee "$SUMMARY_FILE"

echo -e "\n${GREEN}✓ 已完成所選 NVMe 磁碟的清除與 SMART 擷取作業。${NC}"
echo -e "總結報告已保存至：${CYAN}${SUMMARY_FILE}${NC}"
