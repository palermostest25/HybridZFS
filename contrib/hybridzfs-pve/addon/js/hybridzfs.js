// SPDX-License-Identifier: AGPL-3.0-or-later
//
// HybridZFS additions to the Proxmox VE web interface: pools from disks of
// different sizes, disk management for ZFS pools, and file shares.
//
// Loaded after pvemanagerlib.js.  Every hook into an existing class checks
// that what it needs is there and otherwise leaves the class alone, so that
// a changed Proxmox VE release loses an addition instead of breaking.

Ext.ns('PVE.HybridZFS');

(function () {
    // No strict mode: Ext's callParent() needs Function.caller.

    const enc = Ext.htmlEncode;
    const GiB = 1024 * 1024 * 1024;

    PVE.HybridZFS.guard = function (what, code) {
        try {
            return code();
        } catch (err) {
            console.error(`HybridZFS: ${what} is not available:`, err);
            return undefined;
        }
    };

    PVE.HybridZFS.canModify = () => {
        let caps = Ext.state.Manager.get('GuiCap');
        return !!caps?.nodes['Sys.Modify'];
    };

    // Decimal units, as in the disk and pool lists of Proxmox VE.
    PVE.HybridZFS.size = (bytes) => Proxmox.Utils.format_size(bytes, true);

    Proxmox.Utils.override_task_descriptions?.({
        zfsadddisk: ['ZFS Pool', gettext('Add Disk')],
        zfsreplace: ['ZFS Pool', gettext('Replace Disk')],
        zfsremovedisk: ['ZFS Pool', gettext('Remove Disk')],
        zfsrebalance: ['ZFS Pool', gettext('Rebalance')],
        smbpermissions: [gettext('File Share'), gettext('Set Permissions')],
        smbshareremove: [gettext('File Share'), gettext('Remove')],
    });

    // --- capacity ---------------------------------------------------------

    PVE.HybridZFS.levels = {
        anymirror1: { kind: 'mirror', parity: 1, text: gettext('Mixed sizes: Mirror') },
        anymirror2: { kind: 'mirror', parity: 2, text: gettext('Mixed sizes: 3-way Mirror') },
        anyraidz1: { kind: 'raidz', parity: 1, text: gettext('Mixed sizes: RAIDZ') },
        anyraidz2: { kind: 'raidz', parity: 2, text: gettext('Mixed sizes: RAIDZ2') },
        anyraidz3: { kind: 'raidz', parity: 3, text: gettext('Mixed sizes: RAIDZ3') },
    };

    // The same arithmetic as the kernel (anyraid_calculate_size() and
    // calculate_asize() in vdev_anyraid.c): disks are cut into tiles, and
    // each stripe of tiles needs (data + parity) different disks.
    PVE.HybridZFS.tileSize = function (sizes) {
        const reserved = 270 * 1024 * 1024; // labels and tile maps
        let smallest = Math.min(...sizes) - reserved;
        if (smallest < 16 * GiB) {
            return undefined;
        }
        let tile = 16 * GiB;
        while (tile < smallest / 64) {
            tile *= 2;
        }
        return { tile, tiles: sizes.map((size) => Math.floor((size - reserved) / tile)) };
    };

    PVE.HybridZFS.usable = function (sizes, parity, data) {
        let width = parity + data;
        if (sizes.length < width) {
            return 0;
        }
        let layout = PVE.HybridZFS.tileSize(sizes);
        if (!layout) {
            return 0;
        }
        let fits = (rows) =>
            layout.tiles.reduce((sum, count) => sum + Math.min(count, rows), 0) >= rows * width;
        let low = 0;
        // a stripe does not use every disk, so there can be more stripes than
        // the largest disk has tiles
        let high = Math.floor(layout.tiles.reduce((sum, count) => sum + count, 0) / width);
        while (low < high) {
            let mid = Math.ceil((low + high) / 2);
            if (fits(mid)) {
                low = mid;
            } else {
                high = mid - 1;
            }
        }
        return low * data * layout.tile;
    };

    // The widest usable space, but prefer a layout that leaves room to take
    // a disk out later, and narrower stripes when it makes no difference.
    PVE.HybridZFS.bestData = function (sizes, parity) {
        let best;
        for (let data = 1; data + parity <= sizes.length; data++) {
            let usable = PVE.HybridZFS.usable(sizes, parity, data);
            let removable = data + parity < sizes.length;
            if (
                !best ||
                (removable && usable > best.usable) ||
                (!removable && data <= 2 && usable > best.usable)
            ) {
                best = { data, usable };
            }
        }
        return best?.data ?? 1;
    };

    // --- create dialog ----------------------------------------------------

    PVE.HybridZFS.extendCreate = function (win) {
        let level = win.down('field[name=raidlevel]');
        let disks = win.down('pmxMultiDiskSelector');
        let panel = win.down('inputpanel');
        if (!level?.getStore || !disks || !panel) {
            return;
        }

        const stockUrl = win.url;
        const levels = PVE.HybridZFS.levels;
        level.getStore().insert(
            0,
            Object.entries(levels).map(([key, info]) => ({ key, value: info.text })),
        );
        level.setConfig?.('matchFieldWidth', false);

        let dataField = Ext.create('Proxmox.form.KVComboBox', {
            name: 'data',
            fieldLabel: gettext('Data Disks'),
            comboItems: [],
            hidden: true,
            disabled: true,
            allowBlank: false,
            matchFieldWidth: false,
            autoEl: {
                tag: 'div',
                'data-qtip': gettext(
                    'Data disks per stripe. More give more space; fewer let you remove disks later.',
                ),
            },
        });
        let info = Ext.create('Ext.Component', {
            userCls: 'pmx-hint',
            hidden: true,
            margin: '5 0 5 0',
        });
        let column = level.up('container');
        column.add(dataField);
        let box = disks.up('container');
        box.insert(box.items.indexOf(disks) + 1, info);

        let chosen = false; // the user picked a width
        let updating = false;

        let update = function () {
            let current = levels[level.getValue()];
            win.url = current ? stockUrl.replace(/\/disks\/zfs$/, '/hybridzfs/pools') : stockUrl;
            info.setVisible(!!current);
            let isRaidz = current?.kind === 'raidz';
            dataField.setVisible(isRaidz);
            dataField.setDisabled(!isRaidz);
            if (!current) {
                return;
            }

            let sizes = disks.getSelection().map((rec) => Number(rec.get('size')));
            let count = sizes.length;
            let parity = current.parity;
            let render = PVE.HybridZFS.size;

            let data = 1;
            if (isRaidz) {
                let widths = [];
                let max = Math.max(count - parity, 1);
                for (let i = 1; i <= Math.min(max, 16); i++) {
                    let usable = PVE.HybridZFS.usable(sizes, parity, i);
                    widths.push([`${i}`, usable ? `${i} (${render(usable)})` : `${i}`]);
                }
                let old = dataField.getValue();
                updating = true;
                dataField.setComboItems(widths);
                let keep = chosen && Number(old) <= widths.length;
                data = keep ? Number(old) : PVE.HybridZFS.bestData(sizes, parity);
                dataField.setValue(`${data}`);
                updating = false;
            }

            let need = parity + data;
            let lines = [];
            if (count < parity + 1 + (isRaidz ? 1 : 0)) {
                lines.push(
                    Ext.String.format(
                        gettext('Select at least {0} disks. They can have different sizes.'),
                        parity + 1 + (isRaidz ? 1 : 0),
                    ),
                );
            } else if (!PVE.HybridZFS.tileSize(sizes)) {
                lines.push(gettext('Every disk must have at least 17 GiB.'));
            } else {
                let usable = PVE.HybridZFS.usable(sizes, parity, data);
                let total = sizes.reduce((a, b) => a + b, 0);
                let failures =
                    parity === 1
                        ? gettext('Any one disk can fail without data loss.')
                        : Ext.String.format(
                              gettext('Any {0} disks can fail without data loss.'),
                              parity,
                          );
                lines.push(
                    Ext.String.format(
                        gettext('About {0} usable of {1}.'),
                        `<b>${render(usable)}</b>`,
                        render(total),
                    ) + ` ${failures}`,
                );
                lines.push(
                    count > need
                        ? gettext('Disks can be added and removed later.')
                        : gettext('Disks can be added later. Before one can be removed, add another.'),
                );
            }
            lines.push(
                gettext('Experimental: only HybridZFS can read such a pool. Keep backups elsewhere.'),
            );
            info.setHtml(lines.join('<br>'));
        };

        level.on('change', () => {
            chosen = false;
            update();
        });
        dataField.on('change', () => {
            if (!updating) {
                chosen = true;
                update();
            }
        });
        disks.on('selectionchange', update);

        let origValues = panel.onGetValues;
        panel.onGetValues = function (values) {
            let res = origValues ? origValues.call(this, values) : values;
            if (levels[res.raidlevel]?.kind !== 'raidz') {
                delete res.data;
            }
            return res;
        };
    };

    // --- pool window ------------------------------------------------------

    Ext.define('PVE.HybridZFS.DiskEdit', {
        extend: 'Proxmox.window.Edit',

        method: 'POST',
        isCreate: true,
        showProgress: true,
        width: 500,
        fieldDefaults: { labelWidth: 120 },

        initComponent: function () {
            let me = this;

            let items = [];
            if (me.oldDisk) {
                items.push({
                    xtype: 'displayfield',
                    fieldLabel: gettext('Replace'),
                    value: enc(me.oldDisk),
                });
            }
            items.push({
                xtype: 'pmxDiskSelector',
                name: 'device',
                fieldLabel: me.oldDisk ? gettext('New Disk') : gettext('Disk'),
                nodename: me.nodename,
                diskType: 'unused',
                autoSelect: false,
                emptyText: gettext('Select a disk'),
                allowBlank: false,
            });
            if (me.withRebalance) {
                items.push({
                    xtype: 'proxmoxcheckbox',
                    name: 'rebalance',
                    fieldLabel: gettext('Rebalance'),
                    boxLabel: gettext('Spread existing data onto the new disk'),
                    checked: true,
                    uncheckedValue: 0,
                });
            }
            items.push({
                xtype: 'displayfield',
                userCls: 'pmx-hint',
                value:
                    gettext('Everything on the selected disk will be erased.') +
                    ' ' +
                    gettext('If a disk is missing here, wipe it first under Disks.'),
            });
            me.items = [
                {
                    xtype: 'inputpanel',
                    items,
                    onGetValues: (values) => Ext.apply(values, me.fixedValues),
                },
            ];
            me.callParent();
        },
    });

    Ext.define('PVE.HybridZFS.PoolWindow', {
        extend: 'Ext.window.Window',
        alias: 'widget.pveHybridZFSPool',

        modal: true,
        width: 960,
        height: 640,
        minWidth: 320,
        maximizable: true,
        layout: { type: 'vbox', align: 'stretch' },

        viewModel: {
            data: { vdev: null, anyraid: null, busy: true, scanning: false, writable: false },
            formulas: {
                isDisk: (get) => !!get('vdev')?.leaf && /^\d+$/.test(get('vdev')?.guid),
                noDisk: (get) => !get('writable') || !get('isDisk'),
                noAnyraid: (get) => !get('writable') || get('busy') || !get('anyraid'),
                noRemove: (get) => {
                    let parent = get('vdev')?.parentVdev;
                    return (
                        !get('writable') || get('busy') || !get('isDisk') || !parent?.anyraid ||
                        parent.children.length <= parent.parity + parent.data
                    );
                },
                noOnline: (get) => get('noDisk') || get('vdev').state !== 'OFFLINE',
                noOffline: (get) => get('noDisk') || get('vdev').state !== 'ONLINE',
            },
        },

        controller: {
            xclass: 'Ext.app.ViewController',

            init: function (view) {
                let me = this;
                view.setTitle(`ZFS: ${enc(view.pool)}`);
                me.getViewModel().set('writable', PVE.HybridZFS.canModify());
                me.lookup('devices').getStore().setSorters([]);
                me.reload();
                let timer = setInterval(() => {
                    if (!document.hidden) {
                        me.reload(true);
                    }
                }, 5000);
                view.on('destroy', () => clearInterval(timer));
            },

            reload: function (quiet) {
                let me = this;
                let view = me.getView();
                if (me.loading) {
                    return;
                }
                me.loading = true;
                Proxmox.Utils.API2Request({
                    url: view.url,
                    method: 'GET',
                    waitMsgTarget: quiet === true ? undefined : view,
                    callback: () => {
                        me.loading = false;
                    },
                    failure: (response) => {
                        if (!view.destroyed && quiet !== true) {
                            Proxmox.Utils.setErrorMask(view, enc(response.htmlStatus));
                        }
                    },
                    success: ({ result }) => {
                        if (!view.destroyed) {
                            Proxmox.Utils.setErrorMask(view, false);
                            me.show(result.data);
                        }
                    },
                });
            },

            show: function (data) {
                let me = this;
                let vm = me.getViewModel();
                let tree = me.lookup('devices');

                let link = (vdev, parent) => {
                    vdev.parentVdev = parent;
                    vdev.iconCls = vdev.leaf ? 'fa fa-hdd-o' : 'fa fa-cubes';
                    vdev.children?.forEach((child) => link(child, vdev));
                };
                data.children.forEach((vdev) => link(vdev, null));

                let selected = tree.getSelection()[0]?.get('guid');
                let scroll = tree.getView().getScrollY();
                tree.setRootNode({ expanded: true, children: data.children });
                let node = selected && tree.getRootNode().findChild('guid', selected, true);
                if (node) {
                    tree.setSelection(node);
                } else {
                    vm.set('vdev', null);
                    me.updateAnyraid();
                }
                tree.getView().setScrollY(scroll);

                let move = data.relocation;
                vm.set('busy', !!move && move.state !== 'finished');
                vm.set('scanning', data.scan?.state === 'scanning');
                me.lookup('summary').update(me.summary(data));

                let bar = me.lookup('progress');
                let [text, value] = me.progress(data);
                bar.setVisible(text !== undefined);
                if (text !== undefined) {
                    bar.updateProgress(value, text);
                }
            },

            summary: function (data) {
                let size = PVE.HybridZFS.size;
                let rows = [];
                let add = (key, value) => rows.push({ key, value });

                add(gettext('Health'), Proxmox.Utils.render_zfs_health(enc(data.health)));
                if (data.usable) {
                    let percent = ((data.used / data.usable) * 100).toFixed(1);
                    add(
                        gettext('Usage'),
                        `${percent}% (${size(data.used)} ${gettext('of')} ${size(data.usable)})`,
                    );
                }
                let time = (t) => enc(Proxmox.Utils.render_timestamp(t));
                let scan = data.scan;
                if (scan?.state === 'finished') {
                    let what = scan.function === 'scrub' ? 'Scrub' : 'Resilver';
                    add(what, `${time(scan.end)}, ${scan.errors} ${gettext('errors')}`);
                }
                let move = data.relocation;
                if (move?.state === 'finished') {
                    let what =
                        move.operation === 'contract' ? gettext('Disk removed') : gettext('Rebalanced');
                    add(what, `${time(move.end)}, ${size(move.moved)} ${gettext('moved')}`);
                }
                add(
                    gettext('Data Errors'),
                    data.errors
                        ? `<i class="fa fa-times-circle critical"></i> ${data.errors}`
                        : gettext('No known data errors'),
                );
                if (data.status) {
                    add(gettext('Status'), enc(data.status));
                }
                if (data.action) {
                    add(gettext('Action'), enc(data.action));
                }
                return { rows };
            },

            progress: function (data) {
                let pct = (v) => `${(v * 100).toFixed(1)}%`;
                let move = data.relocation;
                let scan = data.scan;
                if (move && move.state === 'scanning') {
                    let what =
                        move.operation === 'contract'
                            ? gettext('Moving data off the disk')
                            : gettext('Rebalancing');
                    let text = move.waiting
                        ? `${what}: ${gettext('paused until the pool is healthy')}`
                        : `${what}: ${pct(move.progress)} (${PVE.HybridZFS.size(move.moved)})`;
                    return [text, move.progress];
                }
                if (scan?.state === 'scanning') {
                    let what = scan.function === 'scrub' ? 'Scrub' : 'Resilver';
                    if (move && move.state === 'scrubbing') {
                        what = gettext('Verifying the moved data');
                    }
                    if (scan.paused) {
                        what += ` (${gettext('paused')})`;
                    }
                    return [`${what}: ${pct(scan.progress)}`, scan.progress];
                }
                if (move && move.state !== 'finished') {
                    return [gettext('Finishing'), 1];
                }
                return [undefined, 0];
            },

            onSelect: function (tree, selection) {
                this.getViewModel().set('vdev', selection[0]?.data ?? null);
                this.updateAnyraid();
            },

            // The AnyRAID vdev that disks are added to: the selected one, or
            // the only one.
            updateAnyraid: function () {
                let me = this;
                let vm = me.getViewModel();
                let vdev = vm.get('vdev');
                let found = [];
                me.lookup('devices')
                    .getRootNode()
                    .cascadeBy((node) => {
                        if (node.get('anyraid')) {
                            found.push(node.data);
                        }
                    });
                let current = vdev?.anyraid ? vdev : vdev?.parentVdev?.anyraid ? vdev.parentVdev : null;
                vm.set('anyraid', current ?? (found.length === 1 ? found[0] : null));
            },

            edit: function (title, action, config) {
                let me = this;
                let view = me.getView();
                Ext.create('PVE.HybridZFS.DiskEdit', {
                    title,
                    subject: title,
                    nodename: view.nodename,
                    url: `${view.url}/${action}`,
                    autoShow: true,
                    apiCallDone: () => me.reload(true),
                    ...config,
                });
            },

            addDisk: function () {
                let vdev = this.getViewModel().get('anyraid');
                this.edit(gettext('Add Disk'), 'add-disk', {
                    submitText: gettext('Add'),
                    fixedValues: { vdev: vdev.guid },
                    withRebalance: true,
                });
            },
            replaceDisk: function () {
                let vdev = this.getViewModel().get('vdev');
                this.edit(gettext('Replace Disk'), 'replace-disk', {
                    submitText: gettext('Replace'),
                    fixedValues: { disk: vdev.guid },
                    oldDisk: vdev.text,
                });
            },

            post: function (action, params, showTask) {
                let me = this;
                let view = me.getView();
                Proxmox.Utils.API2Request({
                    url: `${view.url}/${action}`,
                    method: 'POST',
                    params,
                    waitMsgTarget: view,
                    failure: (response) => Ext.Msg.alert(gettext('Error'), response.htmlStatus),
                    success: ({ result }) => {
                        if (showTask) {
                            Ext.create('Proxmox.window.TaskProgress', {
                                upid: result.data,
                                autoShow: true,
                                taskDone: () => me.reload(true),
                            });
                        }
                        me.reload(true);
                    },
                });
            },
            confirm: function (text, code) {
                Ext.Msg.show({
                    title: gettext('Confirm'),
                    icon: Ext.Msg.WARNING,
                    message: text,
                    buttons: Ext.Msg.YESNO,
                    defaultFocus: 'no',
                    callback: (btn) => {
                        if (btn === 'yes') {
                            code();
                        }
                    },
                });
            },

            removeDisk: function () {
                let me = this;
                let vdev = me.getViewModel().get('vdev');
                me.confirm(
                    Ext.String.format(
                        gettext(
                            'Move all data off {0} and remove it from the pool? This can take hours. ' +
                                'Unplug the disk only after it has disappeared from the list.',
                        ),
                        `<b>${enc(vdev.text)}</b>`,
                    ),
                    () => me.post('remove-disk', { disk: vdev.guid }, true),
                );
            },
            offlineDisk: function () {
                let me = this;
                let vdev = me.getViewModel().get('vdev');
                me.confirm(
                    Ext.String.format(
                        gettext('Take {0} offline? The pool has less redundancy until it is back.'),
                        `<b>${enc(vdev.text)}</b>`,
                    ),
                    () => me.post('disk-state', { disk: vdev.guid, state: 'offline' }),
                );
            },
            onlineDisk: function () {
                let vdev = this.getViewModel().get('vdev');
                this.post('disk-state', { disk: vdev.guid, state: 'online' });
            },
            rebalance: function () {
                let vdev = this.getViewModel().get('anyraid');
                this.post('rebalance', { vdev: vdev.guid }, true);
            },
            scrubStart: function () {
                this.post('scrub', { action: 'start' });
            },
            scrubPause: function () {
                this.post('scrub', { action: 'pause' });
            },
            scrubStop: function () {
                this.post('scrub', { action: 'stop' });
            },
            clearErrors: function () {
                this.post('clear');
            },
        },

        tbar: {
            overflowHandler: 'menu',
            items: [
                { text: gettext('Reload'), iconCls: 'fa fa-refresh', handler: 'reload' },
                '-',
                {
                    text: gettext('Add Disk'),
                    iconCls: 'fa fa-plus-circle',
                    handler: 'addDisk',
                    bind: { disabled: '{noAnyraid}' },
                },
                {
                    text: gettext('Replace Disk'),
                    iconCls: 'fa fa-exchange',
                    handler: 'replaceDisk',
                    bind: { disabled: '{noDisk}' },
                },
                {
                    text: gettext('Remove Disk'),
                    iconCls: 'fa fa-minus-circle',
                    handler: 'removeDisk',
                    bind: { disabled: '{noRemove}' },
                },
                '-',
                { text: 'Online', handler: 'onlineDisk', bind: { disabled: '{noOnline}' } },
                { text: 'Offline', handler: 'offlineDisk', bind: { disabled: '{noOffline}' } },
                '->',
                {
                    text: gettext('Rebalance'),
                    iconCls: 'fa fa-balance-scale',
                    handler: 'rebalance',
                    bind: { disabled: '{noAnyraid}' },
                },
                {
                    text: 'Scrub',
                    iconCls: 'fa fa-search',
                    bind: { disabled: '{!writable}' },
                    menu: [
                        { text: gettext('Start'), iconCls: 'fa fa-fw fa-play', handler: 'scrubStart' },
                        {
                            text: gettext('Pause'),
                            iconCls: 'fa fa-fw fa-pause',
                            handler: 'scrubPause',
                            bind: { disabled: '{!scanning}' },
                        },
                        {
                            text: gettext('Stop'),
                            iconCls: 'fa fa-fw fa-stop',
                            handler: 'scrubStop',
                            bind: { disabled: '{!scanning}' },
                        },
                    ],
                },
                {
                    text: gettext('Clear Errors'),
                    iconCls: 'fa fa-eraser',
                    handler: 'clearErrors',
                    bind: { disabled: '{!writable}' },
                },
            ],
        },

        items: [
            {
                xtype: 'component',
                reference: 'summary',
                padding: '10 15',
                tpl: [
                    '<table style="border-spacing: 0 4px">',
                    '<tpl for="rows">',
                    '<tr><td style="padding-right: 20px; vertical-align: top; white-space: nowrap">',
                    '{key}</td><td>{value}</td></tr>',
                    '</tpl></table>',
                ],
            },
            { xtype: 'progressbar', reference: 'progress', hidden: true, margin: '0 15 10 15' },
            {
                xtype: 'treepanel',
                reference: 'devices',
                flex: 1,
                rootVisible: false,
                store: { fields: ['guid', 'text', 'state'], root: { expanded: true, children: [] } },
                listeners: { selectionchange: 'onSelect' },
                columns: [
                    {
                        xtype: 'treecolumn',
                        text: gettext('Device'),
                        dataIndex: 'text',
                        flex: 3,
                        minWidth: 200,
                        renderer: (v) => enc(v),
                    },
                    {
                        text: gettext('Path'),
                        dataIndex: 'dev',
                        width: 110,
                        renderer: (v) => enc(v ?? ''),
                    },
                    {
                        text: gettext('Health'),
                        dataIndex: 'state',
                        width: 110,
                        renderer: (v) => Proxmox.Utils.render_zfs_health(v || undefined),
                    },
                    {
                        text: gettext('Size'),
                        dataIndex: 'size',
                        width: 100,
                        align: 'right',
                        renderer: (v) => (v ? PVE.HybridZFS.size(v) : ''),
                    },
                    {
                        text: gettext('Errors'),
                        width: 90,
                        align: 'right',
                        renderer: function (v, meta, rec) {
                            if (rec.get('type') === 'class') {
                                return '';
                            }
                            let counts = ['read', 'write', 'cksum'].map((key) => rec.get(key) || 0);
                            meta.tdAttr = `data-qtip="read ${counts[0]}, write ${counts[1]}, checksum ${counts[2]}"`;
                            let sum = counts.reduce((a, b) => a + b, 0);
                            return sum ? `<b class="critical">${sum}</b>` : '0';
                        },
                    },
                    {
                        text: gettext('Message'),
                        dataIndex: 'msg',
                        flex: 2,
                        renderer: (v) => enc(v ?? ''),
                    },
                ],
            },
        ],

        initComponent: function () {
            let me = this;
            me.url = `/nodes/${me.nodename}/hybridzfs/pools/${encodeURIComponent(me.pool)}`;
            let size = Ext.getBody().getViewSize();
            me.width = Math.min(me.width, size.width - 20);
            me.height = Math.min(me.height, size.height - 20);
            me.callParent();
        },
    });

    PVE.HybridZFS.extendList = function (grid) {
        let detail = grid.down('#detailbtn');
        let tbar = detail?.up('toolbar');
        if (!tbar || !grid.nodename) {
            return;
        }

        let open = () => {
            let pool = grid.getSelection()[0]?.get('name');
            if (pool) {
                Ext.create('PVE.HybridZFS.PoolWindow', {
                    nodename: grid.nodename,
                    pool,
                    autoShow: true,
                    listeners: { destroy: () => grid.destroyed || grid.reload() },
                });
            }
        };
        let button = tbar.insert(tbar.items.indexOf(detail) + 1, {
            text: gettext('Manage Disks'),
            iconCls: 'fa fa-hdd-o',
            disabled: true,
            handler: open,
        });
        grid.on('selectionchange', (model, selected) => button.setDisabled(!selected.length));

        // Say so when the module that these pools need is not running.
        Proxmox.Utils.API2Request({
            url: `/nodes/${grid.nodename}/hybridzfs/status`,
            method: 'GET',
            failure: Ext.emptyFn,
            success: ({ result }) => {
                if (!grid.destroyed && result.data.message) {
                    grid.addDocked({
                        xtype: 'component',
                        dock: 'top',
                        padding: '8 12',
                        userCls: 'pmx-hint',
                        html: `<i class="fa fa-exclamation-triangle warning"></i> ${enc(result.data.message)}`,
                    });
                }
            },
        });
    };

    // --- file shares ------------------------------------------------------

    const userList = (users, everyone) =>
        enc([everyone && gettext('everyone'), ...(users || '').split(',')].filter(Boolean).join(', '));
    const yesno = (v) => (v ? '<i class="fa fa-check good"></i>' : '');

    Ext.define('PVE.HybridZFS.SMBUserSelector', {
        extend: 'Ext.form.field.Tag',
        xtype: 'pveSMBUserSelector',

        displayField: 'userid',
        valueField: 'userid',
        queryMode: 'local',
        forceSelection: true,
        filterPickList: true,
        emptyText: gettext('None'),

        initComponent: function () {
            let me = this;
            me.store = {
                fields: ['userid', 'comment'],
                proxy: {
                    type: 'proxmox',
                    url: `/api2/json/nodes/${me.nodename}/hybridzfs/sharing/users`,
                },
                autoLoad: true,
                sorters: 'userid',
            };
            me.callParent();
        },
    });

    Ext.define('PVE.HybridZFS.SMBShareEdit', {
        extend: 'Proxmox.window.Edit',
        alias: 'widget.pveSMBShareEdit',

        subject: gettext('File Share'),
        showProgress: true,
        width: 700,
        fieldDefaults: { labelWidth: 120 },

        viewModel: {
            data: { source: 'new', timemachine: false, smb: true, nfs: false },
            formulas: {
                isNew: (get) => get('source') === 'new',
                sizeable: (get) => get('source') === 'new' || get('timemachine'),
            },
        },

        initComponent: function () {
            let me = this;

            let base = `/nodes/${me.nodename}/hybridzfs/sharing/shares`;
            me.isCreate = !me.share;
            me.url = me.isCreate ? base : `${base}/${encodeURIComponent(me.share)}`;
            me.method = me.isCreate ? 'POST' : 'PUT';

            // A share uses at least one protocol.
            let keepOne = (name) => {
                let vm = me.getViewModel();
                Ext.defer(() => {
                    if (!me.destroyed && !vm.get('smb') && !vm.get('nfs')) {
                        me.down(`field[name=${name}]`).setValue(true);
                    }
                }, 50);
            };

            let where = me.isCreate
                ? [
                      {
                          xtype: 'proxmoxKVComboBox',
                          fieldLabel: gettext('Folder'),
                          submitValue: false,
                          comboItems: [
                              ['new', gettext('Create a new one')],
                              ['existing', gettext('Use an existing one')],
                          ],
                          bind: { value: '{source}' },
                      },
                      {
                          xtype: 'combobox',
                          name: 'location',
                          reference: 'location',
                          fieldLabel: gettext('Create in'),
                          queryMode: 'local',
                          editable: false,
                          displayField: 'name',
                          valueField: 'name',
                          allowBlank: false,
                          emptyText: gettext('No ZFS pool available'),
                          listConfig: {
                              getInnerTpl: () =>
                                  '{name:htmlEncode} ({[PVE.HybridZFS.size(values.avail)]} ' +
                                  `${gettext('free')})`,
                          },
                          bind: { hidden: '{!isNew}', disabled: '{!isNew}' },
                          store: {
                              fields: ['name', 'path', 'avail'],
                              proxy: {
                                  type: 'proxmox',
                                  url: `/api2/json/nodes/${me.nodename}/hybridzfs/sharing/locations`,
                              },
                              autoLoad: true,
                              listeners: {
                                  load: function (store) {
                                      let field = me.down('field[name=location]');
                                      if (field && !field.getValue() && store.getCount()) {
                                          field.setValue(store.first());
                                          field.resetOriginalValue();
                                      }
                                  },
                              },
                          },
                      },
                      {
                          xtype: 'textfield',
                          name: 'path',
                          fieldLabel: gettext('Path'),
                          emptyText: '/tank/media',
                          allowBlank: false,
                          validator: (v) => /^\//.test(v) || gettext('Must start with /'),
                          hidden: true,
                          disabled: true,
                          bind: { hidden: '{isNew}', disabled: '{isNew}' },
                      },
                      {
                          xtype: 'proxmoxcheckbox',
                          name: 'fix-permissions',
                          fieldLabel: gettext('Permissions'),
                          boxLabel: gettext('Let share users access existing files'),
                          hidden: true,
                          disabled: true,
                          bind: { hidden: '{isNew}', disabled: '{isNew}' },
                          autoEl: {
                              tag: 'div',
                              'data-qtip': gettext(
                                  'Changes the group and permissions of everything in the folder.',
                              ),
                          },
                      },
                  ]
                : [{ xtype: 'displayfield', name: 'path', fieldLabel: gettext('Path'), submitValue: false }];

            me.items = [
                {
                    xtype: 'inputpanel',
                    onGetValues: function (values) {
                        for (const key of ['write', 'read']) {
                            if (!me.getViewModel().get('smb')) {
                                delete values[key];
                                continue;
                            }
                            let users = values[key] ?? [];
                            values[key] = Ext.isArray(users) ? users.join(',') : users;
                        }
                        if (me.isCreate) {
                            for (const key of ['write', 'read', 'comment', 'quota']) {
                                if (values[key] === '' || values[key] === undefined) {
                                    delete values[key];
                                }
                            }
                        } else {
                            values.comment ??= '';
                            if (values.quota === '' || values.quota === undefined) {
                                values.quota = 0;
                            }
                            delete values.delete;
                        }
                        return values;
                    },
                    column1: [
                        {
                            xtype: me.isCreate ? 'textfield' : 'displayfield',
                            name: 'share',
                            fieldLabel: gettext('Name'),
                            allowBlank: false,
                            maxLength: 64,
                            submitValue: me.isCreate,
                            regex: /^[A-Za-z0-9]([A-Za-z0-9_.-]{0,62}[A-Za-z0-9_-])?\$?$/,
                            regexText: gettext('Letters, digits, dots, dashes and underscores'),
                        },
                        ...where,
                    ],
                    column2: [
                        {
                            xtype: 'fieldcontainer',
                            fieldLabel: gettext('Share over'),
                            layout: 'hbox',
                            defaults: { uncheckedValue: 0, inputValue: 1, flex: 1 },
                            items: [
                                {
                                    xtype: 'proxmoxcheckbox',
                                    name: 'smb',
                                    boxLabel: 'SMB',
                                    checked: true,
                                    bind: '{smb}',
                                    listeners: { change: (f, on) => on || keepOne('nfs') },
                                },
                                {
                                    xtype: 'proxmoxcheckbox',
                                    name: 'nfs',
                                    boxLabel: 'NFS',
                                    bind: '{nfs}',
                                    listeners: { change: (f, on) => on || keepOne('smb') },
                                },
                            ],
                        },
                        {
                            xtype: 'textfield',
                            name: 'comment',
                            fieldLabel: gettext('Comment'),
                            maxLength: 128,
                        },
                        {
                            xtype: 'proxmoxintegerfield',
                            name: 'quota',
                            fieldLabel: `${gettext('Size Limit')} (GiB)`,
                            emptyText: gettext('unlimited'),
                            minValue: 0,
                            allowBlank: true,
                            bind: { disabled: '{!sizeable}' },
                        },
                        {
                            xtype: 'proxmoxKVComboBox',
                            name: 'guest',
                            fieldLabel: gettext('Guests'),
                            value: 'none',
                            deleteEmpty: false,
                            bind: { disabled: '{!smb}' },
                            comboItems: [
                                ['none', gettext('No access')],
                                ['read', gettext('Read without password')],
                                ['write', gettext('Read and write without password')],
                            ],
                        },
                    ],
                    columnB: [
                        {
                            xtype: 'pveSMBUserSelector',
                            name: 'write',
                            fieldLabel: gettext('Read and Write'),
                            nodename: me.nodename,
                            bind: { disabled: '{!smb}' },
                        },
                        {
                            xtype: 'pveSMBUserSelector',
                            name: 'read',
                            fieldLabel: gettext('Read Only'),
                            nodename: me.nodename,
                            bind: { disabled: '{!smb}' },
                        },
                        {
                            xtype: 'fieldcontainer',
                            fieldLabel: gettext('Options'),
                            defaults: { uncheckedValue: 0, inputValue: 1 },
                            items: [
                                {
                                    xtype: 'proxmoxcheckbox',
                                    name: 'recycle',
                                    boxLabel: gettext('Keep deleted files in .recycle'),
                                    bind: { disabled: '{!smb}' },
                                },
                                {
                                    xtype: 'proxmoxcheckbox',
                                    name: 'timemachine',
                                    boxLabel: gettext('Time Machine target for Macs'),
                                    bind: { value: '{timemachine}', disabled: '{!smb}' },
                                },
                                {
                                    xtype: 'proxmoxcheckbox',
                                    name: 'hidden',
                                    boxLabel: gettext('Hide from the network list'),
                                    bind: { disabled: '{!smb}' },
                                },
                                {
                                    xtype: 'proxmoxcheckbox',
                                    name: 'disable',
                                    boxLabel: gettext('Disabled'),
                                },
                            ],
                        },
                        {
                            xtype: 'textfield',
                            name: 'nfs-clients',
                            fieldLabel: gettext('NFS Clients'),
                            emptyText: '192.168.1.0/24, 10.0.0.5',
                            allowBlank: false,
                            hidden: true,
                            disabled: true,
                            bind: { hidden: '{!nfs}', disabled: '{!nfs}' },
                            autoEl: {
                                tag: 'div',
                                'data-qtip': gettext(
                                    'Networks, addresses or host names that may connect. NFS has no passwords.',
                                ),
                            },
                        },
                        {
                            xtype: 'fieldcontainer',
                            fieldLabel: gettext('NFS Access'),
                            layout: 'hbox',
                            hidden: true,
                            bind: { hidden: '{!nfs}' },
                            items: [
                                {
                                    xtype: 'proxmoxKVComboBox',
                                    name: 'nfs-access',
                                    value: 'write',
                                    deleteEmpty: false,
                                    flex: 1,
                                    margin: '0 10 0 0',
                                    disabled: true,
                                    bind: { disabled: '{!nfs}' },
                                    comboItems: [
                                        ['write', gettext('Read and Write')],
                                        ['read', gettext('Read Only')],
                                    ],
                                },
                                {
                                    xtype: 'proxmoxKVComboBox',
                                    name: 'nfs-users',
                                    value: 'shared',
                                    deleteEmpty: false,
                                    flex: 2,
                                    disabled: true,
                                    bind: { disabled: '{!nfs}' },
                                    comboItems: [
                                        ['shared', gettext('All clients are one user (recommended)')],
                                        ['trust', gettext('Trust user IDs of clients, also root')],
                                    ],
                                },
                            ],
                        },
                    ],
                },
            ];

            me.callParent();
            me.getViewModel().set('source', me.isCreate || me.dataset ? 'new' : 'existing');

            // Offer the node's own network.
            let clients = me.down('field[name=nfs-clients]');
            Proxmox.Utils.API2Request({
                url: `/nodes/${me.nodename}/hybridzfs/sharing/networks`,
                method: 'GET',
                success: ({ result }) => {
                    let net = result.data[0]?.cidr;
                    if (net && !me.destroyed && !clients.getValue()) {
                        clients.setValue(net);
                        clients.resetOriginalValue();
                    }
                },
            });

            if (!me.isCreate) {
                me.load({
                    success: ({ result }) => {
                        let data = result.data;
                        if (!data['nfs-clients']) {
                            delete data['nfs-clients'];
                        }
                        for (const key of ['write', 'read']) {
                            data[key] = data[key] ? data[key].split(',') : [];
                        }
                        data.quota = data.quota || '';
                        me.setValues(data);
                    },
                });
            }
        },
    });

    Ext.define('PVE.HybridZFS.SMBUserEdit', {
        extend: 'Proxmox.window.Edit',
        alias: 'widget.pveSMBUserEdit',

        subject: gettext('SMB User'),
        width: 420,
        fieldDefaults: { labelWidth: 130 },

        initComponent: function () {
            let me = this;

            let base = `/nodes/${me.nodename}/hybridzfs/sharing/users`;
            me.isCreate = !me.userid;
            me.url = me.isCreate ? base : `${base}/${encodeURIComponent(me.userid)}`;
            me.method = me.isCreate ? 'POST' : 'PUT';

            me.items = [
                {
                    xtype: 'inputpanel',
                    onGetValues: function (values) {
                        delete values.verify;
                        delete values.delete;
                        if (!values.password) {
                            delete values.password;
                        }
                        if (!me.isCreate) {
                            values.comment ??= '';
                        }
                        return values;
                    },
                    items: [
                        {
                            xtype: me.isCreate ? 'textfield' : 'displayfield',
                            name: 'userid',
                            fieldLabel: gettext('User name'),
                            value: me.userid,
                            allowBlank: false,
                            maxLength: 31,
                            submitValue: me.isCreate,
                            regex: /^[a-z_][a-z0-9_-]*$/,
                            regexText: gettext('Lowercase letters, digits, dashes and underscores'),
                        },
                        {
                            xtype: 'textfield',
                            inputType: 'password',
                            name: 'password',
                            fieldLabel: gettext('Password'),
                            minLength: 8,
                            maxLength: 127,
                            allowBlank: !me.isCreate,
                            emptyText: me.isCreate ? '' : gettext('Unchanged'),
                            listeners: {
                                change: (field) => field.next()?.validate(),
                            },
                        },
                        {
                            xtype: 'textfield',
                            inputType: 'password',
                            name: 'verify',
                            fieldLabel: gettext('Confirm password'),
                            submitValue: false,
                            validator: function (value) {
                                return (
                                    value === this.previousSibling('field[name=password]').getValue() ||
                                    gettext('Passwords do not match')
                                );
                            },
                        },
                        {
                            xtype: 'textfield',
                            name: 'comment',
                            fieldLabel: gettext('Comment'),
                            value: me.comment,
                            maxLength: 128,
                        },
                        ...(me.isCreate
                            ? []
                            : [
                                  {
                                      xtype: 'proxmoxcheckbox',
                                      name: 'enable',
                                      fieldLabel: gettext('Enabled'),
                                      uncheckedValue: 0,
                                      checked: !!me.enabled,
                                  },
                              ]),
                    ],
                },
            ];
            me.callParent();
        },
    });

    Ext.define('PVE.HybridZFS.SMBShareRemove', {
        extend: 'Proxmox.window.SafeDestroy',

        taskName: 'smbshareremove',
        additionalItems: [
            {
                xtype: 'proxmoxcheckbox',
                reference: 'destroyData',
                boxLabel: gettext('Also destroy all files in the share'),
                checked: false,
            },
        ],

        initComponent: function () {
            let me = this;
            me.callParent();
            me.lookupReference('destroyData').setVisible(!!me.dataset);
        },

        getParams: function () {
            let me = this;
            if (me.lookupReference('destroyData').checked) {
                me.params['destroy-data'] = 1;
            }
            return me.callParent();
        },
    });

    // A grid with reload and add/edit/remove buttons.
    Ext.define('PVE.HybridZFS.SMBGrid', {
        extend: 'Ext.grid.Panel',

        border: false,
        viewConfig: { deferEmptyText: true },

        initComponent: function () {
            let me = this;
            let canModify = PVE.HybridZFS.canModify();
            let url = `/nodes/${me.nodename}/hybridzfs/sharing/${me.resource}`;

            me.store = Ext.create('Ext.data.Store', {
                fields: me.fields,
                proxy: { type: 'proxmox', url: `/api2/json${url}` },
                sorters: me.fields[0],
            });
            me.reload = () => me.store.load();

            let selection = Ext.create('Ext.selection.RowModel', {});
            let edit = () => {
                let rec = selection.getSelection()[0];
                if (rec && canModify) {
                    me.openEdit(rec);
                }
            };
            Ext.apply(me, {
                selModel: selection,
                tbar: [
                    {
                        text: gettext('Add'),
                        iconCls: 'fa fa-plus-circle',
                        disabled: !canModify,
                        handler: () => me.openEdit(),
                    },
                    {
                        xtype: 'proxmoxButton',
                        text: gettext('Edit'),
                        disabled: true,
                        selModel: selection,
                        enableFn: () => canModify,
                        handler: edit,
                    },
                    {
                        xtype: 'proxmoxButton',
                        text: gettext('Remove'),
                        disabled: true,
                        selModel: selection,
                        enableFn: () => canModify,
                        handler: () => me.openRemove(selection.getSelection()[0], url),
                    },
                    ...(me.extraButtons?.(me) ?? []),
                ],
                listeners: { itemdblclick: edit, activate: me.reload },
            });
            me.callParent();
            Proxmox.Utils.monStoreErrors(me, me.store);
            me.reload();
        },
    });

    Ext.define('PVE.HybridZFS.SMBShares', {
        extend: 'PVE.HybridZFS.SMBGrid',
        alias: 'widget.pveSMBShares',

        title: gettext('Shares'),
        resource: 'shares',
        fields: ['share', 'path', 'comment', 'guest', 'write', 'read', 'dataset', 'smb', 'nfs'],
        stateful: true,
        stateId: 'grid-hybridzfs-smb-shares',
        emptyText: gettext('No shares yet. For SMB, create a user first, then add a share.'),
        columns: [
            {
                text: gettext('Name'),
                dataIndex: 'share',
                flex: 1,
                minWidth: 120,
                renderer: function (v, meta, rec) {
                    let icon = 'check-circle good';
                    let tip = gettext('Shared');
                    if (rec.get('disable')) {
                        icon = 'minus-circle';
                        tip = gettext('Disabled');
                    } else if (!rec.get('available')) {
                        icon = 'exclamation-circle warning';
                        tip = gettext('The folder is missing. Is its pool imported?');
                    }
                    return `<i class="fa fa-${icon}" data-qtip="${enc(tip)}"></i> ${enc(v)}`;
                },
            },
            { text: gettext('Path'), dataIndex: 'path', flex: 1, renderer: (v) => enc(v) },
            {
                text: gettext('Address'),
                dataIndex: 'smb',
                flex: 2,
                renderer: function (v, meta, rec) {
                    let host = window.location.hostname;
                    let lines = [];
                    if (rec.get('smb')) {
                        lines.push(`SMB: \\\\${host}\\${rec.get('share')}`);
                    }
                    if (rec.get('nfs')) {
                        lines.push(`NFS: ${host}:${rec.get('path')}`);
                        meta.tdAttr = `data-qtip="${enc(enc(rec.get('nfs-clients')))}"`;
                    }
                    return lines.map(enc).join('<br>');
                },
            },
            {
                text: gettext('Read and Write'),
                dataIndex: 'write',
                flex: 1,
                renderer: (v, meta, rec) => userList(v, rec.get('guest') === 'write'),
            },
            {
                text: gettext('Read Only'),
                dataIndex: 'read',
                flex: 1,
                renderer: (v, meta, rec) => userList(v, rec.get('guest') === 'read'),
            },
            {
                text: gettext('Size Limit'),
                dataIndex: 'quota',
                width: 100,
                align: 'right',
                renderer: (v) => (Number(v) ? `${Number(v)} GiB` : ''),
            },
            { text: 'Time Machine', dataIndex: 'timemachine', hidden: true, width: 110, align: 'center', renderer: yesno },
            { text: gettext('Comment'), dataIndex: 'comment', flex: 1, renderer: (v) => enc(v ?? '') },
        ],

        openEdit: function (rec) {
            let me = this;
            Ext.create('PVE.HybridZFS.SMBShareEdit', {
                nodename: me.nodename,
                share: rec?.get('share'),
                dataset: rec?.get('dataset'),
                autoShow: true,
                autoLoad: false,
                listeners: { destroy: me.reload },
            });
        },
        openRemove: function (rec, url) {
            let me = this;
            let share = rec.get('share');
            Ext.create('PVE.HybridZFS.SMBShareRemove', {
                url: `${url}/${encodeURIComponent(share)}`,
                item: { id: share },
                dataset: rec.get('dataset'),
                showProgress: true,
                taskDone: me.reload,
                note: gettext('Files are kept unless you choose to destroy them.'),
                autoShow: true,
                apiCallDone: me.reload,
            });
        },
    });

    Ext.define('PVE.HybridZFS.SMBUsers', {
        extend: 'PVE.HybridZFS.SMBGrid',
        alias: 'widget.pveSMBUsers',

        title: gettext('SMB Users'),
        resource: 'users',
        fields: ['userid', 'comment', 'enable', 'shares'],
        stateful: true,
        stateId: 'grid-hybridzfs-smb-users',
        emptyText: gettext('No SMB users yet.'),
        columns: [
            { text: gettext('User name'), dataIndex: 'userid', flex: 1, renderer: (v) => enc(v) },
            { text: gettext('Enabled'), dataIndex: 'enable', width: 90, align: 'center', renderer: yesno },
            { text: gettext('Shares'), dataIndex: 'shares', flex: 3, renderer: (v) => enc(v ?? '') },
            { text: gettext('Comment'), dataIndex: 'comment', flex: 2, renderer: (v) => enc(v ?? '') },
        ],

        openEdit: function (rec) {
            let me = this;
            Ext.create('PVE.HybridZFS.SMBUserEdit', {
                nodename: me.nodename,
                userid: rec?.get('userid'),
                comment: rec?.get('comment'),
                enabled: rec?.get('enable'),
                autoShow: true,
                listeners: { destroy: me.reload },
            });
        },
        openRemove: function (rec, url) {
            let me = this;
            let userid = rec.get('userid');
            Ext.Msg.confirm(
                gettext('Confirm'),
                Ext.String.format(
                    gettext('Remove SMB user {0}? Files written by this user are kept.'),
                    `<b>${enc(userid)}</b>`,
                ),
                (btn) => {
                    if (btn === 'yes') {
                        Proxmox.Utils.API2Request({
                            url: `${url}/${encodeURIComponent(userid)}`,
                            method: 'DELETE',
                            waitMsgTarget: me,
                            failure: (response) => Ext.Msg.alert(gettext('Error'), response.htmlStatus),
                            callback: me.reload,
                        });
                    }
                },
            );
        },
    });

    Ext.define('PVE.HybridZFS.SMBClients', {
        extend: 'Ext.grid.Panel',
        alias: 'widget.pveSMBClients',

        title: gettext('Connections'),
        border: false,
        emptyText: gettext('Nobody is connected.'),
        store: { fields: ['user', 'machine', 'protocol', 'shares'], sorters: 'machine', data: [] },
        columns: [
            { text: gettext('User name'), dataIndex: 'user', flex: 1, renderer: (v) => enc(v) },
            { text: gettext('Client'), dataIndex: 'machine', flex: 1, renderer: (v) => enc(v) },
            { text: gettext('Shares'), dataIndex: 'shares', flex: 2, renderer: (v) => enc(v) },
            { text: gettext('Protocol'), dataIndex: 'protocol', width: 120, renderer: (v) => enc(v) },
        ],

        reload: function () {
            let me = this;
            Proxmox.Utils.API2Request({
                url: `/nodes/${me.nodename}/hybridzfs/sharing/status`,
                method: 'GET',
                failure: (response) =>
                    me.destroyed || Proxmox.Utils.setErrorMask(me, response.htmlStatus),
                success: ({ result }) => {
                    if (me.destroyed) {
                        return;
                    }
                    Proxmox.Utils.setErrorMask(me, false);
                    me.getStore().setData(result.data.sessions);
                    let state = (name, running) =>
                        running
                            ? `<i class="fa fa-check-circle good"></i> ${name}: ${gettext('running')}`
                            : `<i class="fa fa-times-circle critical"></i> ${name}: ${gettext('stopped')}`;
                    let { running, nfs } = result.data;
                    let states = [state('SMB', running)];
                    if (nfs.enabled || nfs.running) {
                        states.push(state('NFS', nfs.running));
                    }
                    me.down('#state').setHtml(states.join('&nbsp;&nbsp;'));
                },
            });
        },

        initComponent: function () {
            let me = this;
            me.tbar = [
                { text: gettext('Reload'), iconCls: 'fa fa-refresh', handler: () => me.reload() },
                {
                    text: gettext('Restart Services'),
                    disabled: !PVE.HybridZFS.canModify(),
                    handler: () =>
                        Ext.Msg.confirm(
                            gettext('Confirm'),
                            gettext('Restart the file services? Transfers in progress are interrupted.'),
                            (btn) => {
                                if (btn === 'yes') {
                                    Proxmox.Utils.API2Request({
                                        url: `/nodes/${me.nodename}/hybridzfs/sharing/restart`,
                                        method: 'POST',
                                        waitMsgTarget: me,
                                        failure: (response) =>
                                            Ext.Msg.alert(gettext('Error'), response.htmlStatus),
                                        callback: () => me.reload(),
                                    });
                                }
                            },
                        ),
                },
                '->',
                { xtype: 'tbtext', itemId: 'state', html: '' },
            ];
            me.listeners = { activate: () => me.reload() };
            me.callParent();
        },
    });

    Ext.define('PVE.HybridZFS.SMBSettings', {
        extend: 'Proxmox.grid.ObjectGrid',
        alias: 'widget.pveSMBSettings',

        title: gettext('Settings'),
        border: false,

        initComponent: function () {
            let me = this;
            let url = `/nodes/${me.nodename}/hybridzfs/sharing/config`;
            Ext.apply(me, {
                url: `/api2/json${url}`,
                editorConfig: { url: `/api2/extjs${url}` },
                interval: 10000,
                cwidth1: 250,
            });
            me.add_text_row('workgroup', gettext('Workgroup'), { defaultValue: 'WORKGROUP' });
            me.add_text_row('description', gettext('Server Description'), { defaultValue: '%h' });
            // Samba puts the host name in for %h
            me.rows.description.renderer = (value) =>
                Ext.htmlEncode(`${value ?? ''}`.replace(/%h/g, me.nodename));
            me.add_boolean_row('macos', gettext('Optimize for macOS'));
            me.add_boolean_row('discovery', gettext('Show in network neighborhood'));

            // these settings have no "unset" state
            for (const row of Object.values(me.rows)) {
                if (row.editor?.items) {
                    row.editor.items.deleteEmpty = false;
                    row.editor.items.deleteDefaultValue = false;
                    row.editor.items.uncheckedValue = 0;
                }
            }

            let modify = PVE.HybridZFS.canModify();
            me.tbar = [
                {
                    xtype: 'proxmoxButton',
                    text: gettext('Edit'),
                    disabled: true,
                    enableFn: () => modify,
                    handler: () => me.run_editor(),
                },
            ];
            me.listeners = {
                itemdblclick: () => modify && me.run_editor(),
                activate: () => me.rstore.startUpdate(),
                deactivate: () => me.rstore.stopUpdate(),
                destroy: () => me.rstore.stopUpdate(),
            };
            me.callParent();
        },
    });

    Ext.define('PVE.HybridZFS.SMBPanel', {
        extend: 'Ext.tab.Panel',
        alias: 'widget.pveSMBPanel',

        initComponent: function () {
            let me = this;
            let nodename = me.pveSelNode.data.node;
            me.defaults = { nodename };
            me.items = [
                { xtype: 'pveSMBShares' },
                { xtype: 'pveSMBUsers' },
                { xtype: 'pveSMBClients' },
                { xtype: 'pveSMBSettings' },
            ];
            me.callParent();
        },
    });

    // --- hooks ------------------------------------------------------------

    let hook = function (className, extension) {
        PVE.HybridZFS.guard(className, () => {
            let cls = Ext.ClassManager.get(className);
            if (!cls) {
                throw `class ${className} not found`;
            }
            let orig = cls.prototype.initComponent;
            cls.prototype.initComponent = function () {
                let me = this;
                extension.before && PVE.HybridZFS.guard(className, () => extension.before(me));
                let res = orig.apply(me, arguments);
                extension.after && PVE.HybridZFS.guard(className, () => extension.after(me));
                return res;
            };
        });
    };

    hook('PVE.node.CreateZFS', { after: PVE.HybridZFS.extendCreate });
    hook('PVE.node.ZFSList', { after: PVE.HybridZFS.extendList });
    hook('PVE.panel.Config', {
        before: function (panel) {
            if (panel.$className !== 'PVE.node.Config' || !Ext.isArray(panel.items)) {
                return;
            }
            let caps = Ext.state.Manager.get('GuiCap');
            if (!caps?.nodes['Sys.Audit']) {
                return;
            }
            let pos = panel.items.findIndex((item) => item.itemId === 'zfs');
            panel.items.splice(pos < 0 ? panel.items.length : pos + 1, 0, {
                xtype: 'pveSMBPanel',
                title: gettext('File Shares'),
                itemId: 'file-shares',
                iconCls: 'fa fa-share-alt',
                onlineHelp: 'chapter_storage',
            });
        },
    });
})();
