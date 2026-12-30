#!/usr/bin/perl
#
# shadowtree.pl list tree >file
# shadowtree.pl make target directory <file
#
# Make a shadow of a directory tree: real directories, in which every file is a
# symbolic link to the file of the same name below target, where the original
# tree is mounted. "list" writes down the tree when the image is built, "make"
# creates its shadow in the current live system.
#
# OpenBSD has no union file system. A shadow tree of /usr/local in memory takes
# its place, as in FuguIta (https://fuguita.org): packages can be added,
# replaced and deleted there, while the files that are on the medium already
# take up next to no memory.
#
# This is not left to tar, which sets symbolic links with absolute targets
# only at the end, by the full path of each. In the live system every lookup
# in /usr goes through FUSE, and that makes it slower by orders of magnitude.

use strict;
use warnings;
use File::Copy ();
use File::Find ();

# Files that the package tools change in place are copied, not linked
my $copy = qr{^(?:man/mandoc\.db|(?:share/)?info/dir|
    libdata/perl5/site_perl/OpenBSD/.*)$}x;

# One line for each entry, a directory before its contents:
#   d mode uid gid path    directory
#   l path target          symbolic link that is one in the original, too
#   c path                 file to copy
#   f path                 file to link to
sub list {
	my ($src) = @_;
	File::Find::find({ no_chdir => 1, wanted => sub {
		my $rel = $_ eq $src ? '.' : substr($_, length($src) + 1);
		die "$_: unsupported file name\n" if $rel =~ /[\t\n]/;
		my @st = lstat($_) or die "$_: $!\n";
		my @entry = -l _ ? ('l', $rel, readlink($_))
		    : -d _ ? ('d', sprintf('%o', $st[2] & 07777), @st[4, 5], $rel)
		    : $rel =~ $copy ? ('c', $rel)
		    : ('f', $rel);
		print join("\t", @entry), "\n";
	} }, $src);
}

sub make {
	my ($target, $dst) = @_;
	my $failed = 0;
	# Relative names from here on, which do not go through FUSE
	chdir($dst) or die "$dst: $!\n";
	umask 022;
	while (my $line = <STDIN>) {
		chomp $line;
		my ($type, @f) = split /\t/, $line;
		my $ok;
		if ($type eq 'f') {
			$ok = symlink("$target/$f[0]", $f[0]);
		} elsif ($type eq 'l') {
			$ok = symlink($f[1], $f[0]);
		} elsif ($type eq 'c') {
			$ok = File::Copy::copy("$target/$f[0]", $f[0]);
		} elsif ($type eq 'd') {
			my ($mode, $uid, $gid, $dir) = @f;
			$ok = ($dir eq '.' || mkdir($dir)) &&
			    chown($uid, $gid, $dir) && chmod(oct($mode), $dir);
		}
		next if $ok;
		warn "shadowtree: $line: $!\n";
		$failed = 1;
	}
	return $failed;
}

my $mode = shift // '';
if ($mode eq 'list' && @ARGV == 1) {
	list(@ARGV);
} elsif ($mode eq 'make' && @ARGV == 2) {
	exit make(@ARGV);
} else {
	die "usage: shadowtree.pl list tree | make target directory\n";
}
