#!/usr/bin/perl
#
# usbboot.pl image.iso usbmbr.bin
#
# Make the live ISO bootable from a USB stick as well. ISO 9660 leaves the
# first 32 KB of the medium unused; this writes there
#
#   - a master boot record with the code from usbmbr.S, for a BIOS
#   - a GUID partition table (GPT) with the EFI system partition, for UEFI. It
#     is the FAT image eficdboot that is also the El Torito image
#   - an OpenBSD disk label whose partition a is the whole ISO 9660 file system
#
# The label is what lets the kernel find its root file system on a stick. Disk
# numbers differ from machine to machine, so the boot loader hands over the
# unique ID (DUID) from the label of the disk it was started from, and the
# kernel takes the disk with that ID. Without a label there is no ID and the
# kernel stops at "root device:". The label has no partition b, so there is
# nothing the kernel could swap on.
#
# The GPT is there because UEFI firmware also understands El Torito on a stick.
# It would then start the EFI boot loader as if from a CD, and the loader would
# look for a drive "cd0" that does not exist. Firmware looks for a GPT first.
#
# Layout, in 512-byte sectors:
#    0      MBR
#    1      GPT header
#   13      disk label for a stick
#   14-45   GPT entries
#   49      disk label for a CD
#   64-     ISO 9660 file system
#   at the end: backup of the GPT entries and header

use strict;
use warnings;
use Compress::Zlib ();

my ($iso, $mbrbin) = @ARGV;
die "usage: usbboot.pl image.iso usbmbr.bin\n" unless defined $mbrbin;

open(my $fh, '+<:raw', $iso) or die "$iso: $!\n";

sub pread {
	my ($off, $len) = @_;
	seek($fh, $off, 0) or die "$iso: $!\n";
	my $got = read($fh, my $buf, $len);
	die "$iso: short read at $off\n" unless defined $got && $got == $len;
	return $buf;
}

sub pwrite {
	my ($off, $data) = @_;
	seek($fh, $off, 0) or die "$iso: $!\n";
	print $fh $data or die "$iso: $!\n";
}

# Find the boot files in the root directory of the ISO 9660 file system
my $pvd = pread(16 * 2048, 2048);
die "$iso: not an ISO 9660 image\n" unless substr($pvd, 0, 6) eq "\1CD001";
my ($rootlba, $rootlen) = unpack('x2 V x4 V', substr($pvd, 156, 34));
my $dir = pread($rootlba * 2048, $rootlen);
my %file;
for (my $pos = 0; $pos < $rootlen;) {
	my $len = ord(substr($dir, $pos, 1));
	if ($len == 0) {	# records do not cross sectors
		$pos = (int($pos / 2048) + 1) * 2048;
		next;
	}
	my ($lba, $size) = unpack('x2 V x4 V', substr($dir, $pos, 14));
	my $name = substr($dir, $pos + 33, ord(substr($dir, $pos + 32, 1)));
	$name =~ s/\.?(;\d+)?$//;
	$file{lc $name} = [$lba, $size];
	$pos += $len;
}
for my $f (qw(cdboot eficdboot)) {
	die "$iso: no /$f\n" unless $file{$f};
}

open(my $mfh, '<:raw', $mbrbin) or die "$mbrbin: $!\n";
my $code = do { local $/; <$mfh> };
close($mfh);
die "$mbrbin: unexpected size\n" unless length($code) >= 0x1b2 && length($code) <= 440;
$code .= "\0" x (446 - length($code));

# Where the code finds cdboot, in 512-byte sectors
my ($cdlba, $cdsize) = @{$file{cdboot}};
substr($code, 0x1a8, 4) = pack('V', $cdlba * 4);
substr($code, 0x1b0, 2) = pack('v', int(($cdsize + 511) / 512));

# The partition table of the MBR: the OpenBSD partition only has to hold the
# label; OpenBSD's boot loaders and kernel use this table because it has more
# than the protective entry (0xee) that tells UEFI firmware there is a GPT
my ($obsdstart, $obsdsize) = (12, 52);
my $chs = "\xfe\xff\xff";	# "use LBA"
my $table = pack('C a3 C a3 V V', 0x80, $chs, 0xa6, $chs, $obsdstart, $obsdsize) .
    pack('C a3 C a3 V V', 0, "\0\2\0", 0xee, $chs, 1, $obsdstart - 1);
my $mbr = $code . $table . "\0" x 32 . "\x55\xaa";
die "internal error: MBR size\n" unless length($mbr) == 512;

open(my $rnd, '<:raw', '/dev/urandom') or die "/dev/urandom: $!\n";
sub randombytes {
	my ($len) = @_;
	my $buf;
	do {
		(read($rnd, $buf, $len) // 0) == $len or die "/dev/urandom: short read\n";
	} while ($buf !~ /[^\0]/);
	return $buf;
}
my $duid = randombytes(8);

# GPT. The image grows by 36 sectors (whole CD sectors) for the backup.
my $isobytes = -s $fh;
die "$iso: size is not a multiple of 2048\n" if $isobytes % 2048;
my $bytes = $isobytes + 36 * 512;
my $lastlba = $bytes / 512 - 1;
my ($efilba, $efisize) = @{$file{eficdboot}};
sub guid { my $g = randombytes(16); vec($g, 7, 8) = vec($g, 7, 8) & 0x0f | 0x40;
	vec($g, 8, 8) = vec($g, 8, 8) & 0x3f | 0x80; return $g; }
my $espguid = pack('V v v H16', 0xc12a7328, 0xf81f, 0x11d2, 'ba4b00a0c93ec93b');
my $entries = $espguid . guid() .
    pack('V V V V x8', $efilba * 4, 0, $efilba * 4 + int($efisize / 512) - 1, 0) .
    pack('a72', pack('v*', unpack('C*', 'EFI system')));
$entries .= "\0" x (128 * 128 - length($entries));
my $diskguid = guid();
sub gptheader {
	my ($my, $other, $entrylba) = @_;
	my $h = pack('a8 V V V x4 V x4 V x4 V x4 V x4 a16 V x4 V V V', 'EFI PART',
	    0x10000, 92, 0, $my, $other, 64, $lastlba - 33, $diskguid, $entrylba,
	    128, 128, Compress::Zlib::crc32($entries));
	substr($h, 16, 4) = pack('V', Compress::Zlib::crc32($h));
	return $h;
}

# struct disklabel, version 1 (sys/disklabel.h)
sub disklabel {
	my ($secsize, $type, $typename, $uid) = @_;
	my $secs = int($bytes / $secsize);
	my $nparts = 16;
	my $part = sub { pack('V V v v C C v', $_[0], 0, 0, 0, $_[1], 0, 0) };
	my $l = pack('V v v a16 a16', 0x82564557, $type, 0, $typename, 'Gershwin live') .
	    pack('V6', $secsize, 63, 255, int($secs / (63 * 255)) + 1, 63 * 255, $secs) .
	    $uid .
	    pack('V v v V V V x20 v v x16 V v v x8', 0, 0, 0,
	        $obsdstart, $obsdstart + $obsdsize, 0, 0, 1, 0x82564557, 0, $nparts) .
	    $part->($secs, 12) .		# a: ISO 9660
	    $part->(0, 0) .			# b: no swap
	    $part->($secs, 0) .			# c: the whole disk
	    $part->(0, 0) x ($nparts - 3);
	my $sum = 0;
	$sum ^= $_ for unpack('v*', $l);
	substr($l, 136, 2) = pack('v', $sum);
	return $l;
}

# The label is in the second 512-byte block of the OpenBSD partition. A CD has
# 2048-byte sectors, which the partition table then counts in, so the same
# table points to another place there; that one gets a label for a CD. The
# type (SCSI or ATAPI) makes the EFI boot loader call the drive hd0 or cd0.
# The label for a CD has no DUID: the kernel does not read the label of a CD
# that early, would not find the ID and panic. Without it, it takes cd0.
my $area = "\0" x 32768;
sub place {
	my ($sector, $data) = @_;
	substr($area, $sector * 512, length($data)) = $data;
}
place(0, $mbr);
place(1, gptheader(1, $lastlba, 14));
place($obsdstart + 1, disklabel(512, 4, 'SCSI disk', $duid));
place(14, $entries);
place($obsdstart * 4 + 1, disklabel(2048, 13, 'ATAPI CD-ROM', "\0" x 8));
die "internal error: system area\n" unless length($area) == 32768;

my $backup = $entries . gptheader($lastlba, 1, $lastlba - 32);
$backup .= "\0" x (33 * 512 - length($backup));
pwrite($isobytes, "\0" x (3 * 512) . $backup);
pwrite(0, $area);
close($fh) or die "$iso: $!\n";

printf "USB boot: cdboot at sector %d, EFI system partition at sector %d, DUID %s\n",
    $cdlba * 4, $efilba * 4, unpack('H*', $duid);
