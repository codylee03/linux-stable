#!/bin/bash
# usage: run2vm.sh <bzImage> <tests> <logprefix> [mount options] [scenarios]
#   Boots a server VM and a client VM, each with a virtio-net NIC (path A)
#   and an e1000 NIC (path B), joined by QEMU socket netdevs, and carries
#   out the client's "@@CMD <vm> <a|b> <off|on>" requests with the QEMU
#   monitor command set_link. Logs: <logprefix>-server.txt, -client.txt.
#   Scenarios: see init2vm.sh (basic, allfail, flap, load, mem, switch).
#   Environment: NICS=4 adds a second virtio-net NIC (path C) and an e1000e NIC
#   (path D) to each VM; NCONN=N sets nconnect (default 2); VSPEED sets
#   the link speed of the virtio-net NICs in Mbit/s (default 1000, the
#   speed of the e1000 and e1000e NICs).
D=$(cd "$(dirname "$0")" && pwd)
K=$1 TESTS=$2 L=$3 OPTS=${4:-timeo=50,retrans=1} SCEN=${5:-basic}
T=$(mktemp -d)
NICS=${NICS:-2} NCONN=${NCONN:-2} VSPEED=${VSPEED:-1000}
PA=$((20000 + RANDOM % 20000))
MODELS="virtio-net-pci e1000 virtio-net-pci e1000e"

vm() {	# vm <role> <host id> <listen|connect> <logfile>
	local how=$3 i=0 p nets=
	for p in a b c d; do
		[ $i -lt $NICS ] || break
		i=$((i + 1))
		nets="$nets -netdev socket,id=$p,$how=127.0.0.1:$((PA + i - 1))"
		m=$(echo $MODELS | cut -d' ' -f$i)
		[ $m = virtio-net-pci ] && m="$m,speed=$VSPEED,duplex=full"
		nets="$nets -device $m,netdev=$p,mac=52:54:00:00:0$2:0$p"
	done
	qemu-system-x86_64 -accel tcg,thread=multi -m 1536 -smp 2 -kernel $K \
	  -initrd $D/initramfs.cpio.gz \
	  -append "console=ttyS0 panic=-1 nfsrole=$1 nfstests=$TESTS nfsopts=$OPTS nfsscen=$SCEN nfsnics=$NICS nfsnconn=$NCONN" \
	  $nets \
	  -qmp unix:$T/$1.qmp,server,nowait \
	  -nographic -no-reboot > $4 2>&1 &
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

vm server 1 listen $L-server.txt
SPID=$!
sleep 2
vm client 2 connect $L-client.txt
CPID=$!

# act on the client's requests until it powers off (or 90 minutes pass)
deadline=$((SECONDS + 5400))
tail -n +1 -F $L-client.txt 2>/dev/null | while read -r line; do
	case $line in
	*"@@CMD "*)
		line=$(echo "${line#*@@CMD }" | tr -d '\r')
		set -- $line
		echo "### host $(date +%s) set_link $1 $2 $3" >> $L-client.txt.host
		qmp $1 $2 $3 >> $L-client.txt.host 2>&1 ;;
	*"ALL DONE"*|*"reboot: Power down"*)
		break ;;
	esac
done &
TPID=$!
while kill -0 $CPID 2>/dev/null && [ $SECONDS -lt $deadline ]; do
	sleep 5
done
kill $CPID $SPID $TPID 2>/dev/null
pkill -P $TPID 2>/dev/null
wait 2>/dev/null
rm -rf $T
