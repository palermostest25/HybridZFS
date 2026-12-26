package PVE::HybridZFS::Loader;

# SPDX-License-Identifier: AGPL-3.0-or-later

use strict;
use warnings;

my $JS_FILE = '/usr/share/pve-manager/js/hybridzfs.js';
my $loaded = 0;

# Add our script to the web interface as the page is delivered.  The index
# template belongs to pve-manager and stays as shipped.
sub inject_script {
    my ($page) = @_;

    my $mtime = (stat($JS_FILE))[9] // return $page;
    my $tag = qq{<script type="text/javascript" src="/pve2/js/hybridzfs.js?ver=$mtime"></script>};
    # right after the manager's own library, before the workspace is created
    $page =~ s!(<script[^>]*src="/pve2/js/pvemanagerlib\.js[^>]*></script>)!$1\n    $tag!;
    return $page;
}

my sub wrap_template {
    require Template;
    my $orig = Template->can('process') or die "Template has no process method\n";

    no warnings 'redefine'; ## no critic
    *Template::process = sub {
        my ($self, $template, $vars, $out, @rest) = @_;
        my $res = $orig->($self, $template, $vars, $out, @rest);
        if ($res && ref($out) eq 'SCALAR' && !ref($template)
            && $template =~ m!^/usr/share/pve-manager/+index\.html\.tpl$!) {
            eval { $$out = inject_script($$out) };
            warn "HybridZFS: $@" if $@;
        }
        return $res;
    };
}

sub load {
    return if $loaded;
    $loaded = 1;

    require PVE::RESTHandler;
    require PVE::API2::HybridZFS;

    # Nodes.pm is loaded later than the storage plugins; the registry is
    # keyed by class name, so registering early is fine.
    PVE::RESTHandler::register_method(
        'PVE::API2::Nodes::Nodeinfo',
        {
            subclass => 'PVE::API2::HybridZFS',
            path => 'hybridzfs',
        },
    );

    wrap_template() if $0 =~ m!pveproxy!;
}

1;
