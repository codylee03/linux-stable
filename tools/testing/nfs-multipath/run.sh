#!/bin/sh
# usage: run.sh <bzImage> <tests> <logfile> [mount options]
#   tests: comma separated NFS versions, e.g. 3,4.0,4.1,4.2
D=$(cd "$(dirname "$0")" && pwd)
timeout 1500 qemu-system-x86_64 -accel tcg,thread=multi -m 2048 -smp 4 -kernel $1 \
  -initrd $D/initramfs.cpio.gz \
  -append "console=ttyS0 panic=-1 nfstests=$2 nfsopts=${4:-timeo=50,retrans=1}" -nographic -no-reboot > $3 2>&1
