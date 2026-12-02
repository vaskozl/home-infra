#!/usr/bin/env perl
# Withdraws packages from the apk repo: those whose origin matches no ORIGIN
# built for that arch, those a newer build of their origin no longer
# produces, and those older than the newest --keep versions of their name.
# ORIGINs come from the arguments and --origins-file, one per line; ORIGIN
# may contain *, and without :ARCH it is built for every --arch.
use strict;
use warnings;
use File::Basename qw(basename);
use File::Temp qw(tempdir);
use Getopt::Long qw(GetOptions);
use POSIX qw(_exit);

my %opt = (
  repo          => '/apks',
  arch          => [],
  keep          => 3,
  'min-built'   => 50,
  'signing-key' => '/keys/melange.rsa',
  wolfictl      => 'wolfictl',
  settle        => 60,
);
GetOptions(\%opt, 'repo=s', 'arch=s@', 'keep=i', 'min-built=i', 'dry-run', 'signing-key=s',
  'wolfictl=s', 'settle=i', 'origins-file=s', 'help')
  or usage(2);
usage(0) if $opt{help};

sub usage {
  print STDERR <<"USAGE";
usage: $0 [--dry-run] [--repo DIR] [--arch ARCH]... [--keep N] [--min-built N]
       [--signing-key FILE] [--wolfictl PATH] [--settle SECONDS] [--origins-file FILE]
       [ORIGIN[:ARCH,...]...]
USAGE
  exit $_[0];
}

my @arches = @{ $opt{arch} } ? @{ $opt{arch} } : qw(x86_64 aarch64);
my $keep   = $opt{keep};
my $dry    = $opt{'dry-run'};
die "--keep must be >= 1\n" if $keep < 1;
my @origins = @ARGV;
if (defined $opt{'origins-file'}) {
  open my $fh, '<', $opt{'origins-file'} or die "$opt{'origins-file'}: $!\n";
  push @origins, map { /(\S+)/ ? $1 : () } <$fh>;
}
die "only ${\ scalar @origins} built origins given, expected >= $opt{'min-built'}: aborting\n"
  if @origins < $opt{'min-built'};
die "signing key $opt{'signing-key'} not readable\n" unless $dry || -r $opt{'signing-key'};

my %suffix = (alpha => -4, beta => -3, pre => -2, rc => -1, cvs => 1, svn => 2, git => 3, hg => 4, p => 5);

my @built = map {
  my ($origin, $arch) = split /:/, $_, 2;
  my $re = join '.*', map { quotemeta } split /\*/, $origin, -1;
  [qr/^$re$/, $arch ? [split /,/, $arch] : \@arches];
} @origins;
printf "%d built origins, keeping newest %d versions%s\n", scalar @built, $keep, $dry ? ', dry run' : '';

my $failed = 0;
for my $arch (@arches) {
  my $dir   = "$opt{repo}/$arch";
  my $index = "$dir/APKINDEX.tar.gz";
  unless (-f $index) { print "$arch: no $index, skipping\n"; next }

  my $before = fingerprint($index);
  my @pkgs   = read_index($index);
  my @plan   = plan($arch, @pkgs);
  my $verb   = $dry ? 'would withdraw' : 'withdrawing';
  my $bytes  = 0;
  for (@plan) {
    my ($p, $why) = @$_;
    $bytes += $p->{S} // 0;
    print "$arch: $verb $p->{P}-$p->{V}.apk: $why\n";
  }
  printf "%s: %s %d of %d packages, %.1f MiB\n", $arch, $verb, scalar @plan, scalar @pkgs, $bytes / 2**20;
  next if $dry || !@plan;

  eval { withdraw($arch, $dir, $before, scalar @pkgs, map { "$_->[0]{P}-$_->[0]{V}" } @plan); 1 }
    or do { print STDERR "$arch: $@"; $failed = 1 };
}
exit $failed;

sub plan {
  my ($arch, @pkgs) = @_;
  my (%by_name, @withdraw);
  for my $p (@pkgs) {
    my $origin = $p->{o} // $p->{P};
    if (!is_built($origin, $arch)) {
      push @withdraw, [$p, "origin $origin not built for $arch"];
    } else {
      push @{ $by_name{ $p->{P} } }, $p;
    }
  }
  # A subpackage dropped from a yaml keeps its origin, so it is stale once the
  # origin's newest build no longer produces it.
  my %newest;
  for (map { @$_ } values %by_name) {
    my $o = $_->{o} // $_->{P};
    $newest{$o} = $_->{V} if !defined $newest{$o} || vercmp($_->{V}, $newest{$o}) > 0;
  }
  for my $name (sort keys %by_name) {
    my @v = sort { vercmp($b->{V}, $a->{V}) } @{ $by_name{$name} };
    my $o = $v[0]{o} // $name;
    if (vercmp($v[0]{V}, $newest{$o}) != 0) {
      push @withdraw, map { [$_, "not in newest $o build ($newest{$o})"] } @v;
    } else {
      push @withdraw, map { [$_, "older than newest $keep ($v[0]{V})"] } @v[$keep .. $#v];
    }
  }
  return sort { $a->[0]{P} cmp $b->[0]{P} || vercmp($b->[0]{V}, $a->[0]{V}) } @withdraw;
}

# Writes a re-signed index without @gone next to the live one and renames it
# into place. The packages CI rewrites the index on the same volume without a
# lock, so the swap is skipped if the index changed since it was read, and
# .apk files are only deleted if their entries are still absent after
# --settle seconds (a build that read the old index may have put them back).
sub withdraw {
  my ($arch, $dir, $before, $count, @gone) = @_;
  my $index = "$dir/APKINDEX.tar.gz";
  my $new   = "$index.new";
  my $tmp   = tempdir(CLEANUP => 1);
  my $list  = "$tmp/withdraw";
  open my $fh, '>', $list or die "$list: $!\n";
  print $fh "$_\n" for @gone;
  close $fh or die "$list: $!\n";

  my $ok = eval {
    run_wolfictl($index, $new, $list);
    my %left = map { ("$_->{P}-$_->{V}" => 1) } read_index($new);
    my @kept = grep { $left{$_} } @gone;
    die "new index still has @kept\n" if @kept;
    die "new index has ", scalar keys %left, " packages, expected ", $count - @gone, "\n"
      if keys %left != $count - @gone;
    my $sig = '.SIGN.RSA256.' . basename($opt{'signing-key'}) . '.pub';
    die "new index is not signed with $sig\n" unless grep { $_ eq $sig } tar_list($new);
    die "index changed while pruning, retrying next run\n" if fingerprint($index) ne $before;
    chmod 0644, $new or die "chmod $new: $!\n";
    unlink "$index.bak";
    link $index, "$index.bak" or die "backing up $index: $!\n";
    rename $new, $index or die "renaming $new: $!\n";
    1;
  };
  unless ($ok) { unlink $new; die $@ }
  print "$arch: swapped index, ", scalar @gone, " packages withdrawn\n";

  sleep $opt{settle};
  my %back = map { ("$_->{P}-$_->{V}" => 1) } read_index($index);
  my @delete = grep { !$back{$_} } @gone;
  printf STDERR "%s: %d withdrawn packages are back in the index, keeping their files\n", $arch, @gone - @delete
    if @delete < @gone;
  my ($deleted, $freed) = (0, 0);
  for (@delete) {
    my $size = -s "$dir/$_.apk" // 0;
    if (unlink "$dir/$_.apk") { $deleted++; $freed += $size }
    else                      { print STDERR "$arch: deleting $_.apk: $!\n" }
  }
  printf "%s: deleted %d of %d files, freed %.1f MiB\n", $arch, $deleted, scalar @delete, $freed / 2**20;
}

sub run_wolfictl {
  my ($index, $new, $list) = @_;
  my $pid = fork // die "fork: $!\n";
  if (!$pid) {
    # Not die: that would unwind into the caller's eval in the child.
    open(STDIN, '<', $index) && open(STDOUT, '>', $new)
      && exec $opt{wolfictl}, 'withdraw', '--signing-key', $opt{'signing-key'}, '--packages-file', $list;
    print STDERR "running $opt{wolfictl}: $!\n";
    _exit(127);
  }
  waitpid $pid, 0;
  die "wolfictl withdraw failed: exit ", $? >> 8, "\n" if $?;
}

sub fingerprint {
  my @s = stat $_[0] or die "$_[0]: $!\n";
  return join ':', @s[1, 7, 9];
}

sub tar_list {
  my ($file) = @_;
  open my $fh, '-|', 'tar', '-tzf', $file or die "$file: $!\n";
  chomp(my @names = <$fh>);
  close $fh or die "listing $file failed\n";
  return @names;
}

sub is_built {
  my ($origin, $arch) = @_;
  for (@built) {
    my ($re, $arches) = @$_;
    return 1 if $origin =~ $re && grep { $_ eq $arch } @$arches;
  }
  return 0;
}

sub read_index {
  my ($file) = @_;
  open my $fh, '-|', 'tar', '-xzOf', $file, 'APKINDEX' or die "$file: $!\n";
  local $/ = '';
  my @pkgs;
  while (my $rec = <$fh>) {
    my %p = $rec =~ /^(\w):(.*)$/mg;
    push @pkgs, \%p if $p{P} && defined $p{V};
  }
  close $fh or die "reading $file failed\n";
  return @pkgs;
}

# apk version comparison: dotted numbers, optional letter, _suffixes
# (pre-release ones sort before the bare version), optional ~hash, -rN.
sub vparse {
  my ($v) = @_;
  my $rev = $v =~ s/-r(\d+)$// ? $1 : 0;
  $v =~ s/~[0-9a-f]+$//;
  my ($nums, $letter, $sufs) = $v =~ /^(\d+(?:\.\d+)*)([a-z]?)((?:_[a-z]+\d*)*)$/
    or return;
  my @sufs = map { /^([a-z]+)(\d*)$/; [$suffix{$1} // 0, $2 || 0] } grep { length } split /_/, $sufs;
  return ([split /\./, $nums], $letter, \@sufs, $rev);
}

sub vercmp {
  my ($x, $y) = @_;
  my @a = vparse($x);
  my @b = vparse($y);
  return $x cmp $y unless @a && @b;
  my ($na, $nb) = ($a[0], $b[0]);
  my $c;
  for my $i (0 .. ($#$na < $#$nb ? $#$na : $#$nb)) {
    $c = $na->[$i] <=> $nb->[$i] and return $c;
  }
  $c = @$na <=> @$nb || $a[1] cmp $b[1] and return $c;
  my ($sa, $sb) = ($a[2], $b[2]);
  for my $i (0 .. ($#$sa > $#$sb ? $#$sa : $#$sb)) {
    my $p = $sa->[$i] // [0, 0];
    my $q = $sb->[$i] // [0, 0];
    $c = $p->[0] <=> $q->[0] || $p->[1] <=> $q->[1] and return $c;
  }
  return $a[3] <=> $b[3];
}
