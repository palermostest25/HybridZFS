package PVE::HybridZFS::Pool;

# SPDX-License-Identifier: AGPL-3.0-or-later

use strict;
use warnings;

use Cwd ();
use JSON;
use POSIX ();

use PVE::Systemd;
use PVE::Tools qw(run_command file_read_firstline file_get_contents);

my $ZPOOL = '/usr/sbin/zpool';
my $ZFS = '/usr/sbin/zfs';
my $KERNEL_STATUS = '/var/lib/hybridzfs/kernel-status';

my sub output {
    my ($cmd, %opts) = @_;
    my $out = '';
    run_command($cmd, outfunc => sub { $out .= "$_[0]\n" }, %opts);
    return $out;
}

# Run a zpool subcommand; its messages become the API error.
sub zpool {
    my (@args) = @_;

    my $err = '';
    my $rc = run_command(
        [$ZPOOL, @args],
        outfunc => sub { print "$_[0]\n" },
        errfunc => sub { $err .= "$_[0]\n" },
        noerr => 1,
        quiet => 1,
    );
    chomp $err;
    die(($err || "zpool $args[0] failed") . "\n") if $rc != 0;
    print "$err\n" if $err;
}

# Moving tiles could hang the pool before +hybrid6.  After an update, that
# module is in use until the node reboots.
sub check_module {
    my $module = file_read_firstline('/sys/module/zfs/version') // '';
    die "An update of ZFS is installed but not in use yet. Reboot this node first.\n"
        if $module =~ m/\+hybrid(\d+)/ && $1 < 6;
}

my sub log_zpool {
    my (@args) = @_;
    print "# zpool ", join(' ', @args), "\n";
    zpool(@args);
}

sub module_status {
    my $kernel = (POSIX::uname())[2];
    my $module = file_read_firstline('/sys/module/zfs/version') // '';
    my $userland = '';
    eval {
        my $json = decode_json(output([$ZFS, 'version', '-j'], errfunc => sub { }));
        $userland = $json->{zfs_version}->{userland} // '';
    };

    my $kernels = [];
    if (-e $KERNEL_STATUS) {
        for my $line (split(/\n/, file_get_contents($KERNEL_STATUS))) {
            my ($version, $state) = split(/\s+/, $line);
            push @$kernels, { kernel => $version, state => $state };
        }
    }

    my $active = $module =~ m/\+hybrid/ ? 1 : 0;
    my ($message);
    if (!$active) {
        my ($current) = grep { $_->{kernel} eq $kernel } @$kernels;
        my @ready = grep { $_->{state} eq 'ready' } @$kernels;
        if ($current && $current->{state} eq 'ready') {
            $message = "The HybridZFS kernel module is installed but not loaded yet."
                . " Reboot this node to activate it.";
        } elsif ($current && $current->{state} eq 'build-failed') {
            $message = "The HybridZFS module could not be built for kernel $kernel."
                . " See /var/lib/dkms/zfs/ on the node.";
        } elsif ($current && $current->{state} eq 'no-module' && !@ready) {
            $message = "There is no HybridZFS module for kernel $kernel yet."
                . " Install all updates of this node, then reboot.";
        } elsif ($current && $current->{state} eq 'secure-boot') {
            $message = "Secure Boot is on, so the HybridZFS module cannot load. Turn it off in the"
                . " BIOS setup, then run: systemctl start hybridzfs-kernel-sync";
        } else {
            $message = "The HybridZFS module is not available for the running kernel $kernel.";
            $message .= " Reboot into $ready[-1]->{kernel}." if @ready;
        }
    }
    my $installed = $userland =~ s/^zfs-//r;
    if ($active && $installed && $installed ne $module) {
        $message = "ZFS $installed is installed, but $module is still in use."
            . " Reboot this node to finish the update.";
    }
    # Older kernels do not matter, as the newest one is booted.
    my @failed = @$kernels ? grep { $_->{state} ne 'ready' } $kernels->[-1] : ();
    if (!$message && @failed) {
        $message = "The module is not ready for kernel "
            . $failed[0]->{kernel}
            . "; this node keeps booting the last kernel that works.";
    }

    return {
        active => $active,
        kernel => $kernel,
        module => $module,
        userland => $userland,
        kernels => $kernels,
        ($message ? (message => $message) : ()),
    };
}

sub assert_module {
    my $status = module_status();
    die "$status->{message}\n" if !$status->{active};
}

sub pool_exists {
    my ($name) = @_;
    return run_command(
        [$ZPOOL, 'list', '-H', '-o', 'name', $name],
        noerr => 1, quiet => 1, outfunc => sub { }, errfunc => sub { },
    ) == 0;
}

my sub dataset_space {
    my ($name) = @_;

    my $res = {};
    eval {
        my $out = output([$ZFS, 'list', '-Hp', '-o', 'used,avail', $name], errfunc => sub { });
        chomp $out;
        my ($used, $avail) = split(/\t/, $out);
        $res = { used => int($used), avail => int($avail), usable => $used + $avail };
    };
    return $res;
}

sub list_pools {
    my $res = [];
    my $out = output([$ZPOOL, 'list', '-Hp', '-o', 'name,size,alloc,free,frag,health']);
    for my $line (split(/\n/, $out)) {
        my ($name, $size, $alloc, $free, $frag, $health) = split(/\t/, $line);
        push @$res, {
            name => $name,
            size => $size eq '-' ? 0 : int($size),
            alloc => $alloc eq '-' ? 0 : int($alloc),
            free => $free eq '-' ? 0 : int($free),
            frag => $frag eq '-' ? 0 : int($frag),
            health => $health,
            dataset_space($name)->%*,
        };
    }
    return $res;
}

my $convert_vdev;
$convert_vdev = sub {
    my ($vdev) = @_;

    my $type = $vdev->{vdev_type} // '';
    my $path = $vdev->{path};
    my $label = $vdev->{name};
    if ($type eq 'disk' && defined($path)) {
        # Whole disks are shown without the partition ZFS created on them.
        $label = $path =~ s/-part1$//r;
        $label =~ s!^/dev/disk/by-(?:id|path|vdev)/!!;
        $label =~ s!^/dev/!!;
    }

    my ($guid) = "$vdev->{guid}" =~ m/^(\d+)$/;
    my $res = {
        guid => $guid,
        name => $vdev->{name},
        text => $label,
        type => $type,
        anyraid => $type =~ m/^any(?:raid|mirror)/ ? 1 : 0,
        state => $vdev->{state},
        class => $vdev->{class} // 'normal',
        read => int($vdev->{read_errors} // 0),
        write => int($vdev->{write_errors} // 0),
        cksum => int($vdev->{checksum_errors} // 0),
        size => int($vdev->{phys_space} || $vdev->{total_space} || 0),
    };
    $res->{alloc} = int($vdev->{alloc_space}) if $vdev->{alloc_space};
    $res->{msg} = $vdev->{aux} if $vdev->{aux};
    if (defined($path)) {
        $res->{path} = $path;
        if (my $real = Cwd::realpath($path)) {
            $res->{dev} = $1 if $real =~ m!^(/dev/[\w/-]+)$!;
        }
    }
    if ($type =~ m/^any/ && $vdev->{name} =~ m/^any(mirror|raidz)(\d+)(?::(\d+))?/) {
        $res->{parity} = int($2);
        $res->{data} = int($3 // 1);
    }

    if (my $children = $vdev->{vdevs}) {
        $res->{children} =
            [map { $convert_vdev->($children->{$_}) } sort keys %$children];
        $res->{leaf} = 0;
        $res->{expanded} = 1;
    } else {
        $res->{leaf} = 1;
    }
    return $res;
};

sub pool_detail {
    my ($name) = @_;

    # -P: full paths, so that equal short names cannot hide each other
    my $json = output([$ZPOOL, 'status', '-j', '--json-int', '-P', '-p', $name]);
    my $data = decode_json($json);
    my $pool = $data->{pools}->{$name} // die "no such pool '$name'\n";

    my $root = $pool->{vdevs}->{$name}
        // (values(($pool->{vdevs} // {})->%*))[0]
        // die "pool '$name' has no devices\n";
    my $tree = $convert_vdev->($root);
    my @children = ($tree->{children} // [])->@*;
    for my $class (qw(dedup special logs l2cache spares)) {
        my $vdevs = $pool->{$class} or next;
        push @children, {
            text => $class,
            name => $class,
            type => 'class',
            guid => "$class",
            leaf => 0,
            expanded => 1,
            children => [map { $convert_vdev->($vdevs->{$_}) } sort keys %$vdevs],
        };
    }

    my $res = {
        name => $name,
        health => $pool->{state},
        errors => int($pool->{error_count} // 0),
        children => \@children,
        dataset_space($name)->%*,
    };
    for my $key (qw(status action)) {
        $res->{$key} = PVE::Tools::trim($pool->{$key} =~ s/\s+/ /gr) if $pool->{$key};
    }

    # Pools made by an older ZFS work as they are.  Upgrading the boot pool
    # would only lock out the ZFS version of Proxmox VE.
    delete $res->@{qw(status action)} if ($res->{status} // '') =~ m/features are not enabled/;

    if (my $scan = $pool->{scan_stats}) {
        my $total = $scan->{to_examine} || 0;
        $res->{scan} = {
            function => lc($scan->{function} // ''),
            state => lc($scan->{state} // ''),
            errors => int($scan->{errors} // 0),
            paused => $scan->{scrub_pause} && "$scan->{scrub_pause}" ne '-' ? 1 : 0,
            progress => $total ? ($scan->{issued} // 0) / $total : 0,
            start => $scan->{start_time},
            end => $scan->{end_time},
        };
        $res->{scan}->{progress} = 1 if $res->{scan}->{progress} > 1;
    }

    if (my $move = $pool->{anyraid_rebalance_stats}) {
        $res->{relocation} = {
            operation => $move->{operation},
            state => lc($move->{state}),
            vdev => $move->{guid} // '',
            moved => int($move->{moved}),
            tiles => int($move->{tiles}),
            'tiles-moved' => int($move->{tiles_moved}),
            progress => $move->{progress} / 10000,
            waiting => $move->{waiting_for_resilver} ? 1 : 0,
            start => $move->{start_time},
            end => $move->{end_time},
        };
    }
    return $res;
}

# Returns the vdev with the GUID and its parent.
sub find_vdev {
    my ($pool, $guid) = @_;

    my @todo = map { [$_, undef] } pool_detail($pool)->{children}->@*;
    while (my $entry = shift @todo) {
        my ($vdev, $parent) = @$entry;
        return ($vdev, $parent) if $vdev->{guid} eq $guid;
        push @todo, map { [$_, $vdev] } ($vdev->{children} // [])->@*;
    }
    die "no device '$guid' in pool '$pool'\n";
}

sub assert_anyraid {
    my ($pool, $guid) = @_;

    my ($vdev) = find_vdev($pool, $guid);
    die "'$vdev->{text}' is not an AnyRAID vdev\n" if !$vdev->{anyraid};
    return $vdev;
}

sub assert_idle {
    my ($pool) = @_;

    my $move = pool_detail($pool)->{relocation} // return;
    die "a $move->{operation} is still running on pool '$pool', wait for it to finish\n"
        if $move->{state} ne 'finished';
}

sub layout_spec {
    my ($level, $data, $count) = @_;

    my ($kind, $parity) = $level =~ m/^any(mirror|raidz)(\d)$/ or die "unknown level '$level'\n";
    if ($kind eq 'mirror') {
        die "'data' is only used with anyraidz\n" if defined($data);
        $data = 1;
    } elsif (!defined($data)) {
        $data = 2;
    }
    my $need = $parity + $data;
    die "this layout needs at least $need disks\n" if $count < $need;

    return $kind eq 'mirror' ? $level : "$level:$data";
}

# Validates disks for use and returns paths that are stable across reboots.
sub check_new_disks {
    my ($devs) = @_;

    require PVE::Diskmanage;
    my $res = [];
    my $seen = {};
    for my $dev (@$devs) {
        my $path = PVE::Diskmanage::verify_blockdev_path($dev);
        die "disk '$path' given twice\n" if $seen->{$path}++;
        PVE::Diskmanage::assert_disk_unused($path);
        push @$res, $path;
    }
    die "no disks given\n" if !@$res;
    return $res;
}

my sub stable_path {
    my ($dev) = @_;

    PVE::Diskmanage::assert_disk_unused($dev);
    my $sys = $dev;
    if (PVE::Diskmanage::is_partition($dev)) {
        eval {
            PVE::Diskmanage::change_parttype($dev, '6a898cc3-1dd2-11b2-99a6-080020736631');
        };
        warn $@ if $@;
        $sys = PVE::Diskmanage::get_blockdev($dev) =~ s!^/dev/!/sys/block/!r;
        $sys .= '/' . ($dev =~ s!^/dev/!!r);
    } else {
        $sys =~ s!^/dev/!/sys/block/!;
    }
    # Partitions that a wipe removed can still be known to the kernel.  They
    # would come and go while ZFS partitions the disk, and it would miss them.
    run_command(['blockdev', '--rereadpt', $dev], noerr => 1, quiet => 1, errfunc => sub { });
    run_command(['udevadm', 'settle', '--timeout=60'], noerr => 1, quiet => 1);
    my $info = PVE::Diskmanage::get_udev_info($sys);
    return $info->{by_id_link} // $dev;
}

sub create {
    my ($name, $spec, $devs, $ashift, $compression) = @_;

    my @paths = map { stable_path($_) } @$devs;
    log_zpool(
        'create', '-o', "ashift=$ashift", '-o', 'autoexpand=on',
        '-O', "compression=$compression", $name, $spec, @paths,
    );

    my $unit = 'zfs-import@' . PVE::Systemd::escape_unit($name) . '.service';
    print "# systemctl enable $unit\n";
    run_command(['systemctl', 'enable', $unit]);
    PVE::Diskmanage::udevadm_trigger(@$devs);
}

sub add_disk {
    my ($pool, $guid, $dev, $rebalance) = @_;

    check_module() if $rebalance;
    log_zpool('attach', $pool, $guid, stable_path($dev));
    PVE::Diskmanage::udevadm_trigger($dev);
    if ($rebalance) {
        # An attach can start a short resilver, which holds off a rebalance.
        log_zpool('wait', '-t', 'resilver', $pool);
        log_zpool('rebalance', $pool, $guid);
        print "Data is being moved in the background; the pool stays usable.\n";
    }
}

sub replace_disk {
    my ($pool, $guid, $dev) = @_;

    log_zpool('replace', $pool, $guid, stable_path($dev));
    PVE::Diskmanage::udevadm_trigger($dev);
    print "The new disk is being filled in the background; the pool stays usable.\n";
}

sub remove_disk {
    my ($pool, $vdev, $disk) = @_;

    check_module();
    log_zpool('contract', $pool, $vdev, $disk);
    print "Data is being moved off the disk in the background.\n"
        . "Do not unplug it until it has disappeared from the pool.\n";
}

1;
