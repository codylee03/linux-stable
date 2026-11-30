/*
 * Allocate and touch memory until the OOM killer stops it.
 * Used by init2vm.sh (scenario "oom").
 */
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(void)
{
	for (;;) {
		char *p = malloc(1 << 20);

		if (p == NULL) {
			usleep(10000);
			continue;
		}
		memset(p, 1, 1 << 20);
	}
}
