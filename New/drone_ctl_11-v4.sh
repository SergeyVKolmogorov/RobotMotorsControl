#!/data/data/com.termux/files/usr/bin/bash
# Если запускается на обычном Linux 20, используйте #!/usr/bin/env bash

# ==============================================================================
# БЛОК 1: КОНФИГУРАЦИЯ, ЦВЕТОВАЯ ПАЛИТРА И ПЕРЕМЕННЫЕ ОКРУЖЕНИЯ
# ==============================================================================
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="$BASE_DIR/BlackBox.log"
CSV_FILE="$BASE_DIR/BlackBox.csv"
BRIDGE_SCRIPT="$BASE_DIR/usb_bridge.py"
TELEM_PIPE="${TELEM_PIPE:-$BASE_DIR/drone_telem.dat}"

RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
WHITE='\033[1;37m'
CYAN='\033[1;36m'
BG_BLUE='\033[44m'
NC='\033[0m'

CELL_COUNT=4
BAT_MAX_V=16.8
BAT_MIN_V=13.2
CRIT_DISCHARGE_PCT=80

MODE="TEST"
START_TIME=$(date +%s)
HOME_LAT=""
HOME_LON=""
PREV_LAT=""
PREV_LON=""
TOTAL_DIST=0.0
DIST_FROM_HOME=0.0
USB_CONNECTED=0
MOTOR_STATE="DISARM"
MANUAL_MOTOR_OVERRIDE=""
THROTTLE=1000
SATS=0
BAT_PCT=100
BAT_VOLT=16.8
CUR_LAT=0.0
CUR_LON=0.0
BRIDGE_PID=""
STATUS_MSG=""

COL1_W=28
COL2_W=39
INNER_W=$((COL1_W + COL2_W + 5))

# ==============================================================================
# БЛОК 2: ФУНКЦИИ ЛОГИРОВАНИЯ, ВЫРАВНИВАНИЯ ТАБЛИЦЫ И ЭКСПОРТА В CSV
# ==============================================================================
init_logs() {
    if [ ! -f "$LOG_FILE" ]; then
        echo "DATE|TIME|UPTIME|MODE|MOTOR|THROTTLE|LAT|LON|DIST_HOME_M|TOTAL_DIST_M|SATS|BAT_PCT|BAT_VOLT" > "$LOG_FILE"
    fi
}

export_to_csv() {
    local custom_name="$1"
    local target_csv="${custom_name:-$CSV_FILE}"

    if [ -f "$LOG_FILE" ]; then
        sed 's/|/;/g' "$LOG_FILE" > "$target_csv"
        echo -e "${GREEN}[OK] Данные успешно экспортированы в: $target_csv${NC}"
    else
        echo -e "${RED}[ОШИБКА] Файл $LOG_FILE не найден для экспорта.${NC}"
    fi
}

pad_utf8() {
    local text="$1"
    local width="$2"
    local char_len
    char_len=$(LC_ALL=C.UTF-8 bash -c 'printf "%s" "${#1}"' _ "$text" 2>/dev/null)
    if [[ -z "$char_len" ]]; then
        char_len=$(awk -v s="$text" 'BEGIN{print length(s)}')
    fi
    local pad=$((width - char_len))
    if [ "$pad" -lt 0 ]; then
        pad=0
    fi
    printf "%s%*s" "$text" "$pad" ""
}

print_row() {
    local label="$1"
    local value="$2"
    local color="${3:-}"
    local c_label c_val
    c_label="$(pad_utf8 "$label" "$COL1_W")"
    c_val="$(pad_utf8 "$value" "$COL2_W")"
    if [ -n "$color" ]; then
        printf "| %s | %b%s%b |\n" "$c_label" "$color" "$c_val" "$NC"
    else
        printf "| %s | %s |\n" "$c_label" "$c_val"
    fi
}

print_rule() {
    local ch="$1"
    local line1 line2
    printf -v line1 '%*s' $((COL1_W + 2)) ''
    printf -v line2 '%*s' $((COL2_W + 2)) ''
    line1="${line1// /$ch}"
    line2="${line2// /$ch}"
    printf "+%s+%s+\n" "$line1" "$line2"
}

cleanup_and_exit() {
    local reason="$1"
    tput cnorm 2>/dev/null
    if [ -n "$BRIDGE_PID" ] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
        kill "$BRIDGE_PID" 2>/dev/null
    fi
    echo -e "\n${RED}${reason}${NC}"
    export_to_csv "$CSV_FILE"
    exit 0
}

trap 'cleanup_and_exit "Принудительная остановка скрипта. Экспорт BlackBox.csv..."' SIGINT SIGTERM

# ==============================================================================
# БЛОК 3: ПРОВЕРКА ФИЗИЧЕСКОГО ПОДКЛЮЧЕНИЯ USB-OTG И ИНТЕРАКТИВНЫЙ ЗАПРОС
# ==============================================================================
check_usb_otg() {
    if command -v termux-usb >/dev/null 2>&1; then
        local usb_list
        usb_list=$(termux-usb -l 2>/dev/null)
        if [[ "$usb_list" != "[]" && -n "$usb_list" ]]; then
            USB_DEV=$(echo "$usb_list" | jq -r '.[0]')
            return 0
        fi
    fi
    if ls /dev/ttyACM* /dev/ttyUSB* >/dev/null 2>&1; then
        USB_DEV=$(ls /dev/ttyACM* /dev/ttyUSB* 2>/dev/null | head -n 1)
        return 0
    fi
    return 1
}

handle_usb_connection() {
    if check_usb_otg; then
        USB_CONNECTED=1
        return 0
    fi

    echo -e "${YELLOW}Внимание! Кабель USB-OTG от полетного контроллера MicoAir405v2 не обнаружен.${NC}"
    read -r -p "Подключите USB-OTG физически и введите [Yes/No]: " ans1

    if [[ "$ans1" =~ ^[Yy](es)?$ ]]; then
        sleep 2
        if check_usb_otg; then
            USB_CONNECTED=1
            echo -e "${GREEN}USB-OTG успешно подключен ($USB_DEV). Инициализация...${NC}"
            return 0
        else
            cleanup_and_exit "USB-OTG отключен. Остановка и экспорт BlackBox.csv..."
        fi
    else
        echo -e "${CYAN}Физическое подключение отклонено.${NC}"
        read -r -p "Запустить скрипт в Тестовом режиме (эмуляция)? [Yes/No]: " ans2
        if [[ "$ans2" =~ ^[Yy](es)?$ ]]; then
            MODE="TEST"
            USB_CONNECTED=0
            return 0
        else
            cleanup_and_exit "USB-OTG отключен. Остановка и экспорт BlackBox.csv..."
        fi
    fi
}

# ==============================================================================
# БЛОК 4: ЗАПУСК ВНЕШНЕГО PYTHON-МОСТА (usb_bridge.py)
# ==============================================================================
start_external_bridge() {
    if [ ! -f "$BRIDGE_SCRIPT" ]; then
        cleanup_and_exit "Не найден внешний мост $BRIDGE_SCRIPT. Остановка и экспорт BlackBox.csv..."
    fi

    export TELEM_PIPE
    if command -v termux-usb >/dev/null 2>&1; then
        termux-usb -r "$USB_DEV"
        TELEM_PIPE="$TELEM_PIPE" termux-usb -e "python3 $BRIDGE_SCRIPT" "$USB_DEV" &
        BRIDGE_PID=$!
    else
        TELEM_PIPE="$TELEM_PIPE" python3 "$BRIDGE_SCRIPT" "$USB_DEV" "$TELEM_PIPE" &
        BRIDGE_PID=$!
    fi
}

# ==============================================================================
# БЛОК 5: МАТЕМАТИКА ГЕОДЕЗИИ (РАСЧЕТ ДИСТАНЦИИ ПО КООРДИНАТАМ GPS M10Q-5883)
# ==============================================================================
calc_distance_m() {
    local lat1=$1 lon1=$2 lat2=$3 lon2=$4
    awk -v lat1="$lat1" -v lon1="$lon1" -v lat2="$lat2" -v lon2="$lon2" '
    BEGIN {
        if (lat1 == 0 || lat2 == 0 || (lat1 == lat2 && lon1 == lon2)) {
            print "0.00"
            exit
        }
        pi = 3.141592653589793
        R = 6371000.0
        phi1 = lat1 * pi / 180.0
        phi2 = lat2 * pi / 180.0
        dphi = (lat2 - lat1) * pi / 180.0
        dlon = (lon2 - lon1) * pi / 180.0
        a = sin(dphi/2)^2 + cos(phi1)*cos(phi2)*sin(dlon/2)^2
        c = 2 * atan2(sqrt(a), sqrt(1-a))
        printf "%.2f", R * c
    }'
}

# ==============================================================================
# БЛОК 6: ГЕНЕРАТОР ТЕСТОВЫХ ДАННЫХ И ПОЛУЧЕНИЕ ТЕЛЕМЕТРИИ
# ==============================================================================
SIM_STEP=0
update_telemetry() {
    if [[ "$MODE" == "TEST" && "$USB_CONNECTED" -eq 0 ]]; then
        SIM_STEP=$((SIM_STEP + 1))
        CUR_LAT=$(awk -v s="$SIM_STEP" 'BEGIN {printf "%.6f", 59.934280 + (s * 0.00018)}')
        CUR_LON=$(awk -v s="$SIM_STEP" 'BEGIN {printf "%.6f", 30.335090 + (s * 0.00025)}')

        if [ $SIM_STEP -lt 3 ]; then SATS=2
        elif [ $SIM_STEP -lt 6 ]; then SATS=4
        else SATS=11; fi

        BAT_PCT=$((100 - SIM_STEP * 3))
        [ $BAT_PCT -lt 10 ] && BAT_PCT=10
        BAT_VOLT=$(awk -v p="$BAT_PCT" 'BEGIN {printf "%.2f", 13.2 + (p / 100.0) * 3.6}')

        if [[ -n "$MANUAL_MOTOR_OVERRIDE" ]]; then
            MOTOR_STATE="$MANUAL_MOTOR_OVERRIDE"
            if [[ "$MOTOR_STATE" == "DISARM" ]]; then
                THROTTLE=1000
            fi
        else
            if [ $((SIM_STEP % 10)) -lt 3 ]; then
                MOTOR_STATE="DISARM"
                THROTTLE=1000
            else
                MOTOR_STATE="ARM"
                THROTTLE=$((1250 + (SIM_STEP * 35) % 650))
            fi
        fi
    else
        if ! check_usb_otg; then
            cleanup_and_exit "USB-OTG отключен. Остановка и экспорт BlackBox.csv..."
        fi
        if [ -f "$TELEM_PIPE" ]; then
            CUR_LAT=$(jq -r '.lat' "$TELEM_PIPE")
            CUR_LON=$(jq -r '.lon' "$TELEM_PIPE")
            SATS=$(jq -r '.sats' "$TELEM_PIPE")
            BAT_PCT=$(jq -r '.pct' "$TELEM_PIPE")
            BAT_VOLT=$(jq -r '.volt' "$TELEM_PIPE")
            if [[ "$MODE" == "BENCH" && -n "$MANUAL_MOTOR_OVERRIDE" ]]; then
                MOTOR_STATE="$MANUAL_MOTOR_OVERRIDE"
            else
                MOTOR_STATE=$(jq -r '.arm' "$TELEM_PIPE")
                THROTTLE=$(jq -r '.thr' "$TELEM_PIPE")
            fi
        fi
    fi

    if [[ -z "$HOME_LAT" && "$SATS" -ge 4 ]]; then
        HOME_LAT="$CUR_LAT"
        HOME_LON="$CUR_LON"
        PREV_LAT="$CUR_LAT"
        PREV_LON="$CUR_LON"
    fi

    if [[ -n "$HOME_LAT" ]]; then
        DIST_FROM_HOME=$(calc_distance_m "$HOME_LAT" "$HOME_LON" "$CUR_LAT" "$CUR_LON")
        local step_dist
        step_dist=$(calc_distance_m "$PREV_LAT" "$PREV_LON" "$CUR_LAT" "$CUR_LON")
        TOTAL_DIST=$(awk -v t="$TOTAL_DIST" -v s="$step_dist" 'BEGIN {printf "%.2f", t + s}')
        PREV_LAT="$CUR_LAT"
        PREV_LON="$CUR_LON"
    fi
}

# ==============================================================================
# БЛОК 7: ЦВЕТОВАЯ ИНДИКАЦИЯ ПОРОГОВ И ТАБЛИЧНЫЙ ВЫВОД (ОБНОВЛЕНИЕ КАЖДЫЕ 2 СЕК)
# ==============================================================================
render_dashboard() {
    local now_ts=$(date +%s)
    local cur_date=$(date +"%Y-%m-%d")
    local cur_time=$(date +"%H:%M:%S")
    local uptime_sec=$((now_ts - START_TIME))
    local uptime_min=$((uptime_sec / 60))
    local uptime_fmt=$(printf "%02d:%02d:%02d" $((uptime_sec/3600)) $(((uptime_sec%3600)/60)) $((uptime_sec%60)))

    local c_time=$WHITE
    if [ "$uptime_min" -ge 20 ]; then c_time=$RED
    elif [ "$uptime_min" -ge 10 ]; then c_time=$YELLOW; fi

    local c_sats=$GREEN
    if [ "$SATS" -le 2 ]; then c_sats=$RED
    elif [ "$SATS" -le 5 ]; then c_sats=$YELLOW; fi

    local c_home=$WHITE
    local home_zone="Рабочая зона"
    if (( $(echo "$DIST_FROM_HOME < 100" | bc -l) )); then
        c_home=$GREEN; home_zone="База (<100м)"
    elif (( $(echo "$DIST_FROM_HOME >= 1000" | bc -l) )); then
        c_home=$RED; home_zone="РИСК НЕВОЗВРАТА!"
    fi

    local c_tot=$WHITE
    if (( $(echo "$TOTAL_DIST > 1000" | bc -l) )); then c_tot=$RED; fi

    local discharge_pct=$((100 - BAT_PCT))
    local c_bat=$GREEN
    if [ "$discharge_pct" -ge "$CRIT_DISCHARGE_PCT" ]; then
        c_bat=$RED
    elif [ "$discharge_pct" -ge 50 ]; then
        c_bat=$YELLOW
    fi

    local c_motor=$RED
    if [[ "$MOTOR_STATE" == "ARM" ]]; then
        c_motor=$GREEN
    fi

    local header_title="БОЕВОЙ РЕЖИМ (РАДИОКАНАЛ / ПОЛЕТ)"
    if [[ "$MODE" == "TEST" ]]; then header_title="Тестовый режим"
    elif [[ "$MODE" == "BENCH" ]]; then header_title="СТЕНДОВЫЙ РЕЖИМ (НАЛАДКА БЕЗ ВИНТОВ)"; fi

    echo "$cur_date|$cur_time|$uptime_fmt|$MODE|$MOTOR_STATE|$THROTTLE|$CUR_LAT|$CUR_LON|$DIST_FROM_HOME|$TOTAL_DIST|$SATS|$BAT_PCT|$BAT_VOLT" >> "$LOG_FILE"

    local border_eq
    printf -v border_eq '%*s' $((INNER_W + 2)) ''
    border_eq="${border_eq// /=}"
    local header_padded
    header_padded="$(pad_utf8 "$header_title" "$INNER_W")"

    clear
    echo -e "${BG_BLUE}${WHITE}${border_eq}${NC}"
    printf "%b%b %s %b\n" "$BG_BLUE" "$WHITE" "$header_padded" "$NC"
    echo -e "${BG_BLUE}${WHITE}${border_eq}${NC}"
    print_rule "-"
    print_row "Дата / Время (чч:мм:сс)" "$cur_date $cur_time"
    print_row "Общее время работы" "$uptime_fmt ($uptime_min мин)" "$c_time"
    print_rule "-"
    print_row "Статус двигателей (D2216)" "$MOTOR_STATE (Газ: $THROTTLE мкс)" "$c_motor"
    print_row "АКБ OVONIC 4S 5300mAh" "Остаток: ${BAT_PCT}% (${BAT_VOLT}V) | Расход: ${discharge_pct}%" "$c_bat"
    print_row "Спутники GPS (M10Q-5883)" "$SATS шт." "$c_sats"
    print_rule "-"
    print_row "Текущие координаты" "$CUR_LAT, $CUR_LON"
    print_row "Дистанция от взлета" "${DIST_FROM_HOME} м [$home_zone]" "$c_home"
    print_row "Общий пройденный путь" "${TOTAL_DIST} м" "$c_tot"
    print_rule "-"
    echo -e " Команды: ${CYAN}[A]${NC} Arm/Disarm | ${CYAN}[+/-]${NC} Газ | ${CYAN}[E]${NC} Экспорт CSV | ${CYAN}[Q]${NC} Выход"
    if [ -n "$STATUS_MSG" ]; then
        echo -e " $STATUS_MSG"
        STATUS_MSG=""
    fi
}

# ==============================================================================
# БЛОК 8: ИНТЕРАКТИВНОЕ УПРАВЛЕНИЕ СИЛОВОЙ УСТАНОВКОЙ И ВЫБОР РЕЖИМА
# ==============================================================================
select_mode() {
    if [[ "$1" == "--auto" ]]; then
        MODE="COMBAT"
        return
    fi

    clear
    echo -e "${CYAN}=== УПРАВЛЕНИЕ БПЛА: Mark4 V3 Pro 13\" / MicoAir405v2 ===${NC}"
    echo "1) Тестовый режим (эмуляция на Linux 20 / Termux без подключения к дрону)"
    echo "2) Стендовый режим (прогонка на стенде, USB-OTG / Wi-Fi, контроль ESC)"
    echo "3) Боевой режим (полетный режим, телеметрия, авто-лог BlackBox)"
    read -r -p "Выберите режим [1-3] (по умолчанию 1): " m_choice
    case "$m_choice" in
        2) MODE="BENCH" ;;
        3) MODE="COMBAT" ;;
        *) MODE="TEST" ;;
    esac
}

handle_keypress() {
    local key="$1"
    case "$key" in
        [Aa]|[Фф])
            if [[ "$MODE" == "COMBAT" ]]; then
                STATUS_MSG="${RED}[БЛОКИРОВКА] В боевом режиме Arm/Disarm управляется только с пульта!${NC}"
            else
                if [[ "$MOTOR_STATE" == "DISARM" ]]; then
                    MOTOR_STATE="ARM"
                    MANUAL_MOTOR_OVERRIDE="ARM"
                    [ "$THROTTLE" -lt 1100 ] && THROTTLE=1150
                    STATUS_MSG="${GREEN}[CMD] Двигатели переведены в ARM (газ: $THROTTLE мкс)${NC}"
                else
                    MOTOR_STATE="DISARM"
                    MANUAL_MOTOR_OVERRIDE="DISARM"
                    THROTTLE=1000
                    STATUS_MSG="${RED}[CMD] Двигатели переведены в DISARM (газ сброшен до 1000 мкс)${NC}"
                fi
            fi
            ;;
        "+"|"=")
            if [[ "$MODE" == "COMBAT" ]]; then
                STATUS_MSG="${RED}[БЛОКИРОВКА] В боевом режиме газ управляется только с пульта!${NC}"
            elif [[ "$MOTOR_STATE" != "ARM" ]]; then
                STATUS_MSG="${YELLOW}[INFO] Сначала включите двигатели клавишей [A] (ARM)${NC}"
            elif [ "$THROTTLE" -lt 2000 ]; then
                THROTTLE=$((THROTTLE + 50))
                [ "$THROTTLE" -gt 2000 ] && THROTTLE=2000
                STATUS_MSG="${GREEN}[CMD] Газ увеличен: $THROTTLE мкс${NC}"
            fi
            ;;
        "-"|"_")
            if [[ "$MODE" == "COMBAT" ]]; then
                STATUS_MSG="${RED}[БЛОКИРОВКА] В боевом режиме газ управляется только с пульта!${NC}"
            elif [[ "$MOTOR_STATE" != "ARM" ]]; then
                STATUS_MSG="${YELLOW}[INFO] Двигатели в DISARM (газ: 1000 мкс)${NC}"
            elif [ "$THROTTLE" -gt 1000 ]; then
                THROTTLE=$((THROTTLE - 50))
                [ "$THROTTLE" -lt 1000 ] && THROTTLE=1000
                STATUS_MSG="${GREEN}[CMD] Газ уменьшен: $THROTTLE мкс${NC}"
            fi
            ;;
        [Ee]|[Уу])
            tput cnorm 2>/dev/null
            echo ""
            read -r -p "Введите имя файла (Enter для BlackBox_manual.csv): " fname
            export_to_csv "${fname:-$BASE_DIR/BlackBox_manual.csv}"
            sleep 1.2
            tput civis 2>/dev/null
            ;;
        [Qq]|[Йй])
            cleanup_and_exit "Завершение работы оператором. Экспорт BlackBox.csv..."
            ;;
    esac
}

if [[ "$1" == "--export" ]]; then
    export_to_csv "$2"
    exit 0
fi

init_logs
select_mode "$1"

if [[ "$MODE" != "TEST" ]]; then
    handle_usb_connection
    if [[ "$USB_CONNECTED" -eq 1 ]]; then
        start_external_bridge
    fi
fi

tput civis 2>/dev/null
while true; do
    update_telemetry
    render_dashboard

    deadline=$((SECONDS + 2))
    while [ "$SECONDS" -lt "$deadline" ]; do
        rem=$((deadline - SECONDS))
        [ "$rem" -le 0 ] && break
        key=""
        if IFS= read -rsn1 -t "$rem" key; then
            handle_keypress "$key"
            render_dashboard
        fi
    done
done
