/* SPDX-License-Identifier: GPL-2.0 */
/*
 * NFS multipath discovery protocol
 *
 * A small side-band RPC program, served by knfsd on the same transports
 * as the NFS program, that lets an NFSv3 or NFSv4.0 client learn which
 * network addresses reach the same server. NFSv4.1 and later clients
 * use the fs_locations attribute instead (RFC 8881, section 11.5).
 *
 *	program NFS_MPATH_PROGRAM {
 *		version NFS_MPATH_V1 {
 *			void		NFS_MPATHPROC_NULL(void)	= 0;
 *			mpath_addrs	NFS_MPATHPROC_GETADDRS(void)	= 1;
 *		} = 1;
 *	} = 0x20000801;
 *
 *	struct mpath_addrs {
 *		string	addrs<NFS_MPATH_MAX_ADDRS><NFS_MPATH_MAX_ADDRLEN>;
 *	};
 *
 * Each address is in presentation format (e.g. "192.0.2.1" or
 * "2001:db8::1"), without a port: the client uses the port of the
 * transport that carried the request.
 */
#ifndef _LINUX_NFS_MPATH_H
#define _LINUX_NFS_MPATH_H

#define NFS_MPATH_PROGRAM	0x20000801
#define NFS_MPATH_V1		1
#define NFS_MPATHPROC_NULL	0
#define NFS_MPATHPROC_GETADDRS	1

#define NFS_MPATH_MAX_ADDRS	16
#define NFS_MPATH_MAX_ADDRLEN	48	/* INET6_ADDRSTRLEN, rounded up */

#endif /* _LINUX_NFS_MPATH_H */
