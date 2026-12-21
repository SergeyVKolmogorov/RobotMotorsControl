#!/bin/bash
#
# drone_ctrl_10v8.sh — терминальная панель телеметрии FPV-дрона
# Работает на Linux и в Termux (Android, без root).
# Режимы: live (чтение телеметрии с полётного контроллера),
#         test (симуляция телеметрии), export (конвертация лога в CSV).

# === 1. БАЗОВЫЕ НАСТРОЙКИ ================================================
set -u  # падать при обращении к необъявленной переменной (страховка от опечаток)

SCRIPT_VERSION="10.8"
# Описание комплекта оборудования (показывается в шапке таблицы)
AIRFRAME="Mark4 V3 Pro 13\" (Ural)"
MOTORS="D2216KV880 + GemFan 8040-3 9\""
ESC_MODEL="GOOLRC 45A BLHeli_S"
FC_MODEL="MicoAir405v2"
COMPANION="Samsung Galaxy A12 (Android 13, Termux, no-root)"
GPS_MODEL="Matek M10Q-5883"
BATTERY_SPEC="OVONIC LiPo 5300mAh 14.8V (4S) 110C XT60"
BEC_SPEC="MATEKSYS Micro BEC 12S (6-60V)"

# Пути к логам (можно переопределить переменными окружения или флагами --log/--csv)
BASE_DIR="${DRONE_BASE_DIR:-$HOME/drone_ctl}"
LOG_FILE="${BLACKBOX_LOG:-$BASE_DIR/BlackBox.log}"
CSV_FILE="${BLACKBOX_CSV:-$BASE_DIR/BlackBox.csv}"
INTERVAL=2  # период обновления экрана и записи в лог, сек

# === 2. ПОРОГИ ТЕСТОВОГО РЕЖИМА ==========================================
TEST_CRUISE_SPEED_KMH=45        # крейсерская скорость симуляции
TEST_CRUISE_THROTTLE_PCT=50     # процент газа, на котором она достигается
TEST_MAX_SPEED_KMH=65           # максимум при 100% газа
SPEED_WARN_KMH=55               # порог жёлтой подсветки скорости
SPEED_CRIT_KMH=62               # порог красной подсветки скорости

# === 3. МОДЕЛЬ АКБ (СИМУЛЯЦИЯ РАСХОДА) ===================================
BATT_CAP_MAH=5300               # ёмкость батареи, мА·ч
BATT_IDLE_CURRENT_A="1.2"       # ток холостого хода (двигатели не крутятся)
BATT_CRUISE_CURRENT_A="24.0"    # ток на крейсерском газе
BATT_MAX_CURRENT_A="60.0"       # ток при 100% газа
BATT_FULL_V="16.8"              # напряжение полностью заряженной 4S
BATT_EMPTY_V="14.0"             # напряжение разряженной 4S (3.5 В/банка)

# === 4. СОСТОЯНИЕ СКРИПТА ================================================
MODE="live"                     # live | test | export
EXPORT_TARGET=""                # цель экспорта (заполняется из аргументов)
TEST_TICK=0                     # счётчик тиков симуляции (для сценария полёта)
MANUAL_THROTTLE=0               # 1 = газ задан вручную клавишами, симуляция его не трогает
TEST_USED_MAH="0.0"             # израсходованная ёмкость в симуляции

# === 5. ANSI-ЦВЕТА =======================================================
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREEN='\033[0;32m'
WHITE='\033[0;37m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# === 6. ГЕОМЕТРИЯ ТАБЛИЦЫ ================================================
TABLE_COL1_W=28                 # ширина колонки «Параметр»
TABLE_COL2_W=33                 # ширина колонки «Значение»
TABLE_FRAME_DRAWN=0             # 1 = скелет таблицы уже нарисован
TABLE_VAL_START_ROW=8           # строка первой ячейки значений (live)
TABLE_STATUS_ROW=22             # строка подсказки команд (live)

# === 7. СОСТОЯНИЕ ТЕЛЕМЕТРИИ =============================================
HOME_LAT=""                     # координаты точки взлёта (фиксируются при первом тике)
HOME_LON=""
PREV_LAT=""                     # координаты прошлого тика (для накопления дистанции)
PREV_LON=""
TOTAL_DIST_M="0.0"              # суммарный путь, м
START_EPOCH=0                   # время старта для счётчика аптайма
ARM_STATE="Disarm"
THROTTLE_PCT=0
CURRENT_A="0.0"
VOLTAGE_V="16.8"
BATT_PCT=100
SATS=0
LAT="59.934280"                 # стартовые координаты (Дворцовая пл., СПб)
LON="30.335099"
ALT_M="0.0"
SPEED_KMH="0.0"
ACTIVE_PORT=""                  # найденный USB-порт FC или /dev/bus/usb путь termux-usb

# Заголовок CSV-файла (формат BlackBox)
CSV_HEADER="date,time,uptime_s,uptime_fmt,lat,lon,alt_m,speed_kmh,home_dist_m,total_dist_m,sats,batt_pct,voltage_v,current_a,throttle_pct,arm_state,mode"

# === 8. СЕРВИСНЫЕ ФУНКЦИИ ===============================================

# Создать каталог и пустой лог с заголовком, если его нет
ensure_dirs() {
    mkdir -p "$BASE_DIR"
    if [ ! -f "$LOG_FILE" ]; then
        printf "# %s\n" "$CSV_HEADER" > "$LOG_FILE"
    fi
}

# Справка по запуску
print_usage() {
    cat <<USAGE
Использование: bash drone_ctrl_10v8.sh [ОПЦИИ]
  --test                Запуск в тестовом режиме (симуляция телеметрии, шаг 2 сек, крейсерская ${TEST_CRUISE_SPEED_KMH} км/ч при ${TEST_CRUISE_THROTTLE_PCT}% газа, макс. ${TEST_MAX_SPEED_KMH} км/ч)
  --export [ФАЙЛ.csv]   Экспорт BlackBox.log в указанный CSV-файл (по умолчанию BlackBox.csv)
  --log ПУТЬ            Путь к BlackBox.log (по умолчанию: $LOG_FILE)
  --csv ПУТЬ            Путь к BlackBox.csv (по умолчанию: $CSV_FILE)
  -h, --help            Показать справку
USAGE
}

# Разбор аргументов командной строки
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --test)
                MODE="test"
                shift
                ;;
            --export)
                MODE="export"
                # цель экспорта берём, только если следующий аргумент не флаг
                if [ $# -gt 1 ] && [ "${2#-}" = "$2" ]; then
                    EXPORT_TARGET="$2"
                    shift 2
                else
                    EXPORT_TARGET="$CSV_FILE"
                    shift
                fi
                ;;
            # защита от отсутствия значения: без неё set -u уронит скрипт
            --log|--csv)
                if [ $# -ge 2 ]; then
                    if [ "$1" = "--log" ]; then LOG_FILE="$2"; else CSV_FILE="$2"; fi
                    shift 2
                else
                    printf "%bАргумент %s требует путь%b\n" "$RED" "$1" "$RESET"
                    exit 1
                fi
                ;;
            -h|--help)
                print_usage
                exit 0
                ;;
            *)
                printf "%bНеизвестный аргумент: %s%b\n" "$RED" "$1" "$RESET"
                print_usage
                exit 1
                ;;
        esac
    done
}

# Конвертация BlackBox.log в CSV: заголовок + все некомментарийные строки
export_log_to_csv() {
    local src="${1:-$LOG_FILE}"
    local dst="${2:-$CSV_FILE}"
    local dst_dir
    dst_dir="$(dirname "$dst")"
    mkdir -p "$dst_dir"

    if [ ! -f "$src" ]; then
        printf "# %s\n" "$CSV_HEADER" > "$src"
    fi

    {
        printf "%s\n" "$CSV_HEADER"
        grep -v '^[[:space:]]*#' "$src" | grep -v '^[[:space:]]*$'
    } > "$dst"
}

# Экстренная остановка: стереть статусную строку, сообщить, экспортировать, выйти
# $1 — причина (для понятного сообщения)
stop_and_export_disconnected() {
    local reason="${1:-}"
    if [ "$TABLE_FRAME_DRAWN" -eq 1 ]; then
        printf "\033[%d;1H\033[2K" "$TABLE_STATUS_ROW"
    fi
    printf "%b%s%b\n" "$RED" "$reason" "$RESET"
    export_log_to_csv "$LOG_FILE" "$CSV_FILE"
    exit 0
}

# Проверка наличия USB-порта полётного контроллера
# Результат: 0 и ACTIVE_PORT — порт найден; 1 — не найден
check_usb_otg() {
    # принудительное указание порта через переменные окружения
    if [ "${DRONE_FORCE_OTG:-}" = "1" ]; then
        ACTIVE_PORT="${DRONE_SERIAL_PORT:-/dev/ttyACM0}"
        return 0
    fi
    if [ "${DRONE_FORCE_OTG:-}" = "0" ]; then
        ACTIVE_PORT=""
        return 1
    fi

    # обычный Linux: перебор серийных устройств
    local dev
    for dev in /dev/ttyACM* /dev/ttyUSB*; do
        if [ -e "$dev" ]; then
            ACTIVE_PORT="$dev"
            return 0
        fi
    done

    # Termux без root: список устройств спрашиваем у termux-usb
    # и извлекаем реальный путь, а не заглушку «termux-usb»
    if command -v termux-usb >/dev/null 2>&1; then
        local usb_list dev_path
        usb_list="$(termux-usb -l 2>/dev/null || true)"
        if [ -n "$usb_list" ] && [ "$usb_list" != "[]" ]; then
            dev_path="$(printf '%s' "$usb_list" | grep -o '/dev/bus/usb/[^"]*' | head -n 1)"
            if [ -n "$dev_path" ]; then
                ACTIVE_PORT="$dev_path"
                return 0
            fi
        fi
    fi

    ACTIVE_PORT=""
    return 1
}

# Интерактивный диалог Да/Нет (понимает Yes/No/Да/Нет в любом регистре)
prompt_yes_no() {
    local prompt_text="$1"
    local reply=""
    while true; do
        printf "%s [Yes/No]: " "$prompt_text"
        if ! read -r reply; then
            return 1
        fi
        case "$reply" in
            [Yy]|[Yy][Ee][Ss]|Да|да|ДА)
                return 0
                ;;
            [Nn]|[Nn][Oo]|Нет|нет|НЕТ)
                return 1
                ;;
            *)
                printf "Введите Yes или No.\n"
                ;;
        esac
    done
}

# Стартовая проверка OTG: предлагает тестовый режим, если FC не найдена
handle_otg_startup() {
    if [ "$MODE" = "test" ]; then
        return 0
    fi

    if check_usb_otg; then
        return 0
    fi

    if prompt_yes_no "USB-OTG отключен. Подключите кабель физически и подтвердите запуск"; then
        if check_usb_otg; then
            return 0
        fi
        stop_and_export_disconnected "Порт так и не появился. Остановка и экспорт BlackBox.csv..."
    else
        if prompt_yes_no "Включить скрипт в тестовом режиме?"; then
            MODE="test"
            return 0
        else
            stop_and_export_disconnected "Запуск отменен. Экспорт BlackBox.csv..."
        fi
    fi
}

# === 9. РАСЧЁТНЫЕ ФУНКЦИИ ===============================================

# Расстояние между двумя точками по формуле гаверсинуса, метры
calc_haversine_m() {
    local lat1="$1"
    local lon1="$2"
    local lat2="$3"
    local lon2="$4"
    awk -v la1="$lat1" -v lo1="$lon1" -v la2="$lat2" -v lo2="$lon2" '
    BEGIN {
        pi = 3.141592653589793
        r = 6371000.0
        dlat = (la2 - la1) * pi / 180.0
        dlon = (lo2 - lo1) * pi / 180.0
        a = sin(dlat / 2) * sin(dlat / 2) + cos(la1 * pi / 180.0) * cos(la2 * pi / 180.0) * sin(dlon / 2) * sin(dlon / 2)
        if (a > 1.0) a = 1.0
        if (a < 0.0) a = 0.0
        c = 2.0 * atan2(sqrt(a), sqrt(1.0 - a))
        printf "%.1f", r * c
    }'
}

# Симуляция: скорость из газа (кусочно-линейная модель до крейсерской и после)
calc_test_speed_from_throttle() {
    local thr="$1"
    local arm="$2"
    awk -v thr="$thr" -v arm="$arm" \
        -v c_thr="$TEST_CRUISE_THROTTLE_PCT" \
        -v c_spd="$TEST_CRUISE_SPEED_KMH" \
        -v max_spd="$TEST_MAX_SPEED_KMH" '
    BEGIN {
        if (arm != "Arm" || thr <= 0) {
            printf "0.0"
            exit
        }
        if (thr > 100) thr = 100
        if (thr <= c_thr) {
            sp = (thr / c_thr) * c_spd
        } else {
            sp = c_spd + ((thr - c_thr) / (100.0 - c_thr)) * (max_spd - c_spd)
        }
        if (sp > max_spd) sp = max_spd
        if (sp < 0) sp = 0
        printf "%.1f", sp
    }'
}

# Симуляция: ток из газа (линейная интерполяция холостой -> крейсерский -> макс)
calc_test_current_from_throttle() {
    local thr="$1"
    local arm="$2"
    awk -v thr="$thr" -v arm="$arm" \
        -v idle_a="$BATT_IDLE_CURRENT_A" \
        -v c_thr="$TEST_CRUISE_THROTTLE_PCT" \
        -v c_a="$BATT_CRUISE_CURRENT_A" \
        -v max_a="$BATT_MAX_CURRENT_A" '
    BEGIN {
        if (arm != "Arm" || thr <= 0) {
            printf "%.1f", idle_a
            exit
        }
        if (thr > 100) thr = 100
        if (thr <= c_thr) {
            cur = idle_a + (thr / c_thr) * (c_a - idle_a)
        } else {
            cur = c_a + ((thr - c_thr) / (100.0 - c_thr)) * (max_a - c_a)
        }
        printf "%.1f", cur
    }'
}

# Симуляция: расход ёмкости за тик, процент заряда и напряжение с просадкой под током
update_test_battery_from_current() {
    local cur_a="$1"
    local dt_s="$2"
    # израсходованная ёмкость: ток[А]*1000 -> мА, за dt секунд
    TEST_USED_MAH="$(awk -v used="$TEST_USED_MAH" -v cur="$cur_a" -v dt="$dt_s" -v cap="$BATT_CAP_MAH" '
    BEGIN {
        add_mah = (cur * 1000.0) * (dt / 3600.0)
        tot = used + add_mah
        if (tot > cap) tot = cap
        printf "%.2f", tot
    }')"

    BATT_PCT="$(awk -v used="$TEST_USED_MAH" -v cap="$BATT_CAP_MAH" '
    BEGIN {
        rem = 100.0 * (1.0 - (used / cap))
        if (rem < 0.0) rem = 0.0
        if (rem > 100.0) rem = 100.0
        printf "%d", int(rem + 0.5)
    }')"

    # линейный разряд + просадка 12 мВ на ампер, ниже 13.2 В не опускаемся
    VOLTAGE_V="$(awk -v used="$TEST_USED_MAH" -v cap="$BATT_CAP_MAH" -v cur="$cur_a" \
        -v v_full="$BATT_FULL_V" -v v_empty="$BATT_EMPTY_V" '
    BEGIN {
        soc = 1.0 - (used / cap)
        if (soc < 0.0) soc = 0.0
        sag = cur * 0.012
        v = v_empty + soc * (v_full - v_empty) - sag
        if (v < 13.2) v = 13.2
        printf "%.1f", v
    }')"
}

# === 10. ЧТЕНИЕ ТЕЛЕМЕТРИИ ==============================================

# Live-режим: чтение CSV-строки телеметрии с порта или через msp_bridge.py
# Ожидаемый формат: lat,lon,alt,sats,batt_pct,voltage,current,throttle,arm,speed
read_telemetry_live() {
    local raw_line=""
    if [ -n "$ACTIVE_PORT" ] && [ "$ACTIVE_PORT" != "termux-usb" ] && [ -r "$ACTIVE_PORT" ]; then
        raw_line="$(timeout 1 cat "$ACTIVE_PORT" 2>/dev/null | head -n 1 || true)"
    elif command -v python3 >/dev/null 2>&1 && [ -f "$BASE_DIR/msp_bridge.py" ]; then
        raw_line="$(timeout 1 python3 "$BASE_DIR/msp_bridge.py" --port "$ACTIVE_PORT" 2>/dev/null || true)"
    fi

    # валидация: пишем только если ровно 10 полей — иначе пустые хвосты уйдут в лог
    if [ -n "$raw_line" ] && [ "$(printf '%s' "$raw_line" | awk -F',' '{print NF}')" -eq 10 ]; then
        IFS=',' read -r LAT LON ALT_M SATS BATT_PCT VOLTAGE_V CURRENT_A THROTTLE_PCT ARM_STATE SPEED_KMH <<< "$raw_line"
        # подрезка пробелов: иначе « 85» ломает числовые сравнения в цветовых функциях
        BATT_PCT="${BATT_PCT//[[:space:]]/}"
        SATS="${SATS//[[:space:]]/}"
        THROTTLE_PCT="${THROTTLE_PCT//[[:space:]]/}"
        CURRENT_A="${CURRENT_A//[[:space:]]/}"
        VOLTAGE_V="${VOLTAGE_V//[[:space:]]/}"
        SPEED_KMH="${SPEED_KMH//[[:space:]]/}"
        if [ -z "${SPEED_KMH:-}" ]; then
            SPEED_KMH="0.0"
        fi
    fi
}

# Тестовый режим: 6-тактный сценарий полёта (взлёт -> набор -> макс -> возврат)
read_telemetry_test() {
    TEST_TICK=$((TEST_TICK + 1))
    local idx=$(( (TEST_TICK - 1) % 6 ))
    local sim_thr=0
    local sim_arm="Disarm"

    case "$idx" in
        0)  # на земле: 2 спутника, дизарм
            LAT="59.934280"; LON="30.335099"; ALT_M="1.5"
            SATS=2
            sim_thr=0; sim_arm="Disarm"
            ;;
        1)  # взлёт на крейсерском газе
            LAT="59.934820"; LON="30.335700"; ALT_M="22.0"
            SATS=4
            sim_thr="$TEST_CRUISE_THROTTLE_PCT"; sim_arm="Arm"
            ;;
        2)  # набор высоты, 80% газа
            LAT="59.937500"; LON="30.339000"; ALT_M="65.0"
            SATS=8
            sim_thr=80; sim_arm="Arm"
            ;;
        3)  # максимальная точка, 100% газа
            LAT="59.944200"; LON="30.345200"; ALT_M="110.0"
            SATS=11
            sim_thr=100; sim_arm="Arm"
            ;;
        4)  # возврат к крейсерской
            LAT="59.938900"; LON="30.340100"; ALT_M="48.0"
            SATS=9
            sim_thr="$TEST_CRUISE_THROTTLE_PCT"; sim_arm="Arm"
            ;;
        5)  # посадка почти в точке старта
            LAT="59.934290"; LON="30.335110"; ALT_M="0.2"
            SATS=7
            sim_thr=0; sim_arm="Disarm"
            ;;
    esac

    # ручной газ (клавиши +/-) перекрывает сценарий симуляции
    if [ "$MANUAL_THROTTLE" -eq 0 ]; then
        THROTTLE_PCT="$sim_thr"
        ARM_STATE="$sim_arm"
    fi

    SPEED_KMH="$(calc_test_speed_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
    CURRENT_A="$(calc_test_current_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
    update_test_battery_from_current "$CURRENT_A" "$INTERVAL"
}

# === 11. ЦВЕТОВЫЕ ФУНКЦИИ ===============================================
# Каждая возвращает ANSI-код цвета по значению показателя.

# Заряд: <=20% красный, <=40% жёлтый, выше зелёный
color_battery() {
    local pct="$1"
    if [ "$pct" -le 20 ]; then
        printf "%b" "$RED"
    elif [ "$pct" -le 40 ]; then
        printf "%b" "$YELLOW"
    else
        printf "%b" "$GREEN"
    fi
}

# Спутники: <=2 красный, <=5 жёлтый, выше зелёный
color_sats() {
    local s="$1"
    if [ "$s" -le 2 ]; then
        printf "%b" "$RED"
    elif [ "$s" -le 5 ]; then
        printf "%b" "$YELLOW"
    else
        printf "%b" "$GREEN"
    fi
}

# Скорость + примечание одним вызовом awk: возврат «цвет<TAB>примечание»
color_speed_note() {
    awk -v sp="$1" -v warn="$SPEED_WARN_KMH" -v crit="$SPEED_CRIT_KMH" \
        -v w="$WHITE" -v y="$YELLOW" -v r="$RED" '
    BEGIN {
        if (sp >= crit)      printf "%s\t(Макс.)", r
        else if (sp >= warn) printf "%s\t(Близко к макс.)", y
        else                 printf "%s", w
    }'
}

# Дистанция до дома + примечание одним вызовом awk: «цвет<TAB>примечание»
color_home_note() {
    awk -v d="$1" -v g="$GREEN" -v w="$WHITE" -v r="$RED" '
    BEGIN {
        if (d < 100.0)       printf "%s\t(База)", g
        else if (d < 1000.0) printf "%s", w
        else                 printf "%s\t(Риск невозврата)", r
    }'
}

# Общий путь: до 1 км белый, дальше красный
color_total_dist() {
    local d="$1"
    awk -v d="$d" -v w="$WHITE" -v r="$RED" '
    BEGIN {
        if (d <= 1000.0) printf "%s", w
        else printf "%s", r
    }'
}

# Аптайм: <10 мин белый, 10-20 мин жёлтый, дольше красный
color_uptime() {
    local sec="$1"
    if [ "$sec" -lt 600 ]; then
        printf "%b" "$WHITE"
    elif [ "$sec" -le 1200 ]; then
        printf "%b" "$YELLOW"
    else
        printf "%b" "$RED"
    fi
}

# Статус двигателей: Arm зелёный, Disarm красный
color_arm() {
    if [ "$1" = "Arm" ]; then
        printf "%b" "$GREEN"
    else
        printf "%b" "$RED"
    fi
}

# === 12. ФОРМАТИРОВАНИЕ =================================================

# Аптайм в формате чч:мм:сс
format_uptime() {
    local sec="$1"
    local h=$((sec / 3600))
    local m=$(((sec % 3600) / 60))
    local s=$((sec % 60))
    printf "%02d:%02d:%02d" "$h" "$m" "$s"
}

# Повтор символа N раз (для рамок таблицы)
repeat_char() {
    local ch="$1"
    local count="$2"
    local out=""
    local i=0
    while [ "$i" -lt "$count" ]; do
        out="${out}${ch}"
        i=$((i + 1))
    done
    printf "%s" "$out"
}

# Обрезка и выравнивание текста до заданной ширины (чистый bash, без python3 —
# раньше здесь на каждый вызов стартовал интерпретатор, что тормозило Galaxy A12).
# Ограничение: ширина считается посимвольно (кириллица верна, CJK/эмодзи — нет).
fit_cell_text() {
    local s="$1" w="$2"
    if [ "${#s}" -gt "$w" ]; then
        s="${s:0:$((w - 1))}…"
    fi
    printf "%s%*s" "$s" "$((w - ${#s}))" ""
}

# === 13. ОТРИСОВКА ТАБЛИЦЫ ==============================================

# Полная строка таблицы: | подпись | значение | (значение можно покрасить)
print_table_row() {
    local label="$1"
    local value="$2"
    local val_color="${3:-}"
    local c1 c2
    c1="$(fit_cell_text "$label" "$TABLE_COL1_W")"
    c2="$(fit_cell_text "$value" "$TABLE_COL2_W")"
    if [ -n "$val_color" ]; then
        printf "| %s | %b%s%b |\n" "$c1" "$val_color" "$c2" "$RESET"
    else
        printf "| %s | %s |\n" "$c1" "$c2"
    fi
}

# Обновление одной ячейки значений без перерисовки всей таблицы
# (курсор ставится в нужную строку/колонку, значение затирается и печатается заново)
update_table_value_cell() {
    local row_idx="$1"
    local value="$2"
    local val_color="${3:-}"
    local target_row=$((TABLE_VAL_START_ROW + row_idx))
    local val_col=$((TABLE_COL1_W + 6))
    local c2
    c2="$(fit_cell_text "$value" "$TABLE_COL2_W")"
    if [ -n "$val_color" ]; then
        printf "\033[%d;%dH%b%s%b" "$target_row" "$val_col" "$val_color" "$c2" "$RESET"
    else
        printf "\033[%d;%dH%s" "$target_row" "$val_col" "$c2"
    fi
}

# Одноразовая отрисовка каркаса: шапка с комплектацией, строки-подписи, команды
draw_table_skeleton() {
    local total_w=$((TABLE_COL1_W + TABLE_COL2_W + 7))
    local border_eq border_dash sep_c1 sep_c2
    border_eq="$(repeat_char "=" "$total_w")"
    border_dash="$(repeat_char "-" "$total_w")"
    sep_c1="$(repeat_char "-" $((TABLE_COL1_W + 2)))"
    sep_c2="$(repeat_char "-" $((TABLE_COL2_W + 2)))"

    # очистка экрана и курсор в левый верхний угол
    printf "\033[2J\033[H"
    printf "%b%s%b\n" "$CYAN" "$border_eq" "$RESET"
    # строка-заголовок зависит от режима; в тесте на одну строку больше,
    # поэтому все значения сдвигаются вниз, а индексы пересчитываются здесь
    if [ "$MODE" = "test" ]; then
        printf "%b  Тестовый режим | drone_ctrl_v%s | %s%b\n" "$BOLD" "$SCRIPT_VERSION" "$FC_MODEL" "$RESET"
        printf "  Скорость (тест): крейсерская %s км/ч (%s%% газа) | макс. %s км/ч (100%%)\n" "$TEST_CRUISE_SPEED_KMH" "$TEST_CRUISE_THROTTLE_PCT" "$TEST_MAX_SPEED_KMH"
        TABLE_VAL_START_ROW=9
        TABLE_STATUS_ROW=23
    else
        printf "%b  Рабочий режим USB-OTG (%s) | drone_ctrl_v%s | %s%b\n" "$BOLD" "$ACTIVE_PORT" "$SCRIPT_VERSION" "$FC_MODEL" "$RESET"
        TABLE_VAL_START_ROW=8
        TABLE_STATUS_ROW=22
    fi
    printf "  Рама: %s | ВМГ: %s | ESC: %s\n" "$AIRFRAME" "$MOTORS" "$ESC_MODEL"
    printf "  GPS: %s | АКБ: %s | BEC: %s\n" "$GPS_MODEL" "$BATTERY_SPEC" "$BEC_SPEC"
    printf "%b%s%b\n" "$CYAN" "$border_eq" "$RESET"
    print_table_row "Параметр" "Значение"
    printf "|%s|%s|\n" "$sep_c1" "$sep_c2"
    # 12 строк значений: индексы 0..11 (см. update_table_value_cell)
    print_table_row "Дата" ""
    print_table_row "Время (чч:мм:сс)" ""
    print_table_row "Время работы" ""
    print_table_row "Координаты (Lat, Lon)" ""
    print_table_row "Высота (м)" ""
    print_table_row "Скорость (км/ч)" ""
    print_table_row "От точки взлета (м)" ""
    print_table_row "Общее расстояние (м)" ""
    print_table_row "Спутники (Matek M10Q)" ""
    print_table_row "Заряд АКБ (4S 5300mAh)" ""
    print_table_row "Газ / Ток (GOOLRC 45A)" ""
    print_table_row "Статус двигателей" ""
    printf "%b%s%b\n" "$CYAN" "$border_dash" "$RESET"
    printf "Команды: [a] Arm | [d] Disarm | [+] Газ +5%% | [-] Газ -5%% | [r] Авто | [e] Экспорт CSV | [q] Выход\n"

    TABLE_FRAME_DRAWN=1
}

# Добавление записи телеметрии в BlackBox.log
append_log_record() {
    local cur_date="$1"
    local cur_time="$2"
    local up_s="$3"
    local up_fmt="$4"
    local home_d="$5"
    local tot_d="$6"

    printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n" \
        "$cur_date" "$cur_time" "$up_s" "$up_fmt" \
        "$LAT" "$LON" "$ALT_M" "$SPEED_KMH" "$home_d" "$tot_d" \
        "$SATS" "$BATT_PCT" "$VOLTAGE_V" "$CURRENT_A" \
        "$THROTTLE_PCT" "$ARM_STATE" "$MODE" >> "$LOG_FILE"
}

# Обновление всех ячеек значений на уже нарисованной таблице
render_table() {
    local cur_date="$1"
    local cur_time="$2"
    local up_s="$3"
    local up_fmt="$4"
    local home_d="$5"
    local tot_d="$6"

    local c_batt c_sats c_speed c_home c_tot c_up c_arm
    c_batt="$(color_battery "$BATT_PCT")"
    c_sats="$(color_sats "$SATS")"
    c_speed="$(color_speed_note "$SPEED_KMH" | cut -f1)"
    c_home="$(color_home_note "$home_d" | cut -f1)"
    c_tot="$(color_total_dist "$tot_d")"
    c_up="$(color_uptime "$up_s")"
    c_arm="$(color_arm "$ARM_STATE")"

    # примечания берём из тех же awk-вызовов (второй столбец), без отдельных awk
    local speed_note home_note
    speed_note="$(color_speed_note "$SPEED_KMH" | cut -f2)"
    home_note="$(color_home_note "$home_d" | cut -f2)"

    if [ "$TABLE_FRAME_DRAWN" -eq 0 ]; then
        draw_table_skeleton
    fi

    update_table_value_cell 0 "$cur_date"
    update_table_value_cell 1 "$cur_time"
    update_table_value_cell 2 "$up_fmt" "$c_up"
    update_table_value_cell 3 "$LAT, $LON"
    update_table_value_cell 4 "$ALT_M"
    update_table_value_cell 5 "${SPEED_KMH}${speed_note}" "$c_speed"
    update_table_value_cell 6 "${home_d}${home_note}" "$c_home"
    update_table_value_cell 7 "$tot_d" "$c_tot"
    update_table_value_cell 8 "$SATS" "$c_sats"
    update_table_value_cell 9 "${BATT_PCT}% (${VOLTAGE_V} В)" "$c_batt"
    update_table_value_cell 10 "${THROTTLE_PCT}% / ${CURRENT_A} А"
    update_table_value_cell 11 "$ARM_STATE" "$c_arm"
    # курсор на строку статуса — чтобы сообщения не ломали таблицу
    printf "\033[%d;1H" "$TABLE_STATUS_ROW"
}

# === 14. ИНТЕРАКТИВНОЕ УПРАВЛЕНИЕ =======================================

# Обработка одной клавиши с таймаутом INTERVAL
# В live-режиме a/d/+/-/r игнорируются: реальный газ управляется с пульта,
# а телеметрия всё равно перезаписывает эти значения на следующем тике.
handle_interactive_key() {
    local key=""
    # сливаем буфер ввода: накопившиеся нажатия не должны «выстреливать» позже
    while read -r -t 0.001 -n 1 _junk 2>/dev/null; do :; done
    if read -r -t "$INTERVAL" -n 1 key 2>/dev/null; then
        printf "\033[%d;1H\033[2K" "$TABLE_STATUS_ROW"
        case "$key" in
            a|A)
                if [ "$MODE" = "test" ]; then
                    MANUAL_THROTTLE=1
                    ARM_STATE="Arm"
                    if [ "$THROTTLE_PCT" -lt 10 ]; then
                        THROTTLE_PCT=10
                    fi
                    SPEED_KMH="$(calc_test_speed_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
                    CURRENT_A="$(calc_test_current_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
                fi
                ;;
            d|D)
                if [ "$MODE" = "test" ]; then
                    MANUAL_THROTTLE=1
                    ARM_STATE="Disarm"
                    THROTTLE_PCT=0
                    SPEED_KMH="0.0"
                    CURRENT_A="$BATT_IDLE_CURRENT_A"
                fi
                ;;
            +|"=")
                if [ "$MODE" = "test" ] && [ "$ARM_STATE" = "Arm" ]; then
                    MANUAL_THROTTLE=1
                    if [ "$THROTTLE_PCT" -lt 100 ]; then
                        THROTTLE_PCT=$((THROTTLE_PCT + 5))
                        if [ "$THROTTLE_PCT" -gt 100 ]; then
                            THROTTLE_PCT=100
                        fi
                    fi
                    SPEED_KMH="$(calc_test_speed_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
                    CURRENT_A="$(calc_test_current_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
                fi
                ;;
            -|"_")
                if [ "$MODE" = "test" ]; then
                    MANUAL_THROTTLE=1
                    if [ "$THROTTLE_PCT" -ge 5 ]; then
                        THROTTLE_PCT=$((THROTTLE_PCT - 5))
                    else
                        THROTTLE_PCT=0
                    fi
                    SPEED_KMH="$(calc_test_speed_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
                    CURRENT_A="$(calc_test_current_from_throttle "$THROTTLE_PCT" "$ARM_STATE")"
                fi
                ;;
            r|R)
                if [ "$MODE" = "test" ]; then
                    MANUAL_THROTTLE=0  # вернуть управление сценарию симуляции
                fi
                ;;
            e|E)
                export_log_to_csv "$LOG_FILE" "$CSV_FILE"
                printf "%bЭкспорт выполнен: %s%b\n" "$GREEN" "$CSV_FILE" "$RESET"
                ;;
            q|Q)
                export_log_to_csv "$LOG_FILE" "$CSV_FILE"
                printf "%bЗавершение работы. Лог сохранен в %s%b\n" "$GREEN" "$CSV_FILE" "$RESET"
                exit 0
                ;;
        esac
    fi
}

# === 15. ЗАВЕРШЕНИЕ И ГЛАВНЫЙ ЦИКЛ ======================================

# Обработчик сигналов: экспортировать CSV и выйти
cleanup_on_exit() {
    export_log_to_csv "$LOG_FILE" "$CSV_FILE"
    exit 0
}

main() {
    parse_args "$@"
    ensure_dirs

    # режим экспорта: один раз сконвертировать лог и выйти
    if [ "$MODE" = "export" ]; then
        export_log_to_csv "$LOG_FILE" "$EXPORT_TARGET"
        printf "%bЛог %s экспортирован в %s%b\n" "$GREEN" "$LOG_FILE" "$EXPORT_TARGET" "$RESET"
        exit 0
    fi

    # трап ставится ДО стартовых диалогов: Ctrl+C во время prompt_yes_no
    # не должен убивать скрипт без экспорта лога
    trap cleanup_on_exit INT TERM

    handle_otg_startup

    START_EPOCH="$(date +%s)"
    # лимит тиков для отладки: DRONE_MAX_TICKS=10 ограничит 10 циклов
    local max_ticks="${DRONE_MAX_TICKS:-0}"
    local tick=0

    while true; do
        tick=$((tick + 1))

        # в live-режиме проверяем порт на каждом тике: пропал — останавливаемся
        if [ "$MODE" = "live" ] && ! check_usb_otg; then
            stop_and_export_disconnected "USB-OTG отключен. Остановка и экспорт BlackBox.csv..."
        fi

        # источник данных: симуляция или реальный порт
        if [ "$MODE" = "test" ]; then
            read_telemetry_test
        else
            read_telemetry_live
        fi

        # точку взлёта фиксируем по первому тику, дальше от неё считаем дистанции
        if [ -z "$HOME_LAT" ] || [ -z "$HOME_LON" ]; then
            HOME_LAT="$LAT"
            HOME_LON="$LON"
            PREV_LAT="$LAT"
            PREV_LON="$LON"
        fi

        local home_dist step_dist
        home_dist="$(calc_haversine_m "$HOME_LAT" "$HOME_LON" "$LAT" "$LON")"
        step_dist="$(calc_haversine_m "$PREV_LAT" "$PREV_LON" "$LAT" "$LON")"
        TOTAL_DIST_M="$(awk -v t="$TOTAL_DIST_M" -v s="$step_dist" 'BEGIN { printf "%.1f", t + s }')"
        PREV_LAT="$LAT"
        PREV_LON="$LON"

        local now_epoch up_s up_fmt cur_date cur_time
        now_epoch="$(date +%s)"
        # в тесте можно подсунуть фейковый аптайм через DRONE_SIM_UPTIME_S
        if [ "$MODE" = "test" ] && [ -n "${DRONE_SIM_UPTIME_S:-}" ]; then
            up_s="$DRONE_SIM_UPTIME_S"
        else
            up_s=$((now_epoch - START_EPOCH))
        fi
        up_fmt="$(format_uptime "$up_s")"
        cur_date="$(date +%Y-%m-%d)"
        cur_time="$(date +%H:%M:%S)"

        append_log_record "$cur_date" "$cur_time" "$up_s" "$up_fmt" "$home_dist" "$TOTAL_DIST_M"
        render_table "$cur_date" "$cur_time" "$up_s" "$up_fmt" "$home_dist" "$TOTAL_DIST_M"

        # отладочный лимит циклов: экспортировать и выйти
        if [ "$max_ticks" -gt 0 ] && [ "$tick" -ge "$max_ticks" ]; then
            export_log_to_csv "$LOG_FILE" "$CSV_FILE"
            break
        fi

        handle_interactive_key
    done
}

main "$@"
