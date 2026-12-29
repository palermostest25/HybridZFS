package PVE::HybridZFS::Migrate;

# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Moves everything from one or more pools into another pool.
#
#   copy    snapshots every dataset and sends it to the new pool.  The old
#           pools stay in use; running it again sends only what changed.
#   switch  stops what uses the old pools, copies the last changes, exports
#           the old pools, and gives the new datasets their old mount points.
#           Storages and shares are changed to the new datasets.
#   back    undoes a switch.  The old pools were only exported.
#   erase   wipes the disks of an old pool, and can add them to the new one.
#           Only after a scrub of the new pool without errors.
#
# There is one job at a time.  Its state is saved before every step, so that
# an interrupted copy continues and an interrupted switch can be undone.

use strict;
use warnings;

use Cwd ();
use File::Path qw(make_path);
use JSON;
use POSIX ();
use Time::HiRes ();

use PVE::HybridZFS::NFS;
use PVE::HybridZFS::Pool;
use PVE::HybridZFS::SMB;
use PVE::INotify;
use PVE::Systemd;
use PVE::Tools qw(run_command file_get_contents file_set_contents lock_file);

our $STATE = '/etc/hybridzfs/migration.json';
my $LOCK = '/run/lock/hybridzfs-migration.lck';
my $ZFS = '/usr/sbin/zfs';
my $ZPOOL = '/usr/sbin/zpool';
my $TAG = 'org.hybridzfs:migration';
my $SNAP = 'hybridzfs-migrate-';
# What Proxmox VE names the volumes of guests.  The names have to stay.
my $GUEST_VOLUME = qr/^(?:vm|base|subvol|basevol)-\d+-/;

# Inheritable properties that change how a dataset behaves.
my @INHERITED = qw(
    aclinherit aclmode acltype atime checksum compression copies dedup devices
    direct dnodesize exec logbias nbmand overlay prefetch primarycache readonly
    recordsize redundant_metadata relatime secondarycache setuid snapdir
    special_small_blocks sync xattr snapdev volmode
);
my @SIZES = qw(quota refquota reservation refreservation);

my sub untaint { return defined($_[0]) && $_[0] =~ m/\A(.*)\z/s ? $1 : undef; }

my $untaint_all;
$untaint_all = sub {
    my ($data) = @_;
    return { map { untaint($_) => $untaint_all->($data->{$_}) } keys %$data }
        if ref($data) eq 'HASH';
    return [map { $untaint_all->($_) } @$data] if ref($data) eq 'ARRAY';
    return $data ? 1 : 0 if ref($data);
    return untaint($data);
};

# The output of a zfs or zpool command, as rows of fields.
my sub rows {
    my ($cmd, $noerr) = @_;

    my ($res, $err) = ([], '');
    my $rc = run_command(
        $cmd,
        outfunc => sub { push @$res, [map { untaint($_) } split(/\t/, $_[0], -1)] },
        errfunc => sub { $err .= "$_[0]\n" },
        noerr => 1,
        quiet => 1,
    );
    if ($rc != 0) {
        return undef if $noerr;
        chomp $err;
        die(($err || "$cmd->[0] $cmd->[1] failed") . "\n");
    }
    return $res;
}

my sub run {
    my ($cmd, %opts) = @_;
    print '# ', join(' ', map { s!^/usr/sbin/!!r } @$cmd), "\n" if !delete $opts{silent};
    rows($cmd);
}

my sub zfs_get {
    my ($dataset, $prop) = @_;
    my $res = rows([$ZFS, 'get', '-Hp', '-o', 'value', $prop, $dataset], 1) or return undef;
    return $res->[0]->[0];
}

my sub pool_get {
    my ($pool, $prop) = @_;
    return rows([$ZPOOL, 'get', '-Hp', '-o', 'value', $prop, $pool])->[0]->[0];
}

# zfs_list('name,used', '-r', $dataset)
my sub zfs_list {
    my ($cols, @args) = @_;
    return rows([$ZFS, 'list', '-Hp', '-o', $cols, @args]);
}

my sub zfs_exists { return defined(rows([$ZFS, 'list', '-H', '-o', 'name', $_[0]], 1)); }

my sub pool_imported {
    my ($pool, $guid) = @_;
    my $rows = rows([$ZPOOL, 'list', '-H', '-o', 'name,guid']);
    return scalar(grep { $_->[1] eq $guid && $_->[0] eq $pool } @$rows);
}

my sub import_pool {
    my ($pool, $guid) = @_;
    return if pool_imported($pool, $guid);
    die "there is another pool with the name '$pool'\n" if PVE::HybridZFS::Pool::pool_exists($pool);
    run([$ZPOOL, 'import', '-d', '/dev/disk/by-id', '-d', '/dev', $guid]);
}

# --- state -----------------------------------------------------------------

sub read_job {
    return undef if !-e $STATE;
    my $job = eval { decode_json(file_get_contents($STATE)) };
    die "unable to parse '$STATE' - $@" if $@;
    return $untaint_all->($job);
}

# On the disk when this returns, so that what is done next can be undone after
# a power cut.  Not needed for the progress.
my sub save_job {
    my ($job, $nosync) = @_;
    make_path('/etc/hybridzfs', { mode => 0755 });
    file_set_contents($STATE, JSON->new->pretty->canonical->encode($job), 0600);
    run_command(['sync', '-f', $STATE]) if !$nosync;
}

my sub job_running {
    my ($job) = @_;
    return 0 if !$job->{upid};
    require PVE::ProcFSTools;
    my $task = PVE::Tools::upid_decode($job->{upid}, 1) or return 0;
    return PVE::ProcFSTools::check_process_running($task->{pid}, $task->{pstart}) ? 1 : 0;
}

# Run a step of the job, one at a time.
my sub with_job {
    my ($code, $upid) = @_;

    my $res = lock_file($LOCK, 5, sub {
        my $job = read_job() // die "there is no migration\n";
        $job->{upid} = $upid if $upid;
        delete $job->{error};
        save_job($job);
        my $ret = eval { $code->($job) };
        if (my $err = $@) {
            $job->{error} = "$err" =~ s/\s+\z//r;
            delete $job->{progress};
            save_job($job);
            die $err;
        }
        delete $job->{progress};
        save_job($job);
        return $ret;
    });
    die $@ if $@;
    return $res;
}

# --- what is there ---------------------------------------------------------

my sub boot_pools {
    my $res = {};
    for my $path ('/', '/boot', '/usr', '/var', '/etc/pve') {
        my $src = '';
        run_command(
            ['findmnt', '-n', '-o', 'FSTYPE,SOURCE', '--target', $path],
            outfunc => sub { $src = $_[0] }, noerr => 1, quiet => 1,
        );
        $res->{$1} = 1 if $src =~ m!^zfs\s+([^/\s]+)!;
    }
    for my $row (rows([$ZPOOL, 'get', '-H', '-o', 'name,value', 'bootfs'])->@*) {
        $res->{ $row->[0] } = 1 if $row->[1] ne '-';
    }
    return $res;
}

# The leaf vdevs of an imported pool: device, whole disk and size.
my sub pool_leaves {
    my ($pool) = @_;

    my @todo = map { [$_, 0] } PVE::HybridZFS::Pool::pool_detail($pool)->{children}->@*;
    my $res = [];
    while (my $entry = shift @todo) {
        my ($vdev, $aux) = @$entry;
        # a cache, log, special or spare disk
        $aux = 1 if ($vdev->{type} // '') eq 'class' || ($vdev->{class} // 'normal') ne 'normal';
        push @todo, map { [$_, $aux] } ($vdev->{children} // [])->@*;
        next if !$vdev->{leaf} || !$vdev->{path};
        my $leaf = { $vdev->%{qw(path dev state)}, aux => $aux };
        if (my $dev = $leaf->{dev}) {
            my $name = $dev =~ s!^/dev/!!r;
            my $link = Cwd::realpath("/sys/class/block/$name") // '';
            my $disk = $name;
            $disk = $1 if -e "$link/partition" && $link =~ m!/([^/]+)/[^/]+$!;
            $leaf->{disk} = "/dev/$disk";
            my $size = PVE::Tools::file_read_firstline("/sys/class/block/$disk/size") // 0;
            $leaf->{size} = $1 * 512 if $size =~ m/^(\d+)$/;
        }
        push @$res, $leaf;
    }
    return $res;
}

# What the guest volumes of a raidz source need more on a pool with $data data
# and $parity parity disks, because small blocks are padded there.
my sub volume_factor {
    my ($blocksize, $data, $parity) = @_;

    return 1 if !$parity || !$data || $data == 1;
    my $sectors = POSIX::ceil($blocksize / 4096) || 1;
    my $total = $sectors + $parity * POSIX::ceil($sectors / $data);
    $total = POSIX::ceil($total / ($parity + 1)) * ($parity + 1);
    my $factor = ($total / $sectors) / (($data + $parity) / $data);
    return $factor > 1 ? $factor : 1;
}

# Datasets below $root, parents first, with their properties.
my sub list_datasets {
    my ($root) = @_;

    my $res = [];
    my $cols = 'name,guid,type,usedbydataset,usedbysnapshots,usedbyrefreservation,origin,'
        . 'encryption,volblocksize,mountpoint';
    for my $row (zfs_list($cols, '-r', '-t', 'filesystem,volume', $root)->@*) {
        my $ds = {};
        $ds->@{split(/,/, $cols)} = @$row;
        $ds->{size} = ($ds->{usedbydataset} =~ m/^\d+$/ ? $ds->{usedbydataset} : 0)
            + ($ds->{usedbysnapshots} =~ m/^\d+$/ ? $ds->{usedbysnapshots} : 0);
        push @$res, $ds;
    }
    return $res;
}

my sub encrypted { return $_[0]->{encryption} ne 'off' && $_[0]->{encryption} ne '-'; }

sub list_pools {
    my $boot = boot_pools();
    my $res = [];
    for my $pool (PVE::HybridZFS::Pool::list_pools()->@*) {
        my $entry = {
            $pool->%{qw(name size alloc health used avail usable)},
            boot => $boot->{ $pool->{name} } ? 1 : 0,
            disks => [],
        };
        eval {
            my $seen = {};
            $entry->{disks} = [
                map { { dev => $_->{disk}, size => $_->{size} } }
                grep { $_->{disk} && !$_->{aux} && !$seen->{ $_->{disk} }++ }
                pool_leaves($pool->{name})->@*
            ];
            my @any = grep { $_->{anyraid} }
                PVE::HybridZFS::Pool::pool_detail($pool->{name})->{children}->@*;
            $entry->@{qw(data parity)} = $any[0]->@{qw(data parity)} if @any == 1;
        };
        warn $@ if $@;
        push @$res, $entry;
    }
    return $res;
}

# --- names in the new pool ---------------------------------------------------

# Decide where every dataset goes.  The root dataset of an old pool, and the
# guest volumes in it, go to TARGET/POOL.  Other datasets go to TARGET/NAME,
# or TARGET/NAME-POOL when that name is taken.
sub map_names {
    my ($target, $sources, $taken, $known) = @_;

    my $used = { map { $_ => 1 } @$taken, map { values %$_ } values %{ $known // {} } };
    my $unique = sub {
        my ($name, $pool) = @_;
        my $try = $name;
        $try = "$name-$pool" if $used->{$try};
        for (my $i = 2; $used->{$try}; $i++) { $try = "$name-$pool-$i"; }
        $used->{$try} = 1;
        return $try;
    };

    # The first level is kept in the job, so that names stay the same.
    my $top = $known // {};
    for my $pool (sort keys %$sources) {
        $top->{$pool}->{''} //= $unique->($pool, 'old');
    }
    my $res = {};
    for my $pool (sort keys %$sources) {
        for my $name ($sources->{$pool}->@*) {
            if ($name eq $pool) {
                $res->{$name} = "$target/$top->{$pool}->{''}";
                next;
            }
            my ($first, $rest) = $name =~ m!^\Q$pool\E/([^/]+)(.*)$! or die "bad name '$name'\n";
            if ($first =~ $GUEST_VOLUME) {
                $res->{$name} = "$target/$top->{$pool}->{''}/$first$rest";
            } else {
                $top->{$pool}->{$first} //= $unique->($first, $pool);
                $res->{$name} = "$target/$top->{$pool}->{$first}$rest";
            }
        }
    }
    return ($res, $top);
}

# --- what uses the old pools --------------------------------------------------

my sub under {
    my ($path, $dirs) = @_;
    return scalar(grep { $path eq $_ || index($path, "$_/") == 0 } @$dirs);
}

my sub node_name { return PVE::INotify::nodename(); }

# Storages that are on datasets of $pools, or on folders in them.
my sub find_storages {
    my ($pools, $dirs) = @_;

    require PVE::Storage;
    my $cfg = PVE::Storage::config();
    my $node = node_name();
    my $res = { zfs => {}, dir => {} };
    for my $id (sort keys $cfg->{ids}->%*) {
        my $scfg = $cfg->{ids}->{$id};
        next if $scfg->{nodes} && !$scfg->{nodes}->{$node};
        if ($scfg->{type} eq 'zfspool') {
            my $pool = $scfg->{pool} =~ s!/.*!!r;
            $res->{zfs}->{$id} = $scfg if grep { $_ eq $pool } @$pools;
        } elsif ($scfg->{path} && under($scfg->{path}, $dirs)) {
            $res->{dir}->{$id} = $scfg;
        }
    }
    return $res;
}

my sub guest_running {
    my ($guest) = @_;
    # much faster than asking qm and pct
    if ($guest->{type} eq 'qemu') {
        require PVE::QemuServer::Helpers;
        return PVE::QemuServer::Helpers::vm_running_locally($guest->{id}) ? 1 : 0;
    }
    require PVE::LXC;
    return PVE::LXC::check_running($guest->{id}) ? 1 : 0;
}

my sub find_guests {
    my ($storages, $dirs) = @_;

    my @ids = map { keys $_->%* } values %$storages;
    my $volume = @ids ? '(?:' . join('|', map { quotemeta } @ids) . '):' : '(?!)';
    my $path = @$dirs ? '(?:' . join('|', map { quotemeta } @$dirs) . ')(?:[/,\s]|$)' : '(?!)';
    my $base = '/etc/pve/nodes/' . node_name();
    my $res = [];
    for my $kind (['qemu', 'qemu-server'], ['lxc', 'lxc']) {
        for my $file (glob("$base/$kind->[1]/*.conf")) {
            my ($id) = $file =~ m!/(\d+)\.conf$! or next;
            my $conf = join("\n", grep { !m/^#/ } split(/\n/, file_get_contents($file)));
            next if $conf !~ m/[\s=,:]$volume/ && $conf !~ m/[\s=,:]$path/;
            my ($name) = $conf =~ m/^(?:name|hostname):\s*(\S+)/m;
            my $guest = { id => $id, type => $kind->[0], name => untaint($name // '') };
            $guest->{running} = guest_running($guest);
            push @$res, $guest;
        }
    }
    return $res;
}

my sub ha_guests {
    my ($guests) = @_;
    my $conf = -e '/etc/pve/ha/resources.cfg' ? file_get_contents('/etc/pve/ha/resources.cfg') : '';
    return grep { $conf =~ m/^(?:vm|ct):\s*$_->{id}\s*$/m } @$guests;
}

my sub mount_dirs {
    my ($datasets) = @_;
    my $seen = {};
    return [
        grep { !$seen->{$_}++ }
        map { $_->{mountpoint} }
        grep { $_->{type} eq 'filesystem' && $_->{mountpoint} =~ m!^/.! } @$datasets
    ];
}

# Where the key of an encrypted dataset, or of the one it belongs to, is.
my sub key_location {
    my ($dataset) = @_;
    my $root = zfs_get($dataset, 'encryptionroot') // '-';
    return $root eq '-' ? '' : zfs_get($root, 'keylocation') // '';
}

# --- plan --------------------------------------------------------------------

# What a migration would do.  $new describes a pool that does not exist yet:
# its usable size, data and parity disks.
sub plan {
    my ($sources, $target, $new) = @_;

    my ($errors, $warnings) = ([], []);
    my $pools = { map { $_->{name} => $_ } list_pools()->@* };
    die "select at least one old pool\n" if !@$sources;

    my $lists = {};
    my @all;
    for my $pool (@$sources) {
        my $info = $pools->{$pool} // die "no such pool '$pool'\n";
        die "a pool cannot be moved into itself\n" if $pool eq $target;
        push @$errors, "This node boots from '$pool', so it cannot be moved." if $info->{boot};
        push @$errors, "The pool '$pool' is $info->{health}."
            if $info->{health} !~ m/^(?:ONLINE|DEGRADED)$/;
        push @$warnings, "The pool '$pool' is degraded. Replace the failed disk first if you can."
            if $info->{health} eq 'DEGRADED';
        my $readonly = pool_get($pool, 'readonly');
        push @$errors, "The pool '$pool' is imported read-only." if $readonly eq 'on';
        my $detail = PVE::HybridZFS::Pool::pool_detail($pool);
        push @$warnings, "The pool '$pool' has $detail->{errors} files with errors. They cannot"
            . " be copied; delete them or restore them from a backup first."
            if $detail->{errors};
        $lists->{$pool} = list_datasets($pool);
        push @all, $lists->{$pool}->@*;
    }

    my ($taken, $avail, $data, $parity) = ([], 0, 0, 0);
    if ($new) {
        push @$errors, "There is already a pool named '$target'." if $pools->{$target};
        ($avail, $data, $parity) = $new->@{qw(usable data parity)};
    } else {
        my $info = $pools->{$target} // die "no such pool '$target'\n";
        push @$errors, "The new pool '$target' is $info->{health}." if $info->{health} ne 'ONLINE';
        push @$errors, "This node boots from '$target'." if $info->{boot};
        ($avail, $data, $parity) = ($info->{avail} // 0, $info->{data}, $info->{parity});
        $taken = [
            map { $_->[0] =~ s!^[^/]+/!!r } grep { $_->[0] ne $target }
            zfs_list('name', '-d', '1', '-t', 'filesystem,volume', $target)->@*
        ];
    }

    my ($names) = map_names(
        $target, { map { $_ => [map { $_->{name} } $lists->{$_}->@*] } @$sources }, $taken,
    );
    my $need = 0;
    my $datasets = [];
    for my $ds (@all) {
        my $dst = $names->{ $ds->{name} };
        # what the pool does to small blocks of a volume
        my $factor = $ds->{type} eq 'volume'
            ? volume_factor($ds->{volblocksize}, $data, $parity) : 1;
        $need += $ds->{size} * $factor;
        # space that is set aside for a thick volume
        $need += $ds->{usedbyrefreservation} if $ds->{usedbyrefreservation} =~ m/^\d+$/;
        push @$errors, "The new name of '$ds->{name}' is too long." if length($dst) > 200;
        my $plain = $ds->{name} =~ s!^[^/]+/!!r;
        push @$datasets, {
            source => $ds->{name},
            target => $dst,
            type => $ds->{type},
            size => $ds->{size},
            renamed => $ds->{name} =~ m!/! && $dst !~ m!/\Q$plain\E$! ? 1 : 0,
        };
    }
    $need = int($need * 1.03);
    if ($need > $avail * 0.97) {
        push @$errors, sprintf(
            "Not enough space: about %.2f TB are needed, '%s' has %.2f TB.",
            $need / 1e12, $target, $avail / 1e12,
        );
    }

    my $byname = { map { $_->{name} => $_ } @all };
    for my $ds (grep { !encrypted($_) } @all) {
        my $parent = $byname->{ $ds->{name} =~ s!/[^/]+$!!r } // next;
        push @$errors, "'$ds->{name}' is not encrypted, but '$parent->{name}' is. This cannot be"
            . " copied." if encrypted($parent);
    }
    my @locked = grep { encrypted($_) && key_location($_->{name}) !~ m!^file://! } @all;
    push @$warnings, 'Encrypted datasets stay encrypted with the same keys. After the switch,'
        . " unlock each of them once with 'zfs load-key': "
        . join(', ', map { $_->{name} } @locked) . '.' if @locked;

    my $dirs = mount_dirs(\@all);
    my $storages = find_storages($sources, $dirs);
    my $guests = find_guests($storages, $dirs);
    push @$errors, "Guest $_->{id} is managed by HA. Remove it from HA first."
        for ha_guests($guests);
    if (-e '/etc/pve/corosync.conf') {
        for my $id (sort keys $storages->{zfs}->%*) {
            my $nodes = $storages->{zfs}->{$id}->{nodes};
            push @$errors, "The storage '$id' is used by the whole cluster. Limit it to this node"
                . " first." if !$nodes || keys(%$nodes) > 1;
        }
    }
    my $fstab = -e '/etc/fstab' ? file_get_contents('/etc/fstab') : '';
    for my $pool (@$sources) {
        push @$warnings, "/etc/fstab mounts datasets of '$pool'. Change it after the switch."
            if $fstab =~ m!^\s*\Q$pool\E(?:/\S*)?\s!m;
    }

    my $shares = PVE::HybridZFS::SMB::read_config()->{shares};
    return {
        datasets => $datasets,
        need => $need,
        avail => $avail,
        guests => $guests,
        storages => [sort map { keys $_->%* } values %$storages],
        shares => [grep { under($shares->{$_}->{path}, $dirs) } sort keys %$shares],
        errors => $errors,
        warnings => $warnings,
    };
}

# --- copy ----------------------------------------------------------------------

my sub snapshots {
    my ($dataset) = @_;
    my $rows = rows(
        [
            $ZFS, 'list', '-Hp', '-d', '1', '-t', 'snapshot', '-s', 'createtxg', '-o', 'name,guid',
            $dataset,
        ],
        1,
    ) // [];
    return [map { { name => $_->[0] =~ s/^[^@]*@//r, guid => $_->[1] } } @$rows];
}

my sub transfer {
    my ($job, $send, $recv, $progress) = @_;

    print '# ', join(' ', map { length($_) > 60 ? '...' : s!^/usr/sbin/!!r } @$send), ' | ',
        join(' ', map { s!^/usr/sbin/!!r } @$recv), "\n";
    my $err = '';
    my ($shown, $saved) = (time(), 0);
    # -P: tab separated.  What is no progress line is an error message.
    my $rc = run_command(
        [[@$send[0, 1], '-vP', @$send[2 .. $#$send]], $recv],
        errfunc => sub {
            my ($line) = @_;
            if ($line =~ m/^\d\d:\d\d:\d\d\s+(\d+)\s/) {
                $progress->{now} = int($1);
                my $now = time();
                if ($now - $saved >= 5) {
                    $saved = $now;
                    $job->{progress} = {
                        done => $progress->{done} + $progress->{now},
                        total => $progress->{total},
                        dataset => $progress->{dataset},
                    };
                    save_job($job, 1);
                }
                if ($now - $shown >= 60) {
                    $shown = $now;
                    printf("%.1f GB of %s sent\n", $progress->{now} / 1e9, $progress->{dataset});
                }
            } elsif ($line !~ m/^(?:full|incremental|size|resume token contents|nvlist version|\t)/
                && $line !~ m/^\s*(?:object|offset|bytes|toguid|toname|fromguid|\w+ok) = /) {
                $err .= "$line\n";
            }
        },
        outfunc => sub { },
        noerr => 1,
        quiet => 1,
    );
    chomp $err;
    die(($err || 'the copy was interrupted') . "\n") if $rc != 0;
}

# Delete a copy, and the copies below it.  Never anything else.
my sub destroy_copy {
    my ($job, $dst) = @_;

    my $mine = { map { $_->{target} => 1 } grep { $_->{started} } values $job->{datasets}->%* };
    my $rows = zfs_list('name', '-r', '-t', 'filesystem,volume', $dst);
    for my $name (map { $_->[0] } @$rows) {
        die "'$name' was not made by this migration\n" if !$mine->{$name};
    }
    run([$ZFS, 'destroy', '-r', $dst]);
}

# Bring the copy of one dataset up to the snapshot $final.
my sub copy_dataset {
    my ($job, $ds, $entry, $final, $progress) = @_;

    my ($src, $dst) = ($ds->{name}, $entry->{target});
    my @flags = encrypted($ds) ? ('-w') : ('-L', '-c');
    # Embedded blocks cannot be stored encrypted.
    push @flags, '-e' if !encrypted($ds) && (zfs_get($job->{target}, 'encryption') // '') eq 'off';
    my @hide = $ds->{type} eq 'volume' ? ('-o', 'volmode=none') : ('-o', 'canmount=noauto');
    push @hide, '-o', "$TAG=$job->{id}";

    if (!$entry->{started}) {
        die "'$dst' already exists\n" if zfs_exists($dst);
        $entry->{started} = 1;
        save_job($job);
    }

    # Snapshots that were deleted in the old pool since the last copy.  Newer
    # ones than the last common snapshot would also stop an incremental copy.
    my $keep = { map { $_->{guid} => 1 } snapshots($src)->@* };
    for my $snap (snapshots($dst)->@*) {
        rows([$ZFS, 'destroy', "$dst\@$snap->{name}"], 1) if !$keep->{ $snap->{guid} };
    }

    my ($last_state, $failures) = ('', 0);
    while (1) {
        my $have = {};
        my $exists = zfs_exists($dst);
        my $token = $exists ? (zfs_get($dst, 'receive_resume_token') // '-') : '-';
        $have->{ $_->{guid} } = $_->{name} for $exists ? snapshots($dst)->@* : ();

        my $snaps = snapshots($src);
        my ($end) = grep { $snaps->[$_]->{name} eq $final } 0 .. $#$snaps;
        die "the snapshot '$src\@$final' is gone\n" if !defined($end);
        my @send = @$snaps[0 .. $end];
        last if $token eq '-' && $have->{ $send[-1]->{guid} };

        my $state = join(' ', $token, sort keys %$have);
        eval {
            if ($token ne '-') {
                print "continuing where the copy stopped\n";
                transfer($job, [$ZFS, 'send', '-t', $token], [$ZFS, 'recv', '-s', '-u', '-F', $dst],
                    $progress);
                return;
            }
            my ($from) = grep { $have->{ $send[$_]->{guid} } } reverse 0 .. $#send;
            if (defined($from)) {
                transfer(
                    $job,
                    [$ZFS, 'send', @flags, '-I', "\@$send[$from]->{name}", "$src\@$final"],
                    [$ZFS, 'recv', '-s', '-u', '-F', $dst],
                    $progress,
                );
                return;
            }
            if ($exists) {
                # Nothing in common: this copy cannot be continued.
                destroy_copy($job, $dst);
            }
            # A clone stays a clone, when its origin was copied before.
            my (@from_origin, @to_origin);
            if ($ds->{origin} ne '-') {
                my ($name, $snap) = split(/@/, $ds->{origin});
                my ($other) = grep { $_->{source} eq $name } values $job->{datasets}->%*;
                my $guid = zfs_get($ds->{origin}, 'guid') // '';
                if ($other && (zfs_get("$other->{target}\@$snap", 'guid') // '') eq $guid) {
                    @from_origin = ('-i', $ds->{origin});
                    @to_origin = ('-o', "origin=$other->{target}\@$snap");
                }
            }
            transfer(
                $job,
                [$ZFS, 'send', @flags, @from_origin, "$src\@$send[0]->{name}"],
                [$ZFS, 'recv', '-s', '-u', @hide, @to_origin, $dst],
                $progress,
            );
        };
        if (my $err = $@) {
            # Try again as long as something gets across.
            $failures = $state eq $last_state ? $failures + 1 : 0;
            $last_state = $state;
            die "copying '$src' failed: $err" if $failures >= 2;
            print "interrupted: $err";
            if ($token ne '-' && $failures) {
                rows([$ZFS, 'recv', '-A', $dst], 1);
            }
            sleep(2);
        }
    }

    # Not mounted and no device until the switch.  Also after a resumed copy.
    my $hide = $ds->{type} eq 'volume' ? 'volmode' : 'canmount';
    rows([$ZFS, 'set', $hide[1], "$TAG=$job->{id}", $dst])
        if (zfs_get($dst, $hide) // '') ne ($hide[1] =~ s/^.*=//r)
        || (zfs_get($dst, $TAG) // '') ne $job->{id};
}

# The order to copy in: parents before children, origins before clones.
sub copy_order {
    my ($datasets) = @_;

    my $byname = { map { $_->{name} => $_ } @$datasets };
    my ($done, $busy, $res) = ({}, {}, []);
    my $visit;
    $visit = sub {
        my ($ds) = @_;
        my $name = $ds->{name};
        # a loop can only be solved by making one clone a full copy
        return if $done->{$name} || $busy->{$name};
        $busy->{$name} = 1;
        my $parent = $name =~ s!/[^/]+$!!r;
        $visit->($byname->{$parent}) if $parent ne $name && $byname->{$parent};
        my $origin = $ds->{origin} =~ s/@.*//r;
        $visit->($byname->{$origin}) if $byname->{$origin};
        $done->{$name} = 1;
        push @$res, $ds;
    };
    $visit->($_) for @$datasets;
    return $res;
}

# Delete the snapshots this job made, except the one named $keep.
my sub remove_snapshots {
    my ($job, $sources, $keep) = @_;

    my @copies = map { $_->{target} } grep { $_->{started} } values $job->{datasets}->%*;
    for my $root (@$sources, @copies) {
        my $whole = grep { $_ eq $root } @$sources;
        my $rows = rows(
            [
                $ZFS, 'list', '-H', ($whole ? '-r' : ('-d', '1')), '-t', 'snapshot', '-o', 'name',
                $root,
            ],
            1,
        ) // [];
        my $names = { map { $_->[0] =~ s/^[^@]*@//r => 1 } @$rows };
        for my $name (grep { m/^\Q$SNAP\E\d+$/ && $_ ne ($keep // '') } sort keys %$names) {
            rows([$ZFS, 'destroy', ($whole ? '-r' : ()), "$root\@$name"], 1);
        }
    }
}

# One pass over all old pools.
my sub copy_pass {
    my ($job) = @_;

    $job->{pass}++;
    delete $job->{verified};
    my $final = "$SNAP$job->{pass}";
    save_job($job);

    my $sources = [sort keys $job->{sources}->%*];
    for my $pool (@$sources) {
        # After a power cut, a pool without a storage may not be imported.
        import_pool($pool, $job->{sources}->{$pool}->{guid});
        run([$ZFS, 'snapshot', '-r', "$pool\@$final"]);
    }

    my @all = map { list_datasets($_)->@* } @$sources;
    my $bypool = {};
    push $bypool->{ $_->{name} =~ s!/.*!!r }->@*, $_->{name} for @all;
    # Names in the new pool that are not from this migration.
    my $taken = [
        map { $_->[0] =~ s!^[^/]+/!!r }
        grep { $_->[0] =~ m!/! && $_->[1] ne $job->{id} }
        zfs_list("name,$TAG", '-d', '1', '-t', 'filesystem,volume', $job->{target})->@*
    ];
    my ($names, $top) = map_names($job->{target}, $bypool, $taken, $job->{names});
    $job->{names} = $top;

    # Datasets are followed by GUID: a guest's volume is renamed when the
    # guest becomes a template.
    my $current = { map { $_->{guid} => 1 } @all };
    for my $guid (sort { $job->{datasets}->{$b}->{target} cmp $job->{datasets}->{$a}->{target} }
        grep { !$current->{$_} } keys $job->{datasets}->%*) {
        my $gone = delete $job->{datasets}->{$guid};
        print "'$gone->{source}' was deleted\n";
        rows([$ZFS, 'destroy', '-r', $gone->{target}], 1) if $gone->{started};
    }
    my $total = 0;
    for my $ds (@all) {
        my $entry = $job->{datasets}->{ $ds->{guid} } //= {};
        my $dst = $names->{ $ds->{name} };
        if ($entry->{started} && $entry->{target} ne $dst && zfs_exists($entry->{target})) {
            run([$ZFS, 'rename', '-u', $entry->{target}, $dst]);
        }
        $entry->@{qw(source target type size)} = ($ds->{name}, $dst, $ds->@{qw(type size)});
        $total += $ds->{size};
    }
    save_job($job);

    my $progress = { done => 0, now => 0, total => $total, dataset => '' };
    for my $ds (copy_order(\@all)->@*) {
        $progress->{dataset} = $ds->{name};
        $progress->{now} = 0;
        copy_dataset($job, $ds, $job->{datasets}->{ $ds->{guid} }, $final, $progress);
        $progress->{done} += $ds->{size};
    }

    # A snapshot keeps its GUID when it is received: the same GUID is the
    # same content, which ZFS checked while it was received.
    for my $ds (@all) {
        my $dst = $job->{datasets}->{ $ds->{guid} }->{target};
        my $have = { map { $_->{guid} => 1 } snapshots($dst)->@* };
        # Others can have been deleted or made while the copy ran.
        for my $snap (grep { $_->{name} eq $final } snapshots($ds->{name})->@*) {
            die "the copy of '$ds->{name}' is not complete\n" if !$have->{ $snap->{guid} };
        }
    }
    print scalar(@all) . " datasets are up to date\n";
    $job->{final} = $final;
    $job->{copied} = time();
    save_job($job);
    remove_snapshots($job, [@$sources], $final);
}

# --- switch --------------------------------------------------------------------

my sub properties {
    my ($dataset) = @_;
    return {
        map { $_->[0] => { value => join("\t", @$_[1 .. $#$_ - 1]), source => $_->[-1] } }
        grep { @$_ >= 3 }
        rows([$ZFS, 'get', '-Hp', '-o', 'property,value,source', 'all', $dataset])->@*
    };
}

# Properties of the old datasets, as they have to be in the new pool.
my sub wanted_properties {
    my ($job) = @_;

    my $res = {};
    for my $guid (keys $job->{datasets}->%*) {
        my $entry = $job->{datasets}->{$guid};
        my $props = properties($entry->{source});
        my $want = {};
        for my $key (@INHERITED, qw(mountpoint canmount sharenfs sharesmb)) {
            $want->{$key} = $props->{$key}->{value}
                if $props->{$key} && $props->{$key}->{source} ne '-';
        }
        for my $key (@SIZES) {
            my $value = $props->{$key}->{value} // next;
            next if $value !~ m/^\d+$/ || !$value;
            $value = 'auto' if $entry->{type} eq 'volume' && $key eq 'refreservation';
            $want->{$key} = $value;
        }
        for my $key (grep { m/:/ } keys %$props) {
            next if $key eq $TAG || $props->{$key}->{source} !~ m/^(?:local|received)$/;
            $want->{$key} = $props->{$key}->{value};
        }
        if ($props->{encryptionroot}) {
            my $location = key_location($entry->{source});
            $want->{keylocation} = $location if $location =~ m!^(?:file|https?)://!;
        }
        $res->{$guid} = $want;
    }
    return $res;
}

my sub apply_properties {
    my ($job, $wanted) = @_;

    my $datasets = $job->{datasets};
    my @order = sort { $datasets->{$a}->{target} cmp $datasets->{$b}->{target} } keys %$datasets;
    for my $guid (@order) {
        my $dst = $datasets->{$guid}->{target};
        my $want = $wanted->{$guid};
        my $have = properties($dst);
        my @set;
        for my $key (sort keys %$want) {
            next if $key eq 'refreservation' && $want->{$key} eq 'auto';
            next if defined($have->{$key}) && $have->{$key}->{value} eq $want->{$key};
            push @set, [$key, $want->{$key}];
        }
        push @set, ['refreservation', 'auto'] if ($want->{refreservation} // '') eq 'auto';
        # What does not work must not keep the rest from working.
        for my $prop (@set) {
            my ($key, $value) = @$prop;
            eval { rows([$ZFS, 'set', '-u', "$key=$value", $dst]) };
            next if !$@;
            die $@ if $key =~ m/^(?:mountpoint|canmount|volmode)$/;
            print "warning: $dst: $key=$value: $@";
        }
    }
}

# Unlock what has its key in a file.
my sub load_keys {
    my (@datasets) = @_;
    for my $dataset (sort @datasets) {
        next if (zfs_get($dataset, 'keystatus') // '') ne 'unavailable';
        rows([$ZFS, 'load-key', $dataset], 1)
            if (zfs_get($dataset, 'keylocation') // '') =~ m!^file://!;
    }
}

my sub mount_all {
    my ($job) = @_;

    my @mounts;
    load_keys(map { $_->{target} } values $job->{datasets}->%*);
    for my $entry (values $job->{datasets}->%*) {
        next if $entry->{type} ne 'filesystem';
        my ($path, $can, $mounted, $key) =
            zfs_list('mountpoint,canmount,mounted,keystatus', $entry->{target})->[0]->@*;
        if ($key eq 'unavailable') {
            print "'$entry->{target}' is encrypted. Unlock it: zfs load-key '$entry->{target}'"
                . " && zfs mount '$entry->{target}'\n";
            next;
        }
        push @mounts, [$path, $entry->{target}]
            if $path =~ m!^/! && $can eq 'on' && $mounted ne 'yes';
    }
    for my $mount (sort { $a->[0] cmp $b->[0] } @mounts) {
        run([$ZFS, 'mount', $mount->[1]]);
    }
    rows([$ZFS, 'share', '-a'], 1);
}

my sub import_unit { return 'zfs-import@' . PVE::Systemd::escape_unit($_[0]) . '.service'; }

my sub systemctl {
    my (@args) = @_;
    return run_command(
        ['systemctl', @args], noerr => 1, quiet => 1, outfunc => sub { }, errfunc => sub { },
    ) == 0;
}

my sub change_storages {
    my ($code) = @_;
    require PVE::Storage;
    PVE::Storage::lock_storage_config(sub {
        my $cfg = PVE::Storage::config();
        $code->($cfg->{ids});
        PVE::Storage::write_config($cfg);
    }, 'changing the storages failed');
    # A power cut would bring back the old settings otherwise.
    run_command(['sync', '-f', '/var/lib/pve-cluster']);
}

# Proxmox VE imports and mounts the pool of a storage that is in use again.
my sub disable_storages {
    my ($job, $disable) = @_;

    my $old = $job->{storages} // {};
    return if !%$old;
    change_storages(sub {
        my ($ids) = @_;
        for my $id (grep { $ids->{$_} } keys %$old) {
            delete $ids->{$id}->{disable};
            $ids->{$id}->{disable} = 1 if $disable || $old->{$id}->{disable};
        }
    });
}

my sub stop_guests {
    my ($job, $guests) = @_;

    for my $guest (grep { $_->{running} } @$guests) {
        push $job->{stopped}->@*, { $guest->%{qw(id type)} };
        save_job($job);
        print "shutting down guest $guest->{id}\n";
        my $tool = $guest->{type} eq 'qemu' ? 'qm' : 'pct';
        eval {
            run_command([$tool, 'shutdown', $guest->{id}, '--timeout', 300], quiet => 1);
        };
        die "guest $guest->{id} does not shut down. Stop it yourself, then switch again.\n"
            if $@ || guest_running($guest);
    }
}

# Start again what was stopped.
my sub start_all {
    my ($job) = @_;

    while (my $service = pop(($job->{services} // [])->@*)) {
        print "starting $service\n";
        print "warning: $service did not start\n" if !systemctl('start', $service);
        save_job($job);
    }
    while (my $guest = shift(($job->{stopped} // [])->@*)) {
        print "starting guest $guest->{id}\n";
        eval {
            my $tool = $guest->{type} eq 'qemu' ? 'qm' : 'pct';
            run_command([$tool, 'start', $guest->{id}], quiet => 1);
        } if !guest_running($guest);
        print "warning: guest $guest->{id} did not start: $@" if $@;
        save_job($job);
    }
}

my sub unmount {
    my ($dataset, $path) = @_;

    PVE::HybridZFS::NFS::release($path) if $path =~ m!^/!;
    eval { run([$ZFS, 'unmount', $dataset]) };
    my $err = $@ or return;
    my $pids = '';
    # The message names the path when a dataset below is the busy one.
    $path = $1 if $err =~ m!unmount '(/[^']*)'!;
    run_command(
        ['fuser', '-Mm', $path],
        outfunc => sub { $pids .= " $_[0]" }, errfunc => sub { }, noerr => 1, quiet => 1,
    ) if $path =~ m!^/!;
    my @users;
    for my $pid ($pids =~ m/(\d+)/g) {
        my $name = PVE::Tools::file_read_firstline("/proc/$pid/comm") // next;
        push @users, "$name (process $pid)" if @users < 10;
    }
    die $err . (@users ? 'It is used by: ' . join(', ', @users) . "\n" : '');
}

my sub unmount_pool {
    my ($pool) = @_;

    my $rows = zfs_list('name,mounted,mountpoint', '-r', '-t', 'filesystem', $pool);
    for my $row (sort { $b->[2] cmp $a->[2] } grep { $_->[1] eq 'yes' } @$rows) {
        # the ones below are unmounted together with their parent
        unmount($row->@[0, 2]) if (zfs_get($row->[0], 'mounted') // '') eq 'yes';
    }
}

my sub export_pool {
    my ($pool, $guid) = @_;

    my $err;
    for (1 .. 5) {
        eval { run([$ZPOOL, 'export', $pool]) };
        $err = $@;
        sleep(3);
        # a storage check that was under way can import it again
        return if !pool_imported($pool, $guid);
        $err ||= "it was imported again\n";
    }
    die "the pool '$pool' is in use: $err";
}

# The pool that an interrupted erase was looking at.
my sub export_readonly {
    my ($pool, $guid) = @_;
    return if !pool_imported($pool, $guid);
    my $readonly = pool_get($pool, 'readonly');
    export_pool($pool, $guid) if $readonly eq 'on';
}

my sub shares_to {
    my ($map) = @_;
    my $shares = PVE::HybridZFS::SMB::read_config()->{shares};
    return if !grep { $map->{ $_->{dataset} // '' } } values %$shares;
    PVE::HybridZFS::SMB::change_config(sub {
        my ($cfg) = @_;
        for my $share (values $cfg->{shares}->%*) {
            my $new = $map->{ $share->{dataset} // '' } or next;
            $share->{dataset} = $new;
        }
    });
}

# Undo a switch, from any point.
my sub undo_switch {
    my ($job) = @_;

    print "going back to the old pools\n";
    my $datasets = $job->{datasets};
    my $before = $job->{state};
    $job->{state} = 'switching';
    save_job($job);
    if ($job->{touched}) {
        for my $service (qw(nfs-server smbd)) {
            next if grep { $_ eq $service } $job->{services}->@*;
            next if !systemctl('is-active', '--quiet', $service);
            push $job->{services}->@*, $service;
            save_job($job);
            systemctl('stop', $service);
        }
        disable_storages($job, 1);
        # By mount point: nas/media can be below nas/tank.
        my @mounted = grep { $_->[1] eq 'yes' } map { @$_ } grep { $_ } map {
            rows([$ZFS, 'list', '-H', '-o', 'name,mounted,mountpoint', $_->{target}], 1)
        } grep { $_->{type} eq 'filesystem' } values %$datasets;
        eval {
            for my $row (sort { $b->[2] cmp $a->[2] } @mounted) {
                unmount($row->@[0, 2]) if (zfs_get($row->[0], 'mounted') // '') eq 'yes';
            }
        };
        if (my $err = $@) {
            if ($before eq 'switched') {
                # Nothing has changed yet, so stay with the new pool.
                rows([$ZFS, 'mount', '-a'], 1);
                rows([$ZFS, 'share', '-a'], 1);
                disable_storages($job, 0);
                $job->{state} = $before;
                save_job($job);
                start_all($job);
            }
            die $err;
        }
        for my $entry (values %$datasets) {
            if ($entry->{type} eq 'volume') {
                rows([$ZFS, 'set', 'volmode=none', $entry->{target}], 1);
                next;
            }
            rows([$ZFS, 'set', '-u', 'canmount=noauto', $entry->{target}], 1);
            rows([$ZFS, 'inherit', $_, $entry->{target}], 1) for qw(mountpoint sharenfs sharesmb);
        }
    }
    for my $pool (sort keys $job->{sources}->%*) {
        my $source = $job->{sources}->{$pool};
        export_readonly($pool, $source->{guid});
        import_pool($pool, $source->{guid});
        systemctl('enable', import_unit($pool)) if delete $source->{unit};
        load_keys(map { $_->[0] } zfs_list('name', '-r', $pool)->@*);
    }
    rows([$ZFS, 'mount', '-a'], 1);
    rows([$ZFS, 'share', '-a'], 1);
    if ($job->{storages}) {
        my $old = $job->{storages};
        change_storages(sub {
            my ($ids) = @_;
            for my $id (keys %$old) {
                my $scfg = $ids->{$id} or next;
                for my $key (qw(pool mountpoint disable)) {
                    delete $scfg->{$key};
                    $scfg->{$key} = $old->{$id}->{$key} if defined($old->{$id}->{$key});
                }
            }
        });
        delete $job->{storages};
    }
    shares_to({ map { $_->{target} => $_->{source} } values %$datasets });
    delete $job->@{qw(touched switched)};
    $job->{state} = 'copied';
    save_job($job);
    start_all($job);
}

my sub do_switch {
    my ($job) = @_;

    my $sources = [sort keys $job->{sources}->%*];
    my $dirs = mount_dirs([map { list_datasets($_)->@* } @$sources]);
    my $storages = find_storages($sources, $dirs);
    my $guests = find_guests($storages, $dirs);
    if (my @ha = ha_guests($guests)) {
        die "guest $ha[0]->{id} is managed by HA; remove it from HA first\n";
    }

    $job->{state} = 'switching';
    $job->{stopped} //= [];
    $job->{services} //= [];
    save_job($job);
    eval {
        stop_guests($job, $guests);
        for my $service (qw(nfs-server smbd)) {
            next if !systemctl('is-active', '--quiet', $service);
            push $job->{services}->@*, $service;
            save_job($job);
            print "stopping $service\n";
            systemctl('stop', $service);
        }
        $job->{storages} = {
            map {
                my $scfg = $storages->{zfs}->{$_} // $storages->{dir}->{$_};
                $_ => { $scfg->%{qw(type pool mountpoint disable)} }
            } map { keys %$_ } values %$storages
        };
        save_job($job);
        disable_storages($job, 1);

        # Unmounted first, as that can still write something.
        unmount_pool($_) for @$sources;
        print "copying the last changes\n";
        copy_pass($job);
        my $wanted = wanted_properties($job);

        for my $pool (@$sources) {
            my $source = $job->{sources}->{$pool};
            my $unit = import_unit($pool);
            $source->{unit} = 1 if systemctl('is-enabled', '--quiet', $unit);
            $source->{leaves} = pool_leaves($pool);
            save_job($job);
        }
        for my $entry (values $job->{datasets}->%*) {
            my $written = zfs_get($entry->{source}, "written\@$job->{final}");
            die "'$entry->{source}' was still being written to; what uses it?\n"
                if !defined($written) || $written ne '0';
        }
        for my $pool (@$sources) {
            export_pool($pool, $job->{sources}->{$pool}->{guid});
            systemctl('disable', import_unit($pool)) if $job->{sources}->{$pool}->{unit};
        }

        $job->{touched} = 1;
        save_job($job);
        # Someone may have looked at the copies.
        rows([$ZFS, 'unmount', $_], 1) for sort { $b cmp $a } map { $_->{target} }
            grep { $_->{type} eq 'filesystem' } values $job->{datasets}->%*;
        apply_properties($job, $wanted);
        mount_all($job);

        my $names = { map { $_->{source} => $_->{target} } values $job->{datasets}->%* };
        my $mounts = {};
        for my $id (keys $storages->{zfs}->%*) {
            my $new = $names->{ $job->{storages}->{$id}->{pool} }
                // die "the dataset of storage '$id' was not copied\n";
            $mounts->{$id} = [$new, zfs_get($new, 'mountpoint')];
        }
        change_storages(sub {
            my ($ids) = @_;
            for my $id (keys $job->{storages}->%*) {
                my $scfg = $ids->{$id} // next;
                delete $scfg->{disable} if !$job->{storages}->{$id}->{disable};
                next if !$mounts->{$id};
                ($scfg->{pool}, my $path) = $mounts->{$id}->@*;
                delete $scfg->{mountpoint};
                $scfg->{mountpoint} = $path if $path =~ m!^/!;
            }
        }) if $job->{storages}->%*;
        shares_to($names);
        run_command(['udevadm', 'settle', '--timeout=30'], noerr => 1, quiet => 1);
    };
    if (my $err = $@) {
        print "ERROR: $err";
        eval { undo_switch($job) };
        die "$err\nGoing back failed as well: $@" if $@;
        die "$err\nNothing was changed; the old pools are in use again.\n";
    }
    $job->{state} = 'switched';
    $job->{switched} = time();
    save_job($job);
    start_all($job);
    print "\nEverything runs from '$job->{target}' now. The old pools are still intact.\n";
}

my sub start_scrub {
    my ($job) = @_;
    print "checking the new pool with a scrub in the background\n";
    # one that started before the copy was complete does not count
    rows([$ZPOOL, 'scrub', '-s', $job->{target}], 1);
    eval { run([$ZPOOL, 'scrub', $job->{target}]) };
    print "warning: $@" if $@;
}

# --- the steps ---------------------------------------------------------------

sub assert_no_job { die "there is a migration already\n" if read_job(); }

sub create_job {
    my ($sources, $target) = @_;

    my $res = lock_file($LOCK, 5, sub {
        assert_no_job();
        my $job = {
            id => sprintf('%x', int(Time::HiRes::time() * 1000)),
            created => time(),
            target => $target,
            state => 'copying',
            pass => 0,
            sources => { map { $_ => { guid => pool_get($_, 'guid') } } @$sources },
            datasets => {},
        };
        save_job($job);
        return $job;
    });
    die $@ if $@;
    return $res;
}

sub copy {
    my ($upid, $switch) = @_;
    with_job(sub {
        my ($job) = @_;
        die "the switch was interrupted; go back to the old pools first\n"
            if $job->{state} eq 'switching';
        die "the new pool is in use already\n" if $job->{state} eq 'switched';
        $job->{state} = 'copying';
        save_job($job);
        copy_pass($job);
        # what was written during a long copy, so that the switch is short
        copy_pass($job) if $switch;
        $job->{state} = 'copied';
        delete $job->{progress};
        save_job($job);
        if ($switch) {
            do_switch($job);
            start_scrub($job);
        }
    }, $upid);
}

sub switch_back {
    my ($upid) = @_;
    with_job(sub {
        my ($job) = @_;
        die "there is nothing to undo\n" if $job->{state} !~ m/^switch(?:ed|ing)$/;
        die "an old pool was erased already\n"
            if grep { $_->{erased} } values $job->{sources}->%*;
        if ($job->{state} eq 'switched') {
            my $dirs = mount_dirs([
                map { { $_->%{type}, mountpoint => zfs_get($_->{target}, 'mountpoint') // '' } }
                values $job->{datasets}->%*
            ]);
            my $storages = find_storages([$job->{target}], $dirs);
            my $mine = { map { $_->{target} => 1 } values $job->{datasets}->%* };
            delete $storages->{zfs}->{$_} for grep { !$mine->{ $storages->{zfs}->{$_}->{pool} } }
                keys $storages->{zfs}->%*;
            $job->{stopped} //= [];
            stop_guests($job, find_guests($storages, $dirs));
        }
        undo_switch($job);
    }, $upid);
}

# Whether the new pool was read completely, without errors, after the copy.
sub scrub_state {
    my ($job) = @_;

    my $detail = PVE::HybridZFS::Pool::pool_detail($job->{target});
    my $scan = $detail->{scan} // {};
    return ('errors', "'$job->{target}' has data errors") if $detail->{errors};
    return ('unhealthy', "'$job->{target}' is $detail->{health}") if $detail->{health} ne 'ONLINE';
    # A rebalance after erasing the first pool replaces the result of the scrub.
    return ('ok', '') if $job->{verified};
    if (($scan->{function} // '') eq 'scrub') {
        return ('running', "'$job->{target}' is still being scrubbed", $scan->{progress})
            if $scan->{state} eq 'scanning';
        if ($scan->{state} eq 'finished' && ($scan->{start} // 0) >= ($job->{copied} // 0)) {
            return ('errors', "the scrub of '$job->{target}' found errors") if $scan->{errors};
            return ('ok', '');
        }
    }
    return ('missing', "'$job->{target}' has to be scrubbed after the copy");
}

# The disks of an exported pool.  Dies when anything but the pool is on them.
my sub disks_to_wipe {
    my ($pool, $leaves) = @_;

    my $other = {};
    for my $name (map { $_->{name} } PVE::HybridZFS::Pool::list_pools()->@*) {
        $other->{ $_->{disk} } = $name for grep { $_->{disk} } pool_leaves($name)->@*;
    }
    my $res = [];
    my $seen = {};
    for my $leaf (@$leaves) {
        # The path of a disk that is not there can lead to another disk by now.
        if (!$leaf->{disk} || $leaf->{state} !~ m/^(?:ONLINE|DEGRADED|AVAIL)$/) {
            print "$leaf->{path} is $leaf->{state}, it is not erased\n";
            next;
        }
        my $disk = $leaf->{disk};
        next if $seen->{$disk}++;
        die "$disk is used by the pool '$other->{$disk}' too\n" if $other->{$disk};
        die "$disk is not a normal disk. Remove the pool by hand.\n"
            if $disk !~ m!^/dev/(?:sd|vd|hd|xvd|nvme|mmcblk)\w+$!;
        my $name = $disk =~ s!^/dev/!!r;
        my @parts = map { m!/([^/]+)/partition$! ? $1 : () } glob("/sys/block/$name/*/partition");
        for my $part (@parts) {
            next if grep { ($_->{dev} // '') eq "/dev/$part" } @$leaves;
            # partition 9 of a disk that ZFS partitioned
            my $type = '';
            run_command(
                ['lsblk', '-dno', 'PARTTYPE', "/dev/$part"],
                outfunc => sub { $type .= $_[0] }, noerr => 1, quiet => 1,
            );
            next if $type =~ m/6a945a3b-1dd2-11b2-99a6-080020736631/i;
            die "$disk also has the partition $part, which does not belong to '$pool'."
                . " Remove the pool by hand.\n";
        }
        push @$res, untaint($disk);
    }
    return $res;
}

sub erase {
    my ($upid, $pool, $confirm, $add) = @_;

    with_job(sub {
        my ($job) = @_;
        my $source = $job->{sources}->{$pool} // die "'$pool' is not part of the migration\n";
        die "'$pool' was erased already\n" if $source->{erased};
        PVE::HybridZFS::Pool::check_module() if $add;
        my $move = PVE::HybridZFS::Pool::pool_detail($job->{target})->{relocation};
        if ($add && $move && $move->{state} ne 'finished') {
            # Nothing is erased before the disks can be added.
            print "waiting until the $move->{operation} of '$job->{target}' is finished\n";
            PVE::HybridZFS::Pool::zpool('wait', '-t', 'anyraid_relocate', $job->{target});
        }
        die "type the name of the pool to confirm\n" if $confirm ne $pool;
        die "switch to the new pool first\n" if $job->{state} ne 'switched';
        my ($scrub, $why) = scrub_state($job);
        die "$why\n" if $scrub ne 'ok';
        $job->{verified} = 1;
        save_job($job);
        for my $entry (values $job->{datasets}->%*) {
            next if $entry->{source} !~ m!^\Q$pool\E(?:/|$)!;
            die "the copy '$entry->{target}' is not in the new pool any more. If that is intended,"
                . " finish the migration, and wipe the old disks under Disks.\n"
                if !zfs_exists("$entry->{target}\@$job->{final}");
        }

        # Look at the old pool once more, without changing it.
        export_readonly($pool, $source->{guid});
        die "'$pool' is imported; export it first\n" if PVE::HybridZFS::Pool::pool_exists($pool);
        run([
            $ZPOOL, 'import', '-N', '-o', 'readonly=on', '-o', 'cachefile=none', '-d',
            '/dev/disk/by-id', '-d', '/dev', $source->{guid},
        ]);
        my $leaves;
        eval {
            my $known = { map { $_->{source} => 1 } values $job->{datasets}->%* };
            for my $ds (list_datasets($pool)->@*) {
                die "'$ds->{name}' was not copied\n" if !$known->{ $ds->{name} };
                my $written = zfs_get($ds->{name}, "written\@$job->{final}") // '';
                die "'$ds->{name}' was changed after the switch\n" if $written ne '0';
            }
            $leaves = pool_leaves($pool);
        };
        my $err = $@;
        export_pool($pool, $source->{guid});
        die $err if $err;

        my $detail = PVE::HybridZFS::Pool::pool_detail($job->{target});
        my @any = grep { $_->{anyraid} } $detail->{children}->@*;
        die "'$job->{target}' is not a mixed-size pool; disks cannot be added\n"
            if $add && @any != 1;
        my $small = 17 * 1024 * 1024 * 1024;
        die "a disk of '$pool' is too small to be added\n"
            if $add && grep { !$_->{aux} && ($_->{size} // 0) < $small } @$leaves;

        my $disks = disks_to_wipe($pool, $leaves);
        my @new = grep { my $d = $_; grep { $_->{disk} eq $d && !$_->{aux} } @$leaves } @$disks;
        require PVE::Diskmanage;
        PVE::Diskmanage::locked_disk_action(sub {
            print "erasing the old pool '$pool'\n";
            $source->{erased} = time();
            save_job($job);
            for my $leaf (@$leaves) {
                rows([$ZPOOL, 'labelclear', '-f', $leaf->{dev}], 1)
                    if grep { $_ eq ($leaf->{disk} // '') } @$disks;
            }
            for my $disk (@$disks) {
                print "wiping $disk\n";
                PVE::Diskmanage::wipe_blockdev($disk);
            }
            PVE::Diskmanage::udevadm_trigger(@$disks);
            return if !$add;
            eval {
                for my $disk (@new) {
                    PVE::HybridZFS::Pool::zpool('wait', '-t', 'resilver', $job->{target});
                    PVE::HybridZFS::Pool::add_disk($job->{target}, $any[0]->{guid}, $disk, 0);
                }
            };
            die "$@The old pool is erased. Add the remaining disks under Manage Disks.\n" if $@;
            PVE::HybridZFS::Pool::zpool('wait', '-t', 'resilver', $job->{target});
            PVE::HybridZFS::Pool::zpool('rebalance', $job->{target}, $any[0]->{guid});
            print "The data is being spread over all disks in the background.\n";
        });
    }, $upid);
}

# Forget the migration.  Before the switch, this deletes the copies.
sub finish {
    my $res = lock_file($LOCK, 5, sub {
        my $job = read_job() // die "there is no migration\n";
        die "the switch was interrupted; go back to the old pools first\n"
            if $job->{state} eq 'switching';
        if ($job->{state} eq 'switched') {
            remove_snapshots($job, []);
            for my $entry (values $job->{datasets}->%*) {
                rows([$ZFS, 'inherit', $TAG, $entry->{target}], 1);
            }
            print "The migration is finished.\n";
        } else {
            my @left = sort { $b cmp $a } map { $_->{target} } grep { $_->{started} }
                values $job->{datasets}->%*;
            # Clones have to go before what they were made from.
            my $errors = {};
            while (@left) {
                my @again;
                for my $dst (@left) {
                    next if !zfs_exists($dst);
                    rows([$ZFS, 'recv', '-A', $dst], 1)
                        if (zfs_get($dst, 'receive_resume_token') // '-') ne '-';
                    eval { destroy_copy($job, $dst) if zfs_exists($dst) };
                    next if !$@;
                    $errors->{$dst} = $@;
                    push @again, $dst;
                }
                if (@again == @left) {
                    print "warning: '$_' stays in the new pool: $errors->{$_}" for @again;
                    last;
                }
                @left = @again;
            }
            remove_snapshots($job, [grep { pool_imported($_, $job->{sources}->{$_}->{guid}) }
                sort keys $job->{sources}->%*]);
            print "The copies were removed. The old pools were not changed.\n";
        }
        unlink $STATE or die "removing '$STATE' failed: $!\n";
    });
    die $@ if $@;
    return $res;
}

sub status {
    my $job = read_job() // return undef;

    my $res = {
        $job->%{qw(target state created)},
        running => job_running($job),
        datasets => [
            map { { $_->%{qw(source target type size)} } }
            sort { $a->{source} cmp $b->{source} } values $job->{datasets}->%*
        ],
        sources => [
            map { { name => $_, erased => $job->{sources}->{$_}->{erased} ? 1 : 0 } }
            sort keys $job->{sources}->%*
        ],
    };
    for my $key (qw(upid error progress copied switched)) {
        $res->{$key} = $job->{$key} if defined($job->{$key});
    }
    if ($job->{state} =~ m/^(?:copied|switched)$/) {
        eval {
            my ($scrub, $why, $progress) = scrub_state($job);
            $res->{scrub} = { state => $scrub, message => $why, progress => $progress // 0 };
        };
        $res->{scrub} = { state => 'unknown', message => "$@" } if $@;
    }
    return $res;
}

1;
