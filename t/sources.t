use strict;
use warnings;
use utf8;
use Encode qw(encode_utf8);
use Test::More;
use Test::Mojo;
use Digest::SHA ();
use File::Temp qw(tempdir);
use Mojo::File qw(path);
use Mojo::JSON qw(encode_json);
use lib 'lib';
use Mogura::Scanner;
use Mogura::Scanner::Disk;
use Mogura::Scanner::Scan;
use Mogura::Scanner::LVM qw(logical_volumes);
use Mogura::Server;
use Mogura::Protocol qw(random_id INVENTORY_LIMIT);

my $temp = path(tempdir(CLEANUP => 1));
my $root = $temp->child('copy')->make_path;
my $source = {type => 'directory', name => 'backup', path => "$root"};
my $cfg = Mogura::Scanner::Config->new(sources => [$source]);
my $disk = Mogura::Scanner::Disk->new(config => $cfg);

subtest 'UTF-8 directory identities survive a recheck but not replacement' => sub {
    no warnings 'redefine';
    local *Mogura::Scanner::Disk::trusted_path = sub { };
    local *Mogura::Scanner::Disk::_read_block_devices = sub { die 'no disks' };
    for my $name ('復元', 'café') {
        my $path = "$temp/$name";
        my $bytes = encode_utf8($path);
        mkdir $bytes or die $!;
        local $source->{path} = $path;
        my $entry = $disk->inventory->{directories}[0];
        is($entry->{identity}{partition}{name}, $path, 'Keep the display name decoded');
        my $target = $disk->resolve($entry->{token});
        is($target->{root}, $bytes, 'Use filesystem bytes for the scan');
        ok(eval { $disk->verify_directory($target); 1 }, 'Recheck the same directory');
        rename $bytes, "$bytes.old" or die $!;
        mkdir $bytes or die $!;
        eval { $disk->verify_directory($target) };
        like($@, qr/changed/, 'Reject a directory swapped during the scan');
    }
};

subtest 'Only authenticated inventories can exceed the control request limit' => sub {
    my $store = Mogura::Server::Store->new(state => "$temp/large");
    my $app = Mogura::Server->new(store => $store);
    my $t = Test::Mojo->new($app);
    $store->register('fixture', 'a' x 64);
    my $auth = {Authorization => 'Bearer ' . ('a' x 64)};
    my $inventory = {
        disks => [],
        directories => [
            map {
                {
                    name => "copy$_",
                    selectable => 1,
                    token => sprintf('%064x', $_),
                    identity => {
                        kind => 'directory',
                        disk => {name => "copy$_"},
                        partition => {name => "/snapshots/copy$_", inode => "$_"}
                    }
                }
            } 1 .. 1300
        ]
    };
    cmp_ok(length(Mojo::JSON::encode_json($inventory)),
        '>', $app->max_request_size, 'Directory inventory exceeds the ordinary request budget');
    my $origin = $t->ua->server->url->to_string;
    $origin =~ s{/$}{};
    my $config = Mogura::Scanner::Config->new(server => $origin);
    my $client = Mogura::Scanner::Client->new(config => $config, ua => $t->ua, token => 'a' x 64);
    my $node = Mogura::Scanner->new(config => $config, client => $client);
    no warnings 'redefine';
    local *Mogura::Scanner::Disk::inventory = sub { $inventory };
    $node->_send_inventory({}, []);
    is(scalar @{$store->inventories(1)->[0]{directories}}, 1300, 'Receive every directory');
    $t->post_ok('/api/inventory' => json => $inventory)->status_is(401);
    $inventory->{errors} = ['x' x INVENTORY_LIMIT];
    $t->post_ok('/api/inventory' => $auth => json => $inventory)->status_is(413);
    is(scalar @{$store->inventories(1)->[0]{directories}},
        1300, 'Reject the oversized body atomically');
    eval { $node->_send_inventory({}, []) };
    like($@, qr/Inventory exceeds .*Reduce/, 'Explain how to recover from an oversized inventory');
    my $withdrawn = $store->inventories(1)->[0];
    like($withdrawn->{errors}[0], qr/Inventory exceeds/, 'Send a bounded diagnostic to the server');
    ok(!$withdrawn->{directories}, 'Do not leave a partial or stale set of selectable sources');
};

subtest 'Allow only configured directories and recheck their identity' => sub {
    for my $entry (
        {path => '/'},
        {path => '/tmp/../etc'},
        {name => 'a:b'},
        {type => 'disk'},
        {extra => 1}
        )
    {
        eval { Mogura::Scanner::Config::_validate({sources => [{%$source, %$entry}]}, 'config') };
        like($@, qr/sources/, 'Reject malformed directory');
    }
    eval { Mogura::Scanner::Config::_validate({sources => [$source, $source]}, 'config') };
    like($@, qr/duplicate/, 'Reject duplicate source');
    no warnings 'redefine';
    local *Mogura::Scanner::Disk::_read_block_devices = sub { die 'no disks' };
    ok(!$disk->inventory->{directories}[0]{selectable}, 'Reject untrusted directory ancestry');
    local *Mogura::Scanner::Disk::trusted_path = sub { };
    my $inv = $disk->inventory;
    my $token = $inv->{directories}[0]{token};
    my $selected = $disk->resolve($token);
    is($selected->{root}, "$root", 'Use the locally configured path');
    ok(eval { $disk->verify_directory($selected); 1 }, 'Recheck the open directory');
    rename $root, $temp->child('old') or die $!;
    $root->make_path;
    eval { $disk->resolve($token) };
    like($@, qr/missing, replaced/, 'Reject stale directory token');
    eval { $disk->verify_directory($selected) };
    like($@, qr/changed/, 'Detect replacement during a scan');

    my $store = Mogura::Server::Store->new(state => "$temp/state");
    my $t = Test::Mojo->new(Mogura::Server->new(store => $store));
    $store->register('fixture', 'a' x 64);
    my $auth = {Authorization => 'Bearer ' . ('a' x 64)};
    $inv->{capabilities} = {directory => 1, split => 1, btrfs => 1, lvm => 1};
    $t->post_ok('/api/inventory' => $auth => json => $inv)->status_is(200);
    $t->get_ok('/inventory')
        ->status_is(200)
        ->content_like(qr/Btrfs.*LVM/)
        ->element_exists(
        "input[data-target-kind=directory][value=\"fixture:$token\"]:not([disabled])");
    my $id = random_id();
    is($store->submit($id, 'fixture', $token, [], ''),
        202, 'Directory works despite discovery errors');
    $t->get_ok("/scans/$id")
        ->status_is(200)
        ->content_like(qr/backup/)
        ->element_exists_not('[data-removal]');
    my $run = random_id();
    my $route = "/api/jobs/$id/$run";
    $t->post_ok("$route/claim" => $auth => json => {})->status_is(200);
    my %data = (
        syft => '{"source":{},"artifacts":[],"descriptor":{"name":"syft"}}',
        cdx => '{"bomFormat":"CycloneDX","specVersion":"1.6"}',
        grype => '{"matches":[],"descriptor":{"name":"grype"}}'
    );

    for my $kind (sort keys %data) {
        $t->put_ok(
            "$route/files/$kind" => {
                %$auth,
                'Content-Type' => 'application/octet-stream',
                'X-Content-SHA256' => Digest::SHA::sha256_hex($data{$kind})
            } => $data{$kind}
        )->status_is(200);
    }
    my $done =
        {sequence => 1, status => 'completed', phase => 'finished', cleanup_status => 'not_needed'};
    $t->post_ok("$route/complete" => $auth => json => $done)->status_is(200);
    is($store->get($id)->{status}, 'completed', 'Directory completion does not require an unmount');
    for my $bad ({directories => [{}]}, {capabilities => []}) {
        $t->post_ok('/api/inventory' => $auth => json => {%$inv, %$bad})->status_is(400);
    }
    $inv->{blocked} = ['/mount'];
    $t->post_ok('/api/inventory' => $auth => json => $inv)->status_is(200);
    ok(!$store->selectable('fixture', $token), 'Cleanup blocks directory jobs too');
};

{

    package FixtureCommand;
    use Mojo::Base -base;
    has [qw(super list report)];

    sub run {
        my ($self, $args) = @_;
        return $self->super if $args->[1] eq 'inspect-internal';
        return $self->list if $args->[1] eq 'subvolume';
        return $self->report
            if $args->[0] eq '/usr/sbin/pvs'
            && $args->[1] eq '--readonly'
            && $args->[2] eq '--devices'
            && $args->[3] eq '/dev/pv';
        return "TYPE=ext4\nUUID=fs\n" if $args->[0] eq '/usr/sbin/blkid';
        return "1\n" if $args->[1] eq '--getro';
        die "Unexpected command: @$args";
    }

    package FixtureLayout;
    use Mojo::Base 'Mogura::Scanner::Disk';
    has events => sub { [] };
    has entries => sub { [] };
    sub mount_table { shift->entries }
    sub device_path { '/dev/test' }
    sub verify_sequence { 1 }
    sub device_number { '8:17' }

    sub _mount_one {
        my ($self, $target, $dest) = @_;
        push @{$self->events}, 'mount ' . $dest->basename;
        die 'mount interrupted' if $target->{interrupt};
    }

    sub _unmount_one {
        my ($self, $target, $dest) = @_;
        push @{$self->events}, 'unmount ' . $dest->basename;
    }
}
my $cmd = FixtureCommand->new;
my $layout = FixtureLayout->new(command => $cmd, config => $cfg);
subtest 'Capabilities and duplicate devices control selection' => sub {
    my $node = {
        type => 'disk',
        'maj:min' => '8:0',
        name => '/dev/example',
        fstype => 'btrfs',
        serial => 'example',
        diskseq => '123',
        uuid => 'fs'
    };
    my %nodes = ('8:0' => $node);
    my $reader = Mogura::Scanner::Disk->new(capabilities => {});
    my $available =
        sub { $reader->classify(\%nodes, {}, {}, [], 'boot')->{disks}[0]{targets}[0]{selectable} };
    ok(!$available->(), 'Missing tools block Btrfs');
    $reader->capabilities({btrfs => 1});
    ok($available->(), 'Btrfs available');
    $nodes{'8:1'} = {'maj:min' => '8:1', type => 'part', uuid => 'fs'};
    ok(!$available->(), 'Duplicate FSID blocks Btrfs');
};

subtest 'Single-device Btrfs roots and mount verification' => sub {
    my $t = {uuid => 'fs', fstype => 'btrfs', 'maj:min' => '8:17', identity => {}};
    $cmd->super("fsid fs\nnum_devices 2\n");
    eval { $layout->mount($t, $root) };
    like($@, qr/one matching/, 'Reject multi-device Btrfs before mounting');
    $cmd->super("fsid fs\nnum_devices 1\n");
    $cmd->list("ID 256 gen 4 top level 5 path root\nID 257 gen 4 top level 5 path data\n");
    $root->child('root/etc')->make_path;
    $root->child('data')->make_path;
    $layout->mount($t, $root);
    is($t->{subvolid}, 256, 'Select the unique OS root by ID');
    my $child = $layout->_child_source($t, ['UUID=fs', 'btrfs', 'subvol=/data,rw']);
    is($child->{subvolid}, 257, 'Use an enumerated sibling subvolume');
    ok(!$layout->_child_source($t, ['UUID=fs', 'btrfs', 'subvol=../host']),
        'No arbitrary subvolume paths');
    my $mount = {
        target => "$root",
        number => '0:58',
        source => '/dev/test',
        fstype => 'btrfs',
        options => 'ro,nodev,nosuid,noexec,rescue=nologreplay,subvolid=256'
    };
    $layout->entries([$mount]);
    ok(eval { $layout->verify_mount($t, $root); 1 }, 'Btrfs uses anonymous mount numbers');
    $mount->{options} =~ s/256/257/;
    eval { $layout->verify_mount($t, $root) };
    like($@, qr/source verification/, 'Reject a different subvolume');
    $root->child('data/etc')->make_path;
    eval { $layout->mount($t, $root) };
    like($@, qr/unique Btrfs/, 'Reject ambiguous roots');
    $layout->entries([]);
};

subtest 'Scope and reverse cleanup for split volumes' => sub {
    my $scan = Mogura::Scanner::Scan->new(config => $cfg, disk => $layout);
    $root->child($_)->make_path for qw(etc usr var);
    $root->child('etc/fstab')
        ->spurt(
        "UUID=u /usr ext4 rw,exec 0 0\nPARTUUID=v /var xfs defaults 0 0\nserver:/home /home nfs defaults 0 0\n"
        );
    my $usr = {fstype => 'ext4', uuid => 'u', token => 'u'};
    my $var = {fstype => 'xfs', partuuid => 'v', token => 'v'};
    my $target = {peers => [$usr, $var]};
    $layout->events([]);
    $scan->_mount_children($target, $root);
    my $warnings = join ' ', @{$scan->inspect_root($root, [], $target->{mounted_children})};
    unlike($warnings, qr{filesystem: /(?:usr|var)}, 'No warning for inspected volumes');
    like($warnings, qr{filesystem: /home}, 'Uninspected network mount stays visible');
    $layout->unmount($target, $root);
    is_deeply(
        $layout->events,
        ['mount usr', 'mount var', 'unmount var', 'unmount usr', 'unmount copy'],
        'Unmount children before their parent'
    );
    $layout->events([]);
    local $var->{interrupt} = 1;
    delete $target->{mounted_children};
    eval { $scan->_mount_children($target, $root) };
    like($@, qr/interrupted/, 'Stop on a child mount failure');
    $layout->unmount($target, $root);
    is($layout->events->[2], 'unmount var', 'Clean up even the interrupted mount');
    local $target->{uuid} = 'u';
    eval { $scan->_mount_children($target, $root) };
    like($@, qr/Ambiguous/, 'Reject duplicate identifiers');
};

subtest 'LVM ranges and selection' => sub {
    my $pv = {name => '/dev/pv', uuid => 'pv', size => 16777216};
    my $row = {
        pv_uuid => 'pv',
        pv_count => 1,
        vg_name => 'my-vg',
        vg_uuid => 'vg',
        lv_uuid => 'lv',
        lv_name => 'root',
        lv_attr => '-wi-XX----',
        segtype => 'linear',
        seg_count => 1,
        pe_start => 1048576,
        vg_extent_size => 4194304,
        pvseg_start => 1,
        pvseg_size => 2,
        lv_size => 8388608
    };
    my $report = sub { $cmd->report(encode_json({report => [{pvseg => [{%$row, @_}]}]})) };
    $report->();
    $cmd->report(
        Mogura::Scanner::Command->new->run(
            [
                $^X, '-e', 'warn "File descriptor leaked on pvs invocation.\n"; print $ARGV[0]',
                $cmd->report
            ]
        )
    );
    my ($volume) = logical_volumes($cmd, $pv);
    is($volume->{offset}, 5242880, 'Include the PV data offset');
    is($volume->{name}, 'my-vg/root', 'Name the LV');

    for my $change (
        [pv_count => 2],
        [segtype => 'thin'],
        [pvseg_start => 9],
        [seg_count => 2],
        [pv_uuid => 'other'],
        [lv_size => 1]
        )
    {
        $report->(@$change);
        eval { logical_volumes($cmd, $pv) };
        ok($@, "Reject invalid $change->[0]");
    }
};
done_testing;
