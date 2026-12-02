#!/usr/bin/env perl
# Usage: apks-prune.pl ORIGIN[:ARCH,...]...
#
# Lists the packages in the apk repo that would be withdrawn: those whose
# origin matches no ORIGIN built for that arch, and those older than the
# newest $KEEP versions of the same package name. ORIGIN may contain * and
# without :ARCH means every arch.
# Dry-run only: nothing on the repo volume is modified.
use strict;
use warnings;

my $repo   = $ENV{APK_REPO}     // '/apks';
my @arches = split ' ', ($ENV{ARCHES} // 'x86_64 aarch64');
my $keep   = $ENV{KEEP}         // 3;
my $min    = $ENV{MIN_PACKAGES} // 50;
die "KEEP must be >= 1\n" unless $keep =~ /^\d+$/ && $keep >= 1;
die "only ${\ scalar @ARGV} built origins given, expected >= $min: aborting\n" if @ARGV < $min;

my %suffix = (alpha => -4, beta => -3, pre => -2, rc => -1, cvs => 1, svn => 2, git => 3, hg => 4, p => 5);

my @built = map {
  my ($origin, $arch) = split /:/, $_, 2;
  my $re = join '.*', map { quotemeta } split /\*/, $origin, -1;
  [qr/^$re$/, $arch ? [split /,/, $arch] : \@arches];
} @ARGV;
printf "%d built origins, keeping newest %d versions\n", scalar @built, $keep;

for my $arch (@arches) {
  my $index = "$repo/$arch/APKINDEX.tar.gz";
  unless (-f $index) { print "$arch: no $index, skipping\n"; next }

  my (%by_name, @withdraw);
  for my $p (read_index($index)) {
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

  my $bytes = 0;
  for (sort { $a->[0]{P} cmp $b->[0]{P} || vercmp($b->[0]{V}, $a->[0]{V}) } @withdraw) {
    my ($p, $why) = @$_;
    $bytes += $p->{S} // 0;
    print "$arch: would withdraw $p->{P}-$p->{V}.apk: $why\n";
  }
  printf "%s: would withdraw %d packages, %.1f MiB\n", $arch, scalar @withdraw, $bytes / 2**20;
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
