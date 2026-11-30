/*
 * Allocate and touch N MB, hold them for a second, free them, repeat.
 * Used by init3vm.sh (scenario "reclaim") to keep the page allocator
 * ahead of kswapd.
 */
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	size_t mb = argc > 1 ? strtoul(argv[1], NULL, 0) : 256;

	for (;;) {
		/* volatile, or the compiler drops the unused allocation */
		volatile char *p = malloc(mb << 20);
		size_t i;

		if (p != NULL) {
			for (i = 0; i < mb << 20; i += 4096)
				p[i] = 1;
			sleep(1);
			free((void *)p);
		}
		usleep(200000);
	}
}
