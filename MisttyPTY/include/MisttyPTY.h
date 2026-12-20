#pragma once
#include <sys/ioctl.h>
#include <sys/types.h>

pid_t mistty_spawn(int *master, char *const argv[], const char *cwd,
                   char *const env[], struct winsize size, int suspended);
int mistty_wait(pid_t pid, int *status, int block);
int mistty_resize(int fd, struct winsize size);
