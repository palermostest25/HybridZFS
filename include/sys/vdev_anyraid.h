// SPDX-License-Identifier: CDDL-1.0
/*
 * This file and its contents are supplied under the terms of the
 * Common Development and Distribution License ("CDDL"), version 1.0.
 * You may only use this file in accordance with the terms of version
 * 1.0 of the CDDL.
 *
 * A full copy of the text of the CDDL should have accompanied this
 * source.  A copy of the CDDL is also available via the Internet at
 * https://opensource.org/license/CDDL-1.0.
 */

/*
 * Copyright (c) 2025, Klara Inc.
 */

#ifndef _SYS_VDEV_ANYRAID_H
#define	_SYS_VDEV_ANYRAID_H

#include <sys/types.h>
#include <sys/vdev.h>
#include <sys/zfs_rlock.h>
#include <sys/dsl_scan.h>

#ifdef	__cplusplus
extern "C" {
#endif

typedef struct vdev_anyraid_node vdev_anyraid_node_t;

typedef enum vdev_anyraid_parity_type {
	VAP_MIRROR, // includes raid0, i.e. a 0-parity mirror
	VAP_RAIDZ,
	VAP_TYPES,
} vdev_anyraid_parity_type_t;

typedef struct vdev_anyraid_relocate_task {
	list_node_t	vart_node;
	uint8_t		vart_source_disk;
	uint8_t		vart_dest_disk;
	uint16_t	vart_source_idx;
	uint16_t	vart_dest_idx;
	uint32_t	vart_tile;
	uint32_t	vart_task;
	uint32_t	vart_dis_ms; // Only used during resume
} vdev_anyraid_relocate_task_t;

typedef struct vdev_anyraid_relocate {
	list_t 		var_list;
	list_t 		var_done_list;
	uint64_t	var_offset;
	uint64_t	var_task;
	uint64_t	var_synced_offset;
	uint64_t	var_synced_task;
	uint64_t	var_vd;

	anyraid_relocate_state_t var_state;
	uint64_t	var_start_time;
	uint64_t	var_end_time;
	uint64_t	var_tasks;	/* number of tiles to move */
	boolean_t	var_contracting;
	uint64_t	var_bytes_copied;
	uint64_t	var_outstanding_bytes;

	uint64_t	var_failed_offset;
	uint64_t	var_failed_task;
	boolean_t	var_waiting_for_resilver;
	uint64_t	var_dtl_gen;	/* counts DTL reassessments */
	uint64_t	var_failed_dtl_gen; /* when a failed copy began */
	uint64_t	var_offset_pertxg[TXG_SIZE];
	uint64_t	var_task_pertxg[TXG_SIZE];
	uint64_t	var_bytes_copied_pertxg[TXG_SIZE];

	kmutex_t	var_lock;
	kcondvar_t	var_cv;
	uint64_t	var_nonalloc;	/* dspace held back from the pool */
	uint64_t	var_object;
	/*
	 * Metaslabs disabled because their logical tiles could not be
	 * mapped, mostly while tiles are reserved for a relocation, and the
	 * number of logical tiles that can be used when that was found out.
	 */
	uint64_t	var_usable;
	uint8_t		*var_restricted;
	uint64_t	var_restricted_count;
} vdev_anyraid_relocate_t;

typedef struct vdev_anyraid {
	vdev_anyraid_parity_type_t vd_parity_type;
	/*
	 * The parity of the mismatched vdev; 0 for raid0, or the number of
	 * mirrors.
	 */
	uint_t		vd_nparity;
	uint8_t		vd_ndata;
	uint8_t		vd_width;
	uint64_t	vd_tile_size;

	krwlock_t	vd_lock;
	avl_tree_t	vd_tile_map;
	avl_tree_t	vd_children_tree;
	int64_t		vd_checkpoint_tile;
	uint8_t		vd_last_map;
	uint64_t	vd_last_map_txg;
	vdev_anyraid_node_t **vd_children;
	vdev_anyraid_relocate_t vd_relocate;
	int32_t		vd_contracting_leaf;
	zfs_rangelock_t	vd_rangelock;
} vdev_anyraid_t;

#define	VDEV_ANYRAID_MAX_DISKS	(1 << 8)

/*
 * ==========================================================================
 * Externally-accessed function definitions
 * ==========================================================================
 */
extern void vdev_anyraid_write_map_sync(vdev_t *vd, zio_t *pio, uint64_t txg,
    uint64_t *good_writes, int flags, vdev_config_sync_status_t status);

extern void vdev_anyraid_expand(vdev_t *tvd, vdev_t *newvd);
extern boolean_t vdev_anyraid_mapped(vdev_t *vd, uint64_t offset, uint64_t txg);
extern uint64_t vdev_anyraid_count(vdev_t *vd);
extern void vdev_anyraid_map(vdev_t *vd, uint64_t offset);
uint64_t vdev_anyraid_child_num_tiles(vdev_t *vd, vdev_t *cvd);
uint64_t vdev_anyraid_child_capacity(vdev_t *vd, vdev_t *cvd);
int spa_anyraid_relocate_get_stats(spa_t *spa,
    pool_anyraid_relocate_stat_t *pars);
int vdev_anyraid_check_contract(vdev_t *tvd, vdev_t *lvd, dmu_tx_t *tx);
struct metaslab **vdev_anyraid_contract_prepare(vdev_t *tvd, vdev_t *lvd,
    uint64_t *countp);
void vdev_anyraid_contract_unprepare(struct metaslab **mss, uint64_t count);
void vdev_anyraid_setup_contract(vdev_t *tvd, dmu_tx_t *tx);
void vdev_anyraid_compact_children(vdev_t *vd);
int vdev_anyraid_load(vdev_t *vd);
void anyraid_dtl_reassessed(vdev_t *vd);

vdev_anyraid_relocate_t *vdev_anyraid_relocate_status(vdev_t *vd);
int vdev_anyraid_setup_rebalance(vdev_t *vd, dmu_tx_t *tx);
void vdev_anyraid_update_limits(spa_t *spa);
void vdev_anyraid_clear_nonalloc(vdev_t *vd);
void spa_start_anyraid_relocate_thread(spa_t *spa);
dsl_scan_done_func_t *anyraid_setup_scan_done(spa_t *spa, uint64_t vd_id,
    void **arg);

#ifdef	__cplusplus
}
#endif

#endif /* _SYS_VDEV_ANYRAID_H */
