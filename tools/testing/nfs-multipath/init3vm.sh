#!/bin/sh
# NFS mchannel test on iSCSI-backed XFS, three VMs, run as PID 1.
# Started from init.sh when the kernel command line has nfsrole= and
# nfsiscsi=1 (see run3vm.sh).
#
# Roles and addresses, on four shared segments A-D (10.0.1-4.0/24):
#   server  .1  knfsd, iSCSI initiator; the LUN is reached over all four
#               paths, combined with dm-multipath, formatted XFS and
#               exported
#   client  .2  NFS client with mchannel,nconnect=N
#   target  .3  iSCSI target (tgtd); the LUN is a dm device on a loop
#               file, so the "disk" can be made slow or failing
# iSCSI and NFS share the server's NICs. run3vm.sh pulls cables with QEMU
# set_link on "@@CMD <vm> <a|b|c|d> <off|on>" and passes
# "@@CMD target disk <linear|delay MS|flakey UP DOWN>" to the target.
#
# nfsscen= picks the scenario (one per boot):
#   cpu      NIC pulls with every CPU of the server busy
#   reclaim  NIC pulls while the server is short of memory and an
#            allocator keeps grabbing and freeing most of it, so kswapd
#            falls behind and allocations go to direct reclaim
#   oom      NIC pulls while the server is out of memory (OOM killer)
#   disk     the target's disk gets slow, then very slow, then fails
#            intermittently, with one NIC pull while it is slow
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
IP=/usr/sbin/ip
arg() { sed -n "s/.*$1=\([^ ]*\).*/\1/p" /proc/cmdline; }
ROLE=$(arg nfsrole)
TESTS=$(arg nfstests); [ -n "$TESTS" ] || TESTS="3,4.0,4.1,4.2"
XOPTS=$(arg nfsopts); [ -n "$XOPTS" ] || XOPTS="timeo=50,retrans=1"
NCONN=$(arg nfsnconn); [ -n "$NCONN" ] || NCONN=4
SCEN=$(arg nfsscen); [ -n "$SCEN" ] || SCEN=cpu
MPOPTS="mchannel,nconnect=$NCONN,$XOPTS"
# nfsnconn=0: a plain single-connection mount, for comparison
[ "$NCONN" = 0 ] && MPOPTS="$XOPTS"
PATHS="a b c d"
IQN=iqn.2026-12.test:nfs-mchannel

log() { echo "### $(date +%s) $*"; }
cmd() { echo "@@CMD $*"; sleep 2; }
cmdq() { echo "@@CMD $*"; }
up() { cut -d' ' -f1 /proc/uptime; }
pathnum() { case $1 in a) echo 1 ;; b) echo 2 ;; c) echo 3 ;; d) echo 4 ;; esac; }
nic() {
	$IP -o link | awk -v m="$1" 'tolower($0) ~ m { sub(":", "", $2); print $2 }'
}

case $ROLE in
server)	H=1 ;;
client)	H=2 ;;
target)	H=3 ;;
esac
$IP link set lo up
for p in $PATHS; do
	d=$(nic "52:54:00:00:0$H:0$p")
	$IP addr add 10.0.$(pathnum $p).$H/24 dev $d
	$IP link set $d up
done
log "$ROLE: $(nproc) CPUs, $(awk '/MemTotal/ { print int($2 / 1024) }' /proc/meminfo) MB"

reachable() {	# reachable <host id>
	for p in $PATHS; do
		ping -c1 -W1 10.0.$(pathnum $p).$1 >/dev/null 2>&1 || return 1
	done
}
wait_for() {	# wait_for <host id>
	i=0
	until reachable $1; do
		i=$((i + 1))
		[ $i -lt 300 ] || { log "host .$1 unreachable"; poweroff -f; }
		sleep 1
	done
}

# busy loops on every CPU
hogs_start() {
	for i in $(seq $(nproc)); do (while :; do :; done) & done
}
mem_avail() { awk '/MemAvailable/ { print int($2 / 1024) }' /proc/meminfo; }
mem_fill() {
	mkdir -p /hog
	mount -t tmpfs -o size=100% hog /hog
	n=$(($(mem_avail) - $1))
	[ $n -gt 0 ] && dd if=/dev/zero of=/hog/fill bs=1M count=$n 2>/dev/null
}
vmstat_sum() {	# allocation stalls, direct and kswapd scans, OOM kills
	awk '/^allocstall/ { s += $2 } /^pgscan_direct/ { d += $2 }
		/^pgscan_kswapd/ { k += $2 } /^compact_stall/ { c += $2 }
		/^oom_kill/ { o = $2 }
		END { printf "allocstall=%d pgscan_direct=%d pgscan_kswapd=%d compact_stall=%d oom_kill=%d", s, d, k, c, o }' /proc/vmstat
}

# ---------------------------------------------------------------- target
if [ "$ROLE" = target ]; then
	mkdir -p /tmp/disk
	mount -t tmpfs -o size=900m disk /tmp/disk
	dd if=/dev/zero of=/tmp/disk/img bs=1M count=768 2>/dev/null
	losetup /dev/loop0 /tmp/disk/img
	SZ=$(blockdev --getsz /dev/loop0)
	echo "0 $SZ linear /dev/loop0 0" | dmsetup create disk
	tgtd -f > /tmp/tgtd.log 2>&1 &
	sleep 2
	tgtadm --lld iscsi --op new --mode target --tid 1 -T $IQN
	dmsetup mknodes disk
	tgtadm --lld iscsi --op new --mode logicalunit --tid 1 --lun 1 -b /dev/mapper/disk ||
		{ ls -l /dev/mapper; cat /tmp/tgtd.log; }
	tgtadm --lld iscsi --op bind --mode target --tid 1 -I ALL
	log "target ready: $IQN, $((SZ / 2048)) MB"
	# disk commands from the host, on the second serial port
	stty -F /dev/ttyS1 raw -echo 2>/dev/null
	while read -r what a1 a2 < /dev/ttyS1; do
		case $what in
		linear)	t="0 $SZ linear /dev/loop0 0" ;;
		delay)	t="0 $SZ delay /dev/loop0 0 $a1" ;;
		flakey)	t="0 $SZ flakey /dev/loop0 0 $a1 $a2" ;;
		*)	continue ;;
		esac
		dmsetup suspend --noflush disk && echo "$t" | dmsetup load disk && dmsetup resume disk
		log "target: disk is now $what $a1 $a2 ($(dmsetup table disk))"
	done
fi

# ---------------------------------------------------------------- server
if [ "$ROLE" = server ]; then
	wait_for 3
	mkdir -p /etc/iscsi /var/lib/iscsi /run/lock/iscsi
	echo "InitiatorName=iqn.2026-12.test:server" > /etc/iscsi/initiatorname.iscsi
	cat > /etc/iscsi/iscsid.conf <<EOT
node.startup = manual
node.session.timeo.replacement_timeout = 5
node.conn[0].timeo.noop_out_interval = 5
node.conn[0].timeo.noop_out_timeout = 5
node.session.initial_login_retry_max = 8
EOT
	iscsid -f > /tmp/iscsid.log 2>&1 &
	sleep 2
	for p in $PATHS; do
		iscsiadm -m discovery -t st -p 10.0.$(pathnum $p).3 >/dev/null
	done
	iscsiadm -m node -T $IQN -l >/dev/null
	i=0
	while [ $(ls -d /sys/block/sd* 2>/dev/null | wc -l) -lt 4 ] && [ $i -lt 60 ]; do
		sleep 1
		i=$((i + 1))
		# log in again on portals whose first attempt failed
		[ $((i % 10)) = 0 ] && iscsiadm -m node -T $IQN -l >/dev/null 2>&1
	done
	DEVS=
	for s in /sys/block/sd*; do
		DEVS="$DEVS $(cat $s/dev)"
	done
	n=$(echo $DEVS | wc -w)
	SZ=$(blockdev --getsz /dev/$(ls /sys/block | grep sd | head -1))
	T="0 $SZ multipath 1 queue_if_no_path 0 1 1 round-robin 0 $n 1"
	for d in $DEVS; do T="$T $d 100"; done
	echo "$T" | dmsetup create mp
	dmsetup mknodes mp
	log "server: iSCSI sessions=$(iscsiadm -m session | wc -l), dm-multipath paths=$n"
	# what multipathd's path checker would do: reinstate paths that work
	(while :; do
		sleep 5
		for d in $DEVS; do
			dmsetup status mp | grep -q " $d F " || continue
			b=$(basename $(readlink /sys/dev/block/$d))
			timeout 3 dd if=/dev/$b of=/dev/null bs=4k count=1 iflag=direct 2>/dev/null &&
				dmsetup message mp 0 reinstate_path $d
		done
	done) &
	# only the features a 4.19 kernel knows
	mkfs.xfs -q -f -m bigtime=0,inobtcount=0,reflink=0,rmapbt=0 -i nrext64=0 /dev/mapper/mp
	mkdir -p /export
	mount -t xfs /dev/mapper/mp /export
	grep -q " /export xfs " /proc/mounts || log "server: FAIL: /export is not on XFS over iSCSI"
	chmod 777 /export
	mount -t nfsd nfsd /proc/fs/nfsd
	mount -t rpc_pipefs rpc_pipefs /var/lib/nfs/rpc_pipefs 2>/dev/null
	rpcbind -w
	sleep 1
	echo "/export *(rw,no_root_squash,insecure,no_subtree_check,fsid=0)" > /etc/exports
	exportfs -ra
	rpc.mountd -p 20048
	echo 15 > /proc/fs/nfsd/nfsv4leasetime
	echo 15 > /proc/fs/nfsd/nfsv4gracetime
	rpc.nfsd 8
	log "server ready, export $(awk '$2 == "/export" { print $1, $3 }' /proc/mounts), multipath_addrs: $(cat /proc/fs/nfsd/multipath_addrs)"
	case $SCEN in
	cpu)	hogs_start
		log "server: $(nproc) busy loops" ;;
	reclaim)
		# wake kswapd late, so that it falls behind
		echo 1 > /proc/sys/vm/watermark_scale_factor
		echo 8192 > /proc/sys/vm/min_free_kbytes
		echo 1 > /proc/sys/vm/overcommit_memory
		mem_fill 1024
		(while :; do memcycle 900; done) &
		# keep the page cache turning over, so that kswapd has work
		(while :; do cat /dev/mapper/mp > /dev/null; done) &
		log "server: memcycle 900 MB, MemAvailable=$(mem_avail)MB" ;;
	oom)	mem_fill 48
		(while :; do
			sh -c 'echo 1000 > /proc/self/oom_score_adj; exec /bin/memhog'
			sleep 1
		done) &
		log "server: memhog started" ;;
	esac
	# report what happens on the server every 10s
	(while :; do
		sleep 10
		log "server: MemAvailable=$(mem_avail)MB $(vmstat_sum)" \
			"dm=$(dmsetup status mp | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[AF]$/) s = s $i; print s }')" \
			"xfs_shutdown=$(dmesg | grep -c -i 'shutting down filesystem')"
	done) &
	dmesg -n 4
	while :; do sleep 60; done
fi

# ---------------------------------------------------------------- client
wait_for 1
# wait for the server (iSCSI login, mkfs, nfsd), then its grace period
i=0
until nfsmnt 10.0.1.1:/export /mnt nfs "vers=3,proto=tcp,mountproto=tcp,nolock,port=2049,mountport=20048,addr=10.0.1.1,mountaddr=10.0.1.1,soft,timeo=20,retrans=1" 2>/dev/null; do
	i=$((i + 1))
	[ $i -lt 60 ] || { log "server not serving NFS"; poweroff -f; }
	sleep 5
done
umount /mnt
sleep 20
log "network up"
xprt_count() { grep -c "xprt:" /proc/self/mountstats; }

writer() {
	i=0
	while [ -f /tmp/run ]; do
		if dd if=/dev/urandom of=/mnt/w$((i % 4)) bs=64k count=8 conv=fsync 2>/dev/null; then
			echo "$(date +%s) $i $(up)" >> /tmp/progress
		else
			echo "$(date +%s) ERR $(up)" >> /tmp/progress
		fi
		i=$((i + 1))
	done
}
gap_up() {
	awk -v s=$1 -v e=$2 '$2 != "ERR" {
		if ($3 <= s) { p = $3; next }
		if ($3 > e) exit
		if (p != "" && $3 - p > g) g = $3 - p
		p = $3
	} END { printf "%.2fs", g }' /tmp/progress
}
errs_up() { awk -v s=$1 -v e=$2 '$2 == "ERR" && $3 >= s && $3 <= e { n++ } END { print n + 0 }' /tmp/progress; }
ktime() { dmesg | grep -- "$1" | tail -1 | sed 's/^\[ *\([0-9.]*\)\].*/\1/'; }
detect() {
	dmesg | awk -v s=$1 '/offline, failing over/ {
		match($0, /[0-9]+\.[0-9]+/); t = substr($0, RSTART, RLENGTH) + 0
		if (t >= s) { printf "%.2fs", t - s; f = 1; exit }
	} END { if (!f) print "none" }'
}
offlines() {	# "offline" messages after kernel time $1
	dmesg | awk -v s=$1 '/offline, failing over/ {
		match($0, /[0-9]+\.[0-9]+/); if (substr($0, RSTART, RLENGTH) + 0 >= s) n++
	} END { print n + 0 }'
}
online() {
	if grep -q "xprt-state" /proc/self/mountstats; then
		log "v$ver $1: path still offline after recovery: FAIL"
	else
		log "v$ver $1: all paths online after recovery, xprts=$(xprt_count): PASS"
	fi
}

# pull_set <label> <hold> <vm:path>...: pull cables, measure, restore
pull_set() {
	label=$1 hold=$2
	shift 2
	PULLED="$*"
	sleep 10
	U=$(up)
	base=$(gap_up $(awk -v u=$U 'BEGIN { print u - 10 }') $U)
	echo "mchannel-test: pull v$ver $label" > /dev/kmsg
	U0=$(up)
	K0=$(ktime "mchannel-test: pull v$ver $label")
	for x in $PULLED; do cmdq $(echo $x | tr ':' ' ') off; done
	sleep $hold
	U1=$(up)
	log "v$ver $label: NFS path offline after $(detect $K0), longest write pause $(gap_up $U0 $U1)" \
		"(normal $base), write errors $(errs_up $U0 $U1)"
	for x in $PULLED; do cmdq $(echo $x | tr ':' ' ') on; done
	sleep 30
	online "$label"
}

pulls() {
	pull_set "server NIC b (NFS and iSCSI)" 30 server:b
	pull_set "target NIC c (iSCSI only)" 30 target:c
	pull_set "client NIC a (NFS only)" 30 client:a
	pull_set "server NICs a+b+c (NFS and iSCSI)" 30 server:a server:b server:c
}

# disk <label> <hold> <table args...>: change the target disk, measure
disk() {
	label=$1 hold=$2
	shift 2
	U0=$(up)
	echo "mchannel-test: disk v$ver $label" > /dev/kmsg
	K0=$(ktime "mchannel-test: disk v$ver $label")
	cmd target disk "$@"
	sleep $hold
	U1=$(up)
	log "v$ver disk $label: longest write pause $(gap_up $U0 $U1), writes $(awk -v s=$U0 -v e=$U1 '$2 != "ERR" && $3 >= s && $3 <= e { n++ } END { print n + 0 }' /tmp/progress)," \
		"write errors $(errs_up $U0 $U1), NFS paths taken offline $(offlines $K0)"
}

sc_disk() {
	disk "slow (200 ms per I/O)" 40 delay 200
	pull_set "server NIC b while the disk is slow" 30 server:b
	disk "very slow (2 s per I/O)" 60 delay 2000
	disk "failing (I/O errors 1 s out of every 4)" 40 flakey 3 1
	disk "back to normal" 30 linear
}

run_test() {
	ver=$1
	case $ver in
	3)	type=nfs; src=10.0.1.1:/export
		opts="vers=3,proto=tcp,mountproto=tcp,nolock,port=2049,mountport=20048,addr=10.0.1.1,mountaddr=10.0.1.1" ;;
	*)	type=nfs4; src=10.0.1.1:/
		opts="vers=$ver,addr=10.0.1.1,clientaddr=10.0.1.2" ;;
	esac
	log "===== NFS v$ver ====="
	dmesg -c >/dev/null
	if ! nfsmnt $src /mnt $type "$opts,$MPOPTS"; then
		log "v$ver mchannel mount: FAIL"
		return
	fi
	log "v$ver mchannel mount ($MPOPTS): xprts=$(xprt_count) (expect $((4 * NCONN)))"
	rm -f /tmp/progress; touch /tmp/run
	writer &
	WPID=$!
	sleep 10
	case $SCEN in
	disk)	sc_disk ;;
	*)	pulls ;;
	esac
	rm -f /tmp/run
	i=0
	while kill -0 $WPID 2>/dev/null && [ $i -lt 120 ]; do
		sleep 1
		i=$((i + 1))
	done
	if kill -0 $WPID 2>/dev/null; then
		log "v$ver writer hung for 120s after the last event, RPC tasks:"
		mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null
		cat /sys/kernel/debug/sunrpc/rpc_clnt/*/tasks | head -20 | sed 's/^/    /'
		kill -9 $WPID; pkill -9 dd
		wait $WPID
	fi
	log "v$ver write errors: $(grep -c ERR /tmp/progress), writes: $(grep -v -c ERR /tmp/progress)"
	sync
	c1=$(sha1sum /mnt/w0 | cut -d' ' -f1)
	umount /mnt
	nfsmnt $src /mnt $type "$opts"
	c2=$(sha1sum /mnt/w0 2>/dev/null | cut -d' ' -f1)
	[ -n "$c1" ] && [ "$c1" = "$c2" ] && log "v$ver data check: PASS" || log "v$ver data check: FAIL ($c1 vs $c2)"
	rm -f /mnt/w?
	dmesg | grep -E "NFS:|nfs:|BUG|WARNING|INFO: task" | grep -v "added path" | sed 's/^/    /' | tail -12
	umount /mnt || umount -f /mnt
}

for v in $(echo $TESTS | tr ',' ' '); do
	run_test $v
done
log "ALL DONE"
poweroff -f
