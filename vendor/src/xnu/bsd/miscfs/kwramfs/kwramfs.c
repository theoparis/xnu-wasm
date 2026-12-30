/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * kwramfs: a read-write file system in kernel memory, the root of the wasm
 * machine.  XNU has no ramfs or tmpfs, and the wasm machine has no disk to
 * hold HFS or APFS: the host hands over an initrd (a newc cpio archive,
 * normally zstd-compressed) and kwramfs is populated from it at mountroot.
 * Mounted again ("mount -t kwramfs kwramfs /tmp") it is an empty tmpfs.
 *
 * Nodes live in the kernel heap; a file's data is one buffer, at first the
 * file's bytes inside the initrd (copied on the first write).  Mapped files
 * go through UBC: pagein and pageout copy between the buffer and the UPL's
 * pages, which the kernel reaches at their physical address (kernel VA is
 * physical memory on wasm).
 *
 * Locking: kwr_lock covers the name space, the node <-> vnode association
 * and node lifetime; a node's n_rwlock its data.  Neither is held across
 * vnode_create, UBC calls or uiomove of names.
 */
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/kernel.h>
#include <sys/mount_internal.h>
#include <sys/vnode_internal.h>
#include <sys/namei.h>
#include <sys/dirent.h>
#include <sys/stat.h>
#include <sys/errno.h>
#include <sys/fcntl.h>
#include <sys/uio.h>
#include <sys/ubc.h>
#include <sys/xattr.h>
#include <sys/kauth.h>
#include <sys/proc.h>
#include <sys/vfs_context.h>
#include <sys/queue.h>
#include <sys/time.h>
#include <sys/ioctl.h>
#include <kern/kalloc.h>
#include <kern/locks.h>
#include <mach/memory_object_types.h>
#include <vfs/vfs_support.h>
#include <miscfs/specfs/specdev.h>
#include <miscfs/fifofs/fifo.h>

#if defined(__wasm__)
extern void *wasm_boot_initrd(uint64_t *sizep);
extern uint64_t wasm_zstd_size(const void *src, uint64_t size);
extern int64_t wasm_zstd_decompress(const void *src, uint64_t size, void *dst, uint64_t cap);
#endif

/* Slack the zstd decoder's writer needs for its full block buffer. */
#define KWR_ZSTD_SLACK (128 * 1024)

#define KWR_NAME        "kwramfs"
#define VOPFUNC         int (*)(void *)
#define KWR_MAXNAME     255

struct kwr_node;

struct kwr_dirent {
	TAILQ_ENTRY(kwr_dirent) d_link;
	struct kwr_node *d_node;
	uint16_t         d_namlen;
	char             d_name[];
};

struct kwr_node {
	enum vtype       n_type;
	mode_t           n_mode;        /* permission bits */
	uid_t            n_uid;
	gid_t            n_gid;
	uint32_t         n_nlink;
	uint32_t         n_flags;       /* chflags */
	uint32_t         n_kflags;
	uint64_t         n_ino;
	struct timespec  n_atime, n_mtime, n_ctime, n_btime;
	dev_t            n_rdev;
	vnode_t          n_vnode;
	uint32_t         n_vid;
	lck_rw_t         n_rwlock;
	/* VDIR */
	TAILQ_HEAD(, kwr_dirent) n_dir;
	uint32_t         n_dircount;
	struct kwr_node *n_parent;
	/* VREG, VLNK */
	uint8_t         *n_data;
	off_t            n_size;
	size_t           n_cap;         /* 0: n_data points into the initrd */
};

/* n_kflags */
#define KWR_VCREATING   0x1
#define KWR_VWANT       0x2

struct kwr_mount {
	struct kwr_node *km_root;
	uint64_t         km_nodes;
	uint64_t         km_bytes;
	mount_t          km_mp;
};

static LCK_GRP_DECLARE(kwr_lck_grp, KWR_NAME);
static LCK_MTX_DECLARE(kwr_lock, &kwr_lck_grp);
static uint64_t kwr_next_ino = 2;
static vfstable_t kwr_vfstable;

static int (**kwr_vnodeop_p)(void *);

#define VTOK(vp)        ((struct kwr_node *)vnode_fsnode(vp))
#define MPTOK(mp)       ((struct kwr_mount *)vfs_fsprivate(mp))

#pragma mark nodes

static void
kwr_touch(struct timespec *ts)
{
	nanotime(ts);
}

static struct kwr_node *
kwr_node_alloc(struct kwr_mount *km, enum vtype type, mode_t mode, uid_t uid, gid_t gid)
{
	struct kwr_node *np = kalloc_type(struct kwr_node, Z_WAITOK | Z_ZERO | Z_NOFAIL);

	np->n_type = type;
	np->n_mode = mode & ALLPERMS;
	np->n_uid = uid;
	np->n_gid = gid;
	np->n_nlink = (type == VDIR) ? 2 : 1;
	lck_rw_init(&np->n_rwlock, &kwr_lck_grp, LCK_ATTR_NULL);
	TAILQ_INIT(&np->n_dir);
	kwr_touch(&np->n_btime);
	np->n_atime = np->n_mtime = np->n_ctime = np->n_btime;
	lck_mtx_lock(&kwr_lock);
	np->n_ino = kwr_next_ino++;
	if (km) {
		km->km_nodes++;
	}
	lck_mtx_unlock(&kwr_lock);
	return np;
}

static void
kwr_node_free(struct kwr_mount *km, struct kwr_node *np)
{
	if (np->n_cap) {
		kfree_data(np->n_data, np->n_cap);
		if (km) {
			km->km_bytes -= np->n_cap;
		}
	}
	if (km) {
		km->km_nodes--;
	}
	lck_rw_destroy(&np->n_rwlock, &kwr_lck_grp);
	kfree_type(struct kwr_node, np);
}

/* Free a node nothing refers to any more.  kwr_lock held. */
static bool
kwr_node_unused(struct kwr_node *np)
{
	return np->n_vnode == NULLVP && !(np->n_kflags & KWR_VCREATING) &&
	       (np->n_type == VDIR ? np->n_nlink < 2 : np->n_nlink == 0);
}

/* Grow (or shrink) the data buffer to hold size bytes.  n_rwlock held exclusive. */
static int
kwr_resize(struct kwr_mount *km, struct kwr_node *np, off_t size)
{
	size_t cap;
	uint8_t *buf;

	if (size < 0 || size > (off_t)(1ULL << 34)) {
		return EFBIG;
	}
	if (np->n_cap == 0 && size <= np->n_size && size > 0) {
		/* still the initrd's bytes: shrinking needs no copy */
		np->n_size = size;
		return 0;
	}
	if (np->n_cap != 0 && (size_t)size <= np->n_cap) {
		if (size > np->n_size) {
			bzero(np->n_data + np->n_size, (size_t)(size - np->n_size));
		}
		np->n_size = size;
		return 0;
	}
	if (size == 0) {
		if (np->n_cap) {
			kfree_data(np->n_data, np->n_cap);
			km->km_bytes -= np->n_cap;
		}
		np->n_data = NULL;
		np->n_cap = 0;
		np->n_size = 0;
		return 0;
	}
	cap = MAX((size_t)size, np->n_cap * 2);
	cap = MAX(cap, 64);
	cap = round_page(cap) == cap || cap < PAGE_SIZE ? cap : round_page(cap);
	buf = kalloc_data(cap, Z_WAITOK | Z_ZERO);
	if (buf == NULL) {
		return ENOSPC;
	}
	if (np->n_size) {
		memcpy(buf, np->n_data, (size_t)MIN(np->n_size, size));
	}
	if (np->n_cap) {
		kfree_data(np->n_data, np->n_cap);
		km->km_bytes -= np->n_cap;
	}
	np->n_data = buf;
	np->n_cap = cap;
	np->n_size = size;
	km->km_bytes += cap;
	return 0;
}

/* Make the data writable (copy it out of the initrd).  n_rwlock exclusive. */
static int
kwr_own_data(struct kwr_mount *km, struct kwr_node *np)
{
	if (np->n_cap || np->n_size == 0) {
		return 0;
	}
	uint8_t *buf = kalloc_data((size_t)np->n_size, Z_WAITOK);

	if (buf == NULL) {
		return ENOSPC;
	}
	memcpy(buf, np->n_data, (size_t)np->n_size);
	np->n_data = buf;
	np->n_cap = (size_t)np->n_size;
	km->km_bytes += np->n_cap;
	return 0;
}

#pragma mark directories

/* kwr_lock held */
static struct kwr_dirent *
kwr_dir_find(struct kwr_node *dp, const char *name, size_t len)
{
	struct kwr_dirent *de;

	TAILQ_FOREACH(de, &dp->n_dir, d_link) {
		if (de->d_namlen == len && memcmp(de->d_name, name, len) == 0) {
			return de;
		}
	}
	return NULL;
}

/* kwr_lock held for a published mount. The initrd tree is still private. */
static int
kwr_dir_add_entry(struct kwr_node *dp, const char *name, size_t len, struct kwr_node *np,
    zalloc_flags_t flags)
{
	struct kwr_dirent *de;

	if (len == 0 || len > KWR_MAXNAME) {
		return len ? ENAMETOOLONG : EINVAL;
	}
	de = kalloc_data(sizeof(*de) + len + 1, flags);
	if (de == NULL) {
		return ENOSPC;
	}
	de->d_node = np;
	de->d_namlen = (uint16_t)len;
	memcpy(de->d_name, name, len);
	de->d_name[len] = '\0';
	TAILQ_INSERT_TAIL(&dp->n_dir, de, d_link);
	dp->n_dircount++;
	if (np->n_type == VDIR) {
		np->n_parent = dp;
		dp->n_nlink++;
	}
	kwr_touch(&dp->n_mtime);
	dp->n_ctime = dp->n_mtime;
	return 0;
}

static int
kwr_dir_add(struct kwr_node *dp, const char *name, size_t len, struct kwr_node *np)
{
	return kwr_dir_add_entry(dp, name, len, np, Z_NOWAIT);
}

/* kwr_lock held; the entry's node loses a link */
static void
kwr_dir_remove(struct kwr_node *dp, struct kwr_dirent *de)
{
	struct kwr_node *np = de->d_node;

	TAILQ_REMOVE(&dp->n_dir, de, d_link);
	dp->n_dircount--;
	kfree_data(de, sizeof(*de) + de->d_namlen + 1);
	if (np->n_type == VDIR) {
		dp->n_nlink--;
		np->n_nlink = 0;
	} else {
		np->n_nlink--;
	}
	kwr_touch(&dp->n_mtime);
	dp->n_ctime = dp->n_mtime;
	np->n_ctime = dp->n_mtime;
}

#pragma mark vnodes

/* A vnode (with an iocount) for np. */
static int
kwr_vnode_get(mount_t mp, struct kwr_node *np, vnode_t dvp,
    struct componentname *cnp, vnode_t *vpp)
{
	struct vnode_fsparam vfsp;
	vnode_t vp;
	uint32_t vid;
	int error;

	*vpp = NULLVP;
	for (;;) {
		lck_mtx_lock(&kwr_lock);
		if (np->n_vnode != NULLVP) {
			vp = np->n_vnode;
			vid = np->n_vid;
			lck_mtx_unlock(&kwr_lock);
			if (vnode_getwithvid(vp, vid) == 0) {
				*vpp = vp;
				return 0;
			}
			/* being reclaimed: wait for kwr_vnop_reclaim to let go */
			lck_mtx_lock(&kwr_lock);
			if (np->n_vnode == vp && np->n_vid == vid) {
				struct timespec ts = { 0, 10 * 1000 * 1000 };
				(void)msleep(&np->n_vnode, &kwr_lock, PINOD | PDROP, "kwrrecl", &ts);
			} else {
				lck_mtx_unlock(&kwr_lock);
			}
			continue;
		}
		if (np->n_kflags & KWR_VCREATING) {
			np->n_kflags |= KWR_VWANT;
			(void)msleep(np, &kwr_lock, PINOD | PDROP, "kwrvget", NULL);
			continue;
		}
		np->n_kflags |= KWR_VCREATING;
		lck_mtx_unlock(&kwr_lock);
		break;
	}

	bzero(&vfsp, sizeof(vfsp));
	vfsp.vnfs_mp = mp;
	vfsp.vnfs_vtype = np->n_type;
	vfsp.vnfs_str = KWR_NAME;
	vfsp.vnfs_dvp = dvp;
	vfsp.vnfs_fsnode = np;
	vfsp.vnfs_vops = kwr_vnodeop_p;
	vfsp.vnfs_markroot = (np == MPTOK(mp)->km_root);
	vfsp.vnfs_rdev = np->n_rdev;
	vfsp.vnfs_filesize = np->n_size;
	vfsp.vnfs_cnp = cnp;
	vfsp.vnfs_flags = VNFS_ADDFSREF;
	if (dvp == NULLVP || cnp == NULL || !(cnp->cn_flags & MAKEENTRY)) {
		vfsp.vnfs_flags |= VNFS_NOCACHE;
	}
	error = vnode_create(VNCREATE_FLAVOR, VCREATESIZE, &vfsp, &vp);

	lck_mtx_lock(&kwr_lock);
	np->n_kflags &= ~KWR_VCREATING;
	if (error == 0) {
		np->n_vnode = vp;
		np->n_vid = vnode_vid(vp);
	}
	if (np->n_kflags & KWR_VWANT) {
		np->n_kflags &= ~KWR_VWANT;
		wakeup(np);
	}
	lck_mtx_unlock(&kwr_lock);
	if (error == 0) {
		*vpp = vp;
	}
	return error;
}

static int
kwr_vnop_inactive(struct vnop_inactive_args *ap)
{
	struct kwr_node *np = VTOK(ap->a_vp);
	bool unlinked;

	if (np == NULL) {
		return 0;
	}
	lck_mtx_lock(&kwr_lock);
	unlinked = np->n_type == VDIR ? np->n_nlink < 2 : np->n_nlink == 0;
	lck_mtx_unlock(&kwr_lock);
	if (unlinked) {
		vnode_recycle(ap->a_vp);
	}
	return 0;
}

static int
kwr_vnop_reclaim(struct vnop_reclaim_args *ap)
{
	vnode_t vp = ap->a_vp;
	struct kwr_node *np = VTOK(vp);
	struct kwr_mount *km = MPTOK(vnode_mount(vp));
	bool dead = false;

	if (np) {
		lck_mtx_lock(&kwr_lock);
		if (np->n_vnode == vp) {
			np->n_vnode = NULLVP;
			wakeup(&np->n_vnode);
		}
		dead = kwr_node_unused(np) && np != km->km_root;
		lck_mtx_unlock(&kwr_lock);
	}
	vnode_clearfsnode(vp);
	vnode_removefsref(vp);
	if (dead) {
		kwr_node_free(km, np);
	}
	return 0;
}

#pragma mark name space operations

static int
kwr_vnop_lookup(struct vnop_lookup_args *ap)
{
	vnode_t dvp = ap->a_dvp;
	struct componentname *cnp = ap->a_cnp;
	struct kwr_node *dp = VTOK(dvp), *np;
	struct kwr_dirent *de;
	bool last = (cnp->cn_flags & ISLASTCN) != 0;

	*ap->a_vpp = NULLVP;
	if (dp->n_type != VDIR) {
		return ENOTDIR;
	}
	if (cnp->cn_flags & ISDOTDOT) {
		np = dp->n_parent ? dp->n_parent : dp;
		return kwr_vnode_get(vnode_mount(dvp), np, NULLVP, NULL, ap->a_vpp);
	}
	if (cnp->cn_namelen == 1 && cnp->cn_nameptr[0] == '.') {
		int error = vnode_get(dvp);
		if (error == 0) {
			*ap->a_vpp = dvp;
		}
		return error;
	}
	lck_mtx_lock(&kwr_lock);
	de = kwr_dir_find(dp, cnp->cn_nameptr, cnp->cn_namelen);
	np = de ? de->d_node : NULL;
	lck_mtx_unlock(&kwr_lock);
	if (np == NULL) {
		if (last && (cnp->cn_nameiop == CREATE || cnp->cn_nameiop == RENAME)) {
			return EJUSTRETURN;
		}
		return ENOENT;
	}
	return kwr_vnode_get(vnode_mount(dvp), np, dvp, cnp, ap->a_vpp);
}

static uid_t
kwr_ctx_uid(vfs_context_t ctx)
{
	return kauth_cred_getuid(vfs_context_ucred(ctx));
}

/* create, mkdir, mknod, symlink: a new node named cnp in dvp */
static int
kwr_make(vnode_t dvp, struct componentname *cnp, struct vnode_attr *vap,
    vfs_context_t ctx, const char *target, vnode_t *vpp)
{
	mount_t mp = vnode_mount(dvp);
	struct kwr_mount *km = MPTOK(mp);
	struct kwr_node *dp = VTOK(dvp), *np;
	enum vtype type = vap->va_type;
	uid_t uid = VATTR_IS_ACTIVE(vap, va_uid) ? vap->va_uid : kwr_ctx_uid(ctx);
	gid_t gid = VATTR_IS_ACTIVE(vap, va_gid) ? vap->va_gid : dp->n_gid;
	mode_t mode = VATTR_IS_ACTIVE(vap, va_mode) ? vap->va_mode : 0644;
	int error;

	*vpp = NULLVP;
	if (cnp->cn_namelen > KWR_MAXNAME) {
		return ENAMETOOLONG;
	}
	np = kwr_node_alloc(km, type, mode, uid, gid);
	if (type == VBLK || type == VCHR) {
		np->n_rdev = vap->va_rdev;
	}
	if (target) {
		size_t len = strlen(target);
		lck_rw_lock_exclusive(&np->n_rwlock);
		error = kwr_resize(km, np, (off_t)len);
		if (error == 0) {
			memcpy(np->n_data, target, len);
		}
		lck_rw_unlock_exclusive(&np->n_rwlock);
		if (error) {
			kwr_node_free(km, np);
			return error;
		}
	}
	lck_mtx_lock(&kwr_lock);
	if (kwr_dir_find(dp, cnp->cn_nameptr, cnp->cn_namelen)) {
		error = EEXIST;
	} else {
		error = kwr_dir_add(dp, cnp->cn_nameptr, cnp->cn_namelen, np);
	}
	lck_mtx_unlock(&kwr_lock);
	if (error) {
		kwr_node_free(km, np);
		return error;
	}
	VATTR_SET_SUPPORTED(vap, va_mode);
	VATTR_SET_SUPPORTED(vap, va_uid);
	VATTR_SET_SUPPORTED(vap, va_gid);
	VATTR_SET_SUPPORTED(vap, va_type);
	return kwr_vnode_get(mp, np, dvp, cnp, vpp);
}

static int
kwr_vnop_create(struct vnop_create_args *ap)
{
	return kwr_make(ap->a_dvp, ap->a_cnp, ap->a_vap, ap->a_context, NULL, ap->a_vpp);
}

static int
kwr_vnop_mknod(struct vnop_mknod_args *ap)
{
	return kwr_make(ap->a_dvp, ap->a_cnp, ap->a_vap, ap->a_context, NULL, ap->a_vpp);
}

static int
kwr_vnop_mkdir(struct vnop_mkdir_args *ap)
{
	ap->a_vap->va_type = VDIR;
	return kwr_make(ap->a_dvp, ap->a_cnp, ap->a_vap, ap->a_context, NULL, ap->a_vpp);
}

static int
kwr_vnop_symlink(struct vnop_symlink_args *ap)
{
	ap->a_vap->va_type = VLNK;
	return kwr_make(ap->a_dvp, ap->a_cnp, ap->a_vap, ap->a_context, ap->a_target, ap->a_vpp);
}

static int
kwr_unlink_common(vnode_t dvp, vnode_t vp, struct componentname *cnp, bool isdir)
{
	struct kwr_node *dp = VTOK(dvp), *np = VTOK(vp);
	struct kwr_dirent *de;
	int error = 0;

	lck_mtx_lock(&kwr_lock);
	de = kwr_dir_find(dp, cnp->cn_nameptr, cnp->cn_namelen);
	if (de == NULL || de->d_node != np) {
		error = ENOENT;
	} else if (isdir && np->n_type != VDIR) {
		error = ENOTDIR;
	} else if (!isdir && np->n_type == VDIR) {
		error = EPERM;
	} else if (isdir && np->n_dircount) {
		error = ENOTEMPTY;
	} else if (np->n_flags & (IMMUTABLE | APPEND)) {
		error = EPERM;
	} else {
		kwr_dir_remove(dp, de);
	}
	lck_mtx_unlock(&kwr_lock);
	if (error == 0) {
		cache_purge(vp);
		vnode_recycle(vp);
	}
	return error;
}

static int
kwr_vnop_remove(struct vnop_remove_args *ap)
{
	return kwr_unlink_common(ap->a_dvp, ap->a_vp, ap->a_cnp, false);
}

static int
kwr_vnop_rmdir(struct vnop_rmdir_args *ap)
{
	return kwr_unlink_common(ap->a_dvp, ap->a_vp, ap->a_cnp, true);
}

static int
kwr_vnop_link(struct vnop_link_args *ap)
{
	struct kwr_node *np = VTOK(ap->a_vp), *dp = VTOK(ap->a_tdvp);
	struct componentname *cnp = ap->a_cnp;
	int error;

	if (np->n_type == VDIR) {
		return EPERM;
	}
	if (vnode_mount(ap->a_vp) != vnode_mount(ap->a_tdvp)) {
		return EXDEV;
	}
	lck_mtx_lock(&kwr_lock);
	if (kwr_dir_find(dp, cnp->cn_nameptr, cnp->cn_namelen)) {
		error = EEXIST;
	} else if ((error = kwr_dir_add(dp, cnp->cn_nameptr, cnp->cn_namelen, np)) == 0) {
		np->n_nlink++;
		kwr_touch(&np->n_ctime);
	}
	lck_mtx_unlock(&kwr_lock);
	return error;
}

/* Is a an ancestor of (or) b?  kwr_lock held. */
static bool
kwr_is_ancestor(struct kwr_node *a, struct kwr_node *b)
{
	for (; b; b = b->n_parent) {
		if (a == b) {
			return true;
		}
		if (b->n_parent == b) {
			break;
		}
	}
	return false;
}

static int
kwr_vnop_rename(struct vnop_rename_args *ap)
{
	struct kwr_node *fdp = VTOK(ap->a_fdvp), *tdp = VTOK(ap->a_tdvp);
	struct kwr_node *fnp = VTOK(ap->a_fvp), *tnp = ap->a_tvp ? VTOK(ap->a_tvp) : NULL;
	struct componentname *fcnp = ap->a_fcnp, *tcnp = ap->a_tcnp;
	struct kwr_dirent *fde, *tde;
	int error = 0;

	if (vnode_mount(ap->a_fvp) != vnode_mount(ap->a_tdvp)) {
		return EXDEV;
	}
	lck_mtx_lock(&kwr_lock);
	fde = kwr_dir_find(fdp, fcnp->cn_nameptr, fcnp->cn_namelen);
	tde = kwr_dir_find(tdp, tcnp->cn_nameptr, tcnp->cn_namelen);
	if (fde == NULL || fde->d_node != fnp) {
		error = ENOENT;
		goto out;
	}
	if (tde && tde->d_node != tnp) {
		error = ENOENT;         /* raced: let the caller retry */
		goto out;
	}
	if (fnp == (tde ? tde->d_node : NULL)) {
		goto out;               /* rename to itself (or a hard link of it) */
	}
	if (fnp->n_type == VDIR && kwr_is_ancestor(fnp, tdp)) {
		error = EINVAL;
		goto out;
	}
	if (tde) {
		struct kwr_node *t = tde->d_node;
		if (t->n_type == VDIR) {
			if (fnp->n_type != VDIR) {
				error = EISDIR;
				goto out;
			}
			if (t->n_dircount) {
				error = ENOTEMPTY;
				goto out;
			}
		} else if (fnp->n_type == VDIR) {
			error = ENOTDIR;
			goto out;
		}
		kwr_dir_remove(tdp, tde);
	}
	/* move the entry: add to tdp first, so a failure leaves fnp linked */
	error = kwr_dir_add(tdp, tcnp->cn_nameptr, tcnp->cn_namelen, fnp);
	if (error) {
		goto out;
	}
	if (fnp->n_type == VDIR) {
		/* kwr_dir_add counted tdp's new ".."; fdp loses one */
		fdp->n_nlink--;
	}
	fde = kwr_dir_find(fdp, fcnp->cn_nameptr, fcnp->cn_namelen);
	TAILQ_REMOVE(&fdp->n_dir, fde, d_link);
	fdp->n_dircount--;
	kfree_data(fde, sizeof(*fde) + fde->d_namlen + 1);
	kwr_touch(&fdp->n_mtime);
	fdp->n_ctime = fdp->n_mtime;
	fnp->n_ctime = fdp->n_mtime;
out:
	lck_mtx_unlock(&kwr_lock);
	if (error == 0) {
		cache_purge(ap->a_fvp);
		if (ap->a_tvp) {
			cache_purge(ap->a_tvp);
			vnode_recycle(ap->a_tvp);
		}
	}
	return error;
}

static int
kwr_vnop_readdir(struct vnop_readdir_args *ap)
{
	struct kwr_node *dp = VTOK(ap->a_vp);
	uio_t uio = ap->a_uio;
	off_t idx = uio_offset(uio), i;
	struct kwr_dirent *de;
	struct dirent d;
	int error = 0, n = 0;

	if (ap->a_flags & (VNODE_READDIR_EXTENDED | VNODE_READDIR_REQSEEKOFF)) {
		return EINVAL;
	}
	if (dp->n_type != VDIR) {
		return ENOTDIR;
	}
	if (idx < 0) {
		return EINVAL;
	}
	lck_mtx_lock(&kwr_lock);
	de = TAILQ_FIRST(&dp->n_dir);
	for (i = 2; de && i < idx; i++) {
		de = TAILQ_NEXT(de, d_link);
	}
	for (;;) {
		const char *name;
		size_t len;
		struct kwr_node *np;

		if (idx == 0) {
			name = "."; len = 1; np = dp;
		} else if (idx == 1) {
			name = ".."; len = 2; np = dp->n_parent ? dp->n_parent : dp;
		} else if (de) {
			name = de->d_name; len = de->d_namlen; np = de->d_node;
		} else {
			break;
		}
		bzero(&d, sizeof(d));
		d.d_ino = (ino_t)np->n_ino;
		d.d_type = (uint8_t)IFTODT(VTTOIF(np->n_type));
		d.d_namlen = (uint8_t)len;
		memcpy(d.d_name, name, len);
		d.d_reclen = (uint16_t)((offsetof(struct dirent, d_name) + len + 1 + 3) & ~3);
		if (uio_resid(uio) < d.d_reclen) {
			break;
		}
		/* uiomove may fault: not under kwr_lock */
		lck_mtx_unlock(&kwr_lock);
		error = uiomove((caddr_t)&d, d.d_reclen, uio);
		lck_mtx_lock(&kwr_lock);
		if (error) {
			break;
		}
		n++;
		if (idx++ >= 2) {
			/* the list may have changed: find the next entry again */
			de = TAILQ_FIRST(&dp->n_dir);
			for (i = 2; de && i < idx; i++) {
				de = TAILQ_NEXT(de, d_link);
			}
		} else if (idx == 2) {
			de = TAILQ_FIRST(&dp->n_dir);
		}
	}
	if (ap->a_eofflag) {
		*ap->a_eofflag = (idx >= 2 && de == NULL);
	}
	lck_mtx_unlock(&kwr_lock);
	uio_setoffset(uio, idx);
	if (ap->a_numdirent) {
		*ap->a_numdirent = n;
	}
	return error;
}

static int
kwr_vnop_readlink(struct vnop_readlink_args *ap)
{
	struct kwr_node *np = VTOK(ap->a_vp);
	int error;

	if (np->n_type != VLNK) {
		return EINVAL;
	}
	lck_rw_lock_shared(&np->n_rwlock);
	error = uiomove((caddr_t)np->n_data, (int)MIN(np->n_size, uio_resid(ap->a_uio)), ap->a_uio);
	lck_rw_unlock_shared(&np->n_rwlock);
	return error;
}

#pragma mark attributes

static int
kwr_vnop_getattr(struct vnop_getattr_args *ap)
{
	vnode_t vp = ap->a_vp;
	struct kwr_node *np = VTOK(vp);
	struct vnode_attr *vap = ap->a_vap;
	struct kwr_node *parent;

	lck_mtx_lock(&kwr_lock);
	parent = np->n_parent ? np->n_parent : np;
	VATTR_RETURN(vap, va_type, np->n_type);
	VATTR_RETURN(vap, va_mode, np->n_mode);
	VATTR_RETURN(vap, va_nlink, np->n_nlink);
	VATTR_RETURN(vap, va_uid, np->n_uid);
	VATTR_RETURN(vap, va_gid, np->n_gid);
	VATTR_RETURN(vap, va_fsid, vfs_statfs(vnode_mount(vp))->f_fsid.val[0]);
	VATTR_RETURN(vap, va_fileid, np->n_ino);
	VATTR_RETURN(vap, va_linkid, np->n_ino);
	VATTR_RETURN(vap, va_parentid, parent->n_ino);
	VATTR_RETURN(vap, va_data_size, np->n_type == VDIR ? (off_t)(np->n_dircount + 2) * 32 : np->n_size);
	VATTR_RETURN(vap, va_total_size, np->n_size);
	VATTR_RETURN(vap, va_data_alloc, round_page_64(np->n_size));
	VATTR_RETURN(vap, va_total_alloc, round_page_64(np->n_size));
	VATTR_RETURN(vap, va_iosize, PAGE_SIZE);
	VATTR_RETURN(vap, va_access_time, np->n_atime);
	VATTR_RETURN(vap, va_modify_time, np->n_mtime);
	VATTR_RETURN(vap, va_change_time, np->n_ctime);
	VATTR_RETURN(vap, va_create_time, np->n_btime);
	VATTR_RETURN(vap, va_flags, np->n_flags);
	VATTR_RETURN(vap, va_rdev, np->n_rdev);
	VATTR_RETURN(vap, va_gen, 0);
	VATTR_RETURN(vap, va_filerev, 0);
	VATTR_RETURN(vap, va_encoding, 0);
	if (np->n_type == VDIR) {
		VATTR_RETURN(vap, va_nchildren, np->n_dircount);
		VATTR_RETURN(vap, va_dirlinkcount, 1);
	}
	lck_mtx_unlock(&kwr_lock);
	return 0;
}

static int
kwr_truncate(vnode_t vp, struct kwr_node *np, off_t size)
{
	struct kwr_mount *km = MPTOK(vnode_mount(vp));
	off_t old;
	int error;

	if (np->n_type == VDIR) {
		return EISDIR;
	}
	if (np->n_type != VREG) {
		return EINVAL;
	}
	/* mapped pages past the new end must not be written back */
	lck_rw_lock_exclusive(&np->n_rwlock);
	old = np->n_size;
	error = kwr_resize(km, np, size);
	if (error == 0) {
		kwr_touch(&np->n_mtime);
		np->n_ctime = np->n_mtime;
	}
	lck_rw_unlock_exclusive(&np->n_rwlock);
	if (error == 0 && old != size) {
		ubc_setsize(vp, size);
	}
	return error;
}

static int
kwr_vnop_setattr(struct vnop_setattr_args *ap)
{
	vnode_t vp = ap->a_vp;
	struct kwr_node *np = VTOK(vp);
	struct vnode_attr *vap = ap->a_vap;
	int error = 0;

	if (VATTR_IS_ACTIVE(vap, va_data_size)) {
		error = kwr_truncate(vp, np, vap->va_data_size);
		if (error) {
			return error;
		}
		VATTR_SET_SUPPORTED(vap, va_data_size);
	}
	lck_mtx_lock(&kwr_lock);
	if (VATTR_IS_ACTIVE(vap, va_mode)) {
		np->n_mode = vap->va_mode & ALLPERMS;
		VATTR_SET_SUPPORTED(vap, va_mode);
	}
	if (VATTR_IS_ACTIVE(vap, va_uid)) {
		np->n_uid = vap->va_uid;
		VATTR_SET_SUPPORTED(vap, va_uid);
	}
	if (VATTR_IS_ACTIVE(vap, va_gid)) {
		np->n_gid = vap->va_gid;
		VATTR_SET_SUPPORTED(vap, va_gid);
	}
	if (VATTR_IS_ACTIVE(vap, va_flags)) {
		np->n_flags = vap->va_flags;
		VATTR_SET_SUPPORTED(vap, va_flags);
	}
	if (VATTR_IS_ACTIVE(vap, va_access_time)) {
		np->n_atime = vap->va_access_time;
		VATTR_SET_SUPPORTED(vap, va_access_time);
	}
	if (VATTR_IS_ACTIVE(vap, va_modify_time)) {
		np->n_mtime = vap->va_modify_time;
		VATTR_SET_SUPPORTED(vap, va_modify_time);
	}
	if (VATTR_IS_ACTIVE(vap, va_create_time)) {
		np->n_btime = vap->va_create_time;
		VATTR_SET_SUPPORTED(vap, va_create_time);
	}
	if (VATTR_IS_ACTIVE(vap, va_change_time)) {
		VATTR_SET_SUPPORTED(vap, va_change_time);
	}
	kwr_touch(&np->n_ctime);
	lck_mtx_unlock(&kwr_lock);
	return 0;
}

#pragma mark data

static int
kwr_vnop_read(struct vnop_read_args *ap)
{
	vnode_t vp = ap->a_vp;
	struct kwr_node *np = VTOK(vp);
	uio_t uio = ap->a_uio;
	off_t off = uio_offset(uio);
	int error = 0;

	if (np->n_type == VDIR) {
		return EISDIR;
	}
	if (np->n_type != VREG) {
		return EINVAL;
	}
	if (off < 0) {
		return EINVAL;
	}
	/* pages dirtied through a mapping first */
	if (ubc_pages_resident(vp)) {
		(void)ubc_msync(vp, 0, ubc_getsize(vp), NULL, UBC_PUSHDIRTY | UBC_SYNC);
	}
	lck_rw_lock_shared(&np->n_rwlock);
	if (off < np->n_size) {
		user_ssize_t n = MIN(uio_resid(uio), np->n_size - off);
		error = uiomove((caddr_t)(np->n_data + off), (int)n, uio);
	}
	lck_rw_unlock_shared(&np->n_rwlock);
	kwr_touch(&np->n_atime);
	return error;
}

static int
kwr_vnop_write(struct vnop_write_args *ap)
{
	vnode_t vp = ap->a_vp;
	struct kwr_node *np = VTOK(vp);
	struct kwr_mount *km = MPTOK(vnode_mount(vp));
	uio_t uio = ap->a_uio;
	off_t off, end, old;
	int error;

	if (np->n_type == VDIR) {
		return EISDIR;
	}
	if (np->n_type != VREG) {
		return EINVAL;
	}
	if (ubc_pages_resident(vp)) {
		(void)ubc_msync(vp, 0, ubc_getsize(vp), NULL, UBC_PUSHDIRTY | UBC_SYNC);
	}
	lck_rw_lock_exclusive(&np->n_rwlock);
	old = np->n_size;
	off = (ap->a_ioflag & IO_APPEND) ? np->n_size : uio_offset(uio);
	if (off < 0) {
		lck_rw_unlock_exclusive(&np->n_rwlock);
		return EINVAL;
	}
	uio_setoffset(uio, off);
	end = off + uio_resid(uio);
	error = kwr_own_data(km, np);
	if (error == 0 && end > np->n_size) {
		error = kwr_resize(km, np, end);
	}
	if (error == 0 && end > off) {
		error = uiomove((caddr_t)(np->n_data + off), (int)(end - off), uio);
		kwr_touch(&np->n_mtime);
		np->n_ctime = np->n_mtime;
	}
	lck_rw_unlock_exclusive(&np->n_rwlock);
	if (np->n_size != old) {
		ubc_setsize(vp, np->n_size);
	}
	if (error == 0 && end > off && ubc_pages_resident(vp)) {
		(void)ubc_msync(vp, trunc_page_64(off), round_page_64(end), NULL, UBC_INVALIDATE);
	}
	return error;
}

/* The kernel address of a UPL's page: kernel VA is physical memory. */
static uint8_t *
kwr_upl_page(upl_t upl, int index)
{
	upl_page_info_t *pl = ubc_upl_pageinfo(upl);

	return (uint8_t *)(uintptr_t)ptoa_64(upl_phys_page(pl, index));
}

static int
kwr_vnop_pagein(struct vnop_pagein_args *ap)
{
	struct kwr_node *np = VTOK(ap->a_vp);
	upl_t upl = ap->a_pl;
	upl_offset_t pl_off = ap->a_pl_offset;
	off_t f_off = ap->a_f_offset;
	size_t size = ap->a_size, done;
	int flags = ap->a_flags;

	if (upl == NULL) {
		return EINVAL;
	}
	if (np == NULL || np->n_type != VREG || f_off < 0 || (pl_off & PAGE_MASK)) {
		if (!(flags & UPL_NOCOMMIT)) {
			ubc_upl_abort_range(upl, pl_off, (upl_size_t)size, UPL_ABORT_ERROR | UPL_ABORT_FREE_ON_EMPTY);
		}
		return EINVAL;
	}
	lck_rw_lock_shared(&np->n_rwlock);
	for (done = 0; done < size; done += PAGE_SIZE) {
		uint8_t *page = kwr_upl_page(upl, (int)((pl_off + done) / PAGE_SIZE));
		off_t o = f_off + (off_t)done;
		size_t n = 0;

		if (o < np->n_size) {
			n = (size_t)MIN((off_t)PAGE_SIZE, np->n_size - o);
			memcpy(page, np->n_data + o, n);
		}
		if (n < PAGE_SIZE) {
			bzero(page + n, PAGE_SIZE - n);
		}
	}
	lck_rw_unlock_shared(&np->n_rwlock);
	if (!(flags & UPL_NOCOMMIT)) {
		ubc_upl_commit_range(upl, pl_off, (upl_size_t)size,
		    UPL_COMMIT_CLEAR_DIRTY | UPL_COMMIT_FREE_ON_EMPTY);
	}
	return 0;
}

static int
kwr_vnop_pageout(struct vnop_pageout_args *ap)
{
	vnode_t vp = ap->a_vp;
	struct kwr_node *np = VTOK(vp);
	struct kwr_mount *km = MPTOK(vnode_mount(vp));
	upl_t upl = ap->a_pl;
	upl_offset_t pl_off = ap->a_pl_offset;
	off_t f_off = ap->a_f_offset;
	size_t size = ap->a_size, done;
	int flags = ap->a_flags, error = 0;

	if (upl == NULL) {
		return EINVAL;
	}
	if (np == NULL || np->n_type != VREG || f_off < 0 || (pl_off & PAGE_MASK)) {
		error = EINVAL;
		goto out;
	}
	lck_rw_lock_exclusive(&np->n_rwlock);
	error = kwr_own_data(km, np);
	for (done = 0; error == 0 && done < size; done += PAGE_SIZE) {
		off_t o = f_off + (off_t)done;
		if (o >= np->n_size) {
			break;  /* past EOF: nothing to keep */
		}
		size_t n = (size_t)MIN((off_t)PAGE_SIZE, np->n_size - o);
		memcpy(np->n_data + o, kwr_upl_page(upl, (int)((pl_off + done) / PAGE_SIZE)), n);
	}
	lck_rw_unlock_exclusive(&np->n_rwlock);
out:
	if (!(flags & UPL_NOCOMMIT)) {
		if (error) {
			ubc_upl_abort_range(upl, pl_off, (upl_size_t)size, UPL_ABORT_FREE_ON_EMPTY);
		} else {
			ubc_upl_commit_range(upl, pl_off, (upl_size_t)size,
			    UPL_COMMIT_CLEAR_DIRTY | UPL_COMMIT_FREE_ON_EMPTY);
		}
	}
	return error;
}

#pragma mark small operations

static int
kwr_vnop_nop(__unused void *ap)
{
	return 0;
}

static int
kwr_vnop_open(struct vnop_open_args *ap)
{
	(void)ap;
	return 0;
}

static int
kwr_vnop_ioctl(__unused struct vnop_ioctl_args *ap)
{
	return ENOTTY;
}

static int
kwr_vnop_select(__unused struct vnop_select_args *ap)
{
	return 1;
}

static int
kwr_vnop_pathconf(struct vnop_pathconf_args *ap)
{
	switch (ap->a_name) {
	case _PC_LINK_MAX:
		*ap->a_retval = 32767;
		return 0;
	case _PC_NAME_MAX:
		*ap->a_retval = KWR_MAXNAME;
		return 0;
	case _PC_PATH_MAX:
		*ap->a_retval = PATH_MAX;
		return 0;
	case _PC_PIPE_BUF:
		*ap->a_retval = PIPE_BUF;
		return 0;
	case _PC_CHOWN_RESTRICTED:
		*ap->a_retval = 200112;
		return 0;
	case _PC_NO_TRUNC:
		*ap->a_retval = 200112;
		return 0;
	case _PC_CASE_SENSITIVE:
		*ap->a_retval = 1;
		return 0;
	case _PC_CASE_PRESERVING:
		*ap->a_retval = 1;
		return 0;
	case _PC_FILESIZEBITS:
		*ap->a_retval = 64;
		return 0;
	default:
		return EINVAL;
	}
}

static int
kwr_vnop_getxattr(__unused struct vnop_getxattr_args *ap)
{
	return ENOATTR;
}

static int
kwr_vnop_listxattr(struct vnop_listxattr_args *ap)
{
	if (ap->a_size) {
		*ap->a_size = 0;
	}
	return 0;
}

static int
kwr_vnop_setxattr(__unused struct vnop_setxattr_args *ap)
{
	return ENOTSUP;
}

static int
kwr_vnop_removexattr(__unused struct vnop_removexattr_args *ap)
{
	return ENOATTR;
}

static int
kwr_vnop_blktooff(struct vnop_blktooff_args *ap)
{
	*ap->a_offset = (off_t)ap->a_lblkno * PAGE_SIZE;
	return 0;
}

static int
kwr_vnop_offtoblk(struct vnop_offtoblk_args *ap)
{
	*ap->a_lblkno = (daddr64_t)(ap->a_offset / PAGE_SIZE);
	return 0;
}

static int
kwr_vnop_blockmap(__unused struct vnop_blockmap_args *ap)
{
	return ENOTSUP;
}

static const struct vnodeopv_entry_desc kwr_vnodeop_entries[] = {
	{ &vnop_default_desc, (VOPFUNC)vn_default_error },
	{ &vnop_lookup_desc, (VOPFUNC)kwr_vnop_lookup },
	{ &vnop_create_desc, (VOPFUNC)kwr_vnop_create },
	{ &vnop_mknod_desc, (VOPFUNC)kwr_vnop_mknod },
	{ &vnop_open_desc, (VOPFUNC)kwr_vnop_open },
	{ &vnop_close_desc, (VOPFUNC)kwr_vnop_nop },
	{ &vnop_access_desc, (VOPFUNC)kwr_vnop_nop },
	{ &vnop_getattr_desc, (VOPFUNC)kwr_vnop_getattr },
	{ &vnop_setattr_desc, (VOPFUNC)kwr_vnop_setattr },
	{ &vnop_read_desc, (VOPFUNC)kwr_vnop_read },
	{ &vnop_write_desc, (VOPFUNC)kwr_vnop_write },
	{ &vnop_ioctl_desc, (VOPFUNC)kwr_vnop_ioctl },
	{ &vnop_select_desc, (VOPFUNC)kwr_vnop_select },
	{ &vnop_revoke_desc, (VOPFUNC)nop_revoke },
	{ &vnop_mmap_desc, (VOPFUNC)kwr_vnop_nop },
	{ &vnop_mnomap_desc, (VOPFUNC)kwr_vnop_nop },
	{ &vnop_fsync_desc, (VOPFUNC)kwr_vnop_nop },
	{ &vnop_remove_desc, (VOPFUNC)kwr_vnop_remove },
	{ &vnop_link_desc, (VOPFUNC)kwr_vnop_link },
	{ &vnop_rename_desc, (VOPFUNC)kwr_vnop_rename },
	{ &vnop_mkdir_desc, (VOPFUNC)kwr_vnop_mkdir },
	{ &vnop_rmdir_desc, (VOPFUNC)kwr_vnop_rmdir },
	{ &vnop_symlink_desc, (VOPFUNC)kwr_vnop_symlink },
	{ &vnop_readdir_desc, (VOPFUNC)kwr_vnop_readdir },
	{ &vnop_readlink_desc, (VOPFUNC)kwr_vnop_readlink },
	{ &vnop_inactive_desc, (VOPFUNC)kwr_vnop_inactive },
	{ &vnop_reclaim_desc, (VOPFUNC)kwr_vnop_reclaim },
	{ &vnop_pathconf_desc, (VOPFUNC)kwr_vnop_pathconf },
	{ &vnop_advlock_desc, (VOPFUNC)err_advlock },
	{ &vnop_pagein_desc, (VOPFUNC)kwr_vnop_pagein },
	{ &vnop_pageout_desc, (VOPFUNC)kwr_vnop_pageout },
	{ &vnop_blktooff_desc, (VOPFUNC)kwr_vnop_blktooff },
	{ &vnop_offtoblk_desc, (VOPFUNC)kwr_vnop_offtoblk },
	{ &vnop_blockmap_desc, (VOPFUNC)kwr_vnop_blockmap },
	{ &vnop_getxattr_desc, (VOPFUNC)kwr_vnop_getxattr },
	{ &vnop_setxattr_desc, (VOPFUNC)kwr_vnop_setxattr },
	{ &vnop_removexattr_desc, (VOPFUNC)kwr_vnop_removexattr },
	{ &vnop_listxattr_desc, (VOPFUNC)kwr_vnop_listxattr },
	{ (struct vnodeop_desc *)NULL, (VOPFUNC)NULL }
};

static struct vnodeopv_desc kwr_vnodeop_opv_desc = {
	&kwr_vnodeop_p, (struct vnodeopv_entry_desc *)kwr_vnodeop_entries
};

#pragma mark the initrd

static uint64_t
kwr_hex(const char *s)
{
	uint64_t v = 0;

	for (int i = 0; i < 8; i++) {
		char c = s[i];
		v <<= 4;
		if (c >= '0' && c <= '9') {
			v |= (uint64_t)(c - '0');
		} else if (c >= 'a' && c <= 'f') {
			v |= (uint64_t)(c - 'a' + 10);
		} else if (c >= 'A' && c <= 'F') {
			v |= (uint64_t)(c - 'A' + 10);
		}
	}
	return v;
}

/* The directory node for path's parent, made as needed; *leaf its last component. */
static struct kwr_node *
kwr_cpio_dir(struct kwr_mount *km, const char *path, size_t len, const char **leaf, size_t *leaflen)
{
	struct kwr_node *dp = km->km_root;
	size_t i = 0;

	for (;;) {
		while (i < len && path[i] == '/') {
			i++;
		}
		size_t j = i;
		while (j < len && path[j] != '/') {
			j++;
		}
		size_t k = j;
		while (k < len && path[k] == '/') {
			k++;
		}
		if (k >= len) {
			*leaf = path + i;
			*leaflen = j - i;
			return dp;
		}
		/* an intermediate component */
		if (!(j - i == 1 && path[i] == '.')) {
			struct kwr_dirent *de = kwr_dir_find(dp, path + i, j - i);
			if (de == NULL) {
				struct kwr_node *np = kwr_node_alloc(km, VDIR, 0755, 0, 0);
				if (kwr_dir_add_entry(dp, path + i, j - i, np, Z_WAITOK)) {
					kwr_node_free(km, np);
					return NULL;
				}
				dp = np;
			} else if (de->d_node->n_type == VDIR) {
				dp = de->d_node;
			} else {
				return NULL;
			}
		}
		i = j;
	}
}

static int
kwr_cpio_load(struct kwr_mount *km, uint8_t *base, uint64_t size)
{
	uint64_t off = 0;
	unsigned files = 0;

	while (off + 110 <= size) {
		const char *h = (const char *)(base + off);
		if (memcmp(h, "070701", 6) != 0 && memcmp(h, "070702", 6) != 0) {
			printf("kwramfs: bad cpio header at %llu\n", off);
			return EINVAL;
		}
		uint32_t mode = (uint32_t)kwr_hex(h + 14);
		uint32_t uid = (uint32_t)kwr_hex(h + 22);
		uint32_t gid = (uint32_t)kwr_hex(h + 30);
		uint64_t mtime = kwr_hex(h + 46);
		uint64_t fsize = kwr_hex(h + 54);
		uint32_t rmaj = (uint32_t)kwr_hex(h + 78), rmin = (uint32_t)kwr_hex(h + 86);
		uint64_t nsize = kwr_hex(h + 94);
		const char *name = h + 110;
		uint64_t data = (off + 110 + nsize + 3) & ~3ULL;
		uint64_t next = (data + fsize + 3) & ~3ULL;

		if (nsize == 0 || data + fsize > size) {
			return EINVAL;
		}
		size_t nlen = strnlen(name, (size_t)nsize);
		if (nlen == 10 && memcmp(name, "TRAILER!!!", 10) == 0) {
			break;
		}
		const char *leaf = NULL;
		size_t leaflen = 0;
		struct kwr_node *dp = kwr_cpio_dir(km, name, nlen, &leaf, &leaflen);
		if (dp == NULL || leaflen == 0 || (leaflen == 1 && leaf[0] == '.')) {
			/* "." (the root itself) or junk */
			if (leaflen == 1 && leaf[0] == '.') {
				km->km_root->n_mode = mode & ALLPERMS;
			}
			off = next;
			continue;
		}
		enum vtype type;
		switch (mode & S_IFMT) {
		case S_IFDIR: type = VDIR; break;
		case S_IFREG: type = VREG; break;
		case S_IFLNK: type = VLNK; break;
		case S_IFCHR: type = VCHR; break;
		case S_IFBLK: type = VBLK; break;
		case S_IFIFO: type = VFIFO; break;
		case S_IFSOCK: type = VSOCK; break;
		default: type = VNON; break;
		}
		if (type == VNON) {
			off = next;
			continue;
		}
		struct kwr_dirent *de = kwr_dir_find(dp, leaf, leaflen);
		struct kwr_node *np;
		if (de && de->d_node->n_type == VDIR && type == VDIR) {
			np = de->d_node;        /* made earlier as an intermediate */
			np->n_mode = mode & ALLPERMS;
			np->n_uid = uid;
			np->n_gid = gid;
		} else if (de) {
			off = next;             /* duplicate name: the first wins */
			continue;
		} else {
			np = kwr_node_alloc(km, type, mode, uid, gid);
			if (type == VREG || type == VLNK) {
				np->n_data = base + data;       /* borrowed until written */
				np->n_size = (off_t)fsize;
			}
			if (type == VCHR || type == VBLK) {
				np->n_rdev = makedev(rmaj, rmin);
			}
			int error = kwr_dir_add_entry(dp, leaf, leaflen, np, Z_WAITOK);
			if (error) {
				kwr_node_free(km, np);
				return error;
			}
		}
		np->n_mtime.tv_sec = (time_t)mtime;
		np->n_atime = np->n_ctime = np->n_btime = np->n_mtime;
		files++;
		off = next;
	}
	printf("kwramfs: %u files from the initrd (%llu KiB)\n", files, size >> 10);
	return 0;
}

#pragma mark vfs operations

static int
kwr_mount_init(mount_t mp)
{
	struct kwr_mount *km = kalloc_type(struct kwr_mount, Z_WAITOK | Z_ZERO | Z_NOFAIL);

	km->km_mp = mp;
	km->km_root = kwr_node_alloc(km, VDIR, 01777, 0, 0);
	km->km_root->n_parent = NULL;
	vfs_setfsprivate(mp, km);
	vfs_getnewfsid(mp);
	vfs_setflags(mp, MNT_LOCAL | MNT_DOVOLFS);
	vfs_setlocklocal(mp);
	return 0;
}

static int
kwr_vfs_mount(mount_t mp, __unused vnode_t devvp, __unused user_addr_t data, vfs_context_t ctx)
{
	if (vfs_isupdate(mp)) {
		return 0;
	}
	kwr_mount_init(mp);
	MPTOK(mp)->km_root->n_uid = kwr_ctx_uid(ctx);
	MPTOK(mp)->km_root->n_mode = 01777;
	(void)strlcpy(vfs_statfs(mp)->f_mntfromname, KWR_NAME, MAXPATHLEN);
	return 0;
}

static int
kwr_vfs_start(__unused mount_t mp, __unused int flags, __unused vfs_context_t ctx)
{
	return 0;
}

/* free a whole tree; kwr_lock held, no vnodes left */
static void
kwr_free_tree(struct kwr_mount *km, struct kwr_node *dp)
{
	struct kwr_dirent *de;

	while ((de = TAILQ_FIRST(&dp->n_dir)) != NULL) {
		struct kwr_node *np = de->d_node;
		TAILQ_REMOVE(&dp->n_dir, de, d_link);
		kfree_data(de, sizeof(*de) + de->d_namlen + 1);
		if (np->n_type == VDIR) {
			kwr_free_tree(km, np);
			kwr_node_free(km, np);
		} else if (--np->n_nlink == 0) {
			kwr_node_free(km, np);
		}
	}
}

static int
kwr_vfs_unmount(mount_t mp, int mntflags, __unused vfs_context_t ctx)
{
	struct kwr_mount *km = MPTOK(mp);
	int error;

	error = vflush(mp, NULLVP, (mntflags & MNT_FORCE) ? FORCECLOSE : 0);
	if (error) {
		return error;
	}
	lck_mtx_lock(&kwr_lock);
	kwr_free_tree(km, km->km_root);
	lck_mtx_unlock(&kwr_lock);
	kwr_node_free(km, km->km_root);
	vfs_setfsprivate(mp, NULL);
	kfree_type(struct kwr_mount, km);
	return 0;
}

static int
kwr_vfs_root(mount_t mp, vnode_t *vpp, __unused vfs_context_t ctx)
{
	return kwr_vnode_get(mp, MPTOK(mp)->km_root, NULLVP, NULL, vpp);
}

static int
kwr_vfs_getattr(mount_t mp, struct vfs_attr *fsap, __unused vfs_context_t ctx)
{
	struct kwr_mount *km = MPTOK(mp);
	uint64_t total = (uint64_t)max_mem / PAGE_SIZE;
	uint64_t used = km->km_bytes / PAGE_SIZE;

	VFSATTR_RETURN(fsap, f_bsize, PAGE_SIZE);
	VFSATTR_RETURN(fsap, f_iosize, PAGE_SIZE);
	VFSATTR_RETURN(fsap, f_blocks, total);
	VFSATTR_RETURN(fsap, f_bfree, total > used ? total - used : 0);
	VFSATTR_RETURN(fsap, f_bavail, total > used ? total - used : 0);
	VFSATTR_RETURN(fsap, f_bused, used);
	VFSATTR_RETURN(fsap, f_files, km->km_nodes + 1000000);
	VFSATTR_RETURN(fsap, f_ffree, 1000000);
	VFSATTR_RETURN(fsap, f_fssubtype, 0);
	if (VFSATTR_IS_ACTIVE(fsap, f_capabilities)) {
		vol_capabilities_attr_t *cap = &fsap->f_capabilities;
		cap->capabilities[VOL_CAPABILITIES_FORMAT] =
		    VOL_CAP_FMT_SYMBOLICLINKS | VOL_CAP_FMT_HARDLINKS |
		    VOL_CAP_FMT_CASE_SENSITIVE | VOL_CAP_FMT_CASE_PRESERVING |
		    VOL_CAP_FMT_FAST_STATFS | VOL_CAP_FMT_2TB_FILESIZE |
		    VOL_CAP_FMT_HIDDEN_FILES;
		cap->capabilities[VOL_CAPABILITIES_INTERFACES] = 0;
		cap->capabilities[VOL_CAPABILITIES_RESERVED1] = 0;
		cap->capabilities[VOL_CAPABILITIES_RESERVED2] = 0;
		cap->valid[VOL_CAPABILITIES_FORMAT] = cap->capabilities[VOL_CAPABILITIES_FORMAT] |
		    VOL_CAP_FMT_PERSISTENTOBJECTIDS | VOL_CAP_FMT_JOURNAL | VOL_CAP_FMT_SPARSE_FILES;
		cap->valid[VOL_CAPABILITIES_INTERFACES] = VOL_CAP_INT_ADVLOCK | VOL_CAP_INT_FLOCK |
		    VOL_CAP_INT_EXTENDED_ATTR;
		cap->valid[VOL_CAPABILITIES_RESERVED1] = 0;
		cap->valid[VOL_CAPABILITIES_RESERVED2] = 0;
		VFSATTR_SET_SUPPORTED(fsap, f_capabilities);
	}
	return 0;
}

static int
kwr_vfs_sync(__unused mount_t mp, __unused int waitfor, __unused vfs_context_t ctx)
{
	return 0;
}

static int
kwr_vfs_init(__unused struct vfsconf *vfsp)
{
	return 0;
}

static struct vfsops kwr_vfsops = {
	.vfs_mount = kwr_vfs_mount,
	.vfs_start = kwr_vfs_start,
	.vfs_unmount = kwr_vfs_unmount,
	.vfs_root = kwr_vfs_root,
	.vfs_getattr = kwr_vfs_getattr,
	.vfs_sync = kwr_vfs_sync,
	.vfs_init = kwr_vfs_init,
};

static int
kwr_register(void)
{
	static struct vnodeopv_desc *descs[] = { &kwr_vnodeop_opv_desc, NULL };
	struct vfs_fsentry vfe;

	if (kwr_vfstable) {
		return 0;
	}
	bzero(&vfe, sizeof(vfe));
	vfe.vfe_vfsops = &kwr_vfsops;
	vfe.vfe_vopcnt = 1;
	vfe.vfe_opvdescs = descs;
	strlcpy(vfe.vfe_fsname, KWR_NAME, sizeof(vfe.vfe_fsname));
	vfe.vfe_flags = VFS_TBLTHREADSAFE | VFS_TBLFSNODELOCK | VFS_TBLNOTYPENUM |
	    VFS_TBLLOCALVOL | VFS_TBL64BITREADY | VFS_TBLNATIVEXATTR;
	return vfs_fsadd(&vfe, &kwr_vfstable);
}

/*
 * mountroot (bsd_init via setconf): the initrd as the root file system.
 */
int kwramfs_mountroot(void);
int
kwramfs_mountroot(void)
{
	uint64_t size = 0;
	uint64_t archive_size;
	uint8_t *initrd = NULL;
	uint8_t *archive;
	mount_t mp;
	int error;

	error = kwr_register();
	if (error) {
		printf("kwramfs: vfs_fsadd: %d\n", error);
		return error;
	}
#if defined(__wasm__)
	initrd = wasm_boot_initrd(&size);
#endif
	if (initrd == NULL) {
		printf("kwramfs: no initrd\n");
		return ENOENT;
	}
	error = vfs_rootmountalloc(KWR_NAME, KWR_NAME, &mp);
	if (error) {
		return error;
	}
	kwr_mount_init(mp);
	archive = initrd;
	archive_size = size;
#if defined(__wasm__)
	if (size >= 4 && initrd[0] == 0x28 && initrd[1] == 0xb5 &&
	    initrd[2] == 0x2f && initrd[3] == 0xfd) {
		uint64_t plain_size = wasm_zstd_size(initrd, size);
		if (plain_size == 0) {
			printf("kwramfs: bad zstd initrd header\n");
			return EINVAL;
		}
		uint64_t alloc_size = plain_size + KWR_ZSTD_SLACK;
		uint8_t *plain = (uint8_t *)kalloc_data(alloc_size, Z_WAITOK);
		if (plain == NULL) {
			return ENOMEM;
		}
		int64_t n = wasm_zstd_decompress(initrd, size, plain, alloc_size);
		if (n < 0 || (uint64_t)n != plain_size) {
			printf("kwramfs: zstd initrd decompression failed (%lld)\n", (long long)n);
			kfree_data(plain, alloc_size);
			return EINVAL;
		}
		archive = plain;
		archive_size = plain_size;
		/* archive stays allocated: file data borrows its bytes */
	}
#endif
	error = kwr_cpio_load(MPTOK(mp), archive, archive_size);
	if (error) {
		printf("kwramfs: the initrd is not a newc cpio archive (%d)\n", error);
		return error;
	}
	vfs_clearflags(mp, MNT_RDONLY);
	vfs_unbusy(mp);
	mount_list_add(mp);
	return 0;
}

int kwramfs_init(void);
/* Register the file system type (for mounts other than the root). */
int
kwramfs_init(void)
{
	return kwr_register();
}
