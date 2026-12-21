#!/usr/bin/env python3
"""
Внешний мост телеметрии MAVLink для MicoAir405v2 в Termux (Android 13 без root) и Linux.
"""

import json
import os
import sys


def write_telem(out_file, data):
    tmp = out_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, out_file)


def main():
    if len(sys.argv) < 2:
        sys.exit(1)

    target = sys.argv[1]
    out_file = sys.argv[2] if len(sys.argv) > 2 else os.environ.get("TELEM_PIPE", "/tmp/drone_telem.dat")

    try:
        from pymavlink import mavutil

        if target.isdigit():
            mav = mavutil.mavlink_connection(f"fd:{target}")
        elif os.path.exists(target):
            mav = mavutil.mavlink_connection(target, baud=115200)
        else:
            sys.exit(1)

        state = {
            "lat": 59.9343,
            "lon": 30.3351,
            "sats": 0,
            "volt": 16.8,
            "pct": 100,
            "arm": "DISARM",
            "thr": 1000,
        }

        while True:
            msg = mav.recv_match(blocking=True, timeout=1.0)
            if msg:
                mtype = msg.get_type()
                if mtype == "GPS_RAW_INT":
                    state["lat"] = msg.lat / 1e7
                    state["lon"] = msg.lon / 1e7
                    state["sats"] = msg.satellites_visible
                elif mtype == "SYS_STATUS":
                    state["volt"] = round(msg.voltage_battery / 1000.0, 2)
                    state["pct"] = msg.battery_remaining
                elif mtype == "HEARTBEAT":
                    armed = (msg.base_mode & mavutil.mavlink.MAV_MODE_FLAG_SAFETY_ARMED) != 0
                    state["arm"] = "ARM" if armed else "DISARM"
                elif mtype == "RC_CHANNELS":
                    state["thr"] = msg.chan3_raw
            write_telem(out_file, state)
    except Exception:
        sys.exit(1)


if __name__ == "__main__":
    main()
