# Mogura

Inspect a running Linux host, a configured directory or a copy of a Linux disk with Syft and Grype. Both the server and scanner require 64-bit Perl 5.26 or later on x86_64 or aarch64 Linux.

The scanner reads ext2, ext3, ext4, XFS, SquashFS and EROFS. Optional Linux tools add support for single-device Btrfs and contiguous linear LVM volumes. See [supported layouts](docs/operations.md#supported-layouts) for disk identification and mount requirements.

Install the CPAN release and start the server as your regular user.

```sh
cpanm Mogura
mogura server
```

Open [the web interface](http://127.0.0.1:8080), [configure and start a scanner](docs/operations.md#install-and-start-the-scanner), and select a target under its scanner name. Open History to search results, edit tags and notes, or download the original files.

[Build and test](CONTRIBUTING.md) · [Apache-2.0](LICENSE)
