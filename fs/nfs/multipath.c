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
 * Only the fastest addresses are used, as in SMB3 multichannel: those
 * whose interface speed equals the highest speed reported for any
 * server address, the primary one included. If no speed is known, all
 * addresses are used. The addresses are then tested in order (a NULL
 * ping, plus @trunk_test); an address that fails the test is skipped,
 * and testing stops once NFS_MAX_TRUNK_ADDRS addresses have been added.
 * Every address that is added gets "nconnect" connections, like the
 * primary address.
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
	unsigned int i, j, added = 0, fastest = addrs->primary_speed;
	unsigned short port;

	port = rpc_get_port((struct sockaddr *)&clp->cl_addr);
	for (i = 0; i < addrs->naddrs; i++)
		fastest = max(fastest, addrs->addrs[i].speed);

	for (i = 0; i < addrs->naddrs && added < NFS_MAX_TRUNK_ADDRS; i++) {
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
		if (addrs->addrs[i].speed != fastest) {
			pr_info("NFS: %s: server address %pISc not used: "
				"%u Mbit/s, other paths have %u Mbit/s\n",
				clp->cl_hostname, (struct sockaddr *)&addr,
				addrs->addrs[i].speed, fastest);
			continue;
		}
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
		added++;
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
 * @speed: link speed of the address in Mbit/s, 0 if unknown
 *
 * Addresses that cannot be parsed, that are of a different address
 * family than the primary server address, that are IPv6 link-local,
 * or that are the primary address itself (whose speed is recorded) are
 * ignored.
 *
 * Returns 1 if the address was appended, otherwise 0.
 */
int nfs_multipath_add_addr_str(struct nfs_client *clp,
		struct nfs_mpath_addrs *addrs, const char *str, size_t len,
		unsigned int speed)
{
	struct sockaddr_storage addr;
	struct sockaddr *sap = (struct sockaddr *)&addr;
	size_t addrlen;
	unsigned int i;

	if (addrs->naddrs >= NFS_MPATH_MAX_ADDRS)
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
	if (rpc_cmp_addr(sap, (struct sockaddr *)&clp->cl_addr)) {
		addrs->primary_speed = speed;
		return 0;
	}
	for (i = 0; i < addrs->naddrs; i++)
		if (rpc_cmp_addr(sap,
			(struct sockaddr *)&addrs->addrs[i].address))
			return 0;
	memcpy(&addrs->addrs[addrs->naddrs].address, &addr, addrlen);
	addrs->addrs[addrs->naddrs].addrlen = addrlen;
	addrs->addrs[addrs->naddrs].speed = speed;
	addrs->naddrs++;
	return 1;
}
EXPORT_SYMBOL_GPL(nfs_multipath_add_addr_str);

/*
 * NFS_MPATH side-band program: GETADDRS (NFSv3 and NFSv4.0) and
 * GETIFADDRS (all versions, also reports link speeds)
 */
struct nfs_mpath_getaddrs_res {
	unsigned int		naddrs;
	struct {
		unsigned int	len;
		char		data[NFS_MPATH_MAX_ADDRLEN];
		unsigned int	speed;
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

static int nfs_mpath_xdr_dec_addrs(struct xdr_stream *xdr,
				   struct nfs_mpath_getaddrs_res *res,
				   bool speed)
{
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
		res->addrs[i].speed = 0;
		if (speed) {
			p = xdr_inline_decode(xdr, 4);
			if (unlikely(p == NULL))
				return -EIO;
			res->addrs[i].speed = be32_to_cpup(p);
		}
	}
	res->naddrs = n;
	return 0;
}

static int nfs_mpath_xdr_dec_getaddrs(struct rpc_rqst *req,
				      struct xdr_stream *xdr,
				      void *data)
{
	return nfs_mpath_xdr_dec_addrs(xdr, data, false);
}

static int nfs_mpath_xdr_dec_getifaddrs(struct rpc_rqst *req,
					struct xdr_stream *xdr,
					void *data)
{
	return nfs_mpath_xdr_dec_addrs(xdr, data, true);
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
	[NFS_MPATHPROC_GETIFADDRS] = {
		.p_proc		= NFS_MPATHPROC_GETIFADDRS,
		.p_encode	= nfs_mpath_xdr_enc_void,
		.p_decode	= nfs_mpath_xdr_dec_getifaddrs,
		.p_arglen	= 1,	/* void, but must not be zero */
		.p_replen	= 1 + NFS_MPATH_MAX_ADDRS *
				  (2 + XDR_QUADLEN(NFS_MPATH_MAX_ADDRLEN)),
		.p_statidx	= NFS_MPATHPROC_GETIFADDRS,
		.p_name		= "GETIFADDRS",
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

/*
 * Ask the server for its addresses: GETIFADDRS, or, if @fallback is set
 * and the server does not support it, GETADDRS (all speeds unknown).
 */
static int nfs_mpath_query(struct nfs_client *clp,
			   struct nfs_mpath_getaddrs_res *res, bool fallback)
{
	struct rpc_message msg = {
		.rpc_proc = &nfs_mpath_procedures[NFS_MPATHPROC_GETIFADDRS],
		.rpc_resp = res,
	};
	struct rpc_clnt *clnt;
	int status;

	clnt = rpc_bind_new_program(clp->cl_rpcclient, &nfs_mpath_program,
				    NFS_MPATH_V1);
	if (IS_ERR(clnt))
		return PTR_ERR(clnt);
	status = rpc_call_sync(clnt, &msg, RPC_TASK_SOFT | RPC_TASK_TIMEOUT);
	if (status < 0 && fallback) {
		msg.rpc_proc = &nfs_mpath_procedures[NFS_MPATHPROC_GETADDRS];
		status = rpc_call_sync(clnt, &msg,
				       RPC_TASK_SOFT | RPC_TASK_TIMEOUT);
	}
	rpc_shutdown_client(clnt);
	return status;
}

/**
 * nfs_multipath_discover_mpath - Learn the server's addresses (v3/v4.0)
 * @clp: nfs_client mounted with the "mchannel" option
 *
 * Asks the server for its network addresses, and their link speeds, with
 * the NFS_MPATH program and adds a path to each of the fastest ones. A
 * server that does not support the program is left with its single path.
 */
void nfs_multipath_discover_mpath(struct nfs_client *clp)
{
	struct nfs_multipath *mp = clp->cl_multipath;
	struct nfs_mpath_getaddrs_res *res;
	struct nfs_mpath_addrs *addrs;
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

	status = nfs_mpath_query(clp, res, true);
	if (status < 0) {
		pr_info("NFS: %s: server does not advertise multipath "
			"addresses (error %d)\n", clp->cl_hostname, status);
		goto out_free;
	}

	for (i = 0; i < res->naddrs; i++)
		nfs_multipath_add_addr_str(clp, addrs, res->addrs[i].data,
					   res->addrs[i].len,
					   res->addrs[i].speed);
	nfs_multipath_add_addrs(clp, addrs, NULL, NULL);
out_free:
	kfree(addrs);
	kfree(res);
}
EXPORT_SYMBOL_GPL(nfs_multipath_discover_mpath);

/**
 * nfs_multipath_get_speeds - Look up the link speeds of server addresses
 * @clp: nfs_client
 * @addrs: addresses learned otherwise (NFSv4.1+: fs_locations)
 *
 * Fills in the speeds of @addrs, and of the primary address, from the
 * server's GETIFADDRS reply. Speeds stay unknown (0) if the server does
 * not support GETIFADDRS or does not list an address.
 */
void nfs_multipath_get_speeds(struct nfs_client *clp,
			      struct nfs_mpath_addrs *addrs)
{
	struct nfs_mpath_getaddrs_res *res;
	struct nfs_mpath_addrs *known;
	unsigned int i, j;

	res = kzalloc(sizeof(*res), GFP_KERNEL);
	known = kzalloc(sizeof(*known), GFP_KERNEL);
	if (res == NULL || known == NULL)
		goto out_free;
	if (nfs_mpath_query(clp, res, false) < 0)
		goto out_free;

	for (i = 0; i < res->naddrs; i++)
		nfs_multipath_add_addr_str(clp, known, res->addrs[i].data,
					   res->addrs[i].len,
					   res->addrs[i].speed);
	addrs->primary_speed = known->primary_speed;
	for (i = 0; i < addrs->naddrs; i++)
		for (j = 0; j < known->naddrs; j++)
			if (rpc_cmp_addr(
				(struct sockaddr *)&addrs->addrs[i].address,
				(struct sockaddr *)&known->addrs[j].address)) {
				addrs->addrs[i].speed = known->addrs[j].speed;
				break;
			}
out_free:
	kfree(known);
	kfree(res);
}
EXPORT_SYMBOL_GPL(nfs_multipath_get_speeds);
