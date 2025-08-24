package NX::Cmd::generate::named;

use strict;
use warnings;
use 5.012;
use autodie;
use YAML ();
use File::HomeDir;
use NetAddr::IP ();
use Template;
use Template::Stash;
use Path::Class qw( file dir );
use File::ShareDir qw( dist_dir );

# ABSTRACT: DNS configuration script
# VERSION

sub share_dir
{
  state $path;

  unless(defined $path)
  {
    if(defined $NX::Cmd::generate::named::VERSION)
    {
      $path = Path::Class::Dir
        ->new(dist_dir('NX-Cmd-generate-named'));
    }
    else
    {
      $path = Path::Class::File
        ->new(__FILE__)
        ->absolute
        ->dir
        ->parent
        ->parent
        ->parent
        ->parent
        ->subdir('share');
    }
  }
}

sub main
{
  $YAML::UseCode = 1;
  my $config = do {
    local $YAML::UseCode = 1;
    YAML::LoadFile(join('/', File::HomeDir->my_home, qw( web etc named.yml )));
  };

  local $Template::Stash::SCALAR_OPS->{pad} = sub {
    my $scalar = shift;
    my $size = shift;
    sprintf "%-${size}s", $scalar;
  };

  my $output_directory = $config->{options}->{directory} // join('/', File::HomeDir->my_home, qw( web etc named ));

  my $stash = {
    reverse => [],
    domains => [],
    directory => $output_directory,
    forwarders => $config->{options}->{forwarders} // [qw( 8.8.8.8 8.8.4.4 ) ],
    listen_on => $config->{options}->{listen_on} // [],
    allow_recursion => $config->{options}->{allow_recursion} // [],
    allow_transfer => $config->{options}->{allow_transfer} // [],
    contact => $config->{options}->{contact} // 'devnull@wdlabs.com',
    serial => int((time-1302106325)/60),
    acl => $config->{acl} // {},
  };

  foreach my $addr (@{ $config->{reverse} // [] })
  {
    my $reverse = NX::Cmd::generate::named::Reverse->new($addr);
    $reverse->{ns} = $config->{default}->{ns};
    push @{ $stash->{reverse} }, $reverse;
  }

  my $default = $config->{default} // {};

  foreach my $name (sort keys %{ $config->{domain} // [] })
  {
    my $dconfig = $config->{domain}->{$name};
    my $domain = NX::Cmd::generate::named::Domain->new($name, $default, $dconfig);
    push @{ $stash->{domains} }, $domain;

    host_loop:
    foreach my $host (@{ $domain->hosts })
    {
      next unless defined $host->ip;
      foreach my $reverse (@{ $stash->{reverse} })
      {
        if($host->ip->within($reverse->ip))
        {
          next host_loop if $reverse->slave;
          $reverse->add_host($host);
          next host_loop;
        }
      }

      my $reverse = NX::Cmd::generate::named::Reverse->new(join('/', $host->ip->addr, 32));
      $reverse->{ns} = $config->{default}->{ns};
      $reverse->add_host($host);
      push @{ $stash->{reverse} }, $reverse;
    }
  }

  my $tt2 = Template->new({
    INCLUDE_PATH => __PACKAGE__->share_dir->subdir('tmpl')->stringify,
    render_die => 1,
    TEMPLATE_EXTENSION => '.tt2',
  });

  my $process = sub
  {
    my $template_fn = shift;
    my $output_fn = join('/', $output_directory, @_ );
    say "$template_fn => $output_fn";
    $tt2->process($template_fn, $stash, $output_fn) || die $Template::ERROR;
  };

  $process->(qw( options.tt2 options.conf ));
  $process->(qw( local.tt2 local.conf ));

  mkdir join('/', $output_directory, qw( master ))
    unless -d join('/', $output_directory, qw( master ));
  opendir(my $dh, join('/', $output_directory, qw( master )));
  my %zone_files = map { $_ => 1 } grep !/^\./, readdir $dh;
  closedir $dh;

  foreach my $domain (@{ $stash->{domains} })
  {
    next if $domain->slave;
    my $fn = "db." . $domain->name;
    $stash->{domain} = $domain;
    $process->(qw( domain.tt2 master ), $fn);
    delete $stash->{domain};
    delete $zone_files{$fn};
  }

  foreach my $domain (@{ $stash->{reverse} })
  {
    next if $domain->slave;
    my $fn = "db." . $domain->prefix;
    $stash->{domain} = $domain;
    $process->(qw( reverse.tt2 master ), $fn);
    delete $stash->{domain};
    delete $zone_files{$fn};
  }

  foreach my $fn (keys %zone_files)
  {
    my $path = join('/', $output_directory, qw( master ), $fn);
    say "unlink $path";
    unlink $path;
  }

  1;
}

package NX::Cmd::generate::named::Reverse;

sub new
{
  my $ob = shift;
  my $class = ref($ob) || $ob;
  my $arg = shift;
  unless(ref $arg eq 'HASH')
  {
    $arg = { addr => $arg };
  }

  my $self = bless {
    ip => NetAddr::IP->new(split/\//, $arg->{addr}),
    hosts => [],
    ns => [],
    slave => $arg->{slave},
    allow_query => $arg->{allow_query} // [],
  }, $class;
  return $self;
}

sub add_host
{
  my $self = shift;

  die "cannot add host to slave reverse ip table" if $self->slave;

  my %hosts = map { ( $_->ip->addr => $_ ) } @{ $self->{hosts} };

  foreach my $new_host (@_)
  {
    my $old_host = $hosts{$new_host->ip->addr};
    if(defined $old_host)
    {
      if($old_host->prefer && !$new_host->prefer)
      {
        # already using preferred
        #say "already using preferred ", $old_host->name;
      }
      elsif(!$old_host->prefer && $new_host->prefer)
      {
        #say "replace", $new_host->name;
        $hosts{$new_host->ip->addr} = $new_host;
      }
      else
      {
        die "ip address ", $new_host->ip, " used for both ", $new_host->full_hostname, " and ", $old_host->full_hostname;
      }
    }
    else
    {
      #say "new ", $new_host->name unless $new_host->name =~ /^dyn/;
      $hosts{$new_host->ip->addr} = $new_host;
    }
  }

  @{ $self->{hosts} } = sort { $a->ip <=> $b->ip } values %hosts;
}

sub backwards_ip
{
  join '.', reverse split /\./, shift->ip->addr;
}

sub prefix
{
  my $self = shift;
  my $prefix = $self->ip->prefix;
  $prefix =~ s/\.$//;
  return $prefix;
}

sub backwards_prefix
{
  join '.', reverse split /\./, shift->prefix;
}

sub name
{
  return join('.', (reverse split /\./, shift->prefix), qw( in-addr arpa ));
}

sub ip { shift->{ip} }
sub hosts { shift->{hosts} }
sub ns { shift->{ns} }

sub slave {
  my $self = shift;
  return unless defined $self->{slave};
  my @list = ref($self->{slave}) eq 'ARRAY' ? @{ $self->{slave} } : ($self->{slave});
  join '; ', @list;
}

sub allow_query { shift->{allow_query} }

package NX::Cmd::generate::named::Domain;

sub new
{
  my $ob = shift;
  my $class = ref($ob) || $ob;
  my $self = bless { name => shift, ns => [], mx => [], txt => [] }, $class;

  my %host;

  foreach my $arg (@_)
  {
    die $self->name, ":arg is not a hash" unless ref $arg eq 'HASH';
    $self->{ns} = $arg->{ns} if defined $arg->{ns};
    $self->{mx} = $arg->{mx} if defined $arg->{mx};
    $self->{txt} = $arg->{txt} if defined $arg->{txt};
    $self->{xmpp} = $arg->{xmpp} if defined $arg->{xmpp};
    $self->{slave} = $arg->{slave} if defined $arg->{slave};
    $self->{allow_query} = $arg->{allow_query} // [];
    $self->{file} = $arg->{file} if defined $arg->{file};
    if(defined $arg->{host})
    {
      while(my($name,$addr) = each %{ $arg->{host} })
      {
        die $self->name, ": $name appears twice!" if defined $host{$name};
        $host{$name} = $addr;
      }
    }
    if(defined $arg->{host_hook})
    {
      my %h = $arg->{host_hook}->($self);
      while(my($name,$addr) = each %h)
      {
        die $self->name, ": $name appears twice!" if defined $host{name};
        $host{$name} = $addr;
      }
    }
  }

  my @hosts;

  while(my($name,$addr) = each %host)
  {
    my $host = NX::Cmd::generate::named::Host->new($name, $addr);
    $host->{domain} = $self->name;
    $host->{name} = $self->name . '.'
      if $host->name eq '+';
    push @hosts, $host;
  }

  #@hosts = sort { $a->ip <=> $b->ip } @hosts;

  $self->{hosts} = \@hosts;

  return $self;
}

sub name { shift->{name} }
sub ns { shift->{ns} }
sub mx { shift->{mx} }
sub txt { shift->{txt} }
sub xmpp { shift->{xmpp} }
sub hosts { [sort { $a->name cmp $b->name } @{ shift->{hosts} } ] }

sub slave {
  my $self = shift;
  return unless defined $self->{slave};
  my @list = ref($self->{slave}) eq 'ARRAY' ? @{ $self->{slave} } : ($self->{slave});
  join '; ', @list;
}

sub allow_query { shift->{allow_query} }

sub file
{
  my($self) = @_;
  return unless $self->{file};
  Path::Class::File->new(
    File::HomeDir->my_home, qw( web etc ), "named." . $self->{file},
  );
}

package NX::Cmd::generate::named::Host;

sub new
{
  my $ob = shift;
  my $class = ref($ob) || $ob;
  my $self = bless { name => shift, prefer => 0 }, $class;
  my @addresses = split /\s+/, shift;
  if($addresses[0] =~ /^(?<prefer>\+?)(?<ip>\d+\.\d+\.\d+\.\d+)$/)
  {
    shift @addresses;
    $self->{prefer} = 1 if $+{prefer} eq '+';
    $self->{ip} = NetAddr::IP->new($+{ip});
    $self->{cname_self} = \@addresses;
  }
  elsif(@addresses > 1)
  {
    die $self->name, ": if a host has more than address, the first must be an ip";
  }
  else
  {
    $self->{cname_ptr} = shift @addresses;
  }
  return $self;
}

sub backwards_ip
{
  join '.', reverse split /\./, shift->ip->addr;
}

sub full_hostname
{
  my $self = shift;
  return $self->name if $self->name =~ /\.$/;
  return join '.', $self->name, $self->domain, '';
}

sub name { shift->{name} }
sub ip { shift->{ip} }
sub cname_self { shift->{cname_self} }
sub cname_ptr { shift->{cname_ptr} }
sub domain { shift->{domain} }
sub prefer { shift->{prefer} }

1;
