// /init: roda os programas de /b um por vez, depois dois ao mesmo tempo, e desliga.
#include <dirent.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/reboot.h>
#include <sys/wait.h>
#include <sched.h>
#include <sys/syscall.h>
#include <unistd.h>
static unsigned long now(void) { unsigned long t; __asm__ volatile("fence; rdtime %0" : "=r"(t)); return t; }
// prioridade de tempo real: tarefas pendentes do kernel não caem no meio da medição
// pin: fixa nas CPUs de PIN (máscara; 0 = o Linux escolhe)
#ifndef PIN
#define PIN 1
#endif
static pid_t start(const char *n, int pin) {
  char p[300]; snprintf(p, sizeof p, "/b/%s", n);
  pid_t c = fork(); if (!c) { unsigned long m = PIN; if (pin && m) syscall(SYS_sched_setaffinity, 0, sizeof m, &m); struct sched_param q = {.sched_priority = 10}; syscall(SYS_sched_setscheduler, 0, SCHED_FIFO, &q); execl(p, n, (char *)0); _exit(127); } return c;
}
static int cmp(const void *a, const void *b) { return strcmp(*(char **)a, *(char **)b); }
int main(void) {
  int fd = open("/dev/console", O_RDWR); if (fd >= 0) { dup2(fd, 0); dup2(fd, 1); dup2(fd, 2); }
  mkdir("/proc", 0755); mount("proc", "/proc", "proc", 0, 0);
  printf("INIT cpus=%ld ciclo=%lu\n", sysconf(_SC_NPROCESSORS_ONLN), now()); fflush(stdout);
  char *v[64]; int n = 0; DIR *d = opendir("/b"); struct dirent *e;
  while (d && (e = readdir(d)) && n < 64) if (e->d_name[0] != '.') v[n++] = strdup(e->d_name);
  qsort(v, n, sizeof *v, cmp);
  unsigned long a = now();
  for (int i = 0; i < n; i++) { int s; unsigned long t = now(); waitpid(start(v[i], 1), &s, 0); printf("FIM %s status=%d total=%lu\n", v[i], s, now() - t); fflush(stdout); }
  printf("SERIE ciclos=%lu\n", now() - a); fflush(stdout);
  if (n >= 2) {                       // os dois núcleos ocupados: a STU não pode atrapalhar
    int s1, s2; unsigned long t = now(); pid_t p = start(v[0], 0), q = start(v[1], 0); waitpid(p, &s1, 0); waitpid(q, &s2, 0);
    printf("PARALELO %s+%s status=%d,%d ciclos=%lu\n", v[0], v[1], s1, s2, now() - t);
  }
  printf("TUDO FEITO\n"); fflush(stdout); sync(); reboot(RB_POWER_OFF); for (;;) pause();
}
