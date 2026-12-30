# /etc/profile of the memory disk, see stage1.rc. The only login shell here is
# the one init(8) starts for single user mode (boot -s). It would sit on the
# memory disk, with nothing but /rescue: set up the live system and move there.
# Exiting the shell continues the boot.

if /rescue/sh /etc/rc; then
	echo "live: single user mode; exit the shell to continue starting up"
	exec /rescue/chroot /ro /usr/bin/env -i HOME=/root TERM=vt100 \
	    PATH=/sbin:/usr/sbin:/bin:/usr/bin:/usr/pkg/sbin:/usr/pkg/bin \
	    /bin/sh
fi
