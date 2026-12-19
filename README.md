# RobotMotorsControl

Russian

# Mark 4 7" Propulsion Control & BlackBox Logger (`drone_ctl.sh`)

Интерактивный Bash-скрипт для управления силовой установкой квадрокоптера и непрерывного логирования телеметрии в `BlackBox.log` в среде **Termux** на **Android 13 без root**.

## Аппаратная конфигурация

| Узел | Компонент |
| :--- | :--- |
| Рама | Mark 4 7" (H-форма) |
| Моторы | BrotherHobby LPD 2806.5 1300 KV |
| ESC | GOOLRC 45A BLHeli_S |
| Полетный контроллер | MicoAir405v2 (протокол MSP v1) |
| Бортовой компьютер | Samsung Galaxy A12 (Android 13 без root, Termux) |
| GPS-приемник | Matek M10Q-5883 |
| АКБ | GAONENG GNB 3000 мАч LiHV 120C |
| BEC | MATEKSYS Micro BEC 12S (6–60 В) |

## Возможности

- **Два режима связи по этапам испытаний**:
  - `STAGE=bench` (стенд): подключение по **USB OTG** через `termux-usb` (без root) или по **Wi-Fi (UDP)**.
  - `STAGE=flight` (тестовые полеты): разрешен только **Wi-Fi (UDP)**; при передаче другого `LINK_MODE` скрипт принудительно переключается на `wifi`, а помоторный тест блокируется.
- **Управление силовой установкой**: разблокировка (`ARM`), аварийный сброс (`DISARM` — все моторы в `1000`), общий газ (`1000..2000`), шаг `±50` и стендовый тест отдельного мотора (`1..4`, `1000..1500`) через кадры `MSP_SET_MOTOR` (`214`).
- **Опрос телеметрии MSP v1**: запросы `MSP_RAW_GPS` (`106`), `MSP_ANALOG` (`110`) и `MSP_ALTITUDE` (`109`).
- **Фоновое логирование в `BlackBox.log`**: запись с момента запуска до выхода (при выходе или получении `INT`/`TERM` моторы сбрасываются в `1000`). Точка взлета фиксируется при первом приеме `>= 6` спутников, расстояние до нее вычисляется по формуле гаверсинуса.
- **Контроль разряда LiHV**: предупреждение `LOW_BAT` при `3.50 В` на банку и критический статус `CRIT_BAT` при `3.30 В` на банку (число банок задается через `CELLS`).
- **Экспорт в CSV**: выгрузка `BlackBox.log` в отдельный файл `*.csv` из меню или отдельной командой в Bash.

## Установка в Termux

```bash
pkg update && pkg upgrade -y
pkg install -y bash coreutils gawk socat termux-api python
chmod +x drone_ctl.sh
```

Для работы по USB OTG установите приложение **Termux:API** из того же источника, что и Termux. Для автоматического запуска логгера при включении питания можно использовать **Termux:Boot** и добавить вызов скрипта в `~/.termux/boot/start_drone.sh`.

## Запуск

### Этап стенда (`bench`)

По USB OTG через `termux-usb` (скрипт сам найдет устройство, запросит разрешение Android и передаст `TERMUX_USB_FD`):

```bash
STAGE=bench LINK_MODE=usb CELLS=6 ./drone_ctl.sh
```

По Wi-Fi (UDP-мост на стороне полетного контроллера):

```bash
STAGE=bench LINK_MODE=wifi WIFI_IP=192.168.4.1 WIFI_PORT=14550 CELLS=6 ./drone_ctl.sh
```

Локальная проверка без подключенного контроллера (генерация тестовой телеметрии):

```bash
STAGE=bench LINK_MODE=sim CELLS=6 ./drone_ctl.sh
```

### Этап тестовых полетов (`flight`)

```bash
STAGE=flight LINK_MODE=wifi WIFI_IP=192.168.4.1 WIFI_PORT=14550 CELLS=6 ./drone_ctl.sh
```

## Переменные окружения

| Переменная | По умолчанию | Назначение |
| :--- | :--- | :--- |
| `LOG_FILE` | `BlackBox.log` | Путь к файлу журнала |
| `CELLS` | `6` | Количество банок АКБ LiHV (`4` или `6`) |
| `STAGE` | `flight` | Этап работы: `bench` или `flight` |
| `LINK_MODE` | `wifi` | Канал связи: `usb`, `wifi` или `sim` |
| `WIFI_IP` | `192.168.4.1` | IP-адрес Wi-Fi-моста |
| `WIFI_PORT` | `14550` | UDP-порт обмена MSP |
| `POLL_INTERVAL` | `0.5` | Интервал записи в лог, с |
| `USB_DEV` | автоопределение | Путь к USB-устройству для `termux-usb` |

## Формат `BlackBox.log` и экспорт в CSV

Каждая строка журнала содержит 17 полей, разделенных пробелом:

```text
date time lat lon dist_home_m sats vbat_V curr_A alt_m link armed throttle m1 m2 m3 m4 status
```

- `date` — дата в формате `YYYY-MM-DD`.
- `time` — время в формате `чч:мм:сс` (`HH:MM:SS`).
- `lat`, `lon` — широта и долгота от Matek M10Q-5883.
- `dist_home_m` — расчетное расстояние от точки взлета, м.
- `sats` — количество спутников.
- `vbat_V`, `curr_A`, `alt_m` — напряжение (В), ток (А) и высота (м).
- `link` — активный режим связи (`usb`, `wifi`, `sim`).
- `armed`, `throttle`, `m1..m4` — состояние разблокировки, общий газ и значения каналов моторов (`1000..2000`).
- `status` — `OK`, `LOW_BAT`, `CRIT_BAT` или `NO_LINK`.

Экспорт в CSV командой в Bash:

```bash
./drone_ctl.sh export flight_test_01.csv
```

Если имя файла не указано (`./drone_ctl.sh export`), создается файл `BlackBox_YYYYMMDD_HHMMSS.csv`.

## Меры безопасности

- Команда `MSP_SET_MOTOR` (`214`) напрямую задает значения каналов моторов в обход стабилизации полетного контроллера. Любые стендовые проверки выполняйте строго **со снятыми 7-дюймовыми пропеллерами**.
- Выход `MATEKSYS Micro BEC 12S` настройте на `5 В` перед подключением к питанию бортовой электроники.

English

## English Summary

`drone_ctl.sh` is an interactive Bash utility for controlling a **Mark 4 7"** quadcopter propulsion setup (`BrotherHobby LPD 2806.5 1300 KV`, `GOOLRC 45A BLHeli_S`, `MicoAir405v2`, `Matek M10Q-5883`, `GAONENG GNB 3000 mAh LiHV 120C`, `MATEKSYS Micro BEC 12S`) and logging telemetry to `BlackBox.log` inside **Termux on non-rooted Android 13** (`Samsung Galaxy A12`).

- **Link stages**: `STAGE=bench` supports **USB OTG** via `termux-usb` (no root) or **Wi-Fi (UDP)**; `STAGE=flight` enforces **Wi-Fi (UDP)** only and blocks individual motor testing.
- **MSP v1 control & telemetry**: sends `MSP_SET_MOTOR` (`214`) commands and polls `MSP_RAW_GPS` (`106`), `MSP_ANALOG` (`110`), and `MSP_ALTITUDE` (`109`). On exit (`EXIT`/`INT`/`TERM`), all motors reset to `1000`.
- **Logging & CSV export**: records date, `HH:MM:SS` time, coordinates, Haversine distance from the home point (locked at `>= 6` satellites), satellite count, LiHV voltage/current, altitude, link mode, motor values, and battery/link status (`OK`, `LOW_BAT`, `CRIT_BAT`, `NO_LINK`).

```bash
# Install dependencies in Termux
pkg install -y bash coreutils gawk socat termux-api python
chmod +x drone_ctl.sh

# Bench test over USB OTG or Wi-Fi
STAGE=bench LINK_MODE=usb CELLS=6 ./drone_ctl.sh
STAGE=bench LINK_MODE=wifi WIFI_IP=192.168.4.1 WIFI_PORT=14550 CELLS=6 ./drone_ctl.sh

# Flight test (Wi-Fi only)
STAGE=flight LINK_MODE=wifi WIFI_IP=192.168.4.1 WIFI_PORT=14550 CELLS=6 ./drone_ctl.sh

# Export BlackBox.log to CSV
./drone_ctl.sh export flight_test_01.csv
```

> **Safety**: `MSP_SET_MOTOR` (`214`) bypasses flight controller stabilization. Always remove the 7-inch propellers during bench tests.


