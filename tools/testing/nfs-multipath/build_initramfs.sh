#!/bin/bash
# Build a test initramfs: busybox + iproute2 + nfs-utils server tools,
# taken from the build host (needs busybox-static, iproute2, nfs-kernel-server,
# cpio).
set -e
D=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$D/initramfs.cpio.gz}
[ -x $D/nfsmnt ] || gcc -static -O2 -o $D/nfsmnt $D/nfsmnt.c
[ -x $D/memhog ] || gcc -static -O2 -o $D/memhog $D/memhog.c
[ -x $D/memcycle ] || gcc -static -O2 -o $D/memcycle $D/memcycle.c
R=$(mktemp -d)
mkdir -p $R/{bin,sbin,usr/bin,usr/sbin,lib,lib64,etc,proc,sys,dev,tmp,mnt,export,run,var/lib/nfs/v4recovery,var/lib/nfs/rpc_pipefs}; ln -s /run $R/var/run
cp /usr/bin/busybox $R/bin/busybox
for a in $(/usr/bin/busybox --list); do [ -e $R/bin/$a ] || ln -s busybox $R/bin/$a; done
for b in /usr/sbin/ip /usr/sbin/tc /usr/sbin/rpc.nfsd /usr/sbin/exportfs /usr/sbin/rpc.mountd /usr/sbin/rpcbind /usr/sbin/rpcinfo; do
  cp $b $R/usr/sbin/
  for l in $(ldd $b | awk '/=>/ {print $3} /ld-linux/ {print $1}'); do
    mkdir -p $R$(dirname $l); cp -L $l $R$l
  done
done
rm -f $R/bin/ip $R/bin/tc
cp $D/nfsmnt $R/bin/
cp $D/memhog $R/bin/
cp $D/memcycle $R/bin/
# iSCSI test (run3vm.sh): tgt, open-iscsi, dmsetup and xfsprogs, if
# installed. ISCSI_ROOT= can point at a tree of extracted packages.
IR=${ISCSI_ROOT:-}
if [ -x $IR/usr/sbin/tgtd ] && [ -x $IR/usr/sbin/iscsid ] && [ -x /usr/sbin/mkfs.xfs ]; then
  for b in $IR/usr/sbin/tgtd $IR/usr/sbin/tgtadm $IR/usr/sbin/iscsid \
	   $IR/usr/sbin/iscsiadm $IR/usr/sbin/dmsetup /usr/sbin/mkfs.xfs; do
    cp $b $R/usr/sbin/
    for l in $(LD_LIBRARY_PATH=$IR/usr/lib/x86_64-linux-gnu ldd $b | awk '/=>/ {print $3} /ld-linux/ {print $1}'); do
      t=${l#$IR}
      mkdir -p $R$(dirname $t); cp -L $l $R$t
    done
  done
  echo "iscsi 3260/tcp" >> $R/etc/services
fi
cp /etc/netconfig $R/etc/ 2>/dev/null || true
echo "root:x:0:0:root:/:/bin/sh" > $R/etc/passwd
echo "root:x:0:" > $R/etc/group
echo "nogroup:x:65534:" >> $R/etc/group
echo "nobody:x:65534:65534:nobody:/:/bin/false" >> $R/etc/passwd
echo "_rpc:x:100:65534::/run/rpcbind:/usr/sbin/nologin" >> $R/etc/passwd
printf "sunrpc 111/tcp\nsunrpc 111/udp\nnfs 2049/tcp\n" > $R/etc/services
printf "ip 0 IP\ntcp 6 TCP\nudp 17 UDP\n" > $R/etc/protocols
echo "/export *(rw,no_root_squash,insecure,no_subtree_check,fsid=0)" > $R/etc/exports
cp $D/init.sh $R/init
cp $D/init2vm.sh $R/init2vm.sh
cp $D/init3vm.sh $R/init3vm.sh
chmod +x $R/init
(cd $R && find . | cpio -o -H newc 2>/dev/null | gzip -1 > $OUT)
rm -rf $R
ls -la $OUT
