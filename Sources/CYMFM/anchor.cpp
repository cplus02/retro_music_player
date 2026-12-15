// SwiftPM needs at least one source file per target. C++ on purpose: it is
// what makes every product linking the static ymfm archive link libc++ too.
extern "C" int cymfm_anchor(void) { return 0; }
