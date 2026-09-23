#!/usr/bin/env bash
# Run this on the KALI laptop (192.168.50.2).
# Reports CPU / RAM / GPU / VRAM and checks the link to the Windows laptop.
# Usage: bash 01-detect-hardware.sh [WINDOWS_IP]

set -uo pipefail

WIN_IP="${1:-192.168.50.1}"

line() { printf '%s\n' "----------------------------------------------------------"; }

echo "=========================================================="
echo " KALI NODE HARDWARE REPORT   ($(date))"
echo "=========================================================="

line
echo "HOST"
line
echo "hostname : $(hostname)"
echo "kernel   : $(uname -r)"
echo "distro   : $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")"

line
echo "CPU"
line
lscpu | grep -E '^(Model name|Socket|Thread|Core|CPU\(s\)):' || true

line
echo "MEMORY"
line
free -h

line
echo "GPU"
line
if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi --query-gpu=name,memory.total,memory.free,driver_version,compute_cap \
               --format=csv,noheader
    echo
    echo "CUDA toolkit (nvcc):"
    if command -v nvcc >/dev/null 2>&1; then
        nvcc --version | tail -2
    else
        echo "  NOT INSTALLED -- needed to build llama.cpp with CUDA."
        echo "  Install with: sudo apt install -y nvidia-cuda-toolkit"
    fi
else
    echo "nvidia-smi not found. Either no NVIDIA GPU or the driver is missing."
    echo "PCI display devices:"
    lspci 2>/dev/null | grep -Ei 'vga|3d|display' || echo "  (lspci unavailable)"
fi

line
echo "DISK SPACE (models are large)"
line
df -h "$HOME" | tail -1

line
echo "NETWORK"
line
ip -brief addr show | grep -v '^lo' || true
echo
echo "Reachability to Windows node ${WIN_IP}:"
if ping -c 3 -W 2 "$WIN_IP" >/dev/null 2>&1; then
    rtt=$(ping -c 5 -W 2 "$WIN_IP" | tail -1)
    echo "  OK  ${rtt}"
else
    echo "  UNREACHABLE. Check the cable/subnet, and that Windows Defender Firewall"
    echo "  allows ICMP (it blocks ping by default on 'Public' networks)."
fi

line
echo "LINK SPEED (this is your throughput ceiling for distributed inference)"
line
for i in $(ls /sys/class/net | grep -v '^lo$'); do
    sp=$(cat "/sys/class/net/$i/speed" 2>/dev/null || echo "n/a")
    op=$(cat "/sys/class/net/$i/operstate" 2>/dev/null || echo "n/a")
    echo "  $i: ${sp} Mb/s (state: ${op})"
done

line
echo "SUMMARY FOR SIZING"
line
RAM_GB=$(awk '/MemTotal/ {printf "%.0f", $2/1024/1024}' /proc/meminfo)
VRAM_MB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null \
          | awk '{s+=$1} END {printf "%d", s+0}')
[ -z "$VRAM_MB" ] && VRAM_MB=0
echo "  Kali RAM  : ${RAM_GB} GB"
echo "  Kali VRAM : $(( VRAM_MB / 1024 )) GB"
echo
echo "Send this output plus the Windows report back to size the model."
