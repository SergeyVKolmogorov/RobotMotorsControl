#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
msp_bridge.py — мост телеметрии между полётным контроллером и drone_ctrl_10v8.sh

Назначение:
    Читает телеметрию с полётного контроллера (MicoAir405v2, прошивки
    Betaflight/INAV) по протоколу MSP v1 через последовательный порт
    и печатает ОДНУ строку CSV с 10 полями, которую ожидает bash-скрипт:

        LAT,LON,ALT_M,SATS,BATT_PCT,VOLTAGE_V,CURRENT_A,THROTTLE_PCT,ARM_STATE,SPEED_KMH

Вызов из drone_ctrl_10v8.sh:
    python3 ~/drone_ctl/msp_bridge.py --port /dev/ttyACM0
    (обёрнут в `timeout 1`, поэтому мост делает один цикл опроса и завершается;
     опционально можно запустить с --loop для непрерывного вывода строк)

Особенность Termux (Android, no-root):
    Обычный доступ к /dev/ttyACM* в Android закрыт. Мост сначала пробует
    открыть порт напрямую через pyserial; если не удалось и в системе есть
    termux-usb — перезапускает себя через `termux-usb -e`, который открывает
    устройство и передаёт файловый дескриптор процессу.

Зависимости:
    pip install pyserial
"""

# ============================================================
# БЛОК 1. Импорты и константы протокола MSP v1
# ============================================================
# MSP (MultiWii Serial Protocol) — стандартный протокол телеметрии
# Betaflight/INAV/Cleanflight. Кадр всегда выглядит так:
#   запрос:  $M< | длина | команда | контрольная сумма (XOR)
#   ответ:   $M> | длина | команда | payload | контрольная сумма (XOR)
# В XOR входит байт длины, байт команды и все байты payload.

import struct          # распаковка бинарных полей MSP
import time            # паузы между запросами
import sys             # stdout, argv
import argparse        # разбор аргументов командной строки

try:
    import serial      # pyserial — работа с COM/USB-портом
except ImportError:
    serial = None      # мост ещё сможет перезапуститься через termux-usb

# Заголовки кадров MSP v1
MSP_HEADER_REQ = b"$M<"   # начало запроса от хоста к FC
MSP_HEADER_RSP = b"$M>"   # начало ответа от FC к хосту
MSP_DIR_FROM_HOST = 0x3C  # '<' — запрос
MSP_DIR_TO_HOST = 0x3E    # '>' — ответ

# Номера команд MSP (Betaflight/INAV, совпадают с legacy-нумерацией)
MSP_STATUS = 101          # флаги полётных режимов (бит ARM), cycle time
MSP_RAW_GPS = 106         # fix, спутники, lat/lon (град * 1e7), высота, скорость
MSP_RC = 105              # значения RC-каналов (канал 3 = газ, 1000..2000)
MSP_ATTITUDE = 108        # крен/тангаж/рыскание в десятых долях градуса
MSP_ANALOG = 110          # напряжение (0.1 В), мАч, RSSI, ток

# ============================================================
# БЛОК 2. Класс MSPBridge — соединение и обмен кадрами
# ============================================================

class MSPBridge:
    """Устанавливает соединение с портом и реализует кадры MSP."""

    def __init__(self, port, baudrate=115200, timeout=0.5):
        # 115200 — стандартная скорость MSP у Betaflight/INAV
        self.port = port
        self.baudrate = baudrate
        self.timeout = timeout
        self.ser = None

    # --- 2.1. Соединение с портом ---
    def connect(self):
        if serial is None:
            return False
        try:
            self.ser = serial.Serial(
                port=self.port,
                baudrate=self.baudrate,
                bytesize=serial.EIGHTBITS,
                parity=serial.PARITY_NONE,
                stopbits=serial.STOPBITS_ONE,
                timeout=self.timeout,
            )
            self.ser.reset_input_buffer()   # сбрасываем мусор от прошлых сессий
            return True
        except Exception:
            return False

    def close(self):
        if self.ser:
            try:
                self.ser.close()
            except Exception:
                pass
            self.ser = None

    # --- 2.2. Отправка запроса ---
    def send_request(self, command):
        # Формируем кадр запроса: $M< + длина(0) + команда + CRC(команда)
        crc = 0 ^ command
        frame = MSP_HEADER_REQ + bytes([0, command, crc])
        try:
            self.ser.write(frame)
            self.ser.flush()
        except Exception:
            return None
        return self.read_response(command)

    # --- 2.3. Чтение и проверка ответа ---
    def read_response(self, want_cmd):
        # Ищем заголовок $M> с синхронизацией: если в потоке мусор,
        # пропускаем байты до совпадения заголовка.
        deadline = time.time() + self.timeout
        while time.time() < deadline:
            byte = self.ser.read(1)
            if not byte:
                return None
            if byte != b"$":
                continue
            # Прочитали '$' — ждём 'M', затем '>' или '<' (чужой кадр — пропускаем)
            second = self.ser.read(2)
            if second[0:1] != b"M":
                continue
            if second[1:2] == MSP_DIR_TO_HOST:
                break
            # '$M<' — кадр, отражённый назад; пропускаем
        else:
            return None

        length = self.ser.read(1)
        if len(length) != 1:
            return None
        length = length[0]

        cmd_and_payload = self.ser.read(1 + length)
        if len(cmd_and_payload) != 1 + length:
            return None
        cmd = cmd_and_payload[0]
        payload = cmd_and_payload[1:]

        crc = self.ser.read(1)
        if len(crc) != 1:
            return None

        # Проверка контрольной суммы: XOR длины, команды и payload
        calc = length ^ cmd
        for b in payload:
            calc ^= b
        if calc != crc[0] or cmd != want_cmd:
            return None

        return payload

# ============================================================
# БЛОК 3. Разбор payload'ов команд MSP
# ============================================================

class Telemetry:
    """Контейнер значений телеметрии. Заполняется из ответов MSP,
    при отсутствии ответа содержит безопасные нулевые значения."""

    def __init__(self):
        self.lat = 0.0          # градусы
        self.lon = 0.0
        self.alt_m = 0.0
        self.sats = 0
        self.speed_kmh = 0.0
        self.voltage_v = 0.0
        self.current_a = 0.0
        self.batt_pct = 0
        self.throttle_pct = 0
        self.arm_state = "Disarm"

    def as_csv_line(self):
        # Порядок полей жёстко согласован с read_telemetry_live
        # в drone_ctrl_10v8.sh (ожидаются ровно 10 полей).
        return "{},{},{},{},{},{:.2f},{:.2f},{},{},{}".format(
            self.lat, self.lon, self.alt_m, self.sats, self.batt_pct,
            self.voltage_v, self.current_a, self.throttle_pct,
            self.arm_state, self.speed_kmh)


def parse_gps(payload, t):
    # MSP_RAW_GPS: fixType(1) sats(1) lat(i32) lon(i32) alt(u16 м) speed(u16 см/с)
    # lat/lon приходят в градусах * 1e7 (1e7 = градус в единицах MSP)
    if len(payload) < 14:
        return
    fix_type, sats, lat, lon, alt, speed_cms = struct.unpack("<2BiiHH", payload[:14])
    t.sats = sats
    t.lat = lat / 1e7
    t.lon = lon / 1e7
    t.alt_m = alt
    # см/с -> км/ч: * 3.6 / 100
    t.speed_kmh = speed_cms * 0.036


def parse_attitude(payload, t):
    # MSP_ATTITUDE: roll(i16) pitch(i16) yaw(i16) — десятые доли градуса
    # Здесь не выводится в CSV, но поле оставлено для расширения скрипта
    if len(payload) < 6:
        return


def parse_analog(payload, t):
    # MSP_ANALOG: voltage(u16, 0.1 В) mahDrawn(u16) rssi(u16) amperage(u16)
    # Внимание: единицы amperage зависят от прошивки — Betaflight 4.x отдаёт
    # сантиамперы (0.01 А), старые версии — дециамперы (0.1 А). Если ток
    # кажется завышенным в 10 раз, поменяйте множитель.
    if len(payload) < 8:
        return
    voltage_raw, mah_drawn, rssi, amperage_raw = struct.unpack("<4H", payload[:8])
    t.voltage_v = voltage_raw / 10.0
    t.current_a = amperage_raw * 0.01
    # Процент заряда по напряжению (4S: 14.0..16.8 В). Простая линейная
    # оценка без учёта просадки под током — для индикации этого достаточно.
    per_cell = t.voltage_v / 4.0
    pct = (per_cell - 3.3) / (4.2 - 3.3) * 100.0
    t.batt_pct = max(0, min(100, int(pct + 0.5)))


def parse_rc(payload, t):
    # MSP_RC: 8 (или 16) каналов u16. Канал 3 (индекс 2) — газ, 1000..2000.
    if len(payload) < 6:
        return
    channels = struct.unpack("<%dH" % (len(payload) // 2), payload)
    if len(channels) > 2:
        thr_raw = channels[2]
        # от 1000 (0%) до 2000 (100%), обрезаем от выбросов
        t.throttle_pct = max(0, min(100, int((thr_raw - 1000) / 10.0)))


def parse_status(payload, t):
    # MSP_STATUS: cycleTime(u16) i2cErrors(u16) sensors(u32) flags(u32) ...
    # Флаги полётных режимов: бит ARM — обычно бит 0 (первый box в списке).
    if len(payload) < 10:
        return
    _, _, _, flags = struct.unpack("<HHII", payload[:10])
    t.arm_state = "Arm" if (flags & 1) else "Disarm"

# ============================================================
# БЛОК 4. Цикл опроса и вывод строки телеметрии
# ============================================================

def collect_telemetry(bridge):
    """Опрашивает FC и собирает значения в объект Telemetry.

    Каждая команда опрашивается независимо: если какая-то не ответила,
    соответствующее поле остаётся нулевым — скрипт получит все 10 полей
    и отрисует таблицу без падения."""
    t = Telemetry()
    t.arm_state = "Disarm"

    # Порядок опроса: GPS и питание — самое важное, поэтому первыми
    for parser, cmd in (
        (parse_gps, MSP_RAW_GPS),
        (parse_analog, MSP_ANALOG),
        (parse_rc, MSP_RC),
        (parse_status, MSP_STATUS),
        (parse_attitude, MSP_ATTITUDE),
    ):
        payload = bridge.send_request(cmd)
        if payload is not None:
            parser(payload, t)
        # небольшая пауза, чтобы не забивать буфер UART
        time.sleep(0.01)
    return t


def emit(t):
    # flush обязателен: скрипт читает строку через `head -n 1`,
    # без сброса буфера stdout строка может не успеть уйти до timeout 1
    sys.stdout.write(t.as_csv_line() + "\n")
    sys.stdout.flush()

# ============================================================
# БЛОК 5. Обход ограничения Android: termux-usb
# ============================================================

def try_termux_usb_reexec(port):
    """Если прямой доступ к порту запрещён (Android), перезапускаем мост
    через termux-usb -e: он открывает устройство и передаёт нам дескриптор."""
    import shutil, subprocess, os
    if shutil.which("termux-usb") is None:
        return False
    try:
        result = subprocess.run(
            ["termux-usb", "-l"], capture_output=True, text=True, timeout=5)
        devices = result.stdout.strip()
        if not devices or devices == "[]":
            return False
    except Exception:
        return False

    env = dict(os.environ, MSP_BRIDGE_FD="1")
    try:
        # -e выполняет текущий интерпретатор с устройством как fd
        proc = subprocess.run(
            ["termux-usb", "-e", "python3 " + " ".join(sys.argv), port],
            timeout=10, env=env)
        return proc.returncode == 0
    except Exception:
        return False

# ============================================================
# БЛОК 6. Разбор аргументов и точка входа
# ============================================================

def main():
    ap = argparse.ArgumentParser(
        description="MSP-мост телеметрии для drone_ctrl_10v8.sh")
    ap.add_argument("--port", required=True,
                    help="последовательный порт (например /dev/ttyACM0)")
    ap.add_argument("--baud", type=int, default=115200,
                    help="скорость порта (по умолчанию 115200)")
    ap.add_argument("--loop", action="store_true",
                    help="непрерывный вывод строк вместо одного цикла опроса")
    ap.add_argument("--interval", type=float, default=2.0,
                    help="интервал цикла в режиме --loop, сек")
    args = ap.parse_args()

    bridge = MSPBridge(args.port, args.baud)

    if not bridge.connect():
        # Прямой доступ не удался — типичная ситуация на Android без рута.
        # Пробуем termux-usb; если и он недоступен — выходим без вывода,
        # bash-скрипт воспримет это как отсутствие телеметрии.
        if try_termux_usb_reexec(args.port):
            return
        sys.stderr.write("msp_bridge: не удалось открыть порт %s\n" % args.port)
        sys.exit(1)

    try:
        while True:
            t = collect_telemetry(bridge)
            emit(t)
            if not args.loop:
                break
            time.sleep(args.interval)
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
