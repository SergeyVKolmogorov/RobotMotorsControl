# RobotMotorsControl

Терминальная панель телеметрии FPV-дрона **drone_ctrl_10v8.sh** и мост телеметрии
**msp_bridge.py** (протокол MSP v1, Betaflight / INAV).

Проект рассчитан на два сценария работы:

- **Linux-компьютер / ноутбук** — прямое чтение телеметрии с полётного контроллера
  через `/dev/ttyACM*` или `/dev/ttyUSB*`;
- **Android-смартфон в Termux (без root)** — чтение через `termux-usb`, мост
  сам перезапускается с передачей файлового дескриптора устройства.

## Состав репозитория

| Файл | Назначение |
|---|---|
| `drone_ctrl_10v8.sh` | Терминальная панель телеметрии: live / test / export |
| `msp_bridge.py` | Мост MSP v1 между полётным контроллером и bash-скриптом |
| `requirements.txt` | Python-зависимости моста (pyserial) |
| `.gitignore` | Исключает логи BlackBox и служебные файлы |
| `LICENSE` | Лицензия MIT |

## Комплект оборудования

| Компонент | Модель |
|---|---|
| Рама | Mark4 V3 Pro 13" (Ural) |
| Моторы | D2216 KV880 + GemFan 8040-3 9" |
| ESC | GOOLRC 45A BLHeli_S |
| Полётный контроллер | MicoAir405v2 |
| GPS | Matek M10Q-5883 |
| АКБ | OVONIC LiPo 5300 мА·ч 14.8 В (4S) 110C XT60 |
| BEC | MatekSys Micro BEC 12S (6–60 В) |
| Терминал | Samsung Galaxy A12 (Android 13, Termux, без root) |

## Возможности

- **Live-режим** — чтение телеметрии с полётного контроллера напрямую с порта
  или через `msp_bridge.py` (10 полей: координаты, высота, скорость, спутники,
  заряд, напряжение, ток, газ, статус Arm/Disarm).
- **Тестовый режим** (`--test`) — 6-тактный сценарий полёта (взлёт → набор →
  максимальная высота → возврат → посадка) с симуляцией расхода АКБ,
  просадки напряжения и подсветкой порогов скорости.
- **Экспорт** (`--export`) — конвертация журнала `BlackBox.log` в `BlackBox.csv`
  (без комментариев и пустых строк).
- Цветовая индикация: заряд АКБ, спутники, скорость, дистанция до точки взлёта,
  аптайм, статус двигателей.
- Автоматическое сохранение лога и экспорт CSV при отключении USB-OTG, по Ctrl+C
  и при выходе (`q`).
- Горячие клавиши в тестовом режиме: Arm/Disarm, ручной газ ±5%, возврат к
  сценарию симуляции.

## Установка

### Linux

```bash
git clone https://github.com/SergeyVKolmogorov/RobotMotorsControl.git
cd RobotMotorsControl
sudo apt install python3 python3-serial   # только для live-режима через мост
chmod +x drone_ctrl_10v8.sh
./drone_ctrl_10v8.sh --test              # быстрая проверка без железа
./drone_ctrl_10v8.sh                     # live-режим
```

### Termux (Android, без root)

```bash
pkg update && pkg install git python coreutils termux-api
pip install pyserial
# разрешение на USB-устройство выдаётся по запросу termux-usb при первом запуске
git clone https://github.com/SergeyVKolmogorov/RobotMotorsControl.git
cd RobotMotorsControl
bash drone_ctrl_10v8.sh --test
```

> Примечание: `timeout` и `awk` входят в состав coreutils/gawk — на чистом
> Termux достаточно установленного по умолчанию busybox; при проблемах ставьте
> `pkg install coreutils gawk`.

## Запуск

```
bash drone_ctrl_10v8.sh [опции]

  --test                тестовый режим (симуляция телеметрии, шаг 2 с,
                        крейсерская 45 км/ч при 50% газа, макс. 65 км/ч)
  --export [FILE.csv]   экспорт BlackBox.log в CSV (по умолчанию BlackBox.csv)
  --log PATH            путь к BlackBox.log (по умолчанию ~/drone_ctl/BlackBox.log)
  --csv PATH            путь к BlackBox.csv (по умолчанию ~/drone_ctl/BlackBox.csv)
  -h, --help            справка
```

Переменные окружения: `DRONE_BASE_DIR`, `BLACKBOX_LOG`, `BLACKBOX_CSV`,
`DRONE_FORCE_OTG` (1 — принудительно указанный порт, 0 — отключить проверку),
`DRONE_SERIAL_PORT` (порт при `DRONE_FORCE_OTG=1`), `DRONE_MAX_TICKS` (лимит
циклов для отладки), `DRONE_SIM_UPTIME_S` (подмена аптайма в тесте).

### Горячие клавиши

| Клавиша | Действие |
|---|---|
| `a` | Arm (в тестовом режиме: фиксирует газ минимум на 10%) |
| `d` | Disarm (газ 0) |
| `+` / `-` | Газ ±5% (только тестовый режим, при Arm) |
| `r` | Вернуть управление сценарию симуляции |
| `e` | Экспорт BlackBox.csv без выхода |
| `q` | Сохранить лог, экспортировать CSV и выйти |

В live-режиме клавиши Arm/Disarm/газа игнорируются: реальный газ задаётся
с пульта, а телеметрия перезаписывает значения на следующем тике.

## Мост msp_bridge.py

Читает телеметрию по MSP v1 и печатает одну строку CSV из 10 полей:

```
LAT,LON,ALT_M,SATS,BATT_PCT,VOLTAGE_V,CURRENT_A,THROTTLE_PCT,ARM_STATE,SPEED_KMH
```

Используемые команды MSP: `MSP_RAW_GPS` (106), `MSP_ANALOG` (110), `MSP_RC` (105),
`MSP_STATUS` (101), `MSP_ATTITUDE` (108). Опрос каждой команды независим: если
одна не ответила, соответствующее поле остаётся нулевым — таблица не падает.

Запуск вручную (для отладки):

```bash
python3 msp_bridge.py --port /dev/ttyACM0            # один цикл опроса
python3 msp_bridge.py --port /dev/ttyACM0 --loop     # непрерывный вывод
```

На Android без root прямой доступ к `/dev/ttyACM*` закрыт — мост сам
перезапускается через `termux-usb -e`, который открывает устройство и передаёт
дескриптор процессу.

Внимание: единицы тока в `MSP_ANALOG` зависят от версии прошивки. Betaflight 4.x
отдаёт сантиамперы (множитель 0.01), старые версии — дециамперы (0.1). Если ток
завышен в 10 раз — поправьте множитель в `parse_analog`.

## Формат журнала

`BlackBox.log` — CSV с заголовком-комментарием:

```
date,time,uptime_s,uptime_fmt,lat,lon,alt_m,speed_kmh,home_dist_m,total_dist_m,sats,batt_pct,voltage_v,current_a,throttle_pct,arm_state,mode
```

Экспорт в `BlackBox.csv` убирает строку-заголовок-комментарий и пустые строки.
Путь взлёта фиксируется по первому тику, от него считаются дистанция до базы
(гаверсинус) и суммарный путь.

## Поиск неисправностей

| Симптом | Что проверить |
|---|---|
| «USB-OTG отключен» | Кабель OTG, разрешение USB в Termux (`termux-usb -l`) |
| Порт найден, но телеметрии нет | Скорость порта 115200, MSP включён в Betaflight/INAV, не занят ли порт BF Configurator |
| Ток завышен в 10 раз | Множитель в `parse_analog` (0.01 ↔ 0.1) |
| Экран «поломан» | Терминал должен поддерживать ANSI-коды (в Termux — стандартно) |

## Лицензия

MIT — см. [LICENSE](LICENSE).
