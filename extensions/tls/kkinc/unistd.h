#ifndef KK_UNISTD_H
#define KK_UNISTD_H
#include <stddef.h>
typedef long ssize_t;
ssize_t read(int fd, void *buf, size_t n);
int close(int fd);
#endif
