package PVE::API2::HybridZFS;

# SPDX-License-Identifier: AGPL-3.0-or-later
#
# ZFS pools of mixed-size disks (AnyRAID) and SMB shares for a node.

use strict;
use warnings;

use JSON;

use PVE::JSONSchema qw(get_standard_option);
use PVE::RESTHandler;
use PVE::RPCEnvironment;
use PVE::Tools qw(run_command file_read_firstline);

use PVE::API2::HybridSMB;
use PVE::HybridZFS::Pool;

use base qw(PVE::RESTHandler);

__PACKAGE__->register_method({
    subclass => 'PVE::API2::HybridSMB',
    path => 'sharing',
});

my $audit = { check => ['perm', '/', ['Sys.Audit']] };
my $modify = { check => ['perm', '/', ['Sys.Modify']] };

my $vdev_guid = {
    type => 'string',
    pattern => '\d{1,20}',
};

my sub node_param {
    return (node => get_standard_option('pve-node'));
}

my sub pool_param {
    return (
        node_param(),
        pool => get_standard_option('pve-storage-id', { description => 'The name of the zpool.' }),
    );
}

# Run $code as a task, serialized with the other disk tasks of the node.
my sub disk_task {
    my ($type, $pool, $code) = @_;

    my $rpcenv = PVE::RPCEnvironment::get();
    require PVE::Diskmanage;
    return $rpcenv->fork_worker(
        $type, $pool, $rpcenv->get_user(),
        sub { PVE::Diskmanage::locked_disk_action($code); },
    );
}

__PACKAGE__->register_method({
    name => 'index',
    path => '',
    method => 'GET',
    permissions => { user => 'all' },
    description => "Directory index.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => {
        type => 'array',
        items => { type => 'object', properties => { subdir => { type => 'string' } } },
        links => [{ rel => 'child', href => '{subdir}' }],
    },
    code => sub {
        return [map { { subdir => $_ } } qw(status pools sharing)];
    },
});

__PACKAGE__->register_method({
    name => 'status',
    path => 'status',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "Versions and kernel module state.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => { type => 'object' },
    code => sub { return PVE::HybridZFS::Pool::module_status(); },
});

__PACKAGE__->register_method({
    name => 'pools',
    path => 'pools',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "List pools with their usable capacity.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => {
        type => 'array',
        items => { type => 'object', properties => { name => { type => 'string' } } },
        links => [{ rel => 'child', href => '{name}' }],
    },
    code => sub { return PVE::HybridZFS::Pool::list_pools(); },
});

__PACKAGE__->register_method({
    name => 'create',
    path => 'pools',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => {
        description =>
            "Requires additionally 'Datastore.Allocate' on /storage when setting 'add_storage'",
        check => ['perm', '/', ['Sys.Modify']],
    },
    description => "Create a pool from disks of different sizes.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            name => get_standard_option('pve-storage-id'),
            raidlevel => {
                type => 'string',
                description => 'The kind of redundancy.',
                enum => [qw(anymirror1 anymirror2 anyraidz1 anyraidz2 anyraidz3)],
            },
            data => {
                type => 'integer',
                description => 'Data disks per stripe (anyraidz only).',
                minimum => 1,
                maximum => 32,
                optional => 1,
            },
            devices => {
                type => 'string',
                format => 'string-list',
                description => 'The block devices to use.',
            },
            ashift => {
                type => 'integer',
                minimum => 9,
                maximum => 16,
                optional => 1,
                default => 12,
                description => 'Pool sector size exponent.',
            },
            compression => {
                type => 'string',
                enum => ['on', 'off', 'gzip', 'lz4', 'lzjb', 'zle', 'zstd'],
                optional => 1,
                default => 'on',
                description => 'The compression algorithm to use.',
            },
            add_storage => {
                type => 'boolean',
                optional => 1,
                default => 0,
                description => "Add a Proxmox VE storage that uses the pool.",
            },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;

        my $rpcenv = PVE::RPCEnvironment::get();
        my $user = $rpcenv->get_user();
        require PVE::API2::Storage::Config;

        my ($name, $node) = $param->@{qw(name node)};
        my $devs = PVE::HybridZFS::Pool::check_new_disks(
            [PVE::Tools::split_list($param->{devices})],
        );
        my $spec = PVE::HybridZFS::Pool::layout_spec(
            $param->{raidlevel}, $param->{data}, scalar($devs->@*),
        );
        PVE::HybridZFS::Pool::assert_module();
        die "pool '$name' already exists on node '$node'\n"
            if PVE::HybridZFS::Pool::pool_exists($name);
        die "'$name' is a reserved pool name\n"
            if $name =~ m/^(?:mirror|raidz|draid|spare|anymirror|anyraid|log$)/;

        my $storage_params = {
            type => 'zfspool',
            pool => $name,
            storage => $name,
            content => 'rootdir,images',
            nodes => $node,
        };
        if ($param->{add_storage}) {
            $rpcenv->check($user, "/storage", ['Datastore.Allocate']);
            # reserve the name, disabled until the pool exists
            PVE::API2::Storage::Config->create_or_update(
                $name, $node, $storage_params, ['pool'], 1,
            );
        }

        return disk_task('zfscreate', $name, sub {
            PVE::HybridZFS::Pool::create(
                $name, $spec, $devs, $param->{ashift} // 12, $param->{compression} // 'on',
            );
            PVE::API2::Storage::Config->create_or_update(
                $name, $node, $storage_params, ['pool'],
            ) if $param->{add_storage};
        });
    },
});

__PACKAGE__->register_method({
    name => 'pool_index',
    path => 'pools/{pool}',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "Detailed state of a pool.",
    parameters => { additionalProperties => 0, properties => { pool_param() } },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;
        return PVE::HybridZFS::Pool::pool_detail($param->{pool});
    },
});

__PACKAGE__->register_method({
    name => 'add_disk',
    path => 'pools/{pool}/add-disk',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Add a disk to an AnyRAID vdev and spread existing data onto it.",
    parameters => {
        additionalProperties => 0,
        properties => {
            pool_param(),
            vdev => { %$vdev_guid, description => 'GUID of the AnyRAID vdev.' },
            device => { type => 'string', description => 'The unused disk to add.' },
            rebalance => {
                type => 'boolean',
                optional => 1,
                default => 1,
                description => 'Move data onto the new disk afterwards.',
            },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;

        my ($pool, $guid) = $param->@{qw(pool vdev)};
        PVE::HybridZFS::Pool::assert_anyraid($pool, $guid);
        PVE::HybridZFS::Pool::assert_idle($pool);
        my $devs = PVE::HybridZFS::Pool::check_new_disks([$param->{device}]);

        return disk_task('zfsadddisk', $pool, sub {
            PVE::HybridZFS::Pool::add_disk($pool, $guid, $devs->[0], $param->{rebalance} // 1);
        });
    },
});

__PACKAGE__->register_method({
    name => 'replace_disk',
    path => 'pools/{pool}/replace-disk',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Replace a disk with another one of the same size or larger.",
    parameters => {
        additionalProperties => 0,
        properties => {
            pool_param(),
            disk => { %$vdev_guid, description => 'GUID of the disk to replace.' },
            device => { type => 'string', description => 'The unused disk to use instead.' },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;

        my ($pool, $guid) = $param->@{qw(pool disk)};
        PVE::HybridZFS::Pool::find_vdev($pool, $guid);
        my $devs = PVE::HybridZFS::Pool::check_new_disks([$param->{device}]);

        return disk_task('zfsreplace', $pool, sub {
            PVE::HybridZFS::Pool::replace_disk($pool, $guid, $devs->[0]);
        });
    },
});

__PACKAGE__->register_method({
    name => 'remove_disk',
    path => 'pools/{pool}/remove-disk',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Move the data off a disk, then remove it from its AnyRAID vdev.",
    parameters => {
        additionalProperties => 0,
        properties => {
            pool_param(),
            disk => { %$vdev_guid, description => 'GUID of the disk to remove.' },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;

        my ($pool, $guid) = $param->@{qw(pool disk)};
        my ($disk, $parent) = PVE::HybridZFS::Pool::find_vdev($pool, $guid);
        die "only disks of an AnyRAID vdev can be removed this way\n"
            if !$parent || !$parent->{anyraid};
        PVE::HybridZFS::Pool::assert_idle($pool);

        return disk_task('zfsremovedisk', $pool, sub {
            PVE::HybridZFS::Pool::remove_disk($pool, $parent->{guid}, $guid);
        });
    },
});

__PACKAGE__->register_method({
    name => 'rebalance',
    path => 'pools/{pool}/rebalance',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Spread data evenly over the disks of an AnyRAID vdev.",
    parameters => {
        additionalProperties => 0,
        properties => {
            pool_param(),
            vdev => { %$vdev_guid, description => 'GUID of the AnyRAID vdev.' },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;

        my ($pool, $guid) = $param->@{qw(pool vdev)};
        PVE::HybridZFS::Pool::assert_anyraid($pool, $guid);
        PVE::HybridZFS::Pool::assert_idle($pool);

        return disk_task('zfsrebalance', $pool, sub {
            PVE::HybridZFS::Pool::zpool('rebalance', $pool, $guid);
        });
    },
});

__PACKAGE__->register_method({
    name => 'disk_state',
    path => 'pools/{pool}/disk-state',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Take a disk offline or bring it back online.",
    parameters => {
        additionalProperties => 0,
        properties => {
            pool_param(),
            disk => { %$vdev_guid, description => 'GUID of the disk.' },
            state => { type => 'string', enum => ['online', 'offline'] },
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;

        my ($pool, $guid, $state) = $param->@{qw(pool disk state)};
        PVE::HybridZFS::Pool::find_vdev($pool, $guid);
        # -e: use all of a disk that replaced a smaller one
        PVE::HybridZFS::Pool::zpool(
            $state, ($state eq 'online' ? ('-e') : ()), $pool, $guid,
        );
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'scrub',
    path => 'pools/{pool}/scrub',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Start, pause or stop a scrub.",
    parameters => {
        additionalProperties => 0,
        properties => {
            pool_param(),
            action => { type => 'string', enum => ['start', 'pause', 'stop'] },
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;

        my $flag = { start => [], pause => ['-p'], stop => ['-s'] }->{ $param->{action} };
        PVE::HybridZFS::Pool::zpool('scrub', $flag->@*, $param->{pool});
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'clear',
    path => 'pools/{pool}/clear',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Reset the error counters and resume I/O after a fault.",
    parameters => { additionalProperties => 0, properties => { pool_param() } },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        PVE::HybridZFS::Pool::zpool('clear', $param->{pool});
        return undef;
    },
});

1;
