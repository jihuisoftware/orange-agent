// PID 1 inside the disposable guest. No user-selected command or host mounts.
#define _GNU_SOURCE
#include <fcntl.h>
#include <grp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/reboot.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

static void limit(int what, rlim_t n) {
    struct rlimit r = {n,n};
    if (setrlimit(what,&r)) _exit(125);
}

static int stage(const char *file, char *const argv[]) {
    int log = open(file,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600);
    if (log<0) return -1;
    pid_t pid=fork();
    if (!pid) {
        int null=open("/dev/null",O_RDONLY);
        if (null<0 || dup2(null,0)<0 || dup2(log,1)<0 || dup2(log,2)<0) _exit(125);
        close(null); close(log);
        limit(RLIMIT_CORE,0);
        limit(RLIMIT_NPROC,48);
        limit(RLIMIT_FSIZE,64*1024*1024);
        limit(RLIMIT_NOFILE,96);
        limit(RLIMIT_CPU,10);
        if (setsid()<0 || setgroups(0,NULL) || setgid(1000) || setuid(1000)
            || prctl(PR_SET_NO_NEW_PRIVS,1,0,0,0) || chdir("/work")) _exit(125);
        char *env[]={"PATH=/rust/bin","HOME=/work","TMPDIR=/work","LANG=C","RUST_BACKTRACE=0",NULL};
        execve(argv[0],argv,env);
        _exit(125);
    }
    int code=0;
    close(log);
    if (pid<0 || waitpid(pid,&code,0)!=pid) return -1;
    return WIFEXITED(code)?WEXITSTATUS(code):-1;
}

int main(void) {
    if (getpid()!=1 || getuid()!=0 || mount("proc","/proc","proc",MS_NOSUID|MS_NODEV|MS_NOEXEC,NULL)) return 1;
#ifdef ORANGE_FROZEN_CARGO
    // Files in /project and /vendor are guest-only, read-only inputs.
    // Cargo's home, target and scratch data are private to this boot.
#define CARGO "/rust/bin/cargo","test","--offline","--frozen","--workspace","--tests",\
        "--no-fail-fast","--jobs=1","--color=never","--config","/rust/config.toml",\
        "--manifest-path","/project/Cargo.toml","--target","x86_64-unknown-linux-musl","--target-dir","/work/out"
    char *rust[]={CARGO,"--no-run",NULL};
    char *tests[]={CARGO,"--message-format=json","--","--test-threads=1",NULL};
#else
    char *rust[]={"/rust/bin/rustc","--test","--edition=2024","--target=x86_64-unknown-linux-musl",
        "--sysroot=/rust","-Clinker=/rust/bin/rust-lld","-Clinker-flavor=ld.lld","-Ccodegen-units=1",
        "--color=never","/src/lib.rs","-o","/work/suite",NULL};
    char *tests[]={"/work/suite","--test-threads=1","--color=never",NULL};
#endif
    int c=stage("/compile",rust);
    int t=c==0?stage("/tests",tests):-1;
    int fd=open(c==0?"/tests":"/compile",O_RDONLY);
#ifdef ORANGE_FROZEN_CARGO
    // Cargo includes build events before libtest starts. The host consumes
    // them and applies the original 8 KiB cap to the normalized test log.
    unsigned char log[131073];
#else
    unsigned char log[8193];
#endif
    ssize_t len=read(fd,log,sizeof(log));
    if (len>=0 && (size_t)len<sizeof(log) && c!=125 && t!=125) {
#ifdef ORANGE_FROZEN_CARGO
        printf("\nOA_CARGO_2 %d %d ",c,t);
#else
        printf("\nOA_RUST_1 %d %d ",c,t);
#endif
        for (ssize_t i=0;i<len;++i) printf("%02x",log[i]);
        printf(" END\n");
        fflush(stdout);
        // Wait for transmission to the host before ACPI poweroff.
        usleep(75000);
    }
    reboot(RB_POWER_OFF);
    return 1;
}
