// Force-included into every dash source after deps/dash/config.h (meson.build,
// dash_defs): what configure found on the host that dash must not use here.
//
// HAVE_FNMATCH. configure finds the host's fnmatch(3), and native dash would
// match every pattern -- case, ${v#p}, ${v%p}, pathname expansion -- with
// Darwin's. Darwin's rejects a `[` that begins no bracket expression (it
// returns an error, 2, for fnmatch("a[b", "a[b", 0)), where POSIX and glibc
// match it as itself: `t='socket:[686]'; echo ${t#socket:[}` printed
// `socket:[686]` where Devuan's dash prints `686]`, and start-wayland.sh,
// which the app runs under this `sh`, never found its X display. dash's own
// pmatch is the POSIX rule (an unclosed `[` is literal), so it is used instead;
// the escapes follow, since FNMATCH_IS_ENABLED (mystring.h) reads this too.
// Undefined here, not by `configure --disable-fnmatch`, so that a tree already
// configured gets it without being configured again.
#undef HAVE_FNMATCH

// stat64/fstat64/lstat64. configure probes the HOST. On macOS x86_64 the
// pre-64-bit-inode compatibility entry points still exist, so config.h leaves
// these unaliased. iOS is 64-bit-inode only (__DARWIN_ONLY_64_BIT_INO_T), so
// <sys/stat.h> hides struct stat64 and stat64() completely, and dash -- which
// uses struct stat64 unconditionally -- fails with "variable has incomplete
// type 'struct stat64'". arm64 macOS is 64-bit-inode only too, so configure on
// an Apple Silicon host already emits these aliases; that is why CI never saw
// this and an Intel host could not build the app. struct stat is the 64-bit
// structure on both, which is exactly what these aliases mean.
//
// Apple only: glibc (the Linux CI and CLI build) has stat64/fstat64/lstat64
// and struct stat64 of its own. Aliasing them there rewrites glibc's
// "struct stat64" into a second "struct stat", which is a redefinition.
#ifdef __APPLE__
#ifndef stat64
#define stat64 stat
#endif
#ifndef fstat64
#define fstat64 fstat
#endif
#ifndef lstat64
#define lstat64 lstat
#endif
#endif
