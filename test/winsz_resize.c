/*
 * Exercise the real resize_winsz() on a pty and read the window size back,
 * pixel sizes included.
 *
 * resize_winsz() fills a struct winsize that lives on conmon's stack. What the
 * stack held before is not fixed, so a build of conmon can happen to pass
 * zero pixel sizes on to the pty. Here the stack is filled with a non-zero
 * byte first, which is the case a build with a different compiler, different
 * flags or a different call path can meet.
 */
#include "../src/ctrl.c"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>

/* What ctrl.c needs from the rest of conmon, and these tests do not. */
char *opt_bundle_path;

struct file_t recvfd(G_GNUC_UNUSED int sockfd)
{
	struct file_t file = {.name = NULL, .fd = -1};
	return file;
}

void schedule_main_stdin_write(void)
{
}

void reopen_log_files(void)
{
}

/* Leave a recognisable value in the memory that the next call will use. */
static void __attribute__((noinline)) fill_stack(void)
{
	volatile unsigned char junk[1024];
	size_t i;

	for (i = 0; i < sizeof(junk); i++)
		junk[i] = 0xAA;
}

/*
 * Call resize_winsz() from a frame of its own, so that its struct winsize
 * lies inside the memory fill_stack() has just written.
 */
static void __attribute__((noinline)) resize_deeper(int height, int width)
{
	volatile unsigned char pad[64];

	pad[0] = 0;
	resize_winsz(height, width);
	pad[1] = pad[0];
}

int main(void)
{
	struct winsize ws;
	int master = posix_openpt(O_RDWR | O_NOCTTY);
	if (master < 0 || grantpt(master) < 0 || unlockpt(master) < 0) {
		perror("pty");
		return 2;
	}
	char *slave_name = ptsname(master);
	int slave = slave_name ? open(slave_name, O_RDWR | O_NOCTTY) : -1;
	if (slave < 0) {
		perror("pty slave");
		return 2;
	}

	/* conmon holds the master side of the terminal in mainfd_stdout. */
	mainfd_stdout = master;
	fill_stack();
	resize_deeper(24, 80);

	if (ioctl(slave, TIOCGWINSZ, &ws) == -1) {
		perror("TIOCGWINSZ");
		return 2;
	}
	printf("rows=%u cols=%u xpixel=%u ypixel=%u\n", ws.ws_row, ws.ws_col, ws.ws_xpixel, ws.ws_ypixel);
	if (ws.ws_row != 24 || ws.ws_col != 80)
		return 1;
	if (ws.ws_xpixel != 0 || ws.ws_ypixel != 0)
		return 1;
	return 0;
}
