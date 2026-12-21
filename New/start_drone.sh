#!/data/data/com.termux/files/usr/bin/bash
termux-wake-lock
sleep 5
cd ~/drone_sys || exit
./drone_ctl_11-v4.sh --auto
