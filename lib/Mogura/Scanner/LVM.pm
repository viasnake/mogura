package Mogura::Scanner::LVM;
use Mojo::Base -strict;
use Mojo::JSON qw(decode_json);
use Fcntl qw(O_RDONLY O_NONBLOCK);
use Exporter 'import';
our @EXPORT_OK = qw(logical_volumes open_volume);

# Read only the selected PV. Never import a VG or activate guest names in
# the scanner's device-mapper namespace. A linear LV in one extent range
# is a bounded byte range on the verified physical volume.
sub logical_volumes {
    my ($command, $pv) = @_;
    my $fields = join ',', qw(pv_uuid vg_uuid vg_name pv_count pe_start vg_extent_size
        pvseg_start pvseg_size lv_name lv_uuid lv_size segtype seg_count lv_attr);
    my $json = $command->run(
        [
            '/usr/sbin/pvs', '--readonly', '--devices', $pv->{name},
            '--segments', '--units', 'b', '--nosuffix',
            '--reportformat', 'json', '-o', $fields
        ]
    );
    my $rows = decode_json($json)->{report}[0]{pvseg};
    die 'Missing LVM metadata' unless ref $rows eq 'ARRAY' && @$rows;
    my @volumes;
    for my $row (@$rows) {
        die 'Expected a single physical volume'
            unless $row->{pv_count} eq '1'
            && length($pv->{uuid} // '')
            && $row->{pv_uuid} eq $pv->{uuid};
        next if $row->{segtype} eq 'free';
        die 'Only contiguous linear LVs are supported'
            unless $row->{segtype} eq 'linear'
            && $row->{seg_count} eq '1'
            && $row->{lv_attr} =~ /^-/;
        for my $field (qw(pe_start vg_extent_size pvseg_start pvseg_size lv_size)) {
            die 'Invalid LVM extent' unless $row->{$field} =~ /\A[0-9]{1,18}\z/;
        }
        my $offset = $row->{pe_start} + $row->{vg_extent_size} * $row->{pvseg_start};
        my $size = $row->{vg_extent_size} * $row->{pvseg_size};
        die 'Invalid LVM range'
            unless $size
            && $offset
            && $size == $row->{lv_size}
            && $offset + $size <= $pv->{size}
            && !($size % 512 || $offset % 512);
        my $probe = $command->run(
            ['/usr/sbin/blkid', '-p', '-O', "$offset", '-S', "$size", '-o', 'export', $pv->{name}]);
        my %fs = $probe =~ /^(TYPE|UUID)=(\S+)$/mg;
        next if ($fs{TYPE} // '') eq 'swap';
        die 'Unsupported logical volume filesystem'
            unless ($fs{TYPE} // '') =~ /\A(?:ext[234]|xfs|squashfs|erofs)\z/;
        push @volumes,
            {
            name => "$row->{vg_name}/$row->{lv_name}",
            size => $size,
            offset => $offset,
            fstype => $fs{TYPE},
            uuid => $fs{UUID},
            lv_uuid => $row->{lv_uuid},
            vg_uuid => $row->{vg_uuid},
            };
    }
    die 'No supported logical volumes' unless @volumes;
    return @volumes;
}

# linux/loop.h. LOOP_CONFIGURE atomically attaches the held PV descriptor
# with READ_ONLY and AUTOCLEAR. Closing the last reference removes the map,
# including after an interrupted scan. Never detach a pre-existing loop.
use constant LOOP_CTL_GET_FREE => 0x4c82;
use constant LOOP_CONFIGURE => 0x4c0a;
use constant LOOP_GET_STATUS64 => 0x4c05;
use constant LOOP_FLAGS => 1 | 4;

sub open_volume {
    my ($pv, $volume) = @_;
    sysopen my $control, '/dev/loop-control', O_RDONLY or die "Open loop control: $!";
    my $index = ioctl($control, LOOP_CTL_GET_FREE, 0);
    die "Allocate loop: $!" unless defined $index;
    my $name = '/dev/loop' . int($index);
    sysopen my $loop, $name, O_RDONLY | O_NONBLOCK or die "Open loop: $!";
    my $config =
        pack('L x28 Q Q x12 L x240', fileno($pv), $volume->{offset}, $volume->{size}, LOOP_FLAGS);
    ioctl($loop, LOOP_CONFIGURE, $config) or die "Configure read-only loop: $!";
    my $status = "\0" x 232;
    ioctl($loop, LOOP_GET_STATUS64, $status) or die "Read loop status: $!";
    my ($backing, $offset, $size, $flags) = unpack('x16 Q Q Q x12 L', $status);
    die 'Loop verification failed'
        unless $backing == (stat $pv)[6]
        && $offset == $volume->{offset}
        && $size == $volume->{size}
        && ($flags & LOOP_FLAGS) == LOOP_FLAGS;
    return $loop;
}

1;
