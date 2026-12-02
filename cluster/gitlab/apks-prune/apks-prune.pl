#!/usr/bin/env perl
# Lists the packages in the apk repo that would be withdrawn: those whose
# origin is no longer built for that arch by doudous/packages, and those
# older than the newest $KEEP versions of the same package name.
# Dry-run only: nothing on the repo volume is modified.
use strict;
use warnings;
use File::Temp qw(tempdir);
use Mojo::UserAgent;

my $repo    = $ENV{APK_REPO}     // '/apks';
my @arches  = split ' ', ($ENV{ARCHES} // 'x86_64 aarch64');
my $keep    = $ENV{KEEP}         // 3;
my $min     = $ENV{MIN_PACKAGES} // 50;
my $project = $ENV{PROJECT}      // 'doudous/packages';
my $ref     = $ENV{REF}          // 'main';
my $host    = $ENV{GITLAB_HOST}  or die "GITLAB_HOST not set\n";
my $token   = $ENV{GITLAB_TOKEN} or die "GITLAB_TOKEN not set\n";
die "KEEP must be >= 1\n" unless $keep =~ /^\d+$/ && $keep >= 1;

my %suffix = (alpha => -4, beta => -3, pre => -2, rc => -1, cvs => 1, svn => 2, git => 3, hg => 4, p => 5);

my @built = built_origins();
my $n = @built;
die "only $n package yamls in $project\@$ref, expected >= $min: aborting\n" if $n < $min;
print "$n package yamls in $project\@$ref, keeping newest $keep versions\n";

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
  for my $name (sort keys %by_name) {
    my @v = sort { vercmp($b->{V}, $a->{V}) } @{ $by_name{$name} };
    push @withdraw, map { [$_, "older than newest $keep ($v[0]{V})"] } @v[$keep .. $#v];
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
    my ($origins, $arches) = @$_;
    return 1 if (grep { $_ eq $arch } @$arches) && grep { $origin =~ $_ } @$origins;
  }
  return 0;
}

# Returns, per package yaml, the origins it produces (package.name, plus
# subpackage names: melange gives ranged subpackages their own name as
# origin) as anchored patterns with the arches they are built for.
sub built_origins {
  my $dir = tempdir(CLEANUP => 1);
  (my $id = $project) =~ s{/}{%2F}g;
  my $res = Mojo::UserAgent->new(max_redirects => 3, inactivity_timeout => 60)
    ->get("$host/api/v4/projects/$id/repository/archive.tar.gz?sha=$ref" => {'PRIVATE-TOKEN' => $token})
    ->result;
  die "fetching $project archive: ", $res->code, "\n" unless $res->is_success;
  $res->save_to("$dir/src.tar.gz");
  system('tar', '-xzf', "$dir/src.tar.gz", '-C', $dir) == 0 or die "extracting $project archive failed\n";

  my @built;
  for my $file (glob "$dir/*/*.yaml") {
    my ($arch, @origins) = parse_package($file) or next;
    push @built, [\@origins, @$arch ? $arch : [@arches]];
  }
  return @built;
}

# Reads package.name, package.target-architecture, vars, var-transforms and
# subpackage names without a YAML parser: melange yamls keep them as plain
# scalars at fixed indents under their top-level keys.
sub parse_package {
  my ($file) = @_;
  open my $fh, '<', $file or die "$file: $!\n";
  my ($top, $list, $name, @arch, %vars, @subs, @transforms) = ('');
  while (<$fh>) {
    next if /^\s*#/ || !/\S/;
    s/\s+#.*//;
    if (/^([\w-]+):/) { ($top, $list) = ($1, 0); next }
    if ($top eq 'package') {
      if (/^  name:\s*(.*?)\s*$/) {
        $name = unquote($1);
        $list = 0;
      } elsif (/^  target-architecture:\s*(.*?)\s*$/) {
        my $v = $1;
        $list = $v eq '';
        push @arch, map { unquote($_) } split /\s*,\s*/, $1 if $v =~ /^\[\s*(.*?)\s*\]$/;
      } elsif (/^  \S/) {
        $list = 0;
      } elsif ($list && /^\s+-\s*(\S+)/) {
        push @arch, unquote($1);
      }
    } elsif ($top eq 'vars' && /^  ([\w-]+):\s*(.*?)\s*$/) {
      $vars{$1} = unquote($2);
    } elsif ($top eq 'var-transforms' && /^  (?:- |  )(from|match|replace|to):\s*(.*?)\s*$/) {
      push @transforms, {} if $1 eq 'from' || !@transforms;
      $transforms[-1]{$1} = unquote($2);
    } elsif ($top eq 'subpackages' && /^(?:  - |    )name:\s*(.*?)\s*$/) {
      push @subs, unquote($1);
    }
  }
  return unless $name;

  my $expand = sub {
    my ($t) = @_;
    $t =~ s/\$\{\{\s*vars\.([\w-]+)\s*\}\}/$vars{$1} \/\/ $&/ge;
    return $t =~ s/\$\{\{\s*package\.name\s*\}\}/$name/gr;
  };
  for my $x (@transforms) {
    next unless defined $x->{to} && defined $x->{match};
    my $v = $expand->($x->{from} // '');
    my $replace = $x->{replace} // '';
    $v =~ s/$x->{match}/my @c = @{^CAPTURE}; $replace =~ s{\$(\d+)}{$c[$1 - 1] \/\/ ''}ger/e;
    $vars{ $x->{to} } = $v;
  }

  my @origins = (qr/^\Q$name\E$/);
  for my $t (map { $expand->($_) } @subs) {
    if ($t =~ /^\$\{\{/) { warn "$file: skipping subpackage $t\n"; next }
    my $re = join '.+', map { quotemeta } split /\$\{\{.*?\}\}/, $t, -1;
    push @origins, qr/^$re$/;
  }
  return (\@arch, @origins);
}

sub unquote { $_[0] =~ s/^(["'])(.*)\1$/$2/r }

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
