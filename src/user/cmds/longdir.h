/* longdir.h - what dir.c needs for long file names: the calls into longdir.zig, and the list with one line per
   file. It is for drives with directories, and a TDFSD without long names has short ones here:

     2027-01-01  12:05    <DIR>          My Letters
     2026-12-28  09:14          18,204   Quarterly Report.txt
     2026-12-20  16:40           1,024 R README.TXT               (R: read-only) */

/* The command line without its quotes, and the options. An error, or "" for a wrong number of names */
const char *longtail(char **arg, u8 *d, u8 *l);
/* Does the drive have long names? If not, the line is in capitals afterwards */
const char *longdrive(u8 drive, u8 *yes);
/* The files that are wanted, sorted. leaf is "" afterwards if it was a directory */
const char *longread(u8 drive, const char *path, const char **leaf, struct file ***ptr, u16 *count, u16 *dirs);
/* The directory of longread, "" in a user area without directories, or 0 */
const char *longcwd(void);

/* A file (> in the command line) has no end of the screen to wait at */
u16 longrows(void);
#undef ROWS
#define ROWS longrows()

#define CWD (longcwd() ? longcwd() : cwd)
#define AREA (!tree || !*CWD)

/* A message is on the screen, also with > in the command line */
u8 longsay(const char *s);
#define say longsay

static void longline(const struct file *f)
{
    u16 d = f->date, t = f->time;
    u8 month = d >> 5 & 15;
    if (!(d & 31) || !month || month > 12) outs("----------  --:--");
    else {
        num(1980 + (d >> 9), 4, '0');
        outc('-');
        two(month, '-');
        two(d & 31, ' ');
        outc(' ');
        two(t >> 11, ':');
        two(t >> 5 & 63, 0);
    }
    if (f->name[0]) num(f->size, 16, ' '); else outs("    <DIR>       ");
    outs(f->ro ? " R " : "   ");
    if (f->full) outs(f->full); else shortname(f->name + 1);
}

/* 1 after Ctrl-C. A long name takes more than one line of the screen */
static u8 longshow(void)
{
    u16 i, row = 0, rows;
    for (i = 0; i < count; i++) {
        rows = 1;
        if (ptr[i]->full) {
            const char *s = ptr[i]->full;
            u16 n = 36 + 79;
            while (*s) n += (*s++ & 0xC0) != 0x80;
            rows = n / 80;
        }
        if (!opt_l && row && row + rows > ROWS) {
            if (more()) return 1;
            row = 0;
        }
        row += rows;
        longline(ptr[i]);
        crlf();
    }
    return 0;
}
