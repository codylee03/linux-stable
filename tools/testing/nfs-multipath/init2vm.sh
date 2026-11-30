#!/bin/sh
# NFS mchannel failover test with two VMs and emulated NICs, run as PID 1.
# Started from init.sh when the kernel command line has nfsrole=.
#
# Path A: virtio-net NICs, 10.0.1.0/24. Path B: e1000 NICs, 10.0.2.0/24.
# With nfsnics=4 also path C: virtio-net, 10.0.3.0/24, and path D: e1000e,
# 10.0.4.0/24. The server is .1 and the client .2 on each. The NICs are connected by
# QEMU socket netdevs, and run2vm.sh pulls a "cable" with the QEMU
# monitor command set_link when the client prints a line
#   @@CMD <server|client> <a|b|c|d> <off|on>
# Unlike veth, the guest driver sees a real carrier loss.
#
# nfsscen= picks the scenarios run under I/O for each NFS version
# (comma separated, default "basic"):
#   basic    pull one client cable, then one server cable, 45s each
#   allfail  cut every path at once and restore them; cut the paths one
#            after the other and bring back only one of them
#   flap     one path flaps repeatedly; then two paths flap in turn
#   load     basic, with every CPU of both VMs kept busy
#   mem      basic, with both VMs short of memory (tmpfs filled until
#            only a few tens of MB are available)
#   oom      switch, while both VMs are out of memory: a tmpfs fill
#            leaves about 32 MB and memhog, restarted whenever the OOM
#            killer stops it, takes the rest (the writer is exempt from
#            the OOM killer, memhog is its first choice)
#   discover path discovery: the server lists 8 addresses that the client
#            cannot reach (on its NIC A, so their speed is known) before
#            its real ones; all real paths must still be found
#   speed    path selection by link speed: with run2vm.sh VSPEED=10000
#            the virtio-net NICs (paths A and C) are faster than the
#            e1000/e1000e ones, and only A and C must be used
#   switch   RPC switchover timing: pull one client NIC, one server NIC,
#            and with 4 NICs two client NICs at once, then three server
#            NICs at once; report when the client takes the path offline
#            and the longest write pause, at 10 ms resolution
# nfsnconn= sets nconnect (default 2).
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
IP=/usr/sbin/ip
ROLE=$(sed -n 's/.*nfsrole=\([^ ]*\).*/\1/p' /proc/cmdline)
TESTS=$(sed -n 's/.*nfstests=\([^ ]*\).*/\1/p' /proc/cmdline)
[ -n "$TESTS" ] || TESTS="3,4.0,4.1,4.2"
# Mount options of the mchannel mount: nfsopts= replaces the default
# timeo/retrans part, e.g. nfsopts=timeo=600,retrans=2
XOPTS=$(sed -n 's/.*nfsopts=\([^ ]*\).*/\1/p' /proc/cmdline)
[ -n "$XOPTS" ] || XOPTS="timeo=50,retrans=1"
NICS=$(sed -n 's/.*nfsnics=\([^ ]*\).*/\1/p' /proc/cmdline)
[ -n "$NICS" ] || NICS=2
NCONN=$(sed -n 's/.*nfsnconn=\([^ ]*\).*/\1/p' /proc/cmdline)
[ -n "$NCONN" ] || NCONN=2
PATHS=$(echo a b c d | cut -d' ' -f1-$NICS)
MPOPTS="mchannel,nconnect=$NCONN,$XOPTS"
SCEN=$(sed -n 's/.*nfsscen=\([^ ]*\).*/\1/p' /proc/cmdline)
[ -n "$SCEN" ] || SCEN=basic
has() { case ",$SCEN," in *,$1,*) return 0 ;; esac; return 1; }

log() { echo "### $(date +%s) $*"; }
cmd() { echo "@@CMD $*"; sleep 2; }
cmdq() { echo "@@CMD $*"; }	# no wait, for quick sequences
now() { date +%s; }
up() { cut -d' ' -f1 /proc/uptime; }

# busy loops on every CPU
hogs_start() {
	HOGS=
	for i in $(seq $(nproc)); do
		(while :; do :; done) &
		HOGS="$HOGS $!"
	done
}
hogs_stop() { kill $HOGS 2>/dev/null; wait $HOGS 2>/dev/null; }

# fill a tmpfs (not reclaimable, no swap) until about $1 MB are available
mem_avail() { awk '/MemAvailable/ { print int($2 / 1024) }' /proc/meminfo; }
mem_fill() {
	mkdir -p /hog
	mount -t tmpfs -o size=100% hog /hog
	n=$(($(mem_avail) - $1))
	[ $n -gt 0 ] && dd if=/dev/zero of=/hog/fill bs=1M count=$n 2>/dev/null
	log "$ROLE: memory filled, MemAvailable=$(mem_avail)MB MemFree=$(awk '/MemFree/ { print int($2 / 1024) }' /proc/meminfo)MB"
}
mem_free() { rm -f /hog/fill; umount /hog; }

# memhog, restarted 1s after each OOM kill, until /tmp/nohog exists
oom_start() {
	rm -f /tmp/nohog
	(while [ ! -f /tmp/nohog ]; do
		sh -c 'echo 1000 > /proc/self/oom_score_adj; exec /bin/memhog'
		sleep 1
	done) &
	OOMPID=$!
}
oom_stop() { touch /tmp/nohog; pkill memhog; wait $OOMPID 2>/dev/null; }
ooms() { dmesg | grep -c "Killed process"; }

# NICs are found by MAC: 52:54:00:00:<1=server,2=client>:<0a=path A,0b=B,..>
nic() {
	$IP -o link | awk -v m="$1" 'tolower($0) ~ m { sub(":", "", $2); print $2 }'
}
pathnum() { case $1 in a) echo 1 ;; b) echo 2 ;; c) echo 3 ;; d) echo 4 ;; esac; }
dev() { eval echo \$DEV_$1; }

case $ROLE in
server)	H=1 ;;
*)	H=2 ;;
esac
$IP link set lo up
for p in $PATHS; do
	d=$(nic "52:54:00:00:0$H:0$p")
	eval DEV_$p=$d
	$IP addr add 10.0.$(pathnum $p).$H/24 dev $d
	$IP link set $d up
	log "$ROLE: path $p on $d ($(readlink /sys/class/net/$d/device/driver | sed 's|.*/||'))"
done
A=$DEV_a
B=$DEV_b

if [ "$ROLE" = server ]; then
	mount -t nfsd nfsd /proc/fs/nfsd
	mount -t rpc_pipefs rpc_pipefs /var/lib/nfs/rpc_pipefs 2>/dev/null
	rpcbind -w 2>&1
	sleep 1
	exportfs -ra 2>&1
	rpc.mountd -p 20048 2>&1
	# allfail cuts every path for up to 60s: keep the leases (90s is
	# the default) from running out while the client cannot renew
	if has allfail; then
		echo 90 > /proc/fs/nfsd/nfsv4leasetime 2>/dev/null
	else
		echo 15 > /proc/fs/nfsd/nfsv4leasetime 2>/dev/null
	fi
	echo 15 > /proc/fs/nfsd/nfsv4gracetime 2>/dev/null
	rpc.nfsd 8 2>&1
	if has discover; then
		l=
		for i in 1 2 3 4 5 6 7 8; do
			$IP addr add 10.0.9.$i/32 dev $A
			l="$l 10.0.9.$i"
		done
		for p in $PATHS; do l="$l 10.0.$(pathnum $p).1"; done
		echo "$l" > /proc/fs/nfsd/multipath_addrs
	fi
	for p in $PATHS; do
		d=$(dev $p)
		log "server: path $p speed $(cat /sys/class/net/$d/speed 2>/dev/null) Mbit/s"
	done
	log "server ready, multipath_addrs: $(cat /proc/fs/nfsd/multipath_addrs)"
	has load && hogs_start && log "server: $(nproc) busy loops started"
	has mem && mem_fill 64
	if has oom; then
		mem_fill 32
		oom_start
		log "server: memhog started"
	fi
	while :; do sleep 60; done
fi

# --- client ---
i=0
reachable() {
	for p in $PATHS; do
		ping -c1 -W1 10.0.$(pathnum $p).1 >/dev/null 2>&1 || return 1
	done
}
until reachable; do
	i=$((i + 1))
	[ $i -lt 120 ] || { log "server unreachable"; poweroff -f; }
	sleep 1
done
sleep 25	# server grace period
log "network up"

xprt_count() {
	grep -c "xprt:" /proc/self/mountstats
}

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

max_gap() {
	awk -v s=$1 -v e=$2 '$2 != "ERR" && $1 >= s && $1 <= e { if (p && $1 - p > g) g = $1 - p; p = $1; n++ }
		END { printf "writes=%d max_gap=%ds\n", n, g }' /tmp/progress
}

# seconds from $1 until the first write that completed after it
resume() {
	awk -v s=$1 '$2 != "ERR" && $1 >= s { print $1 - s "s"; f = 1; exit }
		END { if (!f) print "never" }' /tmp/progress
}

writes() {
	awk -v s=$1 -v e=$2 '$2 != "ERR" && $1 >= s && $1 <= e { n++ } END { print n + 0 }' /tmp/progress
}

# established TCP connections to the server's NFS port
conns() {
	awk '$4 == "01" && $3 ~ /:0801$/ { n++ } END { print n + 0 }' /proc/net/tcp
}

online() {	# online <label>
	if grep -q "xprt-state" /proc/self/mountstats; then
		log "v$ver $1: path still offline after recovery: FAIL"
		grep -B2 "xprt-state" /proc/self/mountstats | grep -E "xprt:|xprt-state" | awk '{print "    " $1, $2, $3, $4, $5}'
	else
		log "v$ver $1: all paths online after recovery, xprts=$(xprt_count) conns=$(conns): PASS"
	fi
}

# fail <who> <path> <label>: pull a cable for 45s under I/O, then restore
fail() {
	T0=$(date +%s)
	log "v$ver pulling $3 ($1 NIC on path $2)"
	cmd $1 $2 off
	sleep 2
	log "v$ver carrier: A=$(cat /sys/class/net/$A/carrier) B=$(cat /sys/class/net/$B/carrier)," \
		"ping A: $(ping -c1 -W2 10.0.1.1 >/dev/null 2>&1 && echo ok || echo lost)," \
		"ping B: $(ping -c1 -W2 10.0.2.1 >/dev/null 2>&1 && echo ok || echo lost)"
	sleep 39
	T1=$(date +%s)
	log "v$ver during $3 failure: $(max_gap $T0 $T1)"
	grep -B2 "xprt-state" /proc/self/mountstats | grep -E "xprt:|xprt-state" | awk '{print "    " $1, $2, $3, $4, $5}'
	cmd $1 $2 on
	sleep 30
	T2=$(date +%s)
	log "v$ver after $3 recovery: $(max_gap $T1 $T2)"
	online "$3"
}

sc_basic() {
	# local failure: the client's own NIC loses carrier
	fail client a "client cable A"
	# remote failure: the client's NIC stays up, the server side is gone
	fail server b "server cable B"
}

sc_allfail() {
	# every path down at once (hard mount: I/O must wait, not fail)
	T0=$(now)
	log "v$ver cutting all paths (client cables A and B) for 60s"
	cmdq client a off
	cmd client b off
	sleep 58
	T1=$(now)
	log "v$ver all paths down: writes=$(writes $((T0 + 5)) $T1) errors=$(grep -c ERR /tmp/progress)"
	cmdq client a on
	cmd client b on
	sleep 45
	log "v$ver all paths restored: first write after $(resume $T1)"
	online "all paths cut"

	# rolling failure: A goes, then B; only A comes back for 30s
	log "v$ver rolling: client cable A, then server cable B 20s later"
	cmd client a off
	sleep 18
	cmd server b off
	sleep 28
	T1=$(now)
	cmd client a on
	sleep 28
	T2=$(now)
	log "v$ver rolling: A back while B still down: first write after $(resume $T1), then $(max_gap $((T1 + 10)) $T2)"
	cmd server b on
	sleep 30
	online "rolling failure"
}

sc_flap() {
	# path A flaps (2s down, 2s up) 15 times, B stays up
	T0=$(now)
	log "v$ver flapping client cable A 15 times (2s down, 2s up)"
	for i in $(seq 15); do
		cmdq client a off; sleep 2
		cmdq client a on; sleep 2
	done
	T1=$(now)
	log "v$ver during A flapping: $(max_gap $T0 $T1)"
	sleep 30
	online "A flapping"

	# A and B flap in turn, 1s apart: at most one path is down at a
	# time, but the other has just come back and may still be offline
	T0=$(now)
	log "v$ver flapping client cable A and server cable B in turn 10 times"
	for i in $(seq 10); do
		cmdq client a off; sleep 3
		cmdq client a on; sleep 1
		cmdq server b off; sleep 3
		cmdq server b on; sleep 1
	done
	T1=$(now)
	log "v$ver during A/B flapping: $(max_gap $T0 $T1)"
	sleep 40
	online "A/B flapping"
}

# longest pause between completed writes in uptime window $1..$2,
# counting from the last write before $1
gap_up() {
	awk -v s=$1 -v e=$2 '$2 != "ERR" {
		if ($3 <= s) { p = $3; next }
		if ($3 > e) exit
		if (p != "" && $3 - p > g) g = $3 - p
		p = $3
	} END { printf "%.2fs", g }' /tmp/progress
}

# kernel log time of the last line matching $1
ktime() {
	dmesg | grep -- "$1" | tail -1 | sed 's/^\[ *\([0-9.]*\)\].*/\1/'
}

# seconds from kernel time $1 to the first "offline" message after it
detect() {
	dmesg | awk -v s=$1 '/offline, failing over/ {
		match($0, /[0-9]+\.[0-9]+/); t = substr($0, RSTART, RLENGTH) + 0
		if (t >= s) { printf "%.2fs", t - s; f = 1; exit }
	} END { if (!f) print "none" }'
}

# per-transport send counts, one line
sends() { awk '$1 == "xprt:" { printf "%s ", $8 }' /proc/self/mountstats; }

# transports whose send count grew between two sends() snapshots
grown() {
	echo "$1" "|" "$2" | awk '{ n = 0; for (i = 1; $i != "|"; i++) n++
		for (i = 1; i <= n; i++) if ($(n + 1 + i) > $i) g++
		print g + 0 }'
}

# switch <label> <who> <path>...: pull the NICs, measure, restore
switch() {
	label=$1 who=$2
	shift 2
	sleep 10
	U=$(up)
	base=$(gap_up $(awk -v u=$U 'BEGIN { print u - 10 }') $U)
	echo "mchannel-test: pull v$ver $label" > /dev/kmsg
	U0=$(up)
	K0=$(ktime "mchannel-test: pull v$ver $label")
	for p in "$@"; do cmdq $who $p off; done
	# which transports carry RPCs once the failure has been handled
	sleep 20
	S0=$(sends)
	sleep 10
	U1=$(up)
	S1=$(sends)
	log "v$ver switch $label: path offline after $(detect $K0)," \
		"longest write pause $(gap_up $U0 $U1) (normal $base)," \
		"transports sending 20-30s after the pull $(grown "$S0" "$S1")/$(xprt_count)"
	for p in "$@"; do cmdq $who $p on; done
	sleep 25
	online "switch $label"
}

# server addresses that the client has a path to
paths_added() {
	dmesg | sed -n 's/.*added path to server address \(.*\)/\1/p' | sort | tr '\n' ' '
}

sc_discover() {
	log "v$ver discover: added $(paths_added)," \
		"not usable $(dmesg | grep -c 'not usable'), xprts=$(xprt_count)"
	n=$(dmesg | grep -c "added path to server address")
	[ $n -eq $((NICS - 1)) ] && [ $(xprt_count) -eq $((NICS * NCONN)) ] &&
		log "v$ver discover: PASS" || log "v$ver discover: FAIL"
}

sc_speed() {
	log "v$ver speed: added $(paths_added)," \
		"not used $(dmesg | grep -c 'not used:'), xprts=$(xprt_count)"
	dmesg | grep "not used:" | sed 's/^/    /'
	[ "$(paths_added)" = "10.0.3.1 " ] && [ $(xprt_count) -eq $((2 * NCONN)) ] &&
		log "v$ver speed: PASS" || log "v$ver speed: FAIL"
}

sc_switch() {
	switch "client NIC a" client a
	switch "server NIC b" server b
	if [ $NICS -ge 4 ]; then
		switch "client NICs c+d" client c d
		switch "server NICs a+b+c" server a b c
	fi
}

sc_oom() {
	mem_fill 32
	oom_start
	sleep 5
	log "v$ver out of memory: MemAvailable=$(mem_avail)MB, OOM kills so far $(ooms)"
	sc_switch
	log "v$ver OOM kills during the test: $(ooms)"
	oom_stop
	mem_free
	dmesg | grep -i -E "page allocation failure|Out of memory:" | sed 's/^\[[^]]*\] //; s/[0-9]\+/N/g' | sort | uniq -c | tail -5
}

sc_load() {
	hogs_start
	log "v$ver client: $(nproc) busy loops started, loadavg $(cut -d' ' -f1-3 /proc/loadavg)"
	sc_basic
	log "v$ver loadavg $(cut -d' ' -f1-3 /proc/loadavg)"
	hogs_stop
}

sc_mem() {
	mem_fill 48
	sc_basic
	log "v$ver MemAvailable=$(mem_avail)MB"
	mem_free
	dmesg | grep -i -E "out of memory|oom-kill|page allocation failure" | sed 's/^/    /' | tail -5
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
	echo hello > /mnt/hello
	log "v$ver mchannel mount ($MPOPTS): xprts=$(xprt_count) (expect $((NICS * NCONN)))"

	rm -f /tmp/progress; touch /tmp/run
	writer &
	WPID=$!
	echo -1000 > /proc/$WPID/oom_score_adj
	sleep 10
	for s in $(echo $SCEN | tr ',' ' '); do
		log "v$ver scenario $s"
		sc_$s
	done
	rm -f /tmp/run
	wait $WPID
	log "v$ver write errors: $(grep -c ERR /tmp/progress)"

	# data check: what the client wrote is what the server has
	sync
	c1=$(sha1sum /mnt/w0 | cut -d' ' -f1)
	umount /mnt
	nfsmnt $src /mnt $type "$opts"
	c2=$(sha1sum /mnt/w0 | cut -d' ' -f1)
	[ "$c1" = "$c2" ] && log "v$ver data check: PASS" || log "v$ver data check: FAIL"
	rm -f /mnt/w? /mnt/hello
	dmesg | grep -E "NFS:|RPC:|nfs:|BUG|WARNING|INFO: task" | sed 's/^/    /' | tail -20
	umount /mnt || umount -f /mnt
}

for v in $(echo $TESTS | tr ',' ' '); do
	run_test $v
done
log "ALL DONE"
poweroff -f
