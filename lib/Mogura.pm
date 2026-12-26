package Mogura;
use 5.026;
use strict;
use warnings;
our $VERSION = '0.03';
1;

=head1 NAME

Mogura - Linux disk SBOM and vulnerability inspection

=head1 SYNOPSIS

  mogura server
  sudo /opt/mogura-perl/bin/mogura scanner --server https://mogura.example.com --token-file /etc/mogura/scanner-token

=head1 DESCRIPTION

The server stores jobs and results and serves the web interface. Each scanner
pulls its assigned jobs and runs Syft and Grype on its own Linux host.

=head1 REQUIREMENTS

Both the server and scanner require Linux on x86_64 or aarch64 and a 64-bit
build of Perl 5.26 or later. The scanner reads the mounted host root,
configured directories or an attached copy formatted as ext2, ext3, ext4, XFS,
SquashFS or EROFS, with optional Linux tools adding support for single-device
Btrfs and contiguous linear LVM volumes.
Attached disks must have a hardware serial or WWN and support the Linux
disk sequence ioctl.

=head1 LICENSE

Apache License, Version 2.0.

=cut
