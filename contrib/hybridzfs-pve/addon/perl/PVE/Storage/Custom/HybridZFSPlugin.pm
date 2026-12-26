package PVE::Storage::Custom::HybridZFSPlugin;

# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Loads the HybridZFS additions into the Proxmox VE API daemons.
#
# Proxmox VE loads every module in this directory from all of its daemons
# and tools; it is the supported extension point for third-party storage
# code.  Using it means no file owned by a Proxmox package is changed, so
# package updates cannot undo or break the additions.
#
# This is not a storage type: register() does nothing, so none is added.

use strict;
use warnings;

use base qw(PVE::Storage::Plugin);

sub api { return PVE::Storage::APIVER(); }
sub type { return 'hybridzfs-loader'; }
sub plugindata { return { content => [{ none => 1 }, { none => 1 }] }; }
sub properties { return {}; }
sub options { return {}; }
sub register { return; }

if ($0 =~ m!(?:^|/)(?:pvedaemon|pveproxy|pvesh)\b!) {
    # A failure here must never keep the Proxmox daemons from starting.
    eval {
        require PVE::HybridZFS::Loader;
        PVE::HybridZFS::Loader::load();
    };
    warn "HybridZFS additions not loaded: $@" if $@;
}

1;
