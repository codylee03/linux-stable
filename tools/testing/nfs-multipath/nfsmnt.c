#include <stdio.h>
#include <sys/mount.h>
#include <string.h>
#include <errno.h>
int main(int argc, char **argv)
{
	if (argc != 5) { fprintf(stderr, "usage: nfsmnt src dir type opts\n"); return 2; }
	if (mount(argv[1], argv[2], argv[3], 0, argv[4]) < 0) {
		fprintf(stderr, "mount: %s\n", strerror(errno)); return 1;
	}
	return 0;
}
