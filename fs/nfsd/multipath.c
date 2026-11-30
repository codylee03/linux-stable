// SPDX-License-Identifier: GPL-2.0
/*
 * Multipath address advertisement
 *
 * Tells clients which network addresses reach this server, so that a
 * client mounted with the "mchannel" option can open a connection over
 * each network path (much like SMB3 multichannel), and fail over between
 * them. NFSv4.1+ clients get the addresses from the fs_locations
 * attribute (see nfs4xdr.c); NFSv3 and NFSv4.0 clients use the NFS_MPATH
 * side-band program implemented here (see linux/nfs_mpath.h).
 *
 * By default every non-loopback address of the server's network
 * namespace is advertised. /proc/fs/nfsd/multipath_addrs can be used to
 * advertise a fixed list instead, or nothing at all. Each address can be
 * reported with the link speed of its interface (GETIFADDRS), so that
 * clients use only the fastest paths.
 */
#include <linux/ethtool.h>
#include <linux/inetdevice.h>
#include <linux/netdevice.h>
#include <linux/sunrpc/addr.h>
#include <linux/sunrpc/svc.h>
#include <linux/sunrpc/svc_xprt.h>
#include <linux/sunrpc/stats.h>
#include <linux/nfs_mpath.h>
#include <net/addrconf.h>
#include <net/net_namespace.h>

#include "nfsd.h"
#include "netns.h"
#include "cache.h"
#include "xdr.h"

static bool nfsd_mpath_addr_usable(const struct sockaddr *sap)
{
	switch (sap->sa_family) {
	case AF_INET:
		return !ipv4_is_loopback(
			((const struct sockaddr_in *)sap)->sin_addr.s_addr);
	case AF_INET6:
		return !(ipv6_addr_type(
			&((const struct sockaddr_in6 *)sap)->sin6_addr) &
			(IPV6_ADDR_LOOPBACK | IPV6_ADDR_LINKLOCAL));
	}
	return false;
}

static int nfsd_mpath_auto_addrs(struct net *net,
				 struct sockaddr_storage *addrs, int max)
{
	struct net_device *dev;
	int n = 0;

	rcu_read_lock();
	for_each_netdev_rcu(net, dev) {
		struct in_device *in_dev;

		if (!(dev->flags & IFF_UP) || (dev->flags & IFF_LOOPBACK))
			continue;
		in_dev = __in_dev_get_rcu(dev);
		if (in_dev) {
			struct in_ifaddr *ifa;

			/* primary and secondary addresses alike */
			for (ifa = rcu_dereference(in_dev->ifa_list);
			     ifa != NULL && n < max;
			     ifa = rcu_dereference(ifa->ifa_next)) {
				struct sockaddr_in *sin;

				sin = (struct sockaddr_in *)&addrs[n];
				memset(sin, 0, sizeof(*sin));
				sin->sin_family = AF_INET;
				sin->sin_addr.s_addr = ifa->ifa_local;
				if (nfsd_mpath_addr_usable((struct sockaddr *)sin))
					n++;
			}
		}
#if IS_ENABLED(CONFIG_IPV6)
		{
			struct inet6_dev *idev = __in6_dev_get(dev);
			struct inet6_ifaddr *ifp;

			if (idev == NULL)
				continue;
			read_lock_bh(&idev->lock);
			list_for_each_entry(ifp, &idev->addr_list, if_list) {
				struct sockaddr_in6 *sin6;

				if (n >= max)
					break;
				if (ifp->flags & (IFA_F_TENTATIVE |
						  IFA_F_DADFAILED))
					continue;
				sin6 = (struct sockaddr_in6 *)&addrs[n];
				memset(sin6, 0, sizeof(*sin6));
				sin6->sin6_family = AF_INET6;
				sin6->sin6_addr = ifp->addr;
				if (nfsd_mpath_addr_usable(
						(struct sockaddr *)sin6))
					n++;
			}
			read_unlock_bh(&idev->lock);
		}
#endif
	}
	rcu_read_unlock();
	return n;
}

/**
 * nfsd_mpath_get_addrs - addresses to advertise to multipath clients
 * @net: network namespace of the request
 * @addrs: array to fill in (ports are left zero)
 * @max: size of @addrs
 *
 * Returns the number of addresses stored in @addrs.
 */
int nfsd_mpath_get_addrs(struct net *net, struct sockaddr_storage *addrs,
			 int max)
{
	struct nfsd_net *nn = net_generic(net, nfsd_net_id);
	int n;

	spin_lock(&nn->mpath_lock);
	switch (nn->mpath_mode) {
	case NFSD_MPATH_OFF:
		n = 0;
		break;
	case NFSD_MPATH_LIST:
		n = min_t(int, nn->mpath_naddrs, max);
		memcpy(addrs, nn->mpath_addrs, n * sizeof(*addrs));
		break;
	default:
		n = -1;
	}
	spin_unlock(&nn->mpath_lock);
	if (n < 0)
		n = nfsd_mpath_auto_addrs(net, addrs, max);
	return n;
}

/*
 * Link speed, in Mbit/s, of the interface that owns @sap, or 0 if it is
 * unknown. Called with the RTNL held.
 */
static u32 nfsd_mpath_addr_speed(struct net *net, const struct sockaddr *sap)
{
	struct ethtool_link_ksettings ks;
	struct net_device *dev = NULL, *pos;

	ASSERT_RTNL();
	switch (sap->sa_family) {
	case AF_INET:
		dev = __ip_dev_find(net,
			((const struct sockaddr_in *)sap)->sin_addr.s_addr,
			false);
		break;
#if IS_ENABLED(CONFIG_IPV6)
	case AF_INET6:
		for_each_netdev(net, pos)
			if (ipv6_chk_addr(net,
				&((const struct sockaddr_in6 *)sap)->sin6_addr,
				pos, 1)) {
				dev = pos;
				break;
			}
		break;
#endif
	}
	if (dev == NULL || __ethtool_get_link_ksettings(dev, &ks) != 0)
		return 0;
	if (ks.base.speed == SPEED_UNKNOWN)
		return 0;
	return ks.base.speed;
}

void nfsd_mpath_init_net(struct nfsd_net *nn)
{
	spin_lock_init(&nn->mpath_lock);
	nn->mpath_mode = NFSD_MPATH_AUTO;
	nn->mpath_naddrs = 0;
}

/**
 * nfsd_mpath_write - set or report the advertised addresses
 * @net: network namespace
 * @buf: transaction buffer
 * @size: length of the new setting in @buf, or zero to only report
 *
 * The setting is one of:
 *	"auto"			advertise all non-loopback addresses (default)
 *	"off"			advertise nothing
 *	"ADDR [ADDR ...]"	advertise these addresses
 *
 * Returns the length of the current setting written back into @buf,
 * or a negative errno.
 */
ssize_t nfsd_mpath_write(struct net *net, char *buf, size_t size)
{
	struct nfsd_net *nn = net_generic(net, nfsd_net_id);
	struct sockaddr_storage *addrs;
	char *mesg = buf, *word;
	int len, n = 0, mode, i;
	ssize_t ret = 0;

	addrs = kcalloc(NFS_MPATH_MAX_ADDRS, sizeof(*addrs), GFP_KERNEL);
	if (addrs == NULL)
		return -ENOMEM;

	if (size > 0) {
		word = kmalloc(size + 1, GFP_KERNEL);
		if (word == NULL) {
			ret = -ENOMEM;
			goto out;
		}
		mode = NFSD_MPATH_LIST;
		while ((len = qword_get(&mesg, word, size + 1)) > 0) {
			if (strcmp(word, "auto") == 0) {
				mode = NFSD_MPATH_AUTO;
				continue;
			}
			if (strcmp(word, "off") == 0) {
				mode = NFSD_MPATH_OFF;
				continue;
			}
			if (n >= NFS_MPATH_MAX_ADDRS ||
			    rpc_pton(net, word, len, (struct sockaddr *)&addrs[n],
				     sizeof(addrs[n])) == 0) {
				kfree(word);
				ret = -EINVAL;
				goto out;
			}
			rpc_set_port((struct sockaddr *)&addrs[n], 0);
			n++;
		}
		kfree(word);
		if (mode == NFSD_MPATH_LIST && n == 0)
			mode = NFSD_MPATH_OFF;
		spin_lock(&nn->mpath_lock);
		nn->mpath_mode = mode;
		nn->mpath_naddrs = (mode == NFSD_MPATH_LIST) ? n : 0;
		memcpy(nn->mpath_addrs, addrs, n * sizeof(*addrs));
		spin_unlock(&nn->mpath_lock);
	}

	spin_lock(&nn->mpath_lock);
	mode = nn->mpath_mode;
	spin_unlock(&nn->mpath_lock);
	if (mode == NFSD_MPATH_AUTO)
		ret = scnprintf(buf, SIMPLE_TRANSACTION_LIMIT, "auto:");
	else if (mode == NFSD_MPATH_OFF) {
		ret = scnprintf(buf, SIMPLE_TRANSACTION_LIMIT, "off\n");
		goto out;
	}
	n = nfsd_mpath_get_addrs(net, addrs, NFS_MPATH_MAX_ADDRS);
	for (i = 0; i < n; i++)
		ret += scnprintf(buf + ret, SIMPLE_TRANSACTION_LIMIT - ret,
				 " %pISc", (struct sockaddr *)&addrs[i]);
	ret += scnprintf(buf + ret, SIMPLE_TRANSACTION_LIMIT - ret, "\n");
out:
	kfree(addrs);
	return ret;
}

/*
 * The NFS_MPATH side-band program
 */
struct nfsd_mpath_getaddrs_res {
	int			naddrs;
	struct sockaddr_storage	addrs[NFS_MPATH_MAX_ADDRS];
	u32			speed[NFS_MPATH_MAX_ADDRS];	/* GETIFADDRS */
};

static __be32 nfsd_mpath_proc_null(struct svc_rqst *rqstp)
{
	return rpc_success;
}

static __be32 nfsd_mpath_proc_getaddrs(struct svc_rqst *rqstp)
{
	struct nfsd_mpath_getaddrs_res *resp = rqstp->rq_resp;

	resp->naddrs = nfsd_mpath_get_addrs(SVC_NET(rqstp), resp->addrs,
					    NFS_MPATH_MAX_ADDRS);
	return rpc_success;
}

static __be32 nfsd_mpath_proc_getifaddrs(struct svc_rqst *rqstp)
{
	struct nfsd_mpath_getaddrs_res *resp = rqstp->rq_resp;
	struct net *net = SVC_NET(rqstp);
	int i;

	resp->naddrs = nfsd_mpath_get_addrs(net, resp->addrs,
					    NFS_MPATH_MAX_ADDRS);
	rtnl_lock();
	for (i = 0; i < resp->naddrs; i++)
		resp->speed[i] = nfsd_mpath_addr_speed(net,
				(struct sockaddr *)&resp->addrs[i]);
	rtnl_unlock();
	return rpc_success;
}

static int nfsd_mpath_decode_void(struct svc_rqst *rqstp, __be32 *p)
{
	return xdr_argsize_check(rqstp, p);
}

static int nfsd_mpath_encode_void(struct svc_rqst *rqstp, __be32 *p)
{
	return xdr_ressize_check(rqstp, p);
}

static int nfsd_mpath_encode_getaddrs(struct svc_rqst *rqstp, __be32 *p)
{
	struct nfsd_mpath_getaddrs_res *resp = rqstp->rq_resp;
	char str[NFS_MPATH_MAX_ADDRLEN];
	int i, len;

	*p++ = cpu_to_be32(resp->naddrs);
	for (i = 0; i < resp->naddrs; i++) {
		len = snprintf(str, sizeof(str), "%pISc",
			       (struct sockaddr *)&resp->addrs[i]);
		p = xdr_encode_opaque(p, str, len);
	}
	return xdr_ressize_check(rqstp, p);
}

static int nfsd_mpath_encode_getifaddrs(struct svc_rqst *rqstp, __be32 *p)
{
	struct nfsd_mpath_getaddrs_res *resp = rqstp->rq_resp;
	char str[NFS_MPATH_MAX_ADDRLEN];
	int i, len;

	*p++ = cpu_to_be32(resp->naddrs);
	for (i = 0; i < resp->naddrs; i++) {
		len = snprintf(str, sizeof(str), "%pISc",
			       (struct sockaddr *)&resp->addrs[i]);
		p = xdr_encode_opaque(p, str, len);
		*p++ = cpu_to_be32(resp->speed[i]);
	}
	return xdr_ressize_check(rqstp, p);
}

#define NFSD_MPATH_GETADDRS_RESSIZE \
	(1 + NFS_MPATH_MAX_ADDRS * (1 + XDR_QUADLEN(NFS_MPATH_MAX_ADDRLEN)))
#define NFSD_MPATH_GETIFADDRS_RESSIZE \
	(1 + NFS_MPATH_MAX_ADDRS * (2 + XDR_QUADLEN(NFS_MPATH_MAX_ADDRLEN)))

static const struct svc_procedure nfsd_mpath_procedures1[] = {
	[NFS_MPATHPROC_NULL] = {
		.pc_func	= nfsd_mpath_proc_null,
		.pc_decode	= nfsd_mpath_decode_void,
		.pc_encode	= nfsd_mpath_encode_void,
		.pc_cachetype	= RC_NOCACHE,
		.pc_xdrressize	= 1,
	},
	[NFS_MPATHPROC_GETADDRS] = {
		.pc_func	= nfsd_mpath_proc_getaddrs,
		.pc_decode	= nfsd_mpath_decode_void,
		.pc_encode	= nfsd_mpath_encode_getaddrs,
		.pc_ressize	= sizeof(struct nfsd_mpath_getaddrs_res),
		.pc_cachetype	= RC_NOCACHE,
		.pc_xdrressize	= NFSD_MPATH_GETADDRS_RESSIZE,
	},
	[NFS_MPATHPROC_GETIFADDRS] = {
		.pc_func	= nfsd_mpath_proc_getifaddrs,
		.pc_decode	= nfsd_mpath_decode_void,
		.pc_encode	= nfsd_mpath_encode_getifaddrs,
		.pc_ressize	= sizeof(struct nfsd_mpath_getaddrs_res),
		.pc_cachetype	= RC_NOCACHE,
		.pc_xdrressize	= NFSD_MPATH_GETIFADDRS_RESSIZE,
	},
};

static unsigned int nfsd_mpath_count1[ARRAY_SIZE(nfsd_mpath_procedures1)];
static const struct svc_version nfsd_mpath_version1 = {
	.vs_vers	= NFS_MPATH_V1,
	.vs_nproc	= ARRAY_SIZE(nfsd_mpath_procedures1),
	.vs_proc	= nfsd_mpath_procedures1,
	.vs_count	= nfsd_mpath_count1,
	.vs_xdrsize	= sizeof(struct nfsd_mpath_getaddrs_res),
	.vs_hidden	= true,		/* reached on the NFS port only */
};

static const struct svc_version *nfsd_mpath_versions[] = {
	[NFS_MPATH_V1] = &nfsd_mpath_version1,
};

static struct svc_stat nfsd_mpath_svcstats;

struct svc_program nfsd_mpath_program = {
	.pg_prog		= NFS_MPATH_PROGRAM,
	.pg_nvers		= ARRAY_SIZE(nfsd_mpath_versions),
	.pg_vers		= nfsd_mpath_versions,
	.pg_name		= "nfsd_mpath",
	.pg_class		= "nfsd",
	.pg_stats		= &nfsd_mpath_svcstats,
	.pg_authenticate	= &svc_set_client,
};

static struct svc_stat nfsd_mpath_svcstats = {
	.program	= &nfsd_mpath_program,
};
