/*
 * Generic launcher for nix-darwin/home-manager background services.
 *
 * launchd starts this binary (inside a signed .app bundle) as the job's
 * root process, and it forks/execs the real command as a CHILD.  TCC and
 * Background Task Management attribute access to the launchd job's root
 * process, so keeping this parent alive makes the app bundle (name + icon +
 * stable designated requirement) the identity in Privacy & Security and
 * Login Items instead of /bin/sh or /bin/bash.
 *
 * argv[1] is the command to run; remaining args are passed to it.  The
 * launcher waits up to 120s for argv[1] to become executable, covering the
 * boot-time race where launchd starts a job before /nix is mounted.
 */
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static pid_t child = -1;

static void forward_signal(int sig) {
  if (child > 0) {
    kill(child, sig);
  }
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: %s command [args...]\n", argv[0]);
    return 2;
  }

  int tries = 0;
  while (access(argv[1], X_OK) != 0) {
    if (++tries > 120) {
      fprintf(stderr, "launcher: %s not executable after 120s\n", argv[1]);
      return 127;
    }
    sleep(1);
  }

  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = forward_signal;
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);
  sigaction(SIGHUP, &sa, NULL);

  child = fork();
  if (child < 0) {
    perror("fork");
    return 1;
  }
  if (child == 0) {
    execv(argv[1], &argv[1]);
    fprintf(stderr, "launcher: exec %s: %s\n", argv[1], strerror(errno));
    _exit(127);
  }

  int status = 0;
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) {
      return 1;
    }
  }
  if (WIFEXITED(status)) {
    return WEXITSTATUS(status);
  }
  if (WIFSIGNALED(status)) {
    return 128 + WTERMSIG(status);
  }
  return 1;
}
