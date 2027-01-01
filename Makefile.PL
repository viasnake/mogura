use strict;
use warnings;
use Config;

BEGIN {
    # CPAN::Reporter uses this diagnostic to grade unsupported platforms as NA.
    die "OS unsupported: Mogura requires Linux (found $^O)\n" unless $^O eq 'linux';
    die "OS unsupported: Mogura requires Linux x86_64 or aarch64 (found $Config{archname})\n"
        unless $Config{archname} =~ /\A(?:x86_64|aarch64)(?:-|\z)/;
    die "OS unsupported: Mogura requires a 64-bit Perl build\n"
        unless $Config{ptrsize} == 8 && $Config{ivsize} == 8;
}

use ExtUtils::MakeMaker;
use File::Find qw(find);

# Install assets beside the modules so relocatable/local::lib installs work
# without a writable source checkout or a separate asset installer.
my %files;
find(
    sub {
        return unless -f $_;
        my $source = $File::Find::name;
        (my $target = $source) =~ s{^lib/}{};
        $files{$source} = "\$(INST_LIB)/$target";
    },
    'lib'
);
WriteMakefile(
    NAME => 'Mogura',
    VERSION_FROM => 'lib/Mogura.pm',
    ABSTRACT => 'Read-only Linux disk SBOM and vulnerability inspection with a web UI',
    AUTHOR => 'Takuya Oshima <admin@viasnake.com>',
    LICENSE => 'apache_2_0',
    MIN_PERL_VERSION => '5.026000',
    CONFIGURE_REQUIRES => {'CPAN::Meta::YAML' => '0.022', 'ExtUtils::MakeMaker' => '7.78'},
    PREREQ_PM => {
        'Mojolicious' => '9.57',
        'IO::Socket::SSL' => '2.100',
        'YAML::PP' => 'v0.43.0',
        'DBI' => '1.656',
        'DBD::SQLite' => '1.79',
        'File::Path' => '2.24',
        'Module::Load' => '0.40',
        'Net::SSLeay' => '2.00',
        'Cpanel::JSON::XS' => '4.87',
        'JSON::SL' => '1.0.7',
    },
    TEST_REQUIRES => {'Test::More' => '1.302226', 'Test::Mojo' => 0},
    EXE_FILES => ['script/mogura'],
    PM => \%files,
    META_MERGE => {
        'meta-spec' => {version => 2},
        resources => {
            repository => {
                type => 'git',
                url => 'https://github.com/viasnake/mogura.git',
                web => 'https://github.com/viasnake/mogura'
            },
            bugtracker => {web => 'https://github.com/viasnake/mogura/issues'},
        },
        prereqs => {develop => {requires => {'Perl::Tidy' => '20260826'}}},
    },
);
