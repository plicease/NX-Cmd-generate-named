package NX::Cmd::restart::named;

use strict;
use warnings;
use 5.010;
use autodie qw( :all );
use NX::Cmd::generate::named;
use Path::Class qw( dir );

sub main {

  system 'nx', 'generate', 'named';
  system 'sudo', '/etc/init.d/bind9', 'stop';
  
  my $slave_dir = dir(join('/', File::HomeDir->my_home, qw( web etc named slave )));
  foreach my $file ($slave_dir->children)
  {
    say "cleaning $file";
    unlink "$file";
  }
  
  system 'sudo', '/etc/init.d/bind9', 'start';

  1;
}

1;

