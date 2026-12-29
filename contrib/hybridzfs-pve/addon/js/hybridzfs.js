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
        zfsmigrate: ['ZFS Pool', gettext('Migrate')],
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

    // --- moving old pools into a new one -----------------------------------

    const NEW_POOL = '-'; // no pool can have this name
    const sum = (list) => list.reduce((a, b) => a + b, 0);
    const sizesOf = (pool) => pool.disks.map((disk) => Number(disk.size));

    // Leave a little of each pool free, and room for metadata.
    const fits = (need, space) => need * 1.03 <= space * 0.95;

    // The order in which pools can be moved with the disks that are there, so
    // that every disk ends up in one pool with the most space.  `target` is
    // the mixed-size pool to move to, if there is one already.
    //
    // Returns { data, usable, steps }.  A step moves `from` into `to`, which is
    // null for the new pool; `create` holds the disks to create it from.
    PVE.HybridZFS.route = function (pools, empty, parity, target) {
        let all = [...empty, ...(target ? sizesOf(target) : []), ...pools.flatMap(sizesOf)];
        if (!pools.length || pools.length > 6) {
            return undefined;
        }

        let search = function (data) {
            let cache = {};
            let usable = (sizes) =>
                (cache[[...sizes].sort().join()] ??= PVE.HybridZFS.usable(sizes, parity, data));
            let best;
            let visit = function (state, steps) {
                if (best && steps.length >= best.length) {
                    return;
                }
                if (!state.pools.length) {
                    best = steps;
                    return;
                }
                let free = state.pool ? usable(state.pool) - state.used : usable(state.spare);
                // everything that fits right away goes in one step
                let batch = [];
                for (let pool of [...state.pools].sort((a, b) => a.used - b.used)) {
                    if (fits(sum(batch.map((p) => p.used)) + pool.used, free)) {
                        batch.push(pool);
                    }
                }
                for (let from of new Set([batch.length, 1].map((n) => batch.slice(0, n)))) {
                    if (!from.length) {
                        continue;
                    }
                    visit(
                        {
                            pools: state.pools.filter((p) => !from.includes(p)),
                            spare: [],
                            pool: [...(state.pool ?? state.spare), ...from.flatMap(sizesOf)],
                            used: state.used + sum(from.map((p) => p.used)),
                        },
                        [...steps, { from, to: null, create: state.pool ? undefined : state.spare }],
                    );
                }
                for (let from of state.pools) {
                    for (let to of state.pools) {
                        if (from === to || !fits(from.used, to.avail)) {
                            continue;
                        }
                        let bigger = {
                            ...to,
                            used: to.used + from.used,
                            avail: to.avail - from.used,
                        };
                        visit(
                            {
                                pools: state.pools
                                    .filter((p) => p !== from)
                                    .map((p) => (p === to ? bigger : p)),
                                spare: state.pool ? [] : [...state.spare, ...sizesOf(from)],
                                pool: state.pool && [...state.pool, ...sizesOf(from)],
                                used: state.used,
                            },
                            [...steps, { from: [from], to }],
                        );
                    }
                }
            };
            visit(
                {
                    pools,
                    spare: empty,
                    pool: target ? sizesOf(target) : undefined,
                    used: target?.used ?? 0,
                },
                [],
            );
            return best;
        };

        let result;
        let widths = target ? [target.data] : [];
        for (let data = 1; !target && data + parity <= all.length; data++) {
            widths.push(data);
        }
        for (let data of widths) {
            let usable = PVE.HybridZFS.usable(all, parity, data);
            // the same preference as for a new pool: a disk can be removed
            if (!target && data > 2 && data + parity === all.length) {
                continue;
            }
            let steps = usable && search(data);
            // Every step copies data once more, which has to be worth it.
            let score = steps ? usable * (1 - 0.08 * (steps.length - 1)) : 0;
            if (score > (result?.score ?? 0)) {
                result = { data, usable, steps, score };
            }
        }
        return result;
    };

    Ext.define('PVE.HybridZFS.MigrateErase', {
        extend: 'Proxmox.window.Edit',

        title: gettext('Erase Old Pool'),
        method: 'POST',
        isCreate: true,
        submitText: gettext('Erase'),
        width: 500,
        fieldDefaults: { labelWidth: 120 },

        initComponent: function () {
            let me = this;
            me.items = [
                {
                    xtype: 'inputpanel',
                    onGetValues: (values) => Ext.apply(values, { pool: me.pool }),
                    items: [
                        {
                            xtype: 'displayfield',
                            userCls: 'pmx-hint',
                            value: Ext.String.format(
                                gettext(
                                    'This erases {0} and all its disks. After this you cannot go back to it.',
                                ),
                                me.pool,
                            ),
                        },
                        {
                            xtype: 'proxmoxcheckbox',
                            name: 'add',
                            fieldLabel: gettext('Disks'),
                            boxLabel: Ext.String.format(gettext('Add them to {0}'), enc(me.target)),
                            checked: me.canAdd,
                            hidden: !me.canAdd,
                            disabled: !me.canAdd,
                            uncheckedValue: 0,
                        },
                        {
                            xtype: 'textfield',
                            name: 'confirm',
                            fieldLabel: gettext('Pool name'),
                            emptyText: gettext('Type the name of the old pool to confirm'),
                            allowBlank: false,
                            validator: (v) => v === me.pool || gettext('This is not the name of the pool'),
                        },
                    ],
                },
            ];
            me.callParent();
        },
    });

    Ext.define('PVE.HybridZFS.MigrateWindow', {
        extend: 'Ext.window.Window',
        alias: 'widget.pveHybridZFSMigrate',

        title: gettext('Migrate Pools'),
        modal: true,
        width: 860,
        height: 720,
        minWidth: 320,
        maximizable: true,
        layout: 'card',

        viewModel: {
            data: {
                target: null,
                idle: false,
                state: '',
                ready: false,
                starting: false,
                scrubbed: false,
                scrubbing: false,
                erased: false,
            },
            formulas: {
                isNew: (get) => get('target') === NEW_POOL,
                noStart: (get) => !get('ready') || get('starting'),
                noCopy: (get) => !get('idle') || !['copying', 'copied'].includes(get('state')),
                noBack: (get) =>
                    !get('idle') || get('erased') || !['switching', 'switched'].includes(get('state')),
                noFinish: (get) => !get('idle') || get('state') === 'switching',
                noErase: (get) => !get('idle') || get('state') !== 'switched' || !get('scrubbed'),
                noScrub: (get) => !get('idle') || get('state') !== 'switched' || get('scrubbing'),
                finishText: (get) =>
                    get('state') === 'switched' ? gettext('Finish') : gettext('Discard Copy'),
            },
        },

        controller: {
            xclass: 'Ext.app.ViewController',

            init: function (view) {
                let me = this;
                me.updatePlan = Ext.Function.createBuffered(me.loadPlan, 500, me);
                me.reload();
                let timer = setInterval(() => {
                    if (!document.hidden) {
                        me.reload(true);
                    }
                }, 3000);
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
                        if (view.destroyed) {
                            return;
                        }
                        Proxmox.Utils.setErrorMask(view, false);
                        let { pools, job } = result.data;
                        me.pools = pools;
                        if (job) {
                            me.formLoaded = false;
                            view.setActiveItem(me.lookup('status'));
                            me.showJob(job);
                        } else if (!me.formLoaded) {
                            me.formLoaded = true;
                            view.setActiveItem(me.lookup('form'));
                            me.showForm();
                        }
                        me.lookup('formbar').setVisible(!job);
                        me.lookup('jobbar').setVisible(!!job);
                    },
                });
            },

            // --- the form ---

            showForm: function () {
                let me = this;
                me.job = undefined;
                let old = me.pools.filter((pool) => !pool.boot);
                me.lookup('sources').getStore().setData(old);
                me.lookup('devs').getStore().load();
                me.suggest();
            },

            selected: function () {
                return this.lookup('sources')
                    .getSelection()
                    .map((rec) => rec.data);
            },

            level: function () {
                return PVE.HybridZFS.levels[this.lookup('level').getValue()];
            },

            // Find a route for the current disks, and fill in its first step.
            suggest: function () {
                let me = this;
                let store = me.lookup('devs').getStore();
                if (!store.isLoaded() || !me.pools) {
                    return; // called again when it is
                }
                let GB17 = 17 * GiB;
                let empty = store
                    .getRange()
                    .filter((rec) => Number(rec.get('size')) >= GB17);
                let mixed = me.pools.filter((pool) => pool.parity);
                let target = mixed.length === 1 ? mixed[0] : undefined;
                let old = me.pools.filter(
                    (pool) =>
                        !pool.boot &&
                        !pool.parity &&
                        pool.disks.length &&
                        sizesOf(pool).every((size) => size >= GB17),
                );
                let parity = target?.parity ?? me.level().parity;
                let route;
                if (target || me.level().kind === 'raidz') {
                    route = PVE.HybridZFS.route(
                        old,
                        target ? [] : empty.map((rec) => Number(rec.get('size'))),
                        parity,
                        target,
                    );
                }
                me.route = route;
                me.lookup('advice').setHtml(me.advice(route, old, target));

                let step = route?.steps[0];
                me.filling = true;
                let grid = me.lookup('sources');
                let names = step ? step.from.map((pool) => pool.name) : [];
                grid.getSelectionModel().select(
                    grid
                        .getStore()
                        .getRange()
                        .filter((rec) => names.includes(rec.get('name'))),
                );
                me.updateTargets();
                let to = step?.to ?? target;
                me.lookup('target').setValue(to ? to.name : NEW_POOL);
                if (step?.create) {
                    me.lookup('devs').setSelection(empty);
                }
                me.filling = false;
                me.updateForm();
            },

            advice: function (route, old, target) {
                let size = PVE.HybridZFS.size;
                if (!old.length) {
                    return gettext('There is no other pool on this node that could be moved.');
                }
                if (!route) {
                    return gettext(
                        'With the free space and empty disks there are now, not everything can be ' +
                            'combined into one pool. Connect more disks, or free some space. You ' +
                            'can still move single pools below.',
                    );
                }
                let name = target ? target.name : gettext('a new pool');
                let lines = route.steps.map((step) => {
                    let from = step.from.map((pool) => `<b>${enc(pool.name)}</b>`).join(', ');
                    if (step.create) {
                        return Ext.String.format(
                            gettext('Create a new pool from {0} empty disks, move {1} into it, then erase and add the old disks.'),
                            step.create.length,
                            from,
                        );
                    }
                    return step.to
                        ? Ext.String.format(
                              gettext('Move {0} into {1} for now, then erase {0}.'),
                              from,
                              `<b>${enc(step.to.name)}</b>`,
                          )
                        : Ext.String.format(
                              gettext('Move {0} into the new pool, then erase and add the old disks.'),
                              from,
                          );
                });
                return (
                    Ext.String.format(
                        gettext('Best route: everything in {0} with about {1} of space.'),
                        `<b>${enc(name)}</b>`,
                        `<b>${size(route.usable)}</b>`,
                    ) +
                    (lines.length > 1
                        ? `<ol style="margin: 4px 0 0 0; padding-left: 20px">${lines
                              .map((line) => `<li>${line}</li>`)
                              .join('')}</ol>${gettext('The first step is filled in below.')}`
                        : ` ${lines[0]}`)
                );
            },

            updateTargets: function () {
                let me = this;
                let sources = me.selected().map((pool) => pool.name);
                let field = me.lookup('target');
                let items = me.pools
                    .filter((pool) => !pool.boot && !sources.includes(pool.name))
                    .map((pool) => [
                        pool.name,
                        `${enc(pool.name)} (${PVE.HybridZFS.size(pool.avail)} ${gettext('free')})`,
                    ]);
                items.push([NEW_POOL, gettext('Create a new pool')]);
                let old = field.getValue();
                field.setComboItems(items);
                field.setValue(items.some(([name]) => name === old) ? old : NEW_POOL);
            },

            onSources: function () {
                let me = this;
                if (!me.filling) {
                    me.filling = true;
                    me.updateTargets();
                    me.filling = false;
                    me.updateForm();
                }
            },

            // What the form asks for, or undefined when it is not complete.
            values: function () {
                let me = this;
                let sources = me.selected();
                let target = me.lookup('target').getValue();
                if (!sources.length) {
                    return undefined;
                }
                let res = { sources: sources.map((pool) => pool.name).join(',') };
                if (target && target !== NEW_POOL) {
                    return { ...res, target };
                }

                let name = me.lookup('name');
                let level = me.level();
                let sizes = me.lookup('devs')
                    .getSelection()
                    .map((rec) => Number(rec.get('size')));
                if (!name.isValid() || sizes.length < level.parity + 1) {
                    return undefined;
                }
                let final = [...sizes, ...sources.flatMap(sizesOf)];
                let data = 1;
                if (level.kind === 'raidz') {
                    data = me.bestWidth(sizes, final, level.parity, sum(sources.map((p) => p.used)));
                    res.data = data;
                }
                let usable = PVE.HybridZFS.usable(sizes, level.parity, data);
                Ext.apply(res, {
                    target: name.getValue(),
                    raidlevel: me.lookup('level').getValue(),
                    devices: me.lookup('devs').getValue(),
                });
                return { ...res, usable, width: data, parity: level.parity, final };
            },

            // The width with the most space after the old disks have joined.
            // It cannot be changed later.
            bestWidth: function (now, final, parity, need) {
                let me = this;
                let max = now.length - parity;
                if (me.route && !me.route.steps[0].to && me.route.data <= max) {
                    return me.route.data;
                }
                let best;
                for (let data = 1; data <= max; data++) {
                    let usable = PVE.HybridZFS.usable(final, parity, data);
                    let ok = fits(need, PVE.HybridZFS.usable(now, parity, data)) ? 1 : 0;
                    if (data > 2 && data + parity === final.length) {
                        continue;
                    }
                    if (!best || ok > best.ok || (ok === best.ok && usable > best.usable)) {
                        best = { data, usable, ok };
                    }
                }
                return best?.data ?? 1;
            },

            updateForm: function () {
                let me = this;
                if (me.filling) {
                    return;
                }
                let values = me.values();
                let size = PVE.HybridZFS.size;
                let html = '';
                if (values?.usable !== undefined) {
                    html = Ext.String.format(
                        gettext('{0} data and {1} parity disks per stripe: {2} now, {3} once the old disks have joined.'),
                        values.width,
                        values.parity,
                        `<b>${size(values.usable)}</b>`,
                        `<b>${size(PVE.HybridZFS.usable(values.final, values.parity, values.width))}</b>`,
                    );
                    html += `<br>${gettext('Experimental: only HybridZFS can read such a pool. Keep backups elsewhere.')}`;
                }
                me.lookup('newinfo').setHtml(html);
                me.getViewModel().set('ready', false);
                me.lookup('plan').setHtml(
                    values ? `<i class="fa fa-refresh fa-spin"></i> ${gettext('Checking')}...` : '',
                );
                me.updatePlan();
            },

            loadPlan: function () {
                let me = this;
                let view = me.getView();
                let values = !view.destroyed && !me.job && me.pools && me.values();
                if (!values) {
                    return;
                }
                let { sources, target, usable, parity, width } = values;
                let params = { sources, target };
                if (usable !== undefined) {
                    Ext.apply(params, { usable, parity, data: width });
                }
                let request = (me.request = {});
                Proxmox.Utils.API2Request({
                    url: `${view.url}/plan`,
                    method: 'GET',
                    params,
                    failure: (response) => {
                        if (!view.destroyed && request === me.request) {
                            me.lookup('plan').setHtml(enc(response.htmlStatus));
                        }
                    },
                    success: ({ result }) => {
                        if (!view.destroyed && request === me.request) {
                            me.lookup('plan').setHtml(me.planHtml(result.data, target));
                            me.getViewModel().set('ready', !result.data.errors.length);
                        }
                    },
                });
            },

            planHtml: function (plan, target) {
                let size = PVE.HybridZFS.size;
                let icon = (cls) => `<i class="fa fa-fw ${cls}"></i> `;
                let lines = [];
                plan.errors.forEach((text) =>
                    lines.push(icon('fa-times-circle critical') + enc(text)),
                );
                plan.warnings.forEach((text) =>
                    lines.push(icon('fa-exclamation-triangle warning') + enc(text)),
                );
                lines.push(
                    icon('fa-info-circle') +
                        Ext.String.format(
                            gettext('{0} datasets and volumes with all snapshots, {1}. {2} has {3} free.'),
                            plan.datasets.length,
                            size(plan.need),
                            enc(target),
                            size(plan.avail),
                        ),
                );
                let running = plan.guests.filter((guest) => guest.running);
                if (running.length) {
                    let names = running.map((g) => enc(`${g.id} (${g.name})`)).join(', ');
                    lines.push(
                        icon('fa-power-off') +
                            Ext.String.format(gettext('Guests that restart for the switch: {0}'), names),
                    );
                }
                if (plan.storages.length) {
                    lines.push(
                        icon('fa-database') +
                            Ext.String.format(
                                gettext('Storages that keep working: {0}'),
                                enc(plan.storages.join(', ')),
                            ),
                    );
                }
                if (plan.shares.length) {
                    lines.push(
                        icon('fa-folder-open') +
                            Ext.String.format(
                                gettext('File shares that keep working: {0}'),
                                enc(plan.shares.join(', ')),
                            ),
                    );
                }
                let rows = plan.datasets.map(
                    (ds) =>
                        `<tr><td>${enc(ds.source)}</td><td style="padding: 0 10px">` +
                        `<i class="fa fa-long-arrow-right"></i></td><td>` +
                        (ds.renamed
                            ? `<b>${enc(ds.target)}</b> (${gettext('renamed')})`
                            : enc(ds.target)) +
                        `</td><td style="padding-left: 20px; text-align: right">${size(ds.size)}</td></tr>`,
                );
                return (
                    lines.map((line) => `<div style="margin-bottom: 4px">${line}</div>`).join('') +
                    `<table style="margin-top: 8px">${rows.join('')}</table>`
                );
            },

            start: function () {
                let me = this;
                let values = me.values();
                if (!values) {
                    return;
                }
                let { sources, target, raidlevel, devices, data } = values;
                let params = { sources, target };
                if (raidlevel) {
                    Ext.apply(params, { raidlevel, devices });
                    if (data) {
                        params.data = data;
                    }
                }
                params.switch = me.lookup('switch').getValue() ? 1 : 0;
                let text = [
                    raidlevel && gettext('Everything on the selected empty disks will be erased.'),
                    params.switch &&
                        gettext(
                            'When everything is copied, the guests and shares on the old pools stop ' +
                                'for a short time, and continue on the new pool.',
                        ),
                    gettext('The old pools stay as they are until you erase them.'),
                    gettext('Start?'),
                ];
                me.confirm(text.filter(Boolean).join(' '), () => {
                    // Creating the pool takes a moment, and the form stays until then.
                    me.setStarting(true);
                    me.post('', params);
                });
            },

            setStarting: function (starting) {
                let me = this;
                clearTimeout(me.startTimer);
                if (me.getView() && !me.getView().destroyed) {
                    me.getViewModel().set('starting', starting);
                    if (starting) {
                        me.startTimer = setTimeout(() => me.setStarting(false), 60 * 1000);
                    }
                }
            },

            // --- a migration ---

            showJob: function (job) {
                let me = this;
                me.setStarting(false);
                let vm = me.getViewModel();
                let size = PVE.HybridZFS.size;
                me.job = job;
                vm.set({
                    idle: !job.running && PVE.HybridZFS.canModify(),
                    state: job.state,
                    scrubbed: job.scrub?.state === 'ok',
                    scrubbing: job.scrub?.state === 'running',
                    erased: job.sources.some((pool) => pool.erased),
                });

                let target = `<b>${enc(job.target)}</b>`;
                let names = job.sources.map((pool) => `<b>${enc(pool.name)}</b>`).join(', ');
                let text;
                if (job.state === 'copying') {
                    text = job.running
                        ? gettext('Copying {0} to {1}. The old pools stay in use; you can close this window.')
                        : gettext('The copy of {0} to {1} was interrupted. Continue starts where it stopped.');
                } else if (job.state === 'copied') {
                    text = job.running
                        ? gettext('{0} was copied to {1}. The old pools are still in use.')
                        : gettext(
                              '{0} was copied to {1}. The old pools are still in use. Switch Over copies ' +
                                  'what changed since, and continues on the new pool.',
                          );
                } else if (job.state === 'switching') {
                    text = job.running
                        ? gettext('Switching from {0} to {1}. Guests and shares are back in a moment.')
                        : gettext('The switch from {0} to {1} was interrupted. Go back to the old pools, then try again.');
                } else {
                    text = gettext('Everything from {0} runs on {1} now.');
                }
                let lines = [Ext.String.format(text, names, target)];
                if (job.state === 'switched') {
                    let left = job.sources.filter((pool) => !pool.erased);
                    let scrub = job.scrub ?? {};
                    if (!left.length) {
                        lines.push(gettext('All old pools were erased. You can finish the migration.'));
                    } else if (scrub.state === 'ok') {
                        lines.push(
                            '<i class="fa fa-check good"></i> ' +
                                gettext(
                                    'The new pool was read completely without errors. Look whether ' +
                                        'everything is there, then erase the old pools.',
                                ),
                        );
                    } else if (scrub.state === 'running') {
                        lines.push(
                            Ext.String.format(
                                gettext('The new pool is being checked: {0}. After that, the old pools can be erased.'),
                                `${(Number(scrub.progress) * 100).toFixed(1)}%`,
                            ),
                        );
                    } else {
                        lines.push(
                            '<i class="fa fa-exclamation-triangle warning"></i> ' +
                                enc(scrub.message || gettext('The new pool was not checked yet.')),
                        );
                    }
                }
                if (job.error && !job.running) {
                    lines.push(
                        `<i class="fa fa-times-circle critical"></i> ${enc(job.error).replace(/\n/g, '<br>')}`,
                    );
                }
                me.lookup('jobtext').setHtml(
                    lines.map((line) => `<div style="margin-bottom: 8px">${line}</div>`).join(''),
                );

                let bar = me.lookup('progress');
                bar.setVisible(!!job.running);
                if (job.running) {
                    let done = Number(job.progress?.done ?? 0);
                    let total = Number(job.progress?.total ?? 0);
                    let part = total ? Math.min(done / total, 1) : 0;
                    bar.updateProgress(
                        part,
                        total
                            ? `${(part * 100).toFixed(1)}% (${size(done)} ${gettext('of')} ${size(total)}) - ` +
                                  enc(job.progress.dataset)
                            : gettext('Working'),
                    );
                }

                let menu = me.lookup('erase').getMenu();
                let left = job.sources.filter((pool) => !pool.erased).map((pool) => pool.name);
                if (left.join() !== me.eraseItems) {
                    me.eraseItems = left.join();
                    menu.removeAll();
                    left.forEach((name) =>
                        menu.add({
                            text: enc(name),
                            iconCls: 'fa fa-fw fa-trash-o',
                            handler: () => me.erase(name),
                        }),
                    );
                }
                let store = me.lookup('datasets').getStore();
                if (store.getCount() !== job.datasets.length) {
                    store.setData(job.datasets);
                }
            },

            post: function (action, params, method) {
                let me = this;
                let view = me.getView();
                Proxmox.Utils.API2Request({
                    url: view.url + (action ? `/${action}` : ''),
                    method: method ?? 'POST',
                    params,
                    waitMsgTarget: view,
                    failure: (response) => {
                        me.setStarting(false);
                        Ext.Msg.alert(gettext('Error'), response.htmlStatus);
                    },
                    success: ({ result }) => {
                        me.lastTask = result.data;
                        // A pool is created first, which can fail as well.
                        Ext.create('Proxmox.window.TaskViewer', {
                            upid: result.data,
                            autoShow: true,
                            taskDone: () => {
                                me.setStarting(false);
                                me.reload(true);
                            },
                        });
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

            copy: function () {
                this.post('copy');
            },
            switchOver: function () {
                this.confirm(
                    gettext(
                        'Guests and shares on the old pools stop for a short time, and continue on ' +
                            'the new pool. Switch over?',
                    ),
                    () => this.post('copy', { switch: 1 }),
                );
            },
            back: function () {
                let changed =
                    this.job.state === 'switched'
                        ? `${gettext('What was changed since the switch is only on the new pool, and is not taken back.')} `
                        : '';
                this.confirm(`${changed}${gettext('Go back to the old pools?')}`, () => this.post('back'));
            },
            finish: function () {
                let left = this.job.sources.filter((pool) => !pool.erased);
                let text = gettext('Delete the copy? The old pools are not changed.');
                if (this.job.state === 'switched') {
                    text = left.length
                        ? gettext(
                              'Finish without erasing the old pools? They stay on their disks, and ' +
                                  'going back is no longer possible here.',
                          )
                        : gettext('Finish the migration?');
                }
                this.confirm(text, () => this.post('', undefined, 'DELETE'));
            },
            erase: function (pool) {
                let me = this;
                let view = me.getView();
                let target = me.pools.find((entry) => entry.name === me.job.target);
                Ext.create('PVE.HybridZFS.MigrateErase', {
                    pool,
                    target: me.job.target,
                    canAdd: !!target?.parity,
                    url: `${view.url}/erase`,
                    showTaskViewer: true,
                    autoShow: true,
                    apiCallDone: () => me.reload(true),
                });
            },
            scrub: function () {
                let me = this;
                let view = me.getView();
                Proxmox.Utils.API2Request({
                    url: `/nodes/${view.nodename}/hybridzfs/pools/${encodeURIComponent(me.job.target)}/scrub`,
                    method: 'POST',
                    params: { action: 'start' },
                    waitMsgTarget: view,
                    failure: (response) => Ext.Msg.alert(gettext('Error'), response.htmlStatus),
                    success: () => me.reload(true),
                });
            },
            showLog: function () {
                let upid = this.job?.upid ?? this.lastTask;
                if (upid) {
                    Ext.create('Proxmox.window.TaskViewer', { upid, autoShow: true });
                }
            },
        },

        items: [
            {
                xtype: 'panel',
                reference: 'form',
                border: false,
                scrollable: 'y',
                bodyPadding: 10,
                layout: 'anchor',
                defaults: { anchor: '100%' },
                items: [
                    {
                        xtype: 'component',
                        reference: 'advice',
                        userCls: 'pmx-hint',
                        padding: 8,
                        margin: '0 0 10 0',
                    },
                    {
                        xtype: 'gridpanel',
                        reference: 'sources',
                        title: gettext('Old Pools'),
                        border: true,
                        margin: '0 0 10 0',
                        selModel: { selType: 'checkboxmodel', mode: 'SIMPLE' },
                        store: { fields: ['name'], sorters: 'name' },
                        listeners: { selectionchange: 'onSources' },
                        columns: [
                            { text: gettext('Name'), dataIndex: 'name', flex: 1, renderer: (v) => enc(v) },
                            {
                                text: gettext('Used'),
                                dataIndex: 'used',
                                width: 110,
                                align: 'right',
                                renderer: (v) => PVE.HybridZFS.size(v ?? 0),
                            },
                            {
                                text: gettext('Usable'),
                                dataIndex: 'usable',
                                width: 110,
                                align: 'right',
                                renderer: (v) => PVE.HybridZFS.size(v ?? 0),
                            },
                            {
                                text: gettext('Disks'),
                                dataIndex: 'disks',
                                flex: 1,
                                renderer: function (disks) {
                                    let counts = {};
                                    disks.forEach((disk) => {
                                        let size = PVE.HybridZFS.size(disk.size);
                                        counts[size] = (counts[size] ?? 0) + 1;
                                    });
                                    return Object.entries(counts)
                                        .map(([size, count]) => `${count} × ${size}`)
                                        .join(', ');
                                },
                            },
                            {
                                text: gettext('Health'),
                                dataIndex: 'health',
                                width: 110,
                                renderer: (v) => Proxmox.Utils.render_zfs_health(enc(v)),
                            },
                        ],
                    },
                    {
                        xtype: 'proxmoxKVComboBox',
                        reference: 'target',
                        fieldLabel: gettext('Move to'),
                        comboItems: [[NEW_POOL, gettext('Create a new pool')]],
                        value: NEW_POOL,
                        bind: { value: '{target}' },
                        listeners: { change: 'updateForm' },
                    },
                    {
                        xtype: 'container',
                        layout: 'anchor',
                        defaults: { anchor: '100%' },
                        bind: { hidden: '{!isNew}' },
                        items: [
                            {
                                xtype: 'textfield',
                                reference: 'name',
                                fieldLabel: gettext('Name'),
                                value: 'nas',
                                allowBlank: false,
                                vtype: 'StorageId',
                                listeners: { change: 'updateForm' },
                            },
                            {
                                xtype: 'proxmoxKVComboBox',
                                reference: 'level',
                                fieldLabel: gettext('RAID Level'),
                                comboItems: Object.entries(PVE.HybridZFS.levels).map(([key, info]) => [
                                    key,
                                    info.text,
                                ]),
                                value: 'anyraidz1',
                                listeners: { change: 'suggest' },
                            },
                            {
                                xtype: 'component',
                                reference: 'newinfo',
                                margin: '0 0 8 0',
                            },
                        ],
                    },
                    {
                        xtype: 'component',
                        reference: 'plan',
                        margin: '5 0 10 0',
                    },
                    {
                        xtype: 'proxmoxcheckbox',
                        reference: 'switch',
                        checked: true,
                        boxLabel: gettext('Switch over to the new pool when everything is copied'),
                    },
                ],
            },
            {
                xtype: 'panel',
                reference: 'status',
                border: false,
                layout: { type: 'vbox', align: 'stretch' },
                items: [
                    { xtype: 'component', reference: 'jobtext', padding: '15 15 5 15' },
                    { xtype: 'progressbar', reference: 'progress', hidden: true, margin: '0 15 10 15' },
                    {
                        xtype: 'gridpanel',
                        reference: 'datasets',
                        flex: 1,
                        store: { fields: ['source', 'target', 'size'] },
                        columns: [
                            { text: gettext('From'), dataIndex: 'source', flex: 1, renderer: (v) => enc(v) },
                            { text: gettext('To'), dataIndex: 'target', flex: 1, renderer: (v) => enc(v) },
                            {
                                text: gettext('Size'),
                                dataIndex: 'size',
                                width: 100,
                                align: 'right',
                                renderer: (v) => PVE.HybridZFS.size(Number(v ?? 0)),
                            },
                        ],
                    },
                ],
            },
        ],

        dockedItems: [
            {
                xtype: 'toolbar',
                reference: 'formbar',
                dock: 'bottom',
                ui: 'footer',
                items: [
                    '->',
                    { text: gettext('Start'), handler: 'start', bind: { disabled: '{noStart}' } },
                ],
            },
            {
                xtype: 'toolbar',
                reference: 'jobbar',
                dock: 'bottom',
                ui: 'footer',
                hidden: true,
                overflowHandler: 'menu',
                items: [
                    { text: gettext('Show Log'), handler: 'showLog' },
                    '->',
                    {
                        text: gettext('Continue'),
                        handler: 'copy',
                        bind: { disabled: '{noCopy}', hidden: '{state !== "copying"}' },
                    },
                    {
                        text: gettext('Switch Over'),
                        handler: 'switchOver',
                        bind: { disabled: '{noCopy}', hidden: '{state !== "copied"}' },
                    },
                    {
                        text: gettext('Go Back'),
                        handler: 'back',
                        bind: { disabled: '{noBack}', hidden: '{state !== "switching" && state !== "switched"}' },
                    },
                    {
                        text: gettext('Check Again'),
                        handler: 'scrub',
                        bind: { disabled: '{noScrub}', hidden: '{state !== "switched"}' },
                    },
                    {
                        text: gettext('Erase Old Pool'),
                        reference: 'erase',
                        menu: [],
                        bind: { disabled: '{noErase}', hidden: '{state !== "switched"}' },
                    },
                    {
                        handler: 'finish',
                        bind: { text: '{finishText}', disabled: '{noFinish}' },
                    },
                ],
            },
        ],

        initComponent: function () {
            let me = this;
            me.url = `/nodes/${me.nodename}/hybridzfs/migration`;
            let size = Ext.getBody().getViewSize();
            me.width = Math.min(me.width, size.width - 20);
            me.height = Math.min(me.height, size.height - 20);
            // The disk list needs the node when it is created.
            me.callParent();
            let info = me.lookup('newinfo');
            let box = info.up('container');
            let devs = box.insert(box.items.indexOf(info), {
                xtype: 'pmxMultiDiskSelector',
                reference: 'devs',
                nodename: me.nodename,
                diskType: 'unused',
                includePartitions: false,
                height: 170,
                margin: '0 0 8 0',
                emptyText: gettext('No Disks unused'),
            });
            let controller = me.getController();
            devs.on('selectionchange', () => controller.updateForm());
            devs.getStore().on('load', () => me.destroyed || controller.suggest());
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
        tbar.insert(tbar.items.indexOf(button) + 1, {
            text: gettext('Migrate Pools'),
            iconCls: 'fa fa-truck',
            disabled: !PVE.HybridZFS.canModify(),
            handler: () =>
                Ext.create('PVE.HybridZFS.MigrateWindow', {
                    nodename: grid.nodename,
                    autoShow: true,
                    listeners: { destroy: () => grid.destroyed || grid.reload() },
                }),
        });

        let hint = (text) =>
            grid.destroyed ||
            grid.addDocked({
                xtype: 'component',
                dock: 'top',
                padding: '8 12',
                userCls: 'pmx-hint',
                html: `<i class="fa fa-exclamation-triangle warning"></i> ${text}`,
            });
        let get = (path, success) =>
            Proxmox.Utils.API2Request({
                url: `/nodes/${grid.nodename}/hybridzfs/${path}`,
                method: 'GET',
                failure: Ext.emptyFn,
                success: ({ result }) => success(result.data),
            });
        // Say so when the module that these pools need is not running.
        get('status', ({ message }) => message && hint(enc(message)));
        // Storages are off until this is resolved.
        get('migration', ({ job }) => {
            if (job?.state === 'switching' && !job.running) {
                hint(
                    gettext(
                        'Switching to a new pool was interrupted. Click Migrate Pools, then Go Back.',
                    ),
                );
            }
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
