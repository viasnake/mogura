package Mogura::Scanner::Disk;
use Mojo::Base -base;
use Mojo::JSON qw(decode_json);
use Mojo::File qw(path);
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use JSON::PP ();
use POSIX ();
use Cwd qw(abs_path);
use Fcntl qw(O_RDONLY O_NONBLOCK O_NOFOLLOW O_DIRECTORY);
use Mogura::Scanner::Config qw(trusted_path);
use Mogura::Scanner::Command;
use Mogura::Scanner::LVM qw(logical_volumes open_volume);

# _IOR(0x12, 128, __u64) on x86_64 and aarch64, available since Linux 5.15.
use constant BLKGETDISKSEQ => 0x80081280;
use constant BIOS_BOOT_PARTITION_TYPE => '21686148-6449-6e6f-744e-656564454649';

# Keep the on-disk type in the identity, even when several formats use one driver.
my %DRIVER = (
    ext2 => 'ext4',
    ext3 => 'ext4',
    ext4 => 'ext4',
    xfs => 'xfs',
    squashfs => 'squashfs',
    btrfs => 'btrfs',
    erofs => 'erofs'
);

has config => sub { Mogura::Scanner::Config->new };
has command => sub { Mogura::Scanner::Command->new };
has app_root => sub { abs_path(__FILE__) };
has sysfs_root => '/sys/dev/block';

sub device_number {
    my ($self, $file) = @_;
    die "Not a block device: $file" unless -b $file;

    # Linux dev_t stores the major/minor fields in separate bit ranges.
    my $device_id = (stat $file)[6];
    my $major = (($device_id >> 8) & 0xfff) | (($device_id >> 32) & 0xfffff000);
    my $minor = ($device_id & 0xff) | (($device_id >> 12) & 0xffffff00);
    return "$major:$minor";
}

sub mount_table {
    my ($self) = @_;

    my @mounts;
    for my $line (split /\n/, path('/proc/self/mountinfo')->slurp) {

        # Optional mount fields vary in length; the separator anchors the
        # filesystem fields without assuming a fixed number of columns.
        my ($mount_description, $filesystem_description) = split / - /, $line, 2;
        die 'Cannot parse mount table' unless defined $filesystem_description;
        my @mount_fields = split / /, $mount_description;
        my @filesystem_fields = split / /, $filesystem_description;

        # The kernel octal-escapes whitespace and backslashes in these paths.
        my ($root, $mountpoint, $source) = (@mount_fields[3, 4], $filesystem_fields[1]);
        for my $value ($root, $mountpoint, $source) {
            $value =~ s/\\([0-7]{3})/chr(oct($1))/ge;
        }
        push @mounts,
            {
            number => $mount_fields[2],
            root => $root,
            target => $mountpoint,
            source => $source,
            fstype => $filesystem_fields[0],
            options => "$mount_fields[5],$filesystem_fields[2]",
            };
    }
    return \@mounts;
}

sub inventory {
    my ($self) = @_;

    my $host = $self->host_target;
    my $inventory = eval { $self->_disk_inventory($host) };
    $inventory //= {host => $host, disks => [], errors => ["Disk discovery failed: $@"]};
    $inventory->{capabilities} = $self->capabilities;
    $inventory->{directories} = [];
    for my $source (@{$self->config->sources}) {
        my $entry = eval { $self->directory_target($source, $host->{identity}{boot_id}) };
        push @{$inventory->{directories}}, $entry // {name => $source->{name}, selectable => 0};
    }
    return $inventory;
}

sub _path_bytes {
    my ($name) = @_;
    return utf8::is_utf8($name) ? encode_utf8($name) : $name;
}

sub directory_target {
    my ($self, $source, $boot, $hold) = @_;

    # Linux pathnames and /proc links are bytes. Keep the decoded YAML text
    # for the identity sent to the server.
    my $root = _path_bytes($source->{path});
    trusted_path($root, 1);
    for my $name ($self->config->state, $self->config->runtime, $self->config->token_file) {
        next unless defined $name;
        my $private = _path_bytes($name);
        die 'Directory overlaps scanner files'
            if index("$private/", "$root/") == 0 || index("$root/", "$private/") == 0;
    }
    sysopen my $fh, $root, O_RDONLY | O_NOFOLLOW | O_DIRECTORY or die "Open directory: $!";
    my $fd = '/proc/' . $$ . '/fd/' . fileno($fh);
    die 'Directory changed' unless (readlink($fd) // '') eq $root;
    my ($dev, $ino) = stat $fh;
    my ($mount_id) = path('/proc/self/fdinfo', fileno($fh))->slurp =~ /^mnt_id:\s*(\d+)/m;
    die 'Missing directory identity' unless defined $ino && defined $mount_id;
    my $identity = {
        kind => 'directory',
        boot_id => $boot,
        disk => {name => $source->{name}},
        partition =>
            {name => $source->{path}, device => "$dev", inode => "$ino", mount_id => $mount_id}
    };
    return {
        kind => 'directory',
        name => $source->{name},
        selectable => 1,
        identity => $identity,
        token => sha256_hex(JSON::PP->new->canonical->utf8->encode($identity)),
        ($hold ? (handle => $fh, root => $root) : ()),
    };
}

sub verify_directory {
    my ($self, $target) = @_;
    my $fd = '/proc/' . $$ . '/fd/' . fileno($target->{handle});
    die 'Directory changed'
        unless (readlink($fd) // '') eq $target->{root}
        && $self->resolve($target->{token})->{kind} eq 'directory';
}

sub _tool {
    my ($file) = @_;
    return -f $file && -x _ && eval { trusted_path($file); 1 };
}

has capabilities => sub {
    my ($self) = @_;
    my %available = (directory => 1, split => 1);
    my $kernel = (POSIX::uname())[2];
    $available{btrfs} = 1
        if _tool('/usr/bin/btrfs')
        && (path('/proc/filesystems')->slurp =~ /\bbtrfs$/m
        || glob("/lib/modules/$kernel/kernel/fs/btrfs/btrfs.ko*"));
    if (-c '/dev/loop-control' && _tool('/usr/sbin/pvs') && _tool('/usr/sbin/blkid')) {
        my $help = eval { $self->command->run(['/usr/sbin/pvs', '--longhelp']) };
        $available{lvm} = 1 if defined $help && $help =~ /--devices\b/;
    }
    return \%available;
};

sub _disk_inventory {
    my ($self, $host) = @_;
    my ($nodes, $parents) = $self->_read_block_devices;
    my %busy;
    my @errors;

    # Host use is collected separately from supported guest layouts. A disk
    # must pass both checks before any of its partitions can be selected.
    $self->_read_sysfs($nodes, $parents, \%busy);
    for my $mount (@{$self->mount_table}) {
        if ($mount->{fstype} eq 'btrfs') {

            # mountinfo uses an anonymous device number for Btrfs subvolumes.
            my $source = eval { $self->device_number($mount->{source}) };
            if ($source && $nodes->{$source}) {
                $busy{$source} = 'Mounted Btrfs filesystem';
            }
            else {
                push @errors, 'Cannot resolve mounted Btrfs filesystem';
            }
        }
        $busy{$mount->{number}} = 'Mounted filesystem';
        my $node = $nodes->{$mount->{number}} or next;
        push @{$node->{mountpoints}}, $mount->{target};
    }
    $self->_protect_scanner_storage($nodes, \%busy, \@errors);
    $self->_exclude_active_swap($nodes, \%busy);

    my $boot_id = $host->{identity}{boot_id};
    my $inventory = $self->classify($nodes, $parents, \%busy, \@errors, $boot_id);
    $inventory->{host} = $host;

    # Display the live root on its physical disks, including every backing
    # disk of LVM / RAID. This annotation never changes clone eligibility.
    my %root_devices;
    my $root = $host->{identity};
    my $root_number =
        $root->{partition}{fstype} eq 'btrfs'
        ? $self->device_number($root->{disk}{name})
        : $root->{partition}{'maj:min'};
    $self->_exclude_ancestors($root_number, 1, $parents, \%root_devices, {});
    for my $disk (@{$inventory->{disks}}) {
        $disk->{system_root} = $root_devices{$disk->{'maj:min'}} ? 1 : 0;
    }
    return $inventory;
}

sub host_target {
    my ($self) = @_;

    my ($root) = grep { $_->{target} eq '/' } @{$self->mount_table};
    die 'Cannot identify the running root filesystem' unless $root;
    my $identity = {
        kind => 'host',
        boot_id => path('/proc/sys/kernel/random/boot_id')->slurp,
        disk => {name => $root->{source}},
        partition => {name => '/', fstype => $root->{fstype}, 'maj:min' => $root->{number}},
    };
    return {
        kind => 'host',
        selectable => 1,
        identity => $identity,
        token => sha256_hex(JSON::PP->new->canonical->encode($identity)),
    };
}

sub host_exclusions {
    my ($self) = @_;

    # Keep local OS volumes, excluding nested mounts and our own output.
    my %paths = map { $_ => 1 } (
        '/dev',
        '/proc',
        '/sys',
        '/run',
        $self->config->state,
        $self->config->runtime,
        map { $_->{target} }
            grep { $_->{target} !~ m{\A/(?:usr|var)\z} || !exists $DRIVER{$_->{fstype}} }
            @{$self->mount_table},
    );
    delete $paths{'/'};
    return [sort keys %paths];
}

sub _read_block_devices {
    my ($self) = @_;

    my @columns = qw(
        NAME TYPE SIZE MAJ:MIN FSTYPE UUID PARTUUID PTTYPE PARTTYPE SERIAL WWN
    );
    my $json = $self->command->run(
        [
            '/usr/bin/lsblk', '--json', '--bytes', '--paths',
            '--tree', '--output', join(',', @columns),
        ]
    );
    my $devices = decode_json($json)->{blockdevices};
    die 'Missing block device inventory' unless ref $devices eq 'ARRAY';

    my (%nodes, %parents);
    for my $device (@$devices) {
        $self->_index_device($device, undef, \%nodes, \%parents);
    }
    return (\%nodes, \%parents);
}

sub _index_device {
    my ($self, $device, $parent_number, $nodes, $parents) = @_;

    my $number = $device->{'maj:min'};
    die 'Unidentifiable block device' unless ($number // '') =~ /\A\d+:\d+\z/;
    $nodes->{$number} = {%$device};
    $parents->{$number}{$parent_number} = 1 if defined $parent_number;

    for my $child (@{$device->{children} // []}) {
        $self->_index_device($child, $number, $nodes, $parents);
    }
}

sub _read_sysfs {
    my ($self, $nodes, $parents, $busy) = @_;

    # lsblk supplies partition relationships; sysfs adds dependencies beneath
    # device-mapper and RAID so host LVM never conceals its physical disks.
    for my $number (keys %$nodes) {
        my $device_directory = path($self->sysfs_root, $number);
        die "Missing sysfs device $number" unless -d $device_directory;

        # sysfs reports the partition offset in 512-byte sectors.
        if ($nodes->{$number}{type} eq 'part') {
            my $start = $device_directory->child('start')->slurp;
            $start =~ s/\s+\z//;
            die "Invalid partition start for $number" unless $start =~ /\A\d+\z/;
            $nodes->{$number}{start} = 0 + $start;
        }

        # The kernel exposes both relationships as links to directories.
        for my $slave ($device_directory->child('slaves')->list({dir => 1})->each) {
            my $backing_number = path($slave, 'dev')->slurp;
            chomp $backing_number;
            die "Invalid backing device for $number" unless $backing_number =~ /\A\d+:\d+\z/;
            $parents->{$number}{$backing_number} = 1;
        }
        if ($device_directory->child('holders')->list({dir => 1})->size) {
            $busy->{$number} = 'Referenced by device-mapper / RAID or another block device';
        }

        my $sequence_file = $device_directory->child('diskseq');
        my $sequence = -f $sequence_file ? $sequence_file->slurp : '';
        $sequence =~ s/\s+\z//;
        $nodes->{$number}{diskseq} = $sequence;
    }
}

sub _protect_scanner_storage {
    my ($self, $nodes, $busy, $errors) = @_;

    # Incomplete host topology must fail closed, even if no mounted device in
    # lsblk was recognized as belonging to the scanner.
    for my $protected_path ('/', $self->app_root, $self->config->state) {
        my $json = $self->command->run(
            [
                '/usr/bin/findmnt', '--json',
                '--target', $protected_path,
                '--output', 'MAJ:MIN,FSTYPE,SOURCE',
            ]
        );
        my $mount = decode_json($json)->{filesystems}[0];
        my $number = $mount->{'maj:min'} // '';
        if (($mount->{fstype} // '') eq 'btrfs') {

            # findmnt appends the subvolume path in brackets.
            my $source = $mount->{source} // '';
            $source =~ s{\[/.*\]\z}{};
            $number = $self->device_number($source);
        }
        if ($nodes->{$number}) {
            $busy->{$number} = "Scanner storage: $protected_path";
        }
        else {
            push @$errors, "Cannot resolve scanner storage: $protected_path";
        }
    }
}

sub _exclude_active_swap {
    my ($self, $nodes, $busy) = @_;

    my @swap_entries = split /\n/, path('/proc/swaps')->slurp;
    shift @swap_entries; # /proc/swaps begins with a column header.

    for my $entry (@swap_entries) {
        my ($file) = split /\s+/, $entry;
        $file =~ s/\\([0-7]{3})/chr(oct($1))/ge;

        my $number;
        if (-b $file) {
            $number = $self->device_number($file);
        }
        elsif (-f $file) {

            # A swap file protects the filesystem containing it, including
            # every physical ancestor of an LVM or RAID backing device.
            my $json = $self->command->run(
                ['/usr/bin/findmnt', '--json', '--target', $file, '--output', 'MAJ:MIN',]);
            $number = decode_json($json)->{filesystems}[0]{'maj:min'};
        }
        die 'Cannot identify active swap backing device' unless $number && $nodes->{$number};
        $busy->{$number} = 'Active swap';
    }
}

sub classify {
    my ($self, $nodes, $parents, $busy, $errors, $boot_id) = @_;

    my %excluded = %$busy;
    for my $number (keys %$busy) {
        $self->_exclude_ancestors($number, $busy->{$number}, $parents, \%excluded, {});
    }

    my %uuids;
    for my $node (values %$nodes) {
        $uuids{$node->{uuid}}++ if length($node->{uuid} // '');
    }
    my @physical_disks = sort { $a->{name} cmp $b->{name} }
        grep { $_->{type} eq 'disk' } values %$nodes;
    my @disks;
    for my $disk (@physical_disks) {
        my $number = $disk->{'maj:min'};
        my @partitions = sort { ($a->{start} // 0) <=> ($b->{start} // 0) }
            grep { ($parents->{$_->{'maj:min'}} // {})->{$number} } values %$nodes;
        my $reasons = $self->_disk_exclusion_reasons($disk, \@partitions, \%excluded, $errors);

        # A filesystem may occupy either a partition or the complete disk.
        # Every candidate inherits exclusions affecting any part of its disk.
        my @filesystems = @partitions ? @partitions : ($disk);
        my @targets;
        for my $fs (@filesystems) {
            my $type = $fs->{fstype} // '';
            next unless $type eq 'btrfs' || $type eq 'LVM2_member';
            push @$reasons, "Missing or duplicate $type UUID"
                unless length($fs->{uuid} // '') && $uuids{$fs->{uuid}} == 1;
            push @$reasons, "$type support unavailable"
                unless $self->capabilities->{$type eq 'btrfs' ? 'btrfs' : 'lvm'};
        }
        my %volumes;
        unless (@$reasons) {
            for my $fs (@filesystems) {
                next unless ($fs->{fstype} // '') eq 'LVM2_member';
                eval { $volumes{$fs->{name}} = [logical_volumes($self->command, $fs)]; 1 }
                    or push @$reasons, "Cannot inspect LVM: $@";
            }
        }
        for my $fs (@filesystems) {
            for my $volume (@{$volumes{$fs->{name}} // [undef]}) {
                push @targets, $self->_build_target($disk, $fs, $reasons, $boot_id, $volume);
            }
        }

        # Bind the selection to the siblings that may supply /usr or /var.
        my @roots = grep { $_->{selectable} } @targets;
        if (@roots > 1) {
            my $layout = sha256_hex(join '', sort map { $_->{token} } @roots);
            for my $root (@roots) {
                $root->{token} = sha256_hex($root->{token} . $layout);
            }
        }
        push @disks, {%$disk, targets => \@targets, reasons => $reasons};
    }
    return {updated_at => time, disks => \@disks, errors => $errors};
}

sub _exclude_ancestors {
    my ($self, $number, $reason, $parents, $excluded, $visited) = @_;

    return if $visited->{$number};
    $visited->{$number} = 1;
    $excluded->{$number} //= $reason;

    for my $parent (keys %{$parents->{$number} // {}}) {
        $self->_exclude_ancestors($parent, $reason, $parents, $excluded, $visited);
    }
}

sub _disk_exclusion_reasons {
    my ($self, $disk, $partitions, $excluded, $errors) = @_;

    my @reasons = @$errors;
    my $number = $disk->{'maj:min'};
    push @reasons, $excluded->{$number} if $excluded->{$number};

    my $hardware_id = ($disk->{serial} // '') || ($disk->{wwn} // '');
    my $has_sequence = ($disk->{diskseq} // '') =~ /\A[1-9][0-9]*\z/;
    unless (length($hardware_id) && $has_sequence) {
        push @reasons, 'No hardware serial / WWN or kernel disk sequence';
    }

    if (@$partitions) {
        push @reasons, 'Unsupported partition table: ' . ($disk->{pttype} || '<empty>')
            unless ($disk->{pttype} // '') =~ /\A(?:gpt|dos)\z/;
        push @reasons, 'Ambiguous filesystem and partition table'
            if length($disk->{fstype} // '');
    }
    elsif (length($disk->{pttype} // '')) {
        push @reasons, 'Partition table present but no readable partitions';
    }

    for my $partition (@$partitions) {
        my $filesystem = $partition->{fstype} // '';
        my $is_efi =
            lc($partition->{parttype} // '') =~ /\A(?:c12a7328-f81f-11d2-ba4b-00a0c93ec93b|0xef)\z/;
        my $is_bios_boot_type = lc($partition->{parttype} // '') eq BIOS_BOOT_PARTITION_TYPE;
        my $supported =
            $is_bios_boot_type
            ? $self->_is_bios_boot_partition($disk, $partition)
            : exists $DRIVER{$filesystem}
            || ($filesystem eq 'LVM2_member' && length($partition->{uuid} // ''))
            || $filesystem eq 'swap'
            || ($is_efi && $filesystem eq 'vfat');
        unless ($partition->{type} eq 'part' && $supported) {
            my $details = join(', ',
                'PTTYPE=' . ($disk->{pttype} || '<empty>'),
                map { uc($_) . '=' . ($partition->{$_} || '<empty>') } qw(type parttype fstype));
            push @reasons, "Unsupported or unknown partition: $partition->{name} ($details)";
        }
        if ($excluded->{$partition->{'maj:min'}}) {
            push @reasons, "Referenced partition: $partition->{name}";
        }
    }
    return \@reasons;
}

sub _is_bios_boot_partition {
    my ($self, $disk, $partition) = @_;

    # GRUB stores bootloader data here without a filesystem. Only this exact
    # GPT layout may coexist with scan targets; host-use checks still apply.
    return
        ($disk->{pttype} // '') eq 'gpt'
        && ($partition->{type} // '') eq 'part'
        && lc($partition->{parttype} // '') eq BIOS_BOOT_PARTITION_TYPE
        && !length($partition->{fstype} // '');
}

sub _build_target {
    my ($self, $disk, $filesystem, $disk_reasons, $boot_id, $volume) = @_;

    my @reasons = @$disk_reasons;
    if ($self->_is_bios_boot_partition($disk, $filesystem)) {
        push @reasons, 'BIOS boot partition: bootloader only, not scanned';
    }
    elsif (!$volume && !exists $DRIVER{$filesystem->{fstype} // ''}) {
        push @reasons, 'Unsupported filesystem';
    }

    # Serial/WWN identify the hardware; boot ID and disk sequence distinguish
    # attachments even when /dev names, partition UUIDs, and sizes are reused.
    my $identity = {
        boot_id => $boot_id,
        disk => {map { $_ => $disk->{$_} } qw(name maj:min size serial wwn diskseq pttype)},
        partition =>
            {map { $_ => $filesystem->{$_} } qw(name maj:min size start fstype uuid partuuid)},
    };
    $identity->{volume} = $volume if $volume;
    my $canonical_identity = JSON::PP->new->canonical->encode($identity);
    return {
        %$filesystem,
        ($volume ? (%$volume, partuuid => undef) : ()),
        reasons => \@reasons,
        identity => $identity,
        token => sha256_hex($canonical_identity),
        selectable => @reasons ? 0 : 1,
    };
}

sub resolve {
    my ($self, $token) = @_;
    die 'Invalid target token' unless ($token // '') =~ /\A[0-9a-f]{64}\z/;
    my $host = $self->host_target;
    return $host if $host->{token} eq $token;

    for my $source (@{$self->config->sources}) {
        my $item = eval { $self->directory_target($source, $host->{identity}{boot_id}, 1) };
        return $item if $item && $item->{token} eq $token;
    }
    my (@matches, @peers);
    for my $disk (@{$self->inventory->{disks}}) {
        my @available = grep { $_->{selectable} } @{$disk->{targets}};
        my @selected = grep { $_->{token} eq $token } @available;
        next unless @selected;
        push @matches, @selected;
        @peers = grep { $_->{token} ne $token } @available;
    }
    die 'Disk missing, replaced, busy, unsupported, or no longer identifiable' unless @matches == 1;
    my $target = $matches[0];
    $self->_open_target($_) for ($target, @peers);
    $target->{peers} = \@peers;
    return $target;
}

sub _open_target {
    my ($self, $target) = @_;
    for my $item ($target->{identity}{disk}, $target->{identity}{partition}) {
        die 'Device identity changed'
            unless $self->device_number($item->{name}) eq $item->{'maj:min'};
        sysopen my $handle, $item->{name}, O_RDONLY | O_NONBLOCK or die "Open verified device: $!";

        # Keep the device open throughout mounting. External commands resolve
        # these descriptors instead of a /dev name that hotplug can replace.
        my $descriptor = '/proc/' . $$ . '/fd/' . fileno($handle);
        die 'Opened device identity changed'
            unless $self->device_number($descriptor) eq $item->{'maj:min'};
        push @{$target->{handles}}, $handle;
    }
    $self->verify_sequence($target);
    return $target;
}

sub device_path {
    my ($self, $target, $index) = @_;
    my $handle = $target->{handles}[$index] or die 'Verified device descriptor unavailable';
    return '/proc/' . $$ . '/fd/' . fileno($handle);
}

sub verify_sequence {
    my ($self, $target) = @_;

    # Handle 0 is the whole disk; handle 1 is the selected filesystem. A
    # partition reports its parent disk's sequence, so both must still agree.
    for my $index (0, 1) {
        my $handle = $target->{handles}[$index] or die 'Verified device descriptor unavailable';
        my $actual = $self->_disk_sequence($handle);
        die 'Kernel disk sequence changed' unless $actual eq $target->{identity}{disk}{diskseq};
    }
}

sub _disk_sequence {
    my ($self, $handle) = @_;

    # Query the held descriptor so hotplug cannot redirect this check.
    my $sequence = pack('Q', 0);
    ioctl($handle, BLKGETDISKSEQ, $sequence) or die "Read kernel disk sequence: $!";
    return unpack('Q', $sequence);
}

sub make_readonly {
    my ($self, $target) = @_;

    # Open sibling volumes before the first mount makes the whole disk busy.
    my %seen;
    for my $source ($target, @{$target->{peers} // []}) {
        next if $seen{$source->{identity}{partition}{'maj:min'} // ''}++;
        $self->_set_readonly($source);
    }
    return $self->resolve($target->{token});
}

sub _set_readonly {
    my ($self, $target) = @_;
    $self->verify_sequence($target);
    for my $index (0, 1) {
        my $device = $self->device_path($target, $index);
        $self->command->run(['/usr/sbin/blockdev', '--setro', $device]);
        my $result = $self->command->run(['/usr/sbin/blockdev', '--getro', $device]);
        die "Block read-only verification failed: $device" unless $result =~ /\A1\s*\z/;
    }
}

sub options {
    my ($self, $filesystem) = @_;

    # Read-only alone can still replay a journal or log. Suppress recovery
    # explicitly, without modifying UUIDs or repairing the guest filesystem.
    my $driver = $DRIVER{$filesystem} or die 'Unsupported filesystem';
    return 'ro,nologreplay,nodev,nosuid,noexec' if $driver eq 'btrfs';
    return 'ro,noload,nodev,nosuid,noexec' if $driver eq 'ext4';
    return 'ro,norecovery,nouuid,nodev,nosuid,noexec' if $driver eq 'xfs';
    return 'ro,nodev,nosuid,noexec';
}

sub _check_btrfs {
    my ($self, $target) = @_;
    my $info = $self->command->run(
        ['/usr/bin/btrfs', 'inspect-internal', 'dump-super', $self->device_path($target, 1)]);
    my @ids = $info =~ /^fsid\s+(\S+)$/mg;
    my @counts = $info =~ /^num_devices\s+(\d+)$/mg;
    die 'Expected one matching Btrfs device'
        unless @ids == 1
        && $ids[0] eq $target->{uuid}
        && @counts == 1
        && $counts[0] == 1
        && $info !~ /\bSEEDING\b/;
}

sub _btrfs_root {
    my ($self, $mountpoint, $subvolumes) = @_;
    my $output = $self->command->run(['/usr/bin/btrfs', 'subvolume', 'list', "$mountpoint"]);
    my @roots;
    for my $line (split /\n/, $output) {
        next unless $line =~ /^ID (\d+) gen \d+ top level 5 path ([A-Za-z0-9_.\@+-]+)$/;
        my ($id, $name) = ($1, $2);
        next if $name eq '.' || $name eq '..';
        my $dir = path($mountpoint, $name);
        next if -l $dir || !-d $dir;
        die 'Duplicate Btrfs subvolume' if exists $subvolumes->{$name};
        $subvolumes->{$name} = $id;
        next if -l $dir->child('etc');
        push @roots, $id if -d $dir->child('etc');
    }
    my $etc = path($mountpoint, 'etc');
    push @roots, 5 if !-l $etc && -d $etc;
    die 'Expected a unique Btrfs OS root' unless @roots == 1;
    return $roots[0];
}

sub mount {
    my ($self, $target, $mountpoint) = @_;
    if (my $volume = $target->{identity}{volume}) {
        $target->{handles}[2] = open_volume($target->{handles}[1], $volume);
        $target->{'maj:min'} = $self->device_number($self->device_path($target, 2));
    }
    if ($target->{fstype} eq 'btrfs') {
        $self->_check_btrfs($target);
        $target->{subvolid} = 5;
        $self->_mount_one($target, $mountpoint);
        $target->{subvolumes} = {};
        my $id = $self->_btrfs_root($mountpoint, $target->{subvolumes});
        return if $id == 5;
        $self->_unmount_one($target, $mountpoint);
        $target->{subvolid} = $id;
    }
    $self->_mount_one($target, $mountpoint);
}

sub _mount_one {
    my ($self, $target, $mountpoint) = @_;
    $self->verify_sequence($target);
    my $options = $self->options($target->{fstype});
    $options .= ",subvolid=$target->{subvolid}" if defined $target->{subvolid};
    $self->command->run(
        [
            '/usr/bin/mount', '--no-canonicalize',
            '-t', $DRIVER{$target->{fstype}},
            '-o', $options,
            '--', $self->device_path($target, $target->{identity}{volume} ? 2 : 1),
            "$mountpoint"
        ]
    );
    $self->verify_mount($target, $mountpoint);
}

sub _same_source {
    my ($self, $target, $entry) = @_;
    if ($target->{fstype} eq 'btrfs') {
        return
            $entry->{fstype} eq 'btrfs'
            && $self->device_number($entry->{source}) eq $target->{'maj:min'}
            && grep { $_ eq "subvolid=$target->{subvolid}" } split /,/, $entry->{options};
    }
    return $entry->{number} eq $target->{'maj:min'} && $entry->{root} eq '/';
}

sub verify_mount {
    my ($self, $target, $mountpoint) = @_;

    # A successful mount command does not prove its source or options. Check
    # kernel-reported state before allowing a cataloger to read guest files.
    my @mounts = grep { $_->{target} eq "$mountpoint" } @{$self->mount_table};
    die 'Mount source verification failed'
        unless @mounts == 1
        && $self->_same_source($target, $mounts[0])
        && exists $DRIVER{$target->{fstype}}
        && $mounts[0]{fstype} eq $DRIVER{$target->{fstype}};
    my %actual = map { $_ => 1 } split /,/, $mounts[0]{options};
    for my $required (split /,/, $self->options($target->{fstype})) {

        # The kernel reports ext4 noload as norecovery.
        next
            if $required eq 'nologreplay' && ($actual{'rescue=nologreplay'} || $actual{norecovery});
        next if $required eq 'noload' && $actual{norecovery};
        die "Missing mount safety option: $required" unless $actual{$required};
    }
    $self->verify_sequence($target);
    for my $index (0 .. ($target->{identity}{volume} ? 2 : 1)) {
        my $value = $self->command->run(
            ['/usr/sbin/blockdev', '--getro', $self->device_path($target, $index)]);
        die 'Block device is no longer read-only' unless $value =~ /\A1\s*\z/;
    }
    for my $child (@{$target->{mounted_children} // []}) {
        $self->verify_mount(@$child);
    }
}

sub _matches_spec {
    my ($target, $spec) = @_;
    return 1 if length($target->{uuid} // '') && $spec eq "UUID=$target->{uuid}";
    return 1 if length($target->{partuuid} // '') && $spec eq "PARTUUID=$target->{partuuid}";
    return unless $target->{identity}{volume};
    my $mapper = $target->{name} =~ s/-/--/gr;
    $mapper =~ tr{/}{-};
    return $spec eq "/dev/$target->{name}" || $spec eq "/dev/mapper/$mapper";
}

sub _child_source {
    my ($self, $target, $entry) = @_;
    my ($spec, $type, $options) = @$entry;
    my @matches = grep { _matches_spec($_, $spec) } ($target, @{$target->{peers}});
    die 'Ambiguous filesystem identifier' if @matches > 1;
    my $child = $matches[0] or return;
    return unless $type eq 'auto' || $type eq $child->{fstype};
    return $child if $child != $target && $child->{fstype} ne 'btrfs';
    return unless $child == $target && $target->{subvolumes};

    # Translate the guest path to a previously enumerated ID. Never forward
    # a guest's mount path, helper name or mount options to mount(8).
    my @names = $options =~ m{(?:^|,)subvol=/?([^,]+)}g;
    return unless @names == 1;
    my $id = $target->{subvolumes}{$names[0]} or return;
    return if $id == $target->{subvolid};
    return {
        (map { $_ => $target->{$_} } qw(handles identity maj:min fstype uuid)),
        subvolid => $id,
        token => "subvolume-$id",
    };
}

sub mount_children {
    my ($self, $target, $root, $entries) = @_;
    my %used;
    for my $name (qw(usr var)) {
        my $refs = $entries->{$name} or next;
        die "Ambiguous /$name entry" unless @$refs == 1;
        my $child = $self->_child_source($target, $refs->[0]) or next;
        die "Repeated /$name device" if $used{$child->{token}}++;
        my $dest = path($root, $name);
        die "Unsafe /$name mountpoint"
            if -l $dest
            || !-d $dest
            || grep { $_->{target} eq "$dest" } @{$self->mount_table};
        push @{$target->{mounted_children}}, [$child, $dest];
        if ($child->{subvolid}) {
            $self->_mount_one($child, $dest);
        }
        else {
            $self->mount($child, $dest);
        }
    }
}

sub unmount {
    my ($self, $target, $mountpoint) = @_;
    for my $child (reverse @{$target->{mounted_children} // []}) {
        $self->_unmount_one(@$child);
    }
    $self->_unmount_one($target, $mountpoint);
    for my $source ($target, @{$target->{peers} // []}) {
        delete $source->{handles}[2] if $source->{identity}{volume};
    }
}

sub _unmount_one {
    my ($self, $target, $mountpoint) = @_;

    # Never detach an unexpected filesystem that appeared at our mountpoint.
    # Only a normal unmount followed by absence in mountinfo counts as cleanup.
    my @mounts = grep { $_->{target} eq "$mountpoint" } @{$self->mount_table};
    return unless @mounts;
    die 'Refusing cleanup: unexpected mount source'
        unless @mounts == 1
        && $self->_same_source($target, $mounts[0]);
    $self->command->run(['/usr/bin/umount', '--', "$mountpoint"]);
    die 'Mount remains after umount'
        if grep { $_->{target} eq "$mountpoint" } @{$self->mount_table};
}

1;
