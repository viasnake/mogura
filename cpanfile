requires 'perl', '5.026000';

# Carton installs build requirements before we run Makefile.PL.
on 'build' => sub {
    requires 'CPAN::Meta::YAML', '0.022';
    requires 'ExtUtils::MakeMaker', '7.78';
};

# Runtime dependencies are locked, including transitive modules, by Carton.
requires 'Mojolicious', '9.57';
requires 'IO::Socket::SSL', '2.100';
requires 'YAML::PP', 'v0.43.0';
requires 'DBI', '1.656';
requires 'DBD::SQLite', '1.79';

# The parent distributions also accept older versions without security fixes.
requires 'File::Path', '2.24';
requires 'Module::Load', '0.40';
requires 'Net::SSLeay', '2.00';

# Native JSON decoding for metadata; streaming validation for tool artifacts.
requires 'Cpanel::JSON::XS', '4.87';
requires 'JSON::SL', '1.0.7';

on 'test' => sub {
    requires 'Test::More', '1.302226';

    # Test::Mojo ships with Mojolicious and has no independent version.
    requires 'Test::Mojo';
};

on 'develop' => sub {
    requires 'Perl::Tidy', '20260826';
};
