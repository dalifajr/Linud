#!/bin/sh
# Jalankan skrip ini di dalam ALPINE INSTALLER (login SSH sebagai user 'administrator')
# apabila instalasi berhenti dengan error di tahap: ***** ADD DRIVERS: INTEL NIC *****.

set -eu

echo ">>> Mengecek pemanggilan add_driver_intel_nic di /trans.sh..."
grep -n "add_driver_intel_nic" /trans.sh || true

echo ">>> Men-skip pemanggilan add_driver_intel_nic (driver e1000 sudah inbox di Windows 11)..."
sudo -n sed -i 's/^[[:space:]]*add_driver_intel_nic$/            : # skip add_driver_intel_nic/' /trans.sh

echo ">>> Verifikasi hasil patch:"
grep -n -C 2 "add_driver_intel_nic" /trans.sh

echo ">>> Menjalankan ulang /trans.sh..."
exec sudo -n /trans.sh
