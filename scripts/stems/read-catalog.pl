#!/usr/bin/env perl
#
# Print what this version of Home Rec offers for download, as its source says.
#
#   perl scripts/stems/read-catalog.pl HomeRec/HomeRec/Stems/ModelCatalog.swift
#
# One line for each model pinned in `ModelCatalog.shipped`, and one for each id it
# withdraws, with a tab between the parts:
#
#   entry      ID  VERSION  ADDRESS  BYTES  SHA-256
#   withdrawn  ID
#
#   perl scripts/stems/read-catalog.pl --shipped HomeRec/HomeRecTests/Stems/ShippedModels.swift
#
# The same for `ShippedModels.all`, what released versions have offered, with one
# line for each value:
#
#   shipped    ID@VERSION  LABEL  VALUE
#
# With - for the path it reads standard input.
#
# For the shell checks, which have no Swift compiler (check-docs.sh also runs on
# Linux). It reads one way of writing the catalog: everything in place, in plain
# values. Anything else is an error, never a guess, so that a check that uses this
# can't pass on a catalog it didn't understand. Exit status: 0 read, 1 not, with
# the reason on stderr.

use strict;
use warnings;

my $wants_shipped = @ARGV && $ARGV[0] eq '--shipped' && shift @ARGV;
my ($path) = @ARGV;
sub refuse { print STDERR "$_[0]\n"; exit 1 }

refuse("usage: read-catalog.pl path/to/ModelCatalog.swift, or --shipped path/to/ShippedModels.swift") unless @ARGV == 1;
my $file = \*STDIN;
$path eq '-' or open($file, '<', $path) or refuse("$path is missing");
my $source = do { local $/; <$file> };

# A string, whose brackets, commas and slashes mean nothing here.
my $string = qr/"(?:[^"\\\n]|\\.)*"/;

# Comments go; strings stay as they are.
$source =~ s{($string)|//[^\n]*|/\*.*?\*/}{defined $1 ? $1 : ' '}gse;

# parts(TEXT): TEXT cut at the commas that are not inside brackets or a string.
sub parts {
  my ($text) = @_;
  my ($depth, $part, @parts) = (0, '');
  while ($text =~ /\G($string|.)/gs) {
    my $piece = $1;
    $depth++ if $piece =~ /^[(\[{]$/;
    $depth-- if $piece =~ /^[)\]}]$/;
    if ($piece eq ',' && $depth == 0) { push @parts, $part; $part = '' }
    else { $part .= $piece }
  }
  push @parts, $part;
  s/^\s+|\s+$//g for @parts;
  pop @parts if $parts[-1] eq '';   # Nothing at all, or a comma after the last.
  return @parts;
}

# arguments(TEXT): the labelled arguments of a call, by label.
sub arguments {
  my %arguments;
  for (parts($_[0])) {
    /^(\w+)\s*:\s*(.+)$/s or refuse("\"$_\" is not a labelled argument");
    $arguments{$1} = $2;
  }
  return %arguments;
}

# list(LABEL, TEXT): the elements of an array written in place.
sub list {
  my ($label, $text) = @_;
  $text =~ /^\[(.*)\]$/s or refuse("$label is not a list written in place, as in $label: []");
  return parts($1);
}

if ($wants_shipped) {
  my $starts = () = $source =~ /\bstatic let all\b/g;
  refuse("found $starts lines with \"static let all\", not 1") unless $starts == 1;
  $source =~ /\bstatic let all\s*:\s*\[ShippedModel\]\s*=\s*(\[(?:$string|[^\[\]"]|(?1))*\])/
    or refuse("\"static let all: [ShippedModel]\" is not followed by = [...]");
  my @lines;
  for my $model (list('all', $1)) {
    $model =~ /^(?:ShippedModel|\.init)\s*\((.*)\)$/s
      or refuse("\"$model\" is not ShippedModel(...); write each line in place");
    my %model = arguments($1);
    for my $label (keys %model) {
      for ($model{$label}) {
        if (/^$string$/ && !/\t/) { $_ = substr($_, 1, -1) }
        elsif (/^[0-9][0-9_]*$/) { tr/_//d }
        else { refuse("a shipped model's $label is not a plain text or number") }
      }
    }
    defined $model{$_} or refuse("a shipped model has no $_") for qw(id version);
    push @lines, map { "shipped\t$model{id}\@$model{version}\t$_\t$model{$_}" } sort keys %model;
  }
  print "$_\n" for @lines;
  exit 0;
}

my $starts = () = $source =~ /\bstatic let shipped\b/g;
refuse("found $starts lines with \"static let shipped\", not 1") unless $starts == 1;
$source =~ /\bstatic let shipped\s*(?::\s*ModelCatalog\s*)?=\s*(?:ModelCatalog|\.init)\s*(\((?:$string|[^()"]|(?1))*\))/
  or refuse("\"static let shipped\" is not followed by = ModelCatalog(…)");
my %catalog = arguments(substr($1, 1, -1));
refuse("shipped has no entries: argument") unless defined $catalog{entries};

my @lines;
for my $entry (list('entries', $catalog{entries})) {
  $entry =~ /^(?:ModelEntry|\.init)\s*\((.*)\)$/s
    or refuse("\"$entry\" is not ModelEntry(…); write each entry in place");
  my %entry = arguments($1);
  my %plain = (
    id => qr/^"([^"\\\s]+)"$/, version => qr/^"([^"\\\s]+)"$/, archiveSHA256 => qr/^"([^"\\\s]+)"$/,
    url => qr/^URL\(\s*string:\s*"([^"\\\s]+)"\s*\)!$/, archiveBytes => qr/^([0-9][0-9_]*)$/,
  );
  my %kind = (archiveBytes => 'number', url => 'URL(string: "…")!');
  my @values = ('entry');
  for my $label (qw(id version url archiveBytes archiveSHA256)) {
    my $value = defined $entry{$label} ? $entry{$label} : '';
    $value =~ $plain{$label} or refuse("an entry's $label is not a plain " . ($kind{$label} || 'text'));
    push @values, $1;
  }
  $values[4] =~ tr/_//d;
  push @lines, join("\t", @values);
}
for my $id (list('revokedModelIDs', defined $catalog{revokedModelIDs} ? $catalog{revokedModelIDs} : '[]')) {
  $id =~ /^"([^"\\\s]+)"$/ or refuse("a withdrawn id is not a plain text");
  push @lines, "withdrawn\t$1";
}
print "$_\n" for @lines;
