/*
 * Master boot record for the live ISO when it is written to a USB stick and
 * started by a BIOS.
 *
 * A BIOS starts a stick like a hard disk: it loads sector 0 and knows nothing
 * of the El Torito boot images. This code loads OpenBSD's own cdboot from the
 * ISO 9660 file system, just as cdbr does on a CD, but in 512-byte sectors.
 * cdboot finds the disk label that usbboot.pl writes and reads /bsd from its
 * partition a, which is the whole ISO 9660 file system.
 *
 * usbboot.pl fills in where cdboot is, the partition table and the signature.
 */
#define LOADSEG		0x7c0		/* cdboot expects to be loaded here */
#define RELOC		0x600		/* this code moves out of its way */
#define CHUNK		2		/* sectors per read; never crosses 64 KB */

	.text
	.code16
	.globl	start
start:
	cli
	xorw	%ax, %ax
	movw	%ax, %ss
	movw	$0x7c00, %sp
	movw	%ax, %ds
	movw	%ax, %es
	sti
	cld
	movw	$0x7c00, %si
	movw	$RELOC, %di
	movw	$256, %cx
	rep
	movsw
	ljmp	$0, $(RELOC + reloc - start)
reloc:
	/* %dl is the BIOS drive number; keep it for cdboot */
	pushw	%dx
	movb	$0x41, %ah		/* LBA reads supported? */
	movw	$0x55aa, %bx
	int	$0x13
	popw	%dx
	jc	fail
	cmpw	$0xaa55, %bx
	jne	fail

load:
	movw	RELOC + count - start, %cx
	testw	%cx, %cx
	jz	run
	cmpw	$CHUNK, %cx
	jbe	1f
	movw	$CHUNK, %cx
1:	movw	%cx, RELOC + nblk - start
	subw	%cx, RELOC + count - start
	pushw	%cx
	pushw	%dx
	movw	$(RELOC + packet - start), %si
	movb	$0x42, %ah
	int	$0x13
	popw	%dx
	popw	%cx
	jc	fail
	movzwl	%cx, %ecx
	addl	%ecx, RELOC + lba - start
	shlw	$5, %cx			/* sectors to paragraphs */
	addw	%cx, RELOC + seg - start
	jmp	load

run:
	ljmp	$LOADSEG, $0

fail:
	movw	$(RELOC + msg - start), %si
1:	lodsb
	testb	%al, %al
	jz	2f
	movb	$0x0e, %ah
	movw	$7, %bx
	int	$0x10
	jmp	1b
2:	hlt
	jmp	2b

msg:	.asciz	"Cannot read the boot loader from this disk"

	/* Filled in by usbboot.pl */
	. = 0x1a0
packet:	.byte	16, 0
nblk:	.word	0
	.word	0			/* offset */
seg:	.word	LOADSEG
lba:	.long	0, 0			/* first sector of cdboot */
count:	.word	0			/* its size in sectors */
