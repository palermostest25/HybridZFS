package PVE::API2::HybridSMB;

# SPDX-License-Identifier: AGPL-3.0-or-later

use strict;
use warnings;

use PVE::JSONSchema qw(get_standard_option);
use PVE::RESTHandler;
use PVE::RPCEnvironment;
use PVE::Tools;

use PVE::HybridZFS::NFS;
use PVE::HybridZFS::SMB;

use base qw(PVE::RESTHandler);

my $audit = { check => ['perm', '/', ['Sys.Audit']] };
my $modify = { check => ['perm', '/', ['Sys.Modify']] };

my $share_re = '[A-Za-z0-9](?:[A-Za-z0-9_.\-]{0,62}[A-Za-z0-9_\-])?\$?';
my $user_re = '[a-z_][a-z0-9_\-]{0,30}';
# Samba expands % and treats ; and # as comments at the start of a line.
my $text = { type => 'string', pattern => '[^%"\\\\\x00-\x1f]*', maxLength => 128 };

my sub node_param { return (node => get_standard_option('pve-node')); }

my sub share_name {
    return (share => {
        type => 'string',
        description => 'Name of the share.',
        pattern => $share_re,
        maxLength => 64,
    });
}

my sub user_name {
    return (userid => {
        type => 'string',
        description => 'Name of the SMB user.',
        pattern => $user_re,
        maxLength => 31,
    });
}

my sub user_list {
    my ($what) = @_;
    return {
        type => 'string',
        format => 'string-list',
        optional => 1,
        description => "Users that may $what.",
    };
}

my sub share_options {
    return (
        comment => { %$text, optional => 1, description => 'Description shown to clients.' },
        guest => {
            type => 'string',
            enum => ['none', 'read', 'write'],
            optional => 1,
            default => 'none',
            description => 'Access without a password.',
        },
        write => user_list('read and write'),
        read => user_list('only read'),
        hidden => {
            type => 'boolean', optional => 1, default => 0,
            description => 'Do not list the share when browsing.',
        },
        disable => {
            type => 'boolean', optional => 1, default => 0,
            description => 'Keep the settings, but stop sharing.',
        },
        recycle => {
            type => 'boolean', optional => 1, default => 0,
            description => 'Move deleted files to a .recycle directory.',
        },
        timemachine => {
            type => 'boolean', optional => 1, default => 0,
            description => 'Offer the share as a macOS Time Machine target.',
        },
        smb => {
            type => 'boolean', optional => 1, default => 1,
            description => 'Share over SMB.',
        },
        nfs => {
            type => 'boolean', optional => 1, default => 0,
            description => 'Share over NFS.',
        },
        'nfs-clients' => {
            type => 'string', maxLength => 1024, optional => 1, pattern => '[A-Za-z0-9*?.:/,; \-]*',
            description => 'Addresses, networks or host names that may use NFS.',
        },
        'nfs-access' => {
            type => 'string', enum => ['write', 'read'], optional => 1, default => 'write',
            description => 'What NFS clients may do.',
        },
        'nfs-users' => {
            type => 'string', enum => ['shared', 'trust'], optional => 1, default => 'shared',
            description => "Treat all NFS clients as one user with access to the share, or trust"
                . " the user IDs they send, including root.",
        },
        quota => {
            type => 'integer', minimum => 0, maximum => 10_000_000, optional => 1,
            description => 'Size limit in GiB, 0 for none (shares with their own dataset).',
        },
    );
}

# Work that can outlast an API request runs as a task.
my sub smb_task {
    my ($type, $share, $code) = @_;
    my $rpcenv = PVE::RPCEnvironment::get();
    return $rpcenv->fork_worker($type, $share =~ s/\$$//r, $rpcenv->get_user(), $code);
}

my sub apply_share_options {
    my ($cfg, $share, $param) = @_;

    for my $key (qw(
        comment hidden disable recycle timemachine quota smb nfs nfs-clients nfs-access nfs-users
    )) {
        $share->{$key} = $param->{$key} if defined($param->{$key});
    }
    if (defined($param->{guest})) {
        if ($param->{guest} eq 'none') {
            delete $share->{guest};
        } else {
            $share->{guest} = $param->{guest};
        }
    }
    my $seen = {};
    for my $key (qw(write read)) {
        next if !defined($param->{$key});
        my @users = PVE::Tools::split_list($param->{$key});
        for my $user (@users) {
            die "no such SMB user '$user'\n" if !$cfg->{users}->{$user};
        }
        $share->{$key} = \@users;
    }
    for my $key (qw(write read)) {
        for my $user (($share->{$key} // [])->@*) {
            die "user '$user' is listed twice\n" if $seen->{$user}++;
        }
    }
    my $smb = $share->{smb} // 1;
    die "choose SMB, NFS or both\n" if !$smb && !$share->{nfs};
    die "Time Machine needs SMB\n" if !$smb && $share->{timemachine};
    my @clients = PVE::HybridZFS::NFS::parse_clients($share->{'nfs-clients'});
    die "say which clients may use NFS\n" if $share->{nfs} && !@clients;
}

my sub share_info {
    my ($name, $share) = @_;

    my $res = { share => $name, %$share };
    $res->{write} = join(',', ($share->{write} // [])->@*);
    $res->{read} = join(',', ($share->{read} // [])->@*);
    $res->{guest} //= 'none';
    $res->{smb} //= 1;
    # The interface needs real numbers: the string "0" is true in JavaScript.
    $res->{$_} = ($res->{$_} // 0) + 0
        for qw(smb nfs hidden disable recycle timemachine managed quota);
    $res->{available} = -d $share->{path} ? 1 : 0;
    return $res;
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
    code => sub { return [map { { subdir => $_ } } qw(config locations networks shares status users)]; },
});

__PACKAGE__->register_method({
    name => 'status',
    path => 'status',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "Service state and connected clients.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => { type => 'object' },
    code => sub { return PVE::HybridZFS::SMB::service_status(PVE::HybridZFS::SMB::read_config()); },
});

__PACKAGE__->register_method({
    name => 'restart',
    path => 'restart',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Restart the file services. Connected clients are interrupted.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => { type => 'null' },
    code => sub {
        PVE::Tools::run_command(['systemctl', 'restart', 'smbd.service'], quiet => 1);
        PVE::HybridZFS::NFS::restart()
            if PVE::HybridZFS::NFS::enabled(PVE::HybridZFS::SMB::read_config());
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'locations',
    path => 'locations',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "Datasets that new shares can be created in.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => {
        type => 'array',
        items => { type => 'object', properties => { name => { type => 'string' } } },
    },
    code => sub { return PVE::HybridZFS::SMB::parent_datasets(); },
});

__PACKAGE__->register_method({
    name => 'networks',
    path => 'networks',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "Networks of the node, to choose NFS clients from.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => {
        type => 'array',
        items => { type => 'object', properties => { cidr => { type => 'string' } } },
    },
    code => sub { return PVE::HybridZFS::NFS::networks(); },
});

__PACKAGE__->register_method({
    name => 'get_config',
    path => 'config',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "Settings that apply to all shares.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => { type => 'object' },
    code => sub {
        my $global = PVE::HybridZFS::SMB::read_config()->{global};
        $global->{$_} += 0 for qw(macos discovery);
        return $global;
    },
});

__PACKAGE__->register_method({
    name => 'set_config',
    path => 'config',
    method => 'PUT',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Change the settings that apply to all shares.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            workgroup => {
                type => 'string', pattern => '[A-Za-z0-9][A-Za-z0-9_\-]{0,14}', optional => 1,
                description => 'Windows workgroup.',
            },
            description => {
                type => 'string', pattern => '[^"\\\\\x00-\x1f]*', maxLength => 64, optional => 1,
                description => 'Server description; %h is the host name.',
            },
            macos => {
                type => 'boolean', optional => 1,
                description => 'Better support for macOS clients.',
            },
            discovery => {
                type => 'boolean', optional => 1,
                description => 'Announce this server to Windows, macOS and Linux clients.',
            },
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        PVE::HybridZFS::SMB::change_config(sub {
            my ($cfg) = @_;
            for my $key (qw(workgroup description macos discovery)) {
                $cfg->{global}->{$key} = $param->{$key} if defined($param->{$key});
            }
        }, 1);
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'list_shares',
    path => 'shares',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "List shares.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => {
        type => 'array',
        items => { type => 'object', properties => { share => { type => 'string' } } },
        links => [{ rel => 'child', href => '{share}' }],
    },
    code => sub {
        my $shares = PVE::HybridZFS::SMB::read_config()->{shares};
        return [map { share_info($_, $shares->{$_}) } sort keys %$shares];
    },
});

__PACKAGE__->register_method({
    name => 'create_share',
    path => 'shares',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Create a share, either with a new dataset or for an existing directory.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            share_name(),
            location => {
                type => 'string',
                pattern => '[a-zA-Z][a-zA-Z0-9_.:\-/]*',
                maxLength => 200,
                optional => 1,
                description => 'Create a dataset for the share below this one.',
            },
            path => {
                type => 'string', maxLength => 1024, optional => 1,
                description => 'Share this existing directory instead.',
            },
            'fix-permissions' => {
                type => 'boolean', optional => 1, default => 0,
                description => 'Give the share users access to everything below path.',
            },
            share_options(),
        },
    },
    returns => { type => 'string', optional => 1, description => 'Task ID, if one was started.' },
    code => sub {
        my ($param) = @_;

        my $name = $param->{share};
        die "'$name' is a reserved share name\n"
            if $name =~ m/^(?:global|homes|printers|print\$|ipc\$|admin\$|netlogon|sysvol)$/i;
        die "give either 'location' or 'path'\n"
            if defined($param->{location}) == defined($param->{path});

        my $dir = $name =~ s/\$$//r;
        my ($created, $path);
        eval { PVE::HybridZFS::SMB::change_config(sub {
            my ($cfg) = @_;

            # SMB share names ignore case
            die "share '$name' already exists\n"
                if grep { lc($_) eq lc($name) } keys $cfg->{shares}->%*;

            my $share = {};
            apply_share_options($cfg, $share, $param);
            if (defined($param->{location})) {
                ($share->@{qw(dataset path)}) = PVE::HybridZFS::SMB::create_dataset(
                    $param->{location}, $dir, $share->{quota},
                );
                $share->{managed} = 1;
                $created = $share->{dataset};
            } else {
                die "a size limit needs a share with its own dataset\n"
                    if $share->{quota} && !$share->{timemachine};
                $share->{path} = PVE::HybridZFS::SMB::check_path($param->{path});
                $share->{managed} = 1 if $param->{'fix-permissions'};
                $path = $share->{path};
            }
            $cfg->{shares}->{$name} = $share;
        }); };
        if (my $err = $@) {
            eval { PVE::HybridZFS::SMB::destroy_dataset($created, $dir) } if $created;
            die $err;
        }
        return undef if !$param->{'fix-permissions'} || !defined($path);
        return smb_task('smbpermissions', $name, sub {
            print "giving the group $PVE::HybridZFS::SMB::GROUP access to $path\n";
            PVE::HybridZFS::SMB::set_permissions($path, 1);
        });
    },
});

__PACKAGE__->register_method({
    name => 'get_share',
    path => 'shares/{share}',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "Settings of a share.",
    parameters => { additionalProperties => 0, properties => { node_param(), share_name() } },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{share};
        my $share = PVE::HybridZFS::SMB::read_config()->{shares}->{$name}
            // die "no such share '$name'\n";
        return share_info($name, $share);
    },
});

__PACKAGE__->register_method({
    name => 'update_share',
    path => 'shares/{share}',
    method => 'PUT',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Change a share.",
    parameters => {
        additionalProperties => 0,
        properties => { node_param(), share_name(), share_options() },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{share};
        PVE::HybridZFS::SMB::change_config(sub {
            my ($cfg) = @_;
            my $share = $cfg->{shares}->{$name} // die "no such share '$name'\n";
            my $old = $share->{quota} // 0;
            apply_share_options($cfg, $share, $param);
            my $new = $share->{quota} // 0;
            if ($new != $old) {
                if ($share->{dataset}) {
                    PVE::HybridZFS::SMB::set_quota($share->{dataset}, $new);
                } elsif ($new && !$share->{timemachine}) {
                    die "a size limit needs a share with its own dataset\n";
                }
            }
        });
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'delete_share',
    path => 'shares/{share}',
    method => 'DELETE',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Stop sharing. The files are kept unless 'destroy-data' is set.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            share_name(),
            'destroy-data' => {
                type => 'boolean', optional => 1, default => 0,
                description => 'Also destroy the dataset that was created for the share.',
            },
        },
    },
    returns => { type => 'string', optional => 1, description => 'Task ID, if one was started.' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{share};
        my $share = PVE::HybridZFS::SMB::change_config(sub {
            my ($cfg) = @_;
            my $share = delete $cfg->{shares}->{$name} // die "no such share '$name'\n";
            die "share '$name' has no dataset of its own\n"
                if $param->{'destroy-data'} && !$share->{dataset};
            return $share;
        });
        return undef if !$param->{'destroy-data'};
        return smb_task('smbshareremove', $name, sub {
            # Clients may still hold files open.
            PVE::Tools::run_command(['smbcontrol', 'smbd', 'close-share', $name], noerr => 1);
            PVE::HybridZFS::NFS::release($share->{path});
            print "destroying $share->{dataset}\n";
            PVE::HybridZFS::SMB::destroy_dataset($share->{dataset}, $name =~ s/\$$//r);
        });
    },
});

__PACKAGE__->register_method({
    name => 'list_users',
    path => 'users',
    method => 'GET',
    proxyto => 'node',
    protected => 1,
    permissions => $audit,
    description => "List SMB users.",
    parameters => { additionalProperties => 0, properties => { node_param() } },
    returns => {
        type => 'array',
        items => { type => 'object', properties => { userid => { type => 'string' } } },
        links => [{ rel => 'child', href => '{userid}' }],
    },
    code => sub {
        my $cfg = PVE::HybridZFS::SMB::read_config();
        my $access = {};
        for my $name (sort keys $cfg->{shares}->%*) {
            push $access->{$_}->@*, $name for ($cfg->{shares}->{$name}->{write} // [])->@*;
            push $access->{$_}->@*, "$name (read-only)"
                for ($cfg->{shares}->{$name}->{read} // [])->@*;
        }
        return [map { {
            userid => $_,
            comment => $cfg->{users}->{$_}->{comment} // '',
            enable => $cfg->{users}->{$_}->{disable} ? 0 : 1,
            shares => join(', ', ($access->{$_} // [])->@*),
        } } sort keys $cfg->{users}->%*];
    },
});

my $password = {
    type => 'string',
    description => 'The SMB password.',
    pattern => '[^\x00-\x1f]*',
    minLength => 8,
    maxLength => 127,
};

__PACKAGE__->register_method({
    name => 'create_user',
    path => 'users',
    method => 'POST',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Create an SMB user. It cannot log in to the node or the web interface.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            user_name(),
            password => $password,
            comment => { %$text, optional => 1 },
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{userid};
        PVE::HybridZFS::SMB::change_config(sub {
            my ($cfg) = @_;
            my $uid = PVE::HybridZFS::SMB::check_new_user($cfg, $name);
            my $created = !defined($uid);
            PVE::HybridZFS::SMB::create_user($name) if $created;
            eval { PVE::HybridZFS::SMB::set_password($name, $param->{password}); };
            if (my $err = $@) {
                eval { PVE::HybridZFS::SMB::delete_user($name, $created); };
                die $err;
            }
            $cfg->{users}->{$name} = {
                comment => $param->{comment} // '',
                created => $created ? 1 : 0,
            };
        });
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'update_user',
    path => 'users/{userid}',
    method => 'PUT',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Change an SMB user.",
    parameters => {
        additionalProperties => 0,
        properties => {
            node_param(),
            user_name(),
            password => { %$password, optional => 1 },
            comment => { %$text, optional => 1 },
            enable => { type => 'boolean', optional => 1, description => 'Allow the user to connect.' },
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{userid};
        PVE::HybridZFS::SMB::change_config(sub {
            my ($cfg) = @_;
            my $user = $cfg->{users}->{$name} // die "no such SMB user '$name'\n";
            PVE::HybridZFS::SMB::set_password($name, $param->{password})
                if defined($param->{password});
            $user->{comment} = $param->{comment} if defined($param->{comment});
            if (defined($param->{enable})) {
                PVE::HybridZFS::SMB::set_enabled($name, $param->{enable});
                $user->{disable} = $param->{enable} ? 0 : 1;
            }
        });
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'delete_user',
    path => 'users/{userid}',
    method => 'DELETE',
    proxyto => 'node',
    protected => 1,
    permissions => $modify,
    description => "Delete an SMB user. Files are kept.",
    parameters => { additionalProperties => 0, properties => { node_param(), user_name() } },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{userid};
        PVE::HybridZFS::SMB::change_config(sub {
            my ($cfg) = @_;
            my $user = delete $cfg->{users}->{$name} // die "no such SMB user '$name'\n";
            for my $share (values $cfg->{shares}->%*) {
                for my $key (qw(write read)) {
                    $share->{$key} = [grep { $_ ne $name } ($share->{$key} // [])->@*];
                }
            }
            PVE::HybridZFS::SMB::delete_user($name, $user->{created});
        });
        return undef;
    },
});

1;
