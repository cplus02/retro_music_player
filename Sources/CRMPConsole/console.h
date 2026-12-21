// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#ifndef _XOPEN_SOURCE
#define _XOPEN_SOURCE 700
#endif
#define NCURSES_WIDECHAR 1
#include <stdio.h>
#include <wchar.h>
#include <curses.h>
#include <term.h>

// Keep ncurses globals and function-like macros on the C side of the bridge.
static inline int rmp_lines(void) { return LINES; }
static inline int rmp_cols(void) { return COLS; }
static inline int rmp_read_key(wint_t *key) { return wget_wch(stdscr, key); }

enum { RMP_MOUSE = KEY_F(63) };

// macOS ncurses can send only the low byte of repeated wide glyphs through
// terminfo's rep capability (e.g. Ghostty). Emit UTF-8 cells instead.
static inline void rmp_disable_byte_repeat(void) { repeat_char = NULL; }

static inline void rmp_setup(void) {
    raw(); noecho(); curs_set(0); keypad(stdscr, TRUE); set_escdelay(40);
    if (has_colors() && start_color() == OK) {
        short bg = use_default_colors() == OK ? -1 : COLOR_BLACK;
        // Ink raw values, excluding normal. Respect the terminal background.
        const short basic[] = { COLOR_WHITE, COLOR_CYAN, COLOR_GREEN, COLOR_YELLOW,
                                COLOR_RED, COLOR_CYAN, COLOR_MAGENTA, COLOR_BLUE };
        const short rich[] = { 245, 81, 149, 221, 203, 44, 177, 75 };
        for (int i = 0; i < 8 && i + 1 < COLOR_PAIRS; ++i)
            init_pair(i + 1, COLORS >= 256 ? rich[i] : basic[i], bg);
    }
    // macOS terminfo may advertise only legacy mouse reports. Use SGR for
    // reliable wheel direction, dragging and coordinates beyond column 223.
    if (define_key("\033[<", RMP_MOUSE) == OK) {
        fputs("\033[?1002h\033[?1006h", stdout); fflush(stdout);
    }
}
static inline void rmp_finish(void) {
    fputs("\033[?1006l\033[?1002l", stdout); fflush(stdout);
    keypad(stdscr, FALSE); curs_set(1); endwin();
}
static inline int rmp_mouse_event(int *x, int *y) {
    int fields[3] = {0}, i = 0;
    wtimeout(stdscr, 30);
    for (int n = 0; n < 24; n++) {
        int ch = wgetch(stdscr);
        if (ch >= '0' && ch <= '9' && fields[i] < 100000) {
            fields[i] = fields[i] * 10 + ch - '0';
        } else if (ch == ';' && i < 2) {
            ++i;
        } else if ((ch == 'M' || ch == 'm') && i == 2) {
            *x = fields[1] - 1; *y = fields[2] - 1;
            return ch == 'm' ? 3 : fields[0];
        } else break;
    }
    return -1;
}

// Truncate by terminal cells, never UTF-8 bytes. Do not interpret control
// characters embedded in untrusted metadata, including bidi overrides.
static inline void rmp_put(int x, int y, int width, const char *text, int ink, int bold, int inverse) {
    if (width <= 0 || wmove(stdscr, y, x) == ERR) return;
    if (width > COLS - x) width = COLS - x;
    int attr = ink < COLOR_PAIRS ? COLOR_PAIR(ink) : 0;
    if (ink == 1 && COLORS < 256) attr |= A_DIM;
    if (bold) attr |= A_BOLD;
    if (inverse) attr |= A_REVERSE;
    wattrset(stdscr, attr);
    mbstate_t state = {0};
    wchar_t buf[128];
    int count = 0;
    while (*text && width > 0) {
        wchar_t wc;
        size_t n = mbrtowc(&wc, text, 4, &state);
        if (!n || n > 4) break;
        text += n;
        if (wc < 32 || (wc >= 127 && wc < 160) || (wc >= 0x2028 && wc <= 0x202e)
            || (wc >= 0x2066 && wc <= 0x2069) || wc == 0x200e || wc == 0x200f || wc == 0xfeff) continue;
        int cells = wcwidth(wc);
        if (cells < 0) continue;
        if (cells > width) break;
        width -= cells;
        buf[count++] = wc;
        if (count == 128) { waddnwstr(stdscr, buf, count); count = 0; }
    }
    if (count) waddnwstr(stdscr, buf, count);
}
static inline void rmp_frame(void) { wattrset(stdscr, A_NORMAL); werase(stdscr); }
static inline void rmp_present(void) { wrefresh(stdscr); }
