#!/bin/bash
# usage: run3vm.sh <bzImage> <tests> <logprefix> [mount options] [scenario]
#   Boots an iSCSI target VM, an NFS server VM and an NFS client VM (see
#   init3vm.sh) on four shared segments, QEMU multicast socket netdevs,
#   one per path (NICs: virtio-net, e1000, virtio-net, e1000e). Carries
#   out the client's requests:
#     "@@CMD <vm> <a|b|c|d> <off|on>"   QEMU monitor command set_link
#     "@@CMD target disk <args>"        line to the target's ttyS1
#   Logs: <logprefix>-{target,server,client}.txt.
#   Environment: SRV_CPUS (default 2), SRV_MEM (MB, default 6144),
#   NCONN (nconnect, default 4).
D=$(cd "$(dirname "$0")" && pwd)
K=$1 TESTS=$2 L=$3 OPTS=${4:-timeo=50,retrans=1} SCEN=${5:-cpu}
SRV_CPUS=${SRV_CPUS:-2} SRV_MEM=${SRV_MEM:-6144} NCONN=${NCONN:-4}
T=$(mktemp -d)
PA=$((20000 + RANDOM % 20000))
MODELS="virtio-net-pci e1000 virtio-net-pci e1000e"

vm() {	# vm <role> <host id> <cpus> <MB> <logfile> [extra args]
	local role=$1 id=$2 cpus=$3 mem=$4 log=$5 i=0 p nets=
	shift 5
	for p in a b c d; do
		i=$((i + 1))
		nets="$nets -netdev socket,id=$p,mcast=230.0.0.1:$((PA + i - 1)),localaddr=127.0.0.1"
		m=$(echo $MODELS | cut -d' ' -f$i)
		[ $m = virtio-net-pci ] && m="$m,speed=1000,duplex=full"
		nets="$nets -device $m,netdev=$p,mac=52:54:00:00:0$id:0$p"
	done
	qemu-system-x86_64 -accel tcg,thread=multi -m $mem -smp $cpus -kernel $K \
	  -initrd $D/initramfs.cpio.gz \
	  -append "console=ttyS0 panic=-1 nfsiscsi=1 nfsrole=$role nfstests=$TESTS nfsopts=$OPTS nfsscen=$SCEN nfsnconn=$NCONN" \
	  $nets "$@" \
	  -qmp unix:$T/$role.qmp,server,nowait \
	  -nographic -no-reboot > $log 2>&1 &
}

qmp() {	# qmp <vm> <netdev> <on|off>
	local up=true
	[ $3 = off ] && up=false
	python3 - $T/$1.qmp $2 $up <<'EOF'
import json, socket, sys
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
f = s.makefile('rw')
f.readline()
for c in ({"execute": "qmp_capabilities"},
          {"execute": "set_link", "arguments": {"name": sys.argv[2], "up": sys.argv[3] == "true"}}):
    f.write(json.dumps(c) + "\n"); f.flush()
    while True:
        r = json.loads(f.readline())
        if "event" not in r:
            break
    if "error" in r:
        print("qmp error:", r["error"]); sys.exit(1)
EOF
}

ctl() {	# ctl <line>: to the target's second serial port
	python3 - $T/target.ctl "$*" <<'EOF'
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
s.sendall((sys.argv[2] + "\n").encode())
time.sleep(1)	# QEMU drops what it has not read yet when we hang up
s.close()
EOF
}

vm target 3 1 1536 $L-target.txt -serial mon:stdio -serial unix:$T/target.ctl,server,nowait
TPID=$!
sleep 2
vm server 1 $SRV_CPUS $SRV_MEM $L-server.txt
SPID=$!
sleep 2
vm client 2 1 1536 $L-client.txt
CPID=$!

# act on the client's requests until it powers off (or 3 hours pass)
deadline=$((SECONDS + 10800))
tail -n +1 -F $L-client.txt 2>/dev/null | while read -r line; do
	case $line in
	*"@@CMD "*)
		line=$(echo "${line#*@@CMD }" | tr -d '\r')
		set -- $line
		echo "### host $(date +%s) $line" >> $L-client.txt.host
		if [ "$2" = disk ]; then
			shift 2
			ctl "$*" >> $L-client.txt.host 2>&1
		else
			qmp $1 $2 $3 >> $L-client.txt.host 2>&1
		fi ;;
	*"ALL DONE"*|*"reboot: Power down"*)
		break ;;
	esac
done &
WPID=$!
while kill -0 $CPID 2>/dev/null && [ $SECONDS -lt $deadline ]; do
	sleep 5
done
kill $CPID $SPID $TPID $WPID 2>/dev/null
pkill -P $WPID 2>/dev/null
wait 2>/dev/null
rm -rf $T
