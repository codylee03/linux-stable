// SPDX-License-Identifier: GPL-2.0
/*
 * NFS client multipath support
 *
 * Adds extra transports to an nfs_client's RPC client:
 *  - "nconnect=N": N connections to each server address;
 *  - "mchannel_timeo=N": declare a network path dead after N seconds
 *    without TCP progress, instead of waiting for a major RPC timeout;
 *  - "mchannel": additional server addresses that the server advertises
 *    itself, much like SMB3 multichannel. NFSv4.1+ clients read them from
 *    the fs_locations attribute (see nfs4client.c); NFSv3 and NFSv4.0
 *    clients ask the NFS_MPATH side-band program (see linux/nfs_mpath.h).
 *
 * All transports share one rpc_xprt_switch, so requests are spread
 * round-robin over them, and a transport that loses its network path is
 * taken out of the rotation by the RPC layer until it recovers.
 */
#include <linux/types.h>
#include <linux/slab.h>
#include <linux/in6.h>
#include <linux/sunrpc/clnt.h>
#include <linux/sunrpc/addr.h>
#include <linux/sunrpc/xprt.h>
#include <linux/nfs_fs.h>
#include <linux/nfs_mpath.h>
#include <net/ipv6.h>

#include "internal.h"

#define NFSDBG_FACILITY		NFSDBG_CLIENT

/**
 * nfs_multipath_add_conns - Add "nconnect" connections to the primary address
 * @clp: nfs_client whose cl_rpcclient has just been set up
 *
 * Also applies "mchannel_timeo" to the primary transport; the transports
 * that are added later inherit it. The extra connections are added
 * without any test and connect lazily.
 */
void nfs_multipath_add_conns(struct nfs_client *clp)
{
	struct nfs_multipath *mp = clp->cl_multipath;
	struct xprt_create xprt_args = {
		.ident = clp->cl_proto,
		.net = clp->cl_net,
		.dstaddr = (struct sockaddr *)&clp->cl_addr,
		.addrlen = clp->cl_addrlen,
		.servername = clp->cl_hostname,
	};
	unsigned int i;

	if (mp == NULL)
		return;
	if (mp->path_timeo)
		rpc_set_path_timeout(clp->cl_rpcclient,
				     mp->path_timeo * MSEC_PER_SEC);
	if (mp->nconnect < 2)
		return;
	if (clp->cl_proto != XPRT_TRANSPORT_TCP) {
		pr_warn("NFS: %s: nconnect needs proto=tcp, ignored\n",
			clp->cl_hostname);
		return;
	}
	for (i = 1; i < mp->nconnect; i++)
		if (rpc_clnt_add_extra_xprt(clp->cl_rpcclient, &xprt_args) < 0)
			break;
}
EXPORT_SYMBOL_GPL(nfs_multipath_add_conns);

struct nfs_trunk_test {
	int (*test)(struct rpc_clnt *, struct rpc_xprt *, void *);
	void *data;
	int status;
};

static int nfs_trunk_test_and_add(struct rpc_clnt *clnt,
				  struct rpc_xprt *xprt, void *data)
{
	struct nfs_trunk_test *t = data;

	/* a trunk test adds the transport itself when it passes */
	t->status = 0;
	if (t->test)
		t->status = t->test(clnt, xprt, t->data);
	else
		rpc_clnt_xprt_switch_add_xprt(clnt, xprt);
	return t->status;
}

/**
 * nfs_multipath_add_addrs - Add transports to discovered server addresses
 * @clp: nfs_client
 * @addrs: server addresses (ports are ignored)
 * @trunk_test: function that checks that an address reaches the same
 *		server, or NULL to only check connectivity
 * @trunk_data: argument for @trunk_test
 *
 * Each address is tested (a NULL ping, plus @trunk_test); an address that
 * fails the test is skipped. Every address that passes gets "nconnect"
 * connections, like the primary address.
 */
void nfs_multipath_add_addrs(struct nfs_client *clp,
		const struct nfs_mpath_addrs *addrs,
		int (*trunk_test)(struct rpc_clnt *, struct rpc_xprt *, void *),
		void *trunk_data)
{
	const struct nfs_multipath *mp = clp->cl_multipath;
	struct rpc_clnt *clnt = clp->cl_rpcclient;
	struct xprt_create xprt_args = {
		.ident = clp->cl_proto,
		.net = clp->cl_net,
		.servername = clp->cl_hostname,
	};
	unsigned short port;
	unsigned int i, j;

	port = rpc_get_port((struct sockaddr *)&clp->cl_addr);

	for (i = 0; i < addrs->naddrs; i++) {
		struct sockaddr_storage addr;
		struct nfs_trunk_test t = {
			.test = trunk_test,
			.data = trunk_data,
			.status = -EIO,
		};
		struct rpc_add_xprt_test xtest = {
			.add_xprt_test = nfs_trunk_test_and_add,
			.data = &t,
		};

		memcpy(&addr, &addrs->addrs[i].address,
		       addrs->addrs[i].addrlen);
		rpc_set_port((struct sockaddr *)&addr, port);
		xprt_args.dstaddr = (struct sockaddr *)&addr;
		xprt_args.addrlen = addrs->addrs[i].addrlen;

		if (rpc_clnt_xprt_switch_has_addr(clnt,
					(struct sockaddr *)&addr))
			continue;

		rpc_clnt_add_xprt(clnt, &xprt_args,
				  rpc_clnt_setup_test_and_add_xprt, &xtest);
		if (t.status != 0) {
			pr_warn("NFS: %s: server address %pISc not usable "
				"(error %d), not added\n", clp->cl_hostname,
				(struct sockaddr *)&addr, t.status);
			continue;
		}
		pr_info("NFS: %s: added path to server address %pISc\n",
			clp->cl_hostname, (struct sockaddr *)&addr);
		for (j = 1; j < mp->nconnect; j++)
			if (rpc_clnt_add_extra_xprt(clnt, &xprt_args) < 0)
				break;
	}
}
EXPORT_SYMBOL_GPL(nfs_multipath_add_addrs);

/**
 * nfs_multipath_add_addr_str - Append an advertised address to a list
 * @clp: nfs_client
 * @addrs: list to append to
 * @str: address in presentation format (not necessarily NUL-terminated)
 * @len: length of @str
 *
 * Addresses that cannot be parsed, that are of a different address
 * family than the primary server address, that are IPv6 link-local,
 * or that are the primary address itself are ignored.
 *
 * Returns 1 if the address was appended, otherwise 0.
 */
int nfs_multipath_add_addr_str(struct nfs_client *clp,
		struct nfs_mpath_addrs *addrs, const char *str, size_t len)
{
	struct sockaddr_storage addr;
	struct sockaddr *sap = (struct sockaddr *)&addr;
	size_t addrlen;
	unsigned int i;

	if (addrs->naddrs >= NFS_MAX_TRUNK_ADDRS)
		return 0;
	addrlen = rpc_pton(clp->cl_net, str, len, sap, sizeof(addr));
	if (addrlen == 0)
		return 0;
	if (sap->sa_family != clp->cl_addr.ss_family)
		return 0;
	if (sap->sa_family == AF_INET6 &&
	    (ipv6_addr_type(&((struct sockaddr_in6 *)sap)->sin6_addr) &
	     IPV6_ADDR_LINKLOCAL))
		return 0;
	if (rpc_cmp_addr(sap, (struct sockaddr *)&clp->cl_addr))
		return 0;
	for (i = 0; i < addrs->naddrs; i++)
		if (rpc_cmp_addr(sap,
			(struct sockaddr *)&addrs->addrs[i].address))
			return 0;
	memcpy(&addrs->addrs[addrs->naddrs].address, &addr, addrlen);
	addrs->addrs[addrs->naddrs].addrlen = addrlen;
	addrs->naddrs++;
	return 1;
}
EXPORT_SYMBOL_GPL(nfs_multipath_add_addr_str);

/*
 * NFS_MPATH side-band program (NFSv3 and NFSv4.0)
 */
struct nfs_mpath_getaddrs_res {
	unsigned int		naddrs;
	struct {
		unsigned int	len;
		char		data[NFS_MPATH_MAX_ADDRLEN];
	} addrs[NFS_MPATH_MAX_ADDRS];
};

static void nfs_mpath_xdr_enc_void(struct rpc_rqst *req,
				   struct xdr_stream *xdr,
				   const void *data)
{
}

static int nfs_mpath_xdr_dec_void(struct rpc_rqst *req,
				  struct xdr_stream *xdr,
				  void *data)
{
	return 0;
}

static int nfs_mpath_xdr_dec_getaddrs(struct rpc_rqst *req,
				      struct xdr_stream *xdr,
				      void *data)
{
	struct nfs_mpath_getaddrs_res *res = data;
	u32 i, n, len;
	__be32 *p;

	p = xdr_inline_decode(xdr, 4);
	if (unlikely(p == NULL))
		return -EIO;
	n = be32_to_cpup(p);
	if (n > NFS_MPATH_MAX_ADDRS)
		return -EIO;
	for (i = 0; i < n; i++) {
		p = xdr_inline_decode(xdr, 4);
		if (unlikely(p == NULL))
			return -EIO;
		len = be32_to_cpup(p);
		if (len > NFS_MPATH_MAX_ADDRLEN)
			return -EIO;
		p = xdr_inline_decode(xdr, len);
		if (unlikely(p == NULL))
			return -EIO;
		memcpy(res->addrs[i].data, p, len);
		res->addrs[i].len = len;
	}
	res->naddrs = n;
	return 0;
}

static const struct rpc_procinfo nfs_mpath_procedures[] = {
	[NFS_MPATHPROC_NULL] = {
		.p_proc		= NFS_MPATHPROC_NULL,
		.p_encode	= nfs_mpath_xdr_enc_void,
		.p_decode	= nfs_mpath_xdr_dec_void,
		.p_statidx	= NFS_MPATHPROC_NULL,
		.p_name		= "NULL",
	},
	[NFS_MPATHPROC_GETADDRS] = {
		.p_proc		= NFS_MPATHPROC_GETADDRS,
		.p_encode	= nfs_mpath_xdr_enc_void,
		.p_decode	= nfs_mpath_xdr_dec_getaddrs,
		.p_arglen	= 1,	/* void, but must not be zero */
		.p_replen	= 1 + NFS_MPATH_MAX_ADDRS *
				  (1 + XDR_QUADLEN(NFS_MPATH_MAX_ADDRLEN)),
		.p_statidx	= NFS_MPATHPROC_GETADDRS,
		.p_name		= "GETADDRS",
	},
};

static unsigned int nfs_mpath_version1_counts[ARRAY_SIZE(nfs_mpath_procedures)];
static const struct rpc_version nfs_mpath_version1 = {
	.number		= NFS_MPATH_V1,
	.nrprocs	= ARRAY_SIZE(nfs_mpath_procedures),
	.procs		= nfs_mpath_procedures,
	.counts		= nfs_mpath_version1_counts,
};

static const struct rpc_version *nfs_mpath_versions[] = {
	[NFS_MPATH_V1] = &nfs_mpath_version1,
};

static struct rpc_stat nfs_mpath_stats;
static const struct rpc_program nfs_mpath_program = {
	.name		= "nfs_mpath",
	.number		= NFS_MPATH_PROGRAM,
	.nrvers		= ARRAY_SIZE(nfs_mpath_versions),
	.version	= nfs_mpath_versions,
	.stats		= &nfs_mpath_stats,
};

static struct rpc_stat nfs_mpath_stats = {
	.program	= &nfs_mpath_program,
};

/**
 * nfs_multipath_discover_mpath - Learn the server's addresses (v3/v4.0)
 * @clp: nfs_client mounted with the "mchannel" option
 *
 * Asks the server for its network addresses with the NFS_MPATH program
 * and adds a path to each of them. A server that does not support the
 * program is left with its single path.
 */
void nfs_multipath_discover_mpath(struct nfs_client *clp)
{
	struct nfs_multipath *mp = clp->cl_multipath;
	struct nfs_mpath_getaddrs_res *res;
	struct nfs_mpath_addrs *addrs;
	struct rpc_message msg = {
		.rpc_proc = &nfs_mpath_procedures[NFS_MPATHPROC_GETADDRS],
	};
	struct rpc_clnt *clnt;
	unsigned int i;
	int status;

	if (mp == NULL || !mp->discover)
		return;
	if (clp->cl_proto != XPRT_TRANSPORT_TCP) {
		pr_warn("NFS: %s: mchannel needs proto=tcp, ignored\n",
			clp->cl_hostname);
		return;
	}
	if (test_and_set_bit(NFS_MPATH_DISCOVERED, &mp->flags))
		return;

	res = kzalloc(sizeof(*res), GFP_KERNEL);
	addrs = kzalloc(sizeof(*addrs), GFP_KERNEL);
	if (res == NULL || addrs == NULL)
		goto out_free;

	clnt = rpc_bind_new_program(clp->cl_rpcclient, &nfs_mpath_program,
				    NFS_MPATH_V1);
	if (IS_ERR(clnt)) {
		pr_info("NFS: %s: server does not advertise multipath "
			"addresses (error %ld)\n", clp->cl_hostname,
			PTR_ERR(clnt));
		goto out_free;
	}
	msg.rpc_resp = res;
	status = rpc_call_sync(clnt, &msg, RPC_TASK_SOFT | RPC_TASK_TIMEOUT);
	rpc_shutdown_client(clnt);
	if (status < 0) {
		dprintk("NFS: %s: GETADDRS failed: %d\n", __func__, status);
		goto out_free;
	}

	for (i = 0; i < res->naddrs; i++)
		nfs_multipath_add_addr_str(clp, addrs, res->addrs[i].data,
					   res->addrs[i].len);
	nfs_multipath_add_addrs(clp, addrs, NULL, NULL);
out_free:
	kfree(addrs);
	kfree(res);
}
EXPORT_SYMBOL_GPL(nfs_multipath_discover_mpath);
