package PVE::API2::HybridZFS;

# SPDX-License-Identifier: AGPL-3.0-or-later
#
# ZFS pools of mixed-size disks (AnyRAID), moving to them, and file shares.

use strict;
use warnings;

use JSON;

use PVE::JSONSchema qw(get_standard_option);
use PVE::RESTHandler;
use PVE::RPCEnvironment;
use PVE::Tools qw(run_command file_read_firstline);

use PVE::API2::HybridSMB;
use PVE::HybridZFS::Migrate;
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
        return [map { { subdir => $_ } } qw(status pools sharing migration)];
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
            PVE::HybridZFS::Pool::check_module();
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

# --- moving everything from old pools into another one ---

# It stops guests, and changes storages.
my $migrate = {
    check => [
        'and',
        ['perm', '/', ['Sys.Modify']],
        ['perm', '/storage', ['Datastore.Allocate']],
        ['perm', '/vms', ['VM.PowerMgmt']],
    ],
};

my $pool_name = get_standard_option('pve-storage-id');

my sub migration_param {
    return (
        node_param(),
        sources => {
            type => 'string',
            format => 'pve-storage-id-list',
            description => 'The old pools.',
        },
        target => { %$pool_name, description => 'The pool to move everything to.' },
        data => {
            type => 'integer',
            description => 'Data disks per stripe, for a new pool.',
            minimum => 1,
            maximum => 32,
            optional => 1,
        },
    );
}

my sub migration_task {
    my ($target, $code) = @_;

    my $rpcenv = PVE::RPCEnvironment::get();
    return $rpcenv->fork_worker('zfsmigrate', $target, $rpcenv->get_user(), $code);
}

my sub migration_target {
    my $job = PVE::HybridZFS::Migrate::status() // die "there is no migration\n";
    die "the migration is still busy\n" if $job->{running};
    return $job->{target};
}

__PACKAGE__->register_method({
    name => 'migration',
    path => 'migration',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "The pools, and the state of the current migration.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => { type => 'object' },
    code => sub {
        my $job = PVE::HybridZFS::Migrate::status();
        return {
            pools => PVE::HybridZFS::Migrate::list_pools(),
            ($job ? (job => $job) : ()),
        };
    },
});

__PACKAGE__->register_method({
    name => 'migration_plan',
    path => 'migration/plan',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "What a migration would do. Changes nothing.",
    parameters => {
        additionalProperties => 0,
        properties => {
            migration_param(),
            parity => {
                type => 'integer',
                description => 'Parity disks per stripe, for a new pool.',
                minimum => 0,
                maximum => 3,
                optional => 1,
            },
            usable => {
                type => 'integer',
                description => 'The target is a new pool with this capacity, in bytes.',
                minimum => 0,
                optional => 1,
            },
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        my $new;
        $new = {
            usable => $param->{usable},
            data => $param->{data} // 1,
            parity => $param->{parity} // 1,
        } if defined($param->{usable});
        return PVE::HybridZFS::Migrate::plan(
            [PVE::Tools::split_list($param->{sources})], $param->{target}, $new,
        );
    },
});

__PACKAGE__->register_method({
    name => 'migration_start',
    path => 'migration',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $migrate,
    description => "Copy everything from the old pools, and optionally switch over to the copy."
        . " The old pools are not changed.",
    parameters => {
        additionalProperties => 0,
        properties => {
            migration_param(),
            raidlevel => {
                type => 'string',
                description => 'Create the target with this redundancy.',
                enum => [qw(anymirror1 anymirror2 anyraidz1 anyraidz2 anyraidz3)],
                optional => 1,
            },
            devices => {
                type => 'string',
                format => 'string-list',
                description => 'The empty disks to create the target from.',
                optional => 1,
                requires => 'raidlevel',
            },
            switch => {
                type => 'boolean',
                description => 'Switch over to the new pool when everything is copied.',
                optional => 1,
                default => 0,
            },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;

        my ($target, $level) = $param->@{qw(target raidlevel)};
        my %seen;
        my $sources = [grep { !$seen{$_}++ } PVE::Tools::split_list($param->{sources})];
        my $check = sub {
            my $plan = PVE::HybridZFS::Migrate::plan($sources, $target);
            die join("\n", $plan->{errors}->@*) . "\n" if $plan->{errors}->@*;
        };

        PVE::HybridZFS::Migrate::assert_no_job();
        my ($devs, $spec);
        if ($level) {
            $devs = PVE::HybridZFS::Pool::check_new_disks(
                [PVE::Tools::split_list($param->{devices} // '')],
            );
            $spec = PVE::HybridZFS::Pool::layout_spec($level, $param->{data}, scalar(@$devs));
            PVE::HybridZFS::Pool::assert_module();
            die "pool '$target' already exists\n" if PVE::HybridZFS::Pool::pool_exists($target);
            die "'$target' is a reserved pool name\n"
                if $target =~ m/^(?:mirror|raidz|draid|spare|anymirror|anyraid|log$)/;
        } else {
            $check->();
        }

        return migration_task($target, sub {
            my ($upid) = @_;
            if ($spec) {
                require PVE::Diskmanage;
                PVE::Diskmanage::locked_disk_action(sub {
                    PVE::HybridZFS::Pool::create($target, $spec, $devs, 12, 'on');
                });
                $check->();
            }
            PVE::HybridZFS::Migrate::create_job($sources, $target);
            PVE::HybridZFS::Migrate::copy($upid, $param->{switch});
        });
    },
});

__PACKAGE__->register_method({
    name => 'migration_copy',
    path => 'migration/copy',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $migrate,
    description => "Continue the copy, or copy what changed since the last one.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            switch => {
                type => 'boolean',
                description => 'Switch over to the new pool afterwards.',
                optional => 1,
                default => 0,
            },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;
        return migration_task(
            migration_target(),
            sub { PVE::HybridZFS::Migrate::copy($_[0], $param->{switch}); },
        );
    },
});

__PACKAGE__->register_method({
    name => 'migration_back',
    path => 'migration/back',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $migrate,
    description => "Use the old pools again. What was written since the switch stays behind.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => { type => 'string' },
    code => sub {
        return migration_task(
            migration_target(), sub { PVE::HybridZFS::Migrate::switch_back($_[0]); },
        );
    },
});

__PACKAGE__->register_method({
    name => 'migration_erase',
    path => 'migration/erase',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $migrate,
    description => "Erase an old pool, once the new pool was scrubbed without errors.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            pool => { %$pool_name, description => 'The old pool.' },
            confirm => { type => 'string', description => 'The name of the pool again.' },
            add => {
                type => 'boolean',
                description => 'Add the disks to the new pool.',
                optional => 1,
                default => 0,
            },
        },
    },
    returns => { type => 'string' },
    code => sub {
        my ($param) = @_;
        my $target = migration_target();
        die "type the name of the pool to confirm\n" if $param->{confirm} ne $param->{pool};
        return migration_task($target, sub {
            PVE::HybridZFS::Migrate::erase($_[0], $param->@{qw(pool confirm add)});
        });
    },
});

__PACKAGE__->register_method({
    name => 'migration_finish',
    path => 'migration',
    method => 'DELETE',
    proxyto => 'node',
    protected => 1,
    permissions => $migrate,
    description => "Finish the migration. Before the switch, this deletes the copies.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => { type => 'string' },
    code => sub {
        return migration_task(migration_target(), sub { PVE::HybridZFS::Migrate::finish(); });
    },
});

1;
