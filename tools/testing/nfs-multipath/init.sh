#!/bin/sh
# NFS multipath / NIC failover test, run as PID 1 inside QEMU.
#
# Server: the root network namespace (knfsd), addresses 10.0.1.1 + 10.0.2.1.
# Client: network namespace "c", addresses 10.0.1.2 + 10.0.2.2.
# Path A is veth vs1<->vc1, path B is vs2<->vc2. A "cable pull" on path A
# is simulated by taking the server-side end (vs1) down: the client-side
# end loses carrier but keeps its routes, so in-flight requests just hang
# until the RPC layer notices, as with a real cable or switch failure.
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev 2>/dev/null
mount -t tmpfs tmp /tmp
mount -t tmpfs export /export
mount -t tmpfs run /run
mkdir -p /run/rpcbind /var/lib/nfs/v4recovery /run/netns
echo 4 > /proc/sys/kernel/printk
# two-VM test with emulated NICs (run2vm.sh)
# three-VM test with an iSCSI-backed export (run3vm.sh)
grep -q nfsiscsi=1 /proc/cmdline && exec /bin/sh /init3vm.sh
grep -q nfsrole= /proc/cmdline && exec /bin/sh /init2vm.sh
TESTS=$(sed -n 's/.*nfstests=\([^ ]*\).*/\1/p' /proc/cmdline)
[ -n "$TESTS" ] || TESTS="3,4.0,4.1,4.2"
# Mount options of the mchannel mount: nfsopts= replaces the default
# timeo/retrans part, e.g. nfsopts=timeo=600,retrans=2
XOPTS=$(sed -n 's/.*nfsopts=\([^ ]*\).*/\1/p' /proc/cmdline)
[ -n "$XOPTS" ] || XOPTS="timeo=50,retrans=1"
MPOPTS="mchannel,nconnect=2,$XOPTS"

log() { echo "### $(date +%s) $*"; }

# --- network ---
/usr/sbin/ip link set lo up
unshare -n sleep 1000000 &
CPID=$!
sleep 1
C="nsenter -t $CPID -n"
$C /usr/sbin/ip link set lo up
for i in 1 2; do
	/usr/sbin/ip link add vs$i type veth peer name vc$i
	/usr/sbin/ip link set vc$i netns $CPID
	/usr/sbin/ip addr add 10.0.$i.1/24 dev vs$i
	/usr/sbin/ip link set vs$i up
	$C /usr/sbin/ip addr add 10.0.$i.2/24 dev vc$i
	$C /usr/sbin/ip link set vc$i up
done
sleep 2
$C /bin/ping -c1 -W2 10.0.1.1 >/dev/null && $C /bin/ping -c1 -W2 10.0.2.1 >/dev/null && log "network up"

# --- server ---
mount -t nfsd nfsd /proc/fs/nfsd
mount -t rpc_pipefs rpc_pipefs /var/lib/nfs/rpc_pipefs 2>/dev/null
rpcbind -w 2>&1
exportfs -ra 2>&1
rpc.mountd -p 20048 2>&1
echo 15 > /proc/fs/nfsd/nfsv4leasetime 2>/dev/null
echo 15 > /proc/fs/nfsd/nfsv4gracetime 2>/dev/null
rpc.nfsd 8 2>&1
log "nfsd multipath_addrs: $(cat /proc/fs/nfsd/multipath_addrs)"
sleep 16	# let the grace period end

xprt_count() {
	grep -c "xprt:" /proc/self/mountstats
}

writer() {
	i=0
	while [ -f /tmp/run ]; do
		if dd if=/dev/urandom of=/mnt/w$((i % 4)) bs=64k count=8 conv=fsync 2>/dev/null; then
			echo "$(date +%s) $i" >> /tmp/progress
		else
			echo "$(date +%s) ERR" >> /tmp/progress
		fi
		i=$((i + 1))
	done
}

max_gap() {
	# max gap between successful writes, between $1 and $2 (epoch secs)
	awk -v s=$1 -v e=$2 '$2 != "ERR" && $1 >= s && $1 <= e { if (p && $1 - p > g) g = $1 - p; p = $1; n++ }
		END { printf "writes=%d max_gap=%ds\n", n, g }' /tmp/progress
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

	# 1. regression: a plain mount still works
	if $C nfsmnt $src /mnt $type "$opts" ; then
		echo plain > /mnt/plain && [ "$(cat /export/plain)" = plain ] && \
			log "v$ver plain mount: PASS (xprts=$(xprt_count))" || log "v$ver plain mount: FAIL io"
		umount /mnt
	else
		log "v$ver plain mount: FAIL"
	fi

	# 2. mchannel mount: discovery + nconnect
	dmesg -c >/dev/null
	if ! $C nfsmnt $src /mnt $type "$opts,$MPOPTS"; then
		log "v$ver mchannel mount: FAIL"
		return
	fi
	echo hello > /mnt/hello
	n=$(xprt_count)
	log "v$ver mchannel mount ($MPOPTS): xprts=$n (expect 4)"
	grep "xprt:" /proc/self/mountstats | awk '{print "    " $0}' | cut -c1-60
	dmesg | grep -E "NFS:|RPC:" | sed 's/^/    /'

	# 3. I/O while path A fails and recovers
	rm -f /tmp/progress; touch /tmp/run
	writer &
	WPID=$!
	sleep 10
	T0=$(date +%s)
	log "v$ver pulling path A (vs1 down)"
	/usr/sbin/ip link set vs1 down
	sleep 45
	T1=$(date +%s)
	log "v$ver during failure: $(max_gap $T0 $T1)"
	grep -B2 "xprt-state" /proc/self/mountstats | grep -E "xprt:|xprt-state" | awk '{print "    " $1, $2, $3, $4, $5}'

	if [ "$ver" = 4.1 ] || [ "$ver" = 4.2 ]; then
		# 4. callback (delegation recall) with the session's first
		#    connection dead: the back channel must move to path B
		echo deleg > /mnt/deleg
		sh -c 'exec 3</mnt/deleg; cat <&3 >/dev/null; sleep 60' &
		HPID=$!
		sleep 3
		grep -i deleg /proc/locks | sed 's/^/    locks: /'
		S=$(date +%s)
		echo server-write >> /export/deleg
		E=$(date +%s)
		log "v$ver delegation recall over surviving path took $((E - S))s (lease-break limit 45s)"
		kill $HPID 2>/dev/null
	fi

	log "v$ver restoring path A (vs1 up)"
	/usr/sbin/ip link set vs1 up
	sleep 30
	T2=$(date +%s)
	log "v$ver after recovery: $(max_gap $T1 $T2)"
	rm -f /tmp/run
	wait $WPID
	errs=$(grep -c ERR /tmp/progress)
	log "v$ver write errors: $errs"
	if grep -q "xprt-state" /proc/self/mountstats; then
		log "v$ver path A still offline after recovery: FAIL"
	else
		log "v$ver all paths online after recovery: PASS"
	fi
	# data check
	sync
	c1=$(sha1sum /mnt/w0 | cut -d' ' -f1)
	echo 3 > /proc/sys/vm/drop_caches
	c2=$(sha1sum /export/w0 | cut -d' ' -f1)
	[ "$c1" = "$c2" ] && log "v$ver data check: PASS" || log "v$ver data check: FAIL"
	dmesg | grep -E "NFS:|RPC:|nfs:|NFSD" | sed 's/^/    /' | tail -20
	umount /mnt || umount -f /mnt
	rm -f /export/*
}

for v in $(echo $TESTS | tr ',' ' '); do
	run_test $v
done

log "ALL DONE"
poweroff -f
