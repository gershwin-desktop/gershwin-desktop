#!/usr/bin/perl
#
# bootquiet.pl cdbr|cdboot|efi64|efi32 file
#
# Take the progress messages out of OpenBSD's boot loaders. They have no quiet
# setting, so this empties the message strings in the programs themselves. No
# code changes, except that cdbr no longer prints the drive number, the file
# name and its spinning bar. Error messages stay, and so does the "boot>"
# prompt that appears when the kernel cannot be loaded.
#
# Every string has to be there exactly once, or nothing is written: a new
# OpenBSD release with other messages stops the build here instead of getting
# a boot loader patched in the wrong place.

use strict;
use warnings;

my ($kind, $file) = @ARGV;
die "usage: bootquiet.pl cdbr|cdboot|efi64|efi32 file\n" unless defined $file;

# Messages, as format strings
my @common = (
	'%s:',					# "probing:", "disk:"
	' pc%d', ' com%d', ' mem[',	# consoles and memory
	">> OpenBSD/amd64 %s %s",		# name and version
	"cannot open %s: %s\n",			# no random.seed on the medium
	'booting %s: ',				# loading the kernel
	'%s%lu', '+%lu', '%s%ld', "=0x%lx\n",
);
my %messages = (
	cdbr => ['CD-ROM: ', 'Loading '],
	cdboot => [@common, ']', '%uM ', '%uK ', 'a20=o%s] ', ' fd%u', ' hd%u%s',
	    ' cd0', '*', "entry point at 0x%llx\n"],
	efi64 => [@common, ']', '%uM', '%uK', ' hd%d*', ' %cd%d',
	    "entry point at 0x%lx\n"],
	# has a second "]" that is not a message, so that one stays
	efi32 => [@common, '%uM', '%uK', ' hd%d*', ' %cd%d',
	    "entry point at 0x%lx\n"],
);
my $strings = $messages{$kind} or die "bootquiet.pl: unknown kind $kind\n";

open(my $fh, '<:raw', $file) or die "$file: $!\n";
my $data = do { local $/; <$fh> };
close($fh);

# Replace what the pattern's first group matches, exactly once
my $replace = sub {
	my ($what, $re, $new) = @_;
	my @at;
	while ($data =~ /$re/g) {
		push @at, [$-[1], $+[1] - $-[1]];
	}
	die "$file: found '$what' " . @at . " times, expected once\n"
	    unless @at == 1;
	my ($pos, $len) = @{$at[0]};
	substr($data, $pos, $len) = $new x $len;
};

for my $s (@$strings) {
	# cdbr is one packed block, elsewhere a string follows a NUL
	my $before = $kind eq 'cdbr' ? '' : '(?<=\0)';
	$replace->($s, qr/$before(\Q$s\E)\0/s, "\0");
}
if ($kind eq 'cdbr') {
	# The spinning bar: return at the start of twiddle
	$replace->('twiddle', qr/(\x50)\x53\xa0..\x8b\x1e..\xfe\xc0/s, "\xc3");
	# movb drive, %al; call hex_byte (after the greeting)
	$replace->('drive number', qr/\xa0..(\xe8..)\xbe/s, "\x90");
	# mov loader, %si; call display_string
	$replace->('file name', qr/\x8b\x36..(\xe8..)/s, "\x90");
} else {
	$replace->('spinner', qr{(\|/-\\)}, ' ');
}

open($fh, '>:raw', $file) or die "$file: $!\n";
print $fh $data or die "$file: $!\n";
close($fh) or die "$file: $!\n";
