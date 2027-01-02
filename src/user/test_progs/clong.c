/* For tests/run_files.py and tests/run_redirect.py: the C library.

   CLONG ARGS ...   shows its arguments, each between < and >
   CLONG FILES d:   files and directories with long names on a FAT drive
   CLONG SERVER d:  the same on a server drive, which has user areas
   CLONG SHORT d:   a drive that has names of 8.3 characters only
   CLONG LINES      numbers the lines of its input, and tells on stderr what it knows of both
   CLONG AGAIN      reads on for ever after the end of its input
   CLONG FILL       writes for ever */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char drive;
static int server;
static int step;

static void check(int ok, const char *what) {
    step++;
    if (ok) return;
    printf("WRONG %d: %s (errno %d, %s)\n", step, what, errno, strerror(errno));
    exit(1);
}

static void fails(long result, int wanted, const char *what) {
    check(result == -1L && errno == wanted, what);
}

/* A path on the drive. Two can be in use. */
static const char *on(const char *path) {
    static char buf[2][1100];
    static int i;
    i ^= 1;
    snprintf(buf[i], sizeof(buf[i]), "%c:%s", drive, path);
    return buf[i];
}

static void put(const char *path, const char *mode, const char *text) {
    FILE *f = fopen(path, mode);
    check(f != NULL, path);
    check(fputs(text, f) >= 0 && fclose(f) == 0, path);
}

static void expect(const char *path, const char *text) {
    char buf[100];
    FILE *f = fopen(path, "rb");
    check(f != NULL, path);
    size_t n = fread(buf, 1, sizeof(buf), f);
    check(n == strlen(text) && memcmp(buf, text, n) == 0 && fclose(f) == 0, path);
}

static void files(void) {
    static char big[70000], back[70000];
    char cwd[200];

    check(mkdir(on("/C library")) == 0, "mkdir");
    fails(mkdir(on("/c LIBRARY")), EEXIST, "mkdir again");
    check(mkdir(on("/C library/Letters to others")) == 0, "mkdir in it");
    fails(rmdir(on("/C library")), ENOTEMPTY, "rmdir of a full one");
    check(chdir(on("/C library/letters to others")) == 0, "chdir");
    put(on("To the bank, 1984.txt"), "w", "Dear bank\n");
    put(on("To the bank, 1984.txt"), "a", "I have no money\n");
    expect(on("/C library/Letters to others/to the bank, 1984.TXT"), "Dear bank\nI have no money\n");
    check(chdir(on("..")) == 0, "chdir ..");
    expect(on("letters to others\\To the bank, 1984.txt"), "Dear bank\nI have no money\n");

    char before[200];
    check(getcwd(before, sizeof(before)) != NULL, "getcwd");
    if (before[0] == drive) { /* it shows the current drive */
        check(strcmp(before + 1, ":/C library") == 0, before);
        check(chdir("Letters to others") == 0 && getcwd(cwd, sizeof(cwd)) != NULL, "chdir without a drive");
        check(strcmp(cwd + 1, ":/C library/Letters to others") == 0, cwd);
        check(getcwd(cwd, 20) == NULL && errno == ERANGE, "getcwd with little room");
        check(chdir("/") == 0 && getcwd(cwd, sizeof(cwd)) != NULL && strcmp(cwd + 1, ":/") == 0, "chdir /");
        check(chdir(before) == 0, "back again");
    }

    /* Pieces of all sizes, a hole, and both kinds of position. */
    for (size_t i = 0; i < sizeof(big); i++) big[i] = (char)(i * 7U + i / 251U);
    int fd = open(on("A large file.data"), O_RDWR | O_CREAT | O_EXCL, 0666);
    check(fd >= 3, "open");
    fails(open(on("a LARGE file.data"), O_RDWR | O_CREAT | O_EXCL, 0666), EEXIST, "open with O_EXCL");
    for (size_t at = 0, n = 1; at < sizeof(big); at += n, n = n * 3 + 1) {
        if (n > sizeof(big) - at) n = sizeof(big) - at;
        check(write(fd, big + at, n) == (ssize_t)n, "write");
    }
    check(lseek(fd, 0, SEEK_CUR) == (off_t)sizeof(big), "position");
    check(lseek(fd, -69990, SEEK_END) == 10 && read(fd, back, sizeof(back)) == 69990, "read");
    check(memcmp(big + 10, back, 69990) == 0, "contents");
    check(read(fd, back, 10) == 0, "the end");
    fails(lseek(fd, -1, SEEK_SET), EINVAL, "before the start");
    check(lseek(fd, 80000, SEEK_SET) == 80000 && write(fd, "x", 1) == 1, "past the end");
    check(lseek(fd, -2, SEEK_CUR) == 79999 && read(fd, back, 9) == 2 && back[0] == 0 && back[1] == 'x', "a hole");
    fails(unlink(on("A large file.data")), EBUSY, "unlink of an open file");
    check(close(fd) == 0, "close");
    fails(close(fd), EBADF, "close again");
    fd = open(on("A large file.data"), O_RDONLY);
    fails(write(fd, "x", 1), EBADF, "write to a file open for reading");
    check(close(fd) == 0, "close");

    /* fseek, ftell and ungetc on top of it */
    FILE *f = fopen(on("letters to others/To the bank, 1984.txt"), "r+");
    check(f != NULL && fseek(f, 5L, SEEK_SET) == 0 && fgetc(f) == 'b' && ftell(f) == 6L, "fseek");
    check(ungetc('b', f) == 'b' && ftell(f) == 5L && fseek(f, 0L, SEEK_CUR) == 0 && fputs("BANK", f) >= 0, "write in the middle");
    check(fclose(f) == 0, "fclose");
    expect(on("letters to others/To the bank, 1984.txt"), "Dear BANK\nI have no money\n");
    f = fopen(on("letters to others/To the bank, 1984.txt"), "a+");
    check(f != NULL && fputc('!', f) == '!' && ftell(f) == 27L, "ftell after appending");
    check(fclose(f) == 0, "fclose");
    put(on("letters to others/To the bank, 1984.txt"), "w", "");
    expect(on("letters to others/To the bank, 1984.txt"), "");

    /* Names */
    put(on("another file"), "w", "1");
    fails(rename(on("another file"), on("A LARGE file.data")), EEXIST, "rename doesn't replace");
    check(rename(on("another file"), on("Letters to others/Moved here.txt")) == 0, "rename into a directory");
    expect(on("Letters to others/Moved here.txt"), "1");
    fails(rename(on("A large file.data"), drive == 'A' ? "B:/X" : "A:/X"), EXDEV, "rename to another drive");
    fails(open(on("What?"), O_RDWR | O_CREAT, 0666), EINVAL, "a bad name");
    fails(open(on("nothing here"), O_RDONLY), ENOENT, "no such file");
    fails(open(on("nothing/here"), O_RDWR | O_CREAT, 0666), ENOENT, "no such directory");
    fails(open(on("Letters to others"), O_RDONLY), EISDIR, "a directory");
    fails(unlink(on("Letters to others")), EISDIR, "unlink of a directory");
    fails(rmdir(on("A large file.data")), ENOTDIR, "rmdir of a file");
    char name[300];
    memset(name, 'n', sizeof(name));
    name[256] = 0;
    fails(open(on(name), O_RDWR | O_CREAT, 0666), ENAMETOOLONG, "a name of 256");
    name[255] = 0;
    put(on(name), "w", "x");
    check(unlink(on(name)) == 0, "unlink");

    /* A user area before the drive */
    snprintf(name, sizeof(name), "0%c:/C library/A large file.data", drive);
    fd = open(name, O_RDONLY);
    check(fd >= 3 && close(fd) == 0, "user area 0");
    name[0] = '1';
    fails(open(name, O_RDONLY), server ? ENOENT : EINVAL, "user area 1");
    if (server) {
        snprintf(name, sizeof(name), "1%c:Of user 1, by C.txt", drive);
        put(name, "w", "one");
        expect(name, "one");
        fails(open(on("Of user 1, by C.txt"), O_RDONLY), ENOENT, "not in user area 0");
        check(unlink(name) == 0, "unlink in user area 1");
    }

    check(unlink(on("A large file.data")) == 0, "unlink");
    check(unlink(on("Letters to others/Moved here.txt")) == 0, "unlink");
    check(unlink(on("Letters to others/To the bank, 1984.txt")) == 0, "unlink");
    check(rmdir(on("letters to others")) == 0, "rmdir");
    check(chdir(on("/")) == 0 && rmdir(on("/C library")) == 0, "rmdir");
}

static void short_names(void) {
    put(on("CLONG.TMP"), "w", "one");
    put(on("clong.tmp"), "a", " two");
    expect(on("clong.tmp"), "one two");
    fails(open(on("A long name.txt"), O_RDWR | O_CREAT, 0666), EINVAL, "a long name");
    check(unlink(on("CLONG.TMP")) == 0, "unlink");
    fails(open(on("CLONG.TMP"), O_RDONLY), ENOENT, "it is gone");
}

static void lines(void) {
    char line[200];
    int n = 0;
    while (fgets(line, sizeof(line), stdin)) printf("%d=%s", ++n, line);
    fprintf(stderr, "%d lines, in %d out %d err %d\n", n, isatty(0), isatty(1), isatty(2));
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "LINES") == 0) {
        lines();
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "FILL") == 0) for (;;) puts("more and more and more and more and more");
    if (argc > 1 && strcmp(argv[1], "AGAIN") == 0) {
        char c;
        printf("begin\n");
        for (;;) (void)read(0, &c, 1);
    }
    if (argc > 1 && strcmp(argv[1], "ARGS") == 0) {
        for (int i = 2; i < argc; i++) printf("<%s>", argv[i]);
        printf("\n%d arguments\n", argc);
        return 0;
    }
    if (argc != 3) return 1;
    drive = argv[2][0];
    server = strcmp(argv[1], "SERVER") == 0;
    if (server || strcmp(argv[1], "FILES") == 0) files();
    else short_names();
    printf("ALL RIGHT\n");
    return 0;
}
