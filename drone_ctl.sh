#!/usr/bin/env bash
# Интерактивное управление силовой установкой и логирование телеметрии
# Конфигурация: Mark 4 7" | BrotherHobby 2806.5 1300KV | GOOLRC 45A BLHeli_S
# ПК: MicoAir405v2 | GPS: Matek M10Q-5883 | Борт: Galaxy A12 (Android 13, Termux без root)

set -u

LOG_FILE="${LOG_FILE:-BlackBox.log}"
CELLS="${CELLS:-6}"                  # Количество банок GNB LiHV (4 или 6)
LINK_MODE="${LINK_MODE:-udp}"        # udp | file | sim
UDP_HOST="${UDP_HOST:-127.0.0.1}"
UDP_PORT="${UDP_PORT:-14550}"
SERIAL_DEV="${SERIAL_DEV:-/dev/ttyACM0}"
POLL_INTERVAL="${POLL_INTERVAL:-0.5}"

# Пороги LiHV (4.35 В макс, 3.50 В предупреждение, 3.30 В крит.)
WARN_VOLT=$(awk -v c="$CELLS" 'BEGIN { printf "%.2f", c * 3.50 }')
CRIT_VOLT=$(awk -v c="$CELLS" 'BEGIN { printf "%.2f", c * 3.30 }')

# Состояние силовой установки (значения PWM/DShot в диапазоне 1000..2000)
M1=1000; M2=1000; M3=1000; M4=1000
ARMED=0
THROTTLE=1000
HOME_LAT=""
HOME_LON=""
LOGGER_PID=""
CMD_FIFO="$(mktemp -u "${TMPDIR:-/tmp}/drone_cmd.XXXXXX")"
mkfifo "$CMD_FIFO"

cleanup() {
    # При выходе всегда сбрасываем газ в минимум и останавливаем фоновый логгер
    M1=1000; M2=1000; M3=1000; M4=1000; THROTTLE=1000; ARMED=0
    send_motor_frame "$M1" "$M2" "$M3" "$M4" 2>/dev/null || true
    if [[ -n "$LOGGER_PID" ]] && kill -0 "$LOGGER_PID" 2>/dev/null; then
        kill "$LOGGER_PID" 2>/dev/null || true
        wait "$LOGGER_PID" 2>/dev/null || true
    fi
    rm -f "$CMD_FIFO"
}
trap cleanup EXIT INT TERM

# Формирование и отправка кадра MSP v1 ($M< len cmd payload checksum)
send_msp() {
    local cmd="$1"
    shift
    local payload_hex
    payload_hex=$(python3 - "$cmd" "$@" <<'PY'
import struct, sys
cmd = int(sys.argv[1])
vals = [int(x) for x in sys.argv[2:]]
payload = struct.pack('<' + 'H' * len(vals), *vals) if vals else b''
length = len(payload)
chk = length ^ cmd
for b in payload:
    chk ^= b
frame = b'$M<' + bytes([length, cmd]) + payload + bytes([chk])
sys.stdout.buffer.write(frame)
PY
)
    case "$LINK_MODE" in
        udp)
            printf '%s' "$payload_hex" | socat -u - "UDP:${UDP_HOST}:${UDP_PORT}" 2>/dev/null || true
            ;;
        file)
            [[ -w "$SERIAL_DEV" ]] && printf '%s' "$payload_hex" > "$SERIAL_DEV" 2>/dev/null || true
            ;;
        sim)
            :
            ;;
    esac
}

# MSP_SET_MOTOR (214): 4 мотора по 2 байта (1000..2000), остальные 4 канала = 1000
send_motor_frame() {
    send_msp 214 "$1" "$2" "$3" "$4" 1000 1000 1000 1000
}

# Расчет расстояния от точки взлета (формула гаверсинуса, метры)
calc_distance_m() {
    local lat1="$1" lon1="$2" lat2="$3" lon2="$4"
    awk -v lat1="$lat1" -v lon1="$lon1" -v lat2="$lat2" -v lon2="$lon2" '
    function rad(d) { return d * 3.141592653589793 / 180.0 }
    function asin(x) {
        if (x >= 1) return 1.5707963267948966
        if (x <= -1) return -1.5707963267948966
        return atan2(x, sqrt(1 - x * x))
    }
    BEGIN {
        R = 6371000.0
        dlat = rad(lat2 - lat1)
        dlon = rad(lon2 - lon1)
        a = sin(dlat/2)^2 + cos(rad(lat1)) * cos(rad(lat2)) * sin(dlon/2)^2
        c = 2 * asin(sqrt(a))
        printf "%.2f", R * c
    }'
}

# Чтение пакета телеметрии: возвращает "lat lon sats vbat curr alt_m"
# В режиме udp ожидает текстовую строку телеметрии от моста/парсера MSP/MAVLink
read_telemetry() {
    if [[ "$LINK_MODE" == "udp" ]]; then
        local line
        line=$(timeout 0.4 socat -u "UDP-RECV:${UDP_PORT}" - 2>/dev/null | head -n1)
        if [[ -n "$line" ]]; then
            echo "$line"
            return
        fi
    fi
    # Резервная/тестовая генерация (режим sim или нет ответа от ПК)
    awk -v t="$(date +%s)" -v thr="$THROTTLE" -v c="$CELLS" '
    BEGIN {
        lat = 55.755800 + sin(t / 30.0) * 0.00015
        lon = 37.617300 + cos(t / 30.0) * 0.00020
        sats = 14
        load = (thr - 1000) / 1000.0
        vbat = c * 4.28 - load * (c * 0.25)
        curr = 0.8 + load * 38.0
        alt  = load * 12.0
        printf "%.6f %.6f %d %.2f %.2f %.1f\n", lat, lon, sats, vbat, curr, alt
    }'
}

# Фоновая запись в BlackBox.log с момента запуска и до выключения
start_logger() {
    if [[ ! -s "$LOG_FILE" ]]; then
        echo "# date time lat lon dist_home_m sats vbat_V curr_A alt_m armed throttle m1 m2 m3 m4 status" > "$LOG_FILE"
    fi
    (
        local h_lat="" h_lon=""
        while true; do
            local now_date now_time raw lat lon sats vbat curr alt dist status
            now_date="$(date '+%Y-%m-%d')"
            now_time="$(date '+%H:%M:%S')"
            raw="$(read_telemetry)"
            read -r lat lon sats vbat curr alt <<< "$raw"

            # Фиксируем точку взлета при первом уверенном приеме (>= 6 спутников)
            if [[ -z "$h_lat" && "${sats:-0}" -ge 6 ]]; then
                h_lat="$lat"
                h_lon="$lon"
            fi

            if [[ -n "$h_lat" && -n "$h_lon" ]]; then
                dist="$(calc_distance_m "$h_lat" "$h_lon" "$lat" "$lon")"
            else
                dist="0.00"
            fi

            status="OK"
            if awk -v v="$vbat" -v cr="$CRIT_VOLT" 'BEGIN { exit !(v <= cr) }'; then
                status="CRIT_BAT"
            elif awk -v v="$vbat" -v wr="$WARN_VOLT" 'BEGIN { exit !(v <= wr) }'; then
                status="LOW_BAT"
            fi

            # Подхватываем актуальные значения моторов, если были обновлены
            if [[ -r "${TMPDIR:-/tmp}/drone_state.env" ]]; then
                # shellcheck disable=SC1090
                source "${TMPDIR:-/tmp}/drone_state.env"
            fi

            printf '%s %s %s %s %s %s %s %s %s %d %d %d %d %d %d %s\n' \
                "$now_date" "$now_time" "$lat" "$lon" "$dist" "$sats" \
                "$vbat" "$curr" "$alt" "$ARMED" "$THROTTLE" \
                "$M1" "$M2" "$M3" "$M4" "$status" >> "$LOG_FILE"

            sleep "$POLL_INTERVAL"
        done
    ) &
    LOGGER_PID=$!
}

save_state() {
    cat > "${TMPDIR:-/tmp}/drone_state.env" <<EOF
ARMED=$ARMED
THROTTLE=$THROTTLE
M1=$M1
M2=$M2
M3=$M3
M4=$M4
EOF
}

# Экспорт BlackBox.log в отдельный CSV-файл
export_csv() {
    local out_csv="${1:-BlackBox_$(date '+%Y%m%d_%H%M%S').csv}"
    if [[ ! -f "$LOG_FILE" ]]; then
        echo "Файл лога $LOG_FILE не найден." >&2
        return 1
    fi
    awk '
    BEGIN {
        OFS = ","
        print "date,time,lat,lon,dist_home_m,sats,vbat_V,curr_A,alt_m,armed,throttle,m1,m2,m3,m4,status"
    }
    !/^#/ && NF >= 16 {
        print $1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16
    }' "$LOG_FILE" > "$out_csv"
    echo "Экспорт завершен: $out_csv"
}

# Прямой вызов экспорта из командной строки: ./drone_ctl.sh export [файл.csv]
if [[ "${1:-}" == "export" ]]; then
    export_csv "${2:-}"
    exit 0
fi

save_state
start_logger

# Интерактивное меню управления силовой установкой
while true; do
    clear 2>/dev/null || true
    echo "=== Mark 4 7\" | MicoAir405v2 | BrotherHobby 2806.5 1300KV ==="
    echo "Режим связи: $LINK_MODE | Лог: $LOG_FILE (PID логгера: $LOGGER_PID)"
    echo "ARM: $ARMED | Общий газ: $THROTTLE | Моторы M1..M4: $M1 $M2 $M3 $M4"
    echo "Последняя запись лога:"
    tail -n 1 "$LOG_FILE" 2>/dev/null || true
    echo "-----------------------------------------------------------"
    echo "  1) ARM (разблокировать управление моторами)"
    echo "  2) DISARM / Аварийный СТОП (все моторы -> 1000)"
    echo "  3) Задать общий газ (1000..2000)"
    echo "  4) Тест отдельного мотора (1..4, обороты 1000..1500)"
    echo "  5) Шаг газа +50 / 6) Шаг газа -50"
    echo "  7) Экспортировать $LOG_FILE в *.csv"
    echo "  q) Выход (с автоматическим сбросом газа)"
    read -r -p "Выбор: " choice

    case "$choice" in
        1)
            ARMED=1
            save_state
            ;;
        2)
            ARMED=0; THROTTLE=1000
            M1=1000; M2=1000; M3=1000; M4=1000
            save_state
            send_motor_frame "$M1" "$M2" "$M3" "$M4"
            ;;
        3)
            if [[ "$ARMED" -ne 1 ]]; then
                echo "Сначала выполните ARM (пункт 1)."
                sleep 1
                continue
            fi
            read -r -p "Введите газ (1000..2000): " val
            if [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1000 && val <= 2000 )); then
                THROTTLE="$val"
                M1="$val"; M2="$val"; M3="$val"; M4="$val"
                save_state
                send_motor_frame "$M1" "$M2" "$M3" "$M4"
            fi
            ;;
        4)
            if [[ "$ARMED" -ne 1 ]]; then
                echo "Сначала выполните ARM (пункт 1)."
                sleep 1
                continue
            fi
            read -r -p "Номер мотора (1-4): " mnum
            read -r -p "Значение (1000..1500, без пропеллеров!): " mval
            if [[ "$mnum" =~ ^[1-4]$ && "$mval" =~ ^[0-9]+$ ]] && (( mval >= 1000 && mval <= 1500 )); then
                case "$mnum" in
                    1) M1="$mval" ;;
                    2) M2="$mval" ;;
                    3) M3="$mval" ;;
                    4) M4="$mval" ;;
                esac
                save_state
                send_motor_frame "$M1" "$M2" "$M3" "$M4"
            fi
            ;;
        5)
            if [[ "$ARMED" -eq 1 ]] && (( THROTTLE + 50 <= 2000 )); then
                THROTTLE=$((THROTTLE + 50))
                M1="$THROTTLE"; M2="$THROTTLE"; M3="$THROTTLE"; M4="$THROTTLE"
                save_state
                send_motor_frame "$M1" "$M2" "$M3" "$M4"
            fi
            ;;
        6)
            if (( THROTTLE - 50 >= 1000 )); then
                THROTTLE=$((THROTTLE - 50))
                M1="$THROTTLE"; M2="$THROTTLE"; M3="$THROTTLE"; M4="$THROTTLE"
                save_state
                send_motor_frame "$M1" "$M2" "$M3" "$M4"
            fi
            ;;
        7)
            read -r -p "Имя CSV (Enter — авто по дате): " csv_name
            export_csv "$csv_name"
            sleep 1.5
            ;;
        q|Q)
            break
            ;;
