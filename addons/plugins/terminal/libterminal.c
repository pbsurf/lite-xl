#if _WIN32
  // https://devblogs.microsoft.com/commandline/windows-command-line-introducing-the-windows-pseudo-console-conpty/
  #if __MINGW32__ || __MINGW64__ // https://stackoverflow.com/questions/66419746/is-there-support-for-winpty-in-mingw-w64
    #define NTDDI_VERSION 0x0A000006 //NTDDI_WIN10_RS5
    #undef _WIN32_WINNT
    #define _WIN32_WINNT 0x0A00 // _WIN32_WINNT_WIN10
  #endif
  #include <windows.h>
  #include <wincon.h>
  #ifndef PSEUDOCONSOLE_INHERIT_CURSOR
    #define PSEUDOCONSOLE_INHERIT_CURSOR 0x1
  #endif
#else
  #ifndef _GNU_SOURCE
    #define _GNU_SOURCE // posix_openpt, ptsname
  #endif
  #include <unistd.h>
  #include <fcntl.h>
  #include <sys/ioctl.h>
  #include <sys/types.h>
  #include <sys/wait.h>
  #include <signal.h>
  #if __APPLE__
    #include <util.h>
  #else
    #include <pty.h>
  #endif
#endif
#include <stdint.h>
#include <stdio.h>
#include <assert.h>
#include <errno.h>
#include <stdlib.h>
#include <ctype.h>
#include <time.h>
#include <string.h>
#include <math.h>
#include <sys/stat.h>
#include "wcwidth.h"

#if _WIN32
  // ConPTY: Windows Terminal's (conpty.dll from Microsoft.Windows.Console.ConPTY, which starts
  // the OpenConsole.exe beside it) when both are beside this module, else Windows' own.
  // Windows 10's own drops mouse modes and mouse input (vim's wheel and clicks in WSL).
  typedef HRESULT (WINAPI *create_pseudo_console_t)(COORD, HANDLE, HANDLE, DWORD, HPCON*);
  typedef HRESULT (WINAPI *resize_pseudo_console_t)(HPCON, COORD);
  typedef void (WINAPI *close_pseudo_console_t)(HPCON);
  static create_pseudo_console_t create_pseudo_console = CreatePseudoConsole;
  static resize_pseudo_console_t resize_pseudo_console = ResizePseudoConsole;
  static close_pseudo_console_t close_pseudo_console = ClosePseudoConsole;
  static char conpty_path[MAX_PATH * 3]; // UTF-8; empty: Windows' own

  // Replaces the file name of `path` (a full path) with `name`; 0 if it wouldn't fit.
  static int replace_file_name(wchar_t* path, size_t size, const wchar_t* name) {
    wchar_t* slash = wcsrchr(path, L'\\');
    if (!slash || (size_t)(slash + 1 - path) + wcslen(name) + 1 > size)
      return 0;
    wcscpy(slash + 1, name);
    return 1;
  }

  static void load_conpty(void) {
    HMODULE self, conpty;
    wchar_t path[MAX_PATH];
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCWSTR)(void*)&load_conpty, &self))
      return;
    DWORD length = GetModuleFileNameW(self, path, MAX_PATH);
    if (length == 0 || length >= MAX_PATH)
      return;
    if (!replace_file_name(path, MAX_PATH, L"OpenConsole.exe") || GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES)
      return;
    if (!replace_file_name(path, MAX_PATH, L"conpty.dll") || !(conpty = LoadLibraryExW(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH)))
      return;
    create_pseudo_console_t create = (create_pseudo_console_t)(void*)GetProcAddress(conpty, "ConptyCreatePseudoConsole");
    resize_pseudo_console_t resize = (resize_pseudo_console_t)(void*)GetProcAddress(conpty, "ConptyResizePseudoConsole");
    close_pseudo_console_t close = (close_pseudo_console_t)(void*)GetProcAddress(conpty, "ConptyClosePseudoConsole");
    if (!create || !resize || !close) {
      FreeLibrary(conpty);
      return;
    }
    create_pseudo_console = create;
    resize_pseudo_console = resize;
    close_pseudo_console = close;
    if (!WideCharToMultiByte(CP_UTF8, 0, path, -1, conpty_path, sizeof(conpty_path), NULL, NULL))
      conpty_path[0] = 0;
  }
#endif

#ifdef LIBTERMINAL_STANDALONE
  #include <lua.h>
  #include <lauxlib.h>
  #include <lualib.h>
#else
  #define LITE_XL_PLUGIN_ENTRYPOINT
  #include <lite_xl_plugin_api.h>
#endif

#ifndef min
  static int min(int a, int b) { return a < b ? a : b; }
  static int max(int a, int b) { return a > b ? a : b; }
#endif

#define LIBTERMINAL_BACKBUFFER_PAGE_LINES 200
#define LIBTERMINAL_CHUNK_SIZE 4096
#define LIBTERMINAL_MAX_CHUNKS_PROCESSED 10
// Windows: what a read of the output can get, and the output pipe's buffer
#define LIBTERMINAL_WINDOWS_READ_SIZE 65536
#define LIBTERMINAL_MAX_LINE_WIDTH 1024
#define LIBTERMINAL_NAME_MAX 256
// hyperlinks (OSC 8) remembered: older ones are forgotten, their cells no
// longer links
#define LIBTERMINAL_LINKS 4096
#define LIBTERMINAL_DEFAULT_TAB_SIZE 8
// the second cell of a wide character (a noncharacter, never printed): lines()
// has it, so that characters there are cells; the view draws it as a space
// and leaves it out of copied text
#define LIBTERMINAL_WIDE_FILLER 0xFDD0

typedef enum attributes_e {
  // Colors
  ATTRIBUTE_UNSET_COLOR = 0,
  ATTRIBUTE_INVERSE_COLOR = 1,
  ATTRIBUTE_INDEX_COLOR = 2,
  ATTRIBUTE_RGB_COLOR = 3,
  ATTRIBUTE_UNTARGETED_COLOR = 4,
  // Attributes
  ATTRIBUTE_BOLD = 8,
  ATTRIBUTE_ITALIC = 16,
  ATTRIBUTE_UNDERLINE = 32,
  ATTRIBUTE_STYLING_MASK = (32 | 16 | 8)
} attributes_e;

typedef struct color_t {
  union {
    struct {
      uint8_t attributes;
      union {
        struct {
          uint8_t r;
          uint8_t g;
          uint8_t b;
        };
        uint8_t index;
      };
    };
    uint32_t value;
  };
} color_t;
static color_t indexed_color(uint8_t index) { return (color_t) { .attributes = ATTRIBUTE_INDEX_COLOR, .index = index }; }
static color_t rgb_color(uint8_t r, uint8_t g, uint8_t b) { return (color_t) { .attributes = ATTRIBUTE_RGB_COLOR, .r = r, .g = g, .b = b }; }
static color_t UNSET_COLOR = { .attributes = ATTRIBUTE_UNSET_COLOR, .index = 0 };
static color_t INVERSE_COLOR = { .attributes = ATTRIBUTE_INVERSE_COLOR, .index = 0 };
static color_t UNTARGETED_COLOR = { .attributes = ATTRIBUTE_UNTARGETED_COLOR, .index = 0 };

#define LIBTERMINAL_NO_STYLING (buffer_styling_t) { UNSET_COLOR, UNSET_COLOR }

typedef struct buffer_styling_t {
  union {
    struct {
      color_t foreground;
      color_t background;
    };
    uint64_t value;
  };
} buffer_styling_t;

typedef struct buffer_char_t {
  buffer_styling_t styling;
  uint32_t codepoint;
  uint32_t link;    // the hyperlink's id (OSC 8; 0: none), in what was padding
} buffer_char_t;

typedef struct backbuffer_page_t {
  struct backbuffer_page_t* prev;
  struct backbuffer_page_t* next;
  int columns, lines, line;
  buffer_char_t buffer[];
} backbuffer_page_t;

typedef enum view_e {
  VIEW_NORMAL_BUFFER = 0,
  VIEW_ALTERNATE_BUFFER = 1,
  VIEW_MAX = 2
} view_e;

typedef enum cursor_mode_e {
  CURSOR_SOLID         = 0,
  CURSOR_HIDDEN        = 1,
  CURSOR_BLINKING      = 2,
} cursor_mode_e;

typedef enum paste_mode_e {
  PASTE_NORMAL,
  PASTE_BRACKETED
} paste_mode_e;

typedef enum keys_mode_e {
  KEYS_MODE_NORMAL,
  KEYS_MODE_APPLICATION
} keys_mode_e;

typedef enum mouse_tracking_mode_e {
  MOUSE_TRACKING_NONE,
  MOUSE_TRACKING_X10,
  MOUSE_TRACKING_NORMAL
} mouse_tracking_mode_e;

typedef enum charset_e {
  CHARSET_US,
  CHARSET_DEC,
  CHARSET_OTHER
} charset_e;

typedef struct view_t {
  buffer_char_t* buffer;
  int* overflows; // I don't like this, but as a result of how this is architected, this is necessary to ensure proper line outputs.
  int cursor_x, cursor_y;
  int cursor_styling_inversed;
  buffer_styling_t cursor_styling; // What characters are currently being emitted as.
  cursor_mode_e cursor_mode;
  color_t palette[256];                // Custom palette as per the ^][4;#;rgb:24/04/3C command. The fuck?
  charset_e charset;
  int last_graphical_character; // for CSI b
  int tab_size;
  // The index of where the scrolling region starts/ends.
  // If enabled, disables shuffling of text to the scrollback
  // buffer. When applied, shifts cursor to the top, and allows you to write
  // text wherever. However, if you hit newline, at the bottom of the scroll region
  // shifts only that region up.
  int scrolling_region_start, scrolling_region_end;
  // the cursor saved by DECSC (ESC 7, CSI s), restored by DECRC (ESC 8, CSI u)
  int saved_cursor_x, saved_cursor_y;
  buffer_styling_t saved_styling;
  int saved_styling_inversed;
  charset_e saved_charset;
  int saved_origin_mode;
} view_t;

typedef enum mode_e {
  // Acts as a normal terminal, with a pty, and a shell.
  MODE_PTY,
  // Acts as a dummy; text is pumped in manually from lua.
  MODE_DUMMY
} mode_e;

typedef struct {
  int debug;                                         // If true, dumps output to working directory in a file called `terminal.log`.
  backbuffer_page_t* scrollback_buffer_end;          // End of the linked list.
  backbuffer_page_t* scrollback_buffer_start;        // Beginning of linked list.
  backbuffer_page_t* scrollback_target;              // Target based on scrollback_position.
  int scrollback_target_top_offset;                  // The offset that the top of the scrollback_target page is from the start of the buffer.
  int scrollback_total_lines;                        // Cached total amount of lines we can scroll bcak.
  int scrollback_position;                           // Canonical amount of lines we've scrolled back.
  int scrollback_limit;                              // The amount of lines we'll hold in memory maximum.
  int columns, lines;
  view_e current_view;
  view_t views[VIEW_MAX];                            // Normally just two buffers, normal, and alternate.
  paste_mode_e paste_mode;
  int paste_mode_count;                              // Times bracketed paste was turned on, ever.
  mode_e mode;                                       // The mode the terminal is in. 
  int reporting_focus;                               // Enables/disbles reporting focus.
  // Modes of the terminal, not of a buffer: programs set them on either side of
  // switching to the alternate buffer (vim turns the mouse on before, off after).
  keys_mode_e cursor_keys_mode;
  keys_mode_e keypad_keys_mode;
  mouse_tracking_mode_e mouse_tracking_mode;         // which events are reported
  int mouse_sgr;                                     // reported as SGR (1006), else as X10
  int mouse_motion;                                  // also motion: 1 with a button held (1002), 2 any (1003)
  int no_autowrap;                                   // DECAWM off (CSI ? 7 l): the last column is overwritten
  int origin_mode;                                   // DECOM (CSI ? 6 h): rows count from the region's top
  char name[LIBTERMINAL_NAME_MAX];                   // Window name, set with OS command.
  char buffered_sequence[LIBTERMINAL_CHUNK_SIZE];
  int sequence_overflow;                             // The OS command buffered was too long.
  char utf8_pending[4];                              // A character cut off at the end of a read,
  int utf8_pending_length;                           // completed by the next one.
  uint32_t link;                                     // The hyperlink of text written now (0: none).
  uint32_t last_link;                                // The id of the newest hyperlink (0: none yet).
  char* links[LIBTERMINAL_LINKS];                    // Hyperlinks' URIs, by id % LIBTERMINAL_LINKS.
  int output_ended;                                  // The pty's output ended (the shell exited).
  int has_exited, exit_code, exit_signal;            // The child's status once reaped (-1: none).
  long long lines_scrolled;                          // Lines ever scrolled off the top into the scrollback.
  #if _WIN32
    PROCESS_INFORMATION process_information;
    HPCON hpcon;                                       // Closed once the program has exited (update).
    HANDLE topty;
    HANDLE frompty;                                    // Our end of the output: a named pipe, read overlapped.
    OVERLAPPED read_overlapped;                        // Its event is set once a read has completed.
    char* read_buffer;                                 // LIBTERMINAL_WINDOWS_READ_SIZE bytes.
    int read_pending;                                  // A read is under way, or done and not yet taken.
  #else
    int master;                                        // FD for pty.
    int slave;                                         // Its slave, held open by open_pty() (0: none).
    pid_t pid;                                         // pid for shell.
  #endif
} terminal_t;


// The length of the UTF-8 character a byte starts; 0 for a continuation byte or
// one that can't start a character.
static int utf8_sequence_length(unsigned char c) {
  if (c < 0x80) return 1;
  if (c < 0xC0) return 0;
  if (c < 0xE0) return 2;
  if (c < 0xF0) return 3;
  if (c < 0xF8) return 4;
  return 0;
}

// Decodes the character at p, reading no more than len bytes. A malformed one is
// U+FFFD, taking its first byte and the continuation bytes that follow it.
static int utf8_to_codepoint(const char *p, int len, unsigned *dst) {
  const unsigned char *up = (const unsigned char*)p;
  int n = utf8_sequence_length(up[0]);
  if (n == 1) {
    *dst = up[0];
    return 1;
  }
  unsigned res = n == 2 ? up[0] & 0x1F : n == 3 ? up[0] & 0x0F : up[0] & 0x07;
  int i = 1;
  for (; i < n && i < len && (up[i] & 0xC0) == 0x80; ++i)
    res = (res << 6) | (up[i] & 0x3F);
  if (n == 0 || i < n) {
    while (i < len && i < 4 && (up[i] & 0xC0) == 0x80)
      ++i;
    res = 0xFFFD;
  }
  *dst = res;
  return i;
}

// How many bytes at the end of str are a character cut off by the end of the read.
static int utf8_incomplete_tail(const char* str, int len) {
  for (int i = 1; i <= 3 && i <= len; ++i) {
    unsigned char c = str[len - i];
    if ((c & 0xC0) == 0x80)
      continue;
    return utf8_sequence_length(c) > i ? i : 0;
  }
  return 0;
}

static int codepoint_to_utf8(unsigned int codepoint, char* target) {
  if (codepoint < 128) {
    *(target++) = codepoint;
    return 1;
  } else if (codepoint < 2048) {
    *(target++) = 0xC0 | (codepoint >> 6);
    *(target++) = 0x80 | ((codepoint >> 0) & 0x3F);
    return 2;
  } else if (codepoint < 65536) {
    *(target++) = 0xE0 | (codepoint >> 12);
    *(target++) = 0x80 | ((codepoint >> 6) & 0x3F);
    *(target++) = 0x80 | ((codepoint >> 0) & 0x3F);
    return 3;
  }
  *(target++) = 0xF0 | (codepoint >> 18);
  *(target++) = 0x80 | ((codepoint >> 12) & 0x3F);
  *(target++) = 0x80 | ((codepoint >> 6) & 0x3F);
  *(target++) = 0x80 | ((codepoint >> 0) & 0x3F);
  return 4;
}

// Starts searching for the desired scrollback page based on offset, given the starting page of start; should pass NULL if you don't care.
// Target should contain the desired offset, top_offset should match the top offset of start, if start is not null.
static backbuffer_page_t* terminal_find_scrollback_page(terminal_t* terminal, backbuffer_page_t* start, int* offset, int* top_offset) {
  if (!terminal->scrollback_buffer_start || *offset <= 0) {
    *offset = 0;
    *top_offset = 0;
    return NULL;
  }
  while (*offset > *top_offset) {
    if (!start) {
      start = terminal->scrollback_buffer_start;
      *top_offset = start->line;
    } else {
      if (!start->prev) {
        *offset = *top_offset;
        return start;
      }
      start = start->prev;
      *top_offset += start->line;
    }
  }
  while (*offset < (*top_offset - start->line)) {
    if (!start->next) {
      *offset = 0;
      *top_offset = 0;
      return NULL;
    }
    *top_offset -= start->line;
    start = start->next;
  }
  return start;
}

static int terminal_scrollback(terminal_t* terminal, int target) {
  terminal->scrollback_target = terminal_find_scrollback_page(terminal, terminal->scrollback_target, &target, &terminal->scrollback_target_top_offset);
  terminal->scrollback_position = target;
  return terminal->scrollback_position;
}

static int terminal_output(terminal_t* terminal, const char* str, int len);
static void terminal_input(terminal_t* terminal, const char* str, int len) {
  if (terminal->mode == MODE_PTY) {
    #ifdef _WIN32
      WriteFile(terminal->topty, str, len, NULL, NULL);
    #else
      write(terminal->master, str, len);
    #endif
  } else
    terminal_output(terminal, str, len);
}

static void terminal_clear_scrollback_buffer(terminal_t* terminal) {
  backbuffer_page_t* scrollback_buffer = terminal->scrollback_buffer_start;
  while (scrollback_buffer) {
      backbuffer_page_t* prev = scrollback_buffer->prev;
      free(scrollback_buffer);
      scrollback_buffer = prev;
  }
  terminal->scrollback_buffer_start = NULL;
  terminal->scrollback_buffer_end = NULL;
  terminal->scrollback_target = NULL;
  terminal->scrollback_target_top_offset = 0;
  terminal->scrollback_total_lines = 0;
}

// Scrolls rows [top, bottom) of the current view up by n rows (down if n < 0),
// blanking the rows that come in; the rows' wrap flags move with them.
static void terminal_scroll_rows(terminal_t* terminal, int top, int bottom, int n) {
  view_t* view = &terminal->views[terminal->current_view];
  int columns = terminal->columns;
  top = max(top, 0);
  bottom = min(bottom, terminal->lines);
  int rows = bottom - top;
  if (rows <= 0 || n == 0)
    return;
  int count = min(n < 0 ? -n : n, rows);
  int kept = rows - count;
  int from = n > 0 ? top + count : top, to = n > 0 ? top : top + count;
  int blank = n > 0 ? bottom - count : top;
  memmove(&view->buffer[columns * to], &view->buffer[columns * from], sizeof(buffer_char_t) * columns * kept);
  memmove(&view->overflows[to], &view->overflows[from], sizeof(int) * kept);
  memset(&view->buffer[columns * blank], 0, sizeof(buffer_char_t) * columns * count);
  memset(&view->overflows[blank], 0, sizeof(int) * count);
}

static int terminal_region_top(terminal_t* terminal) {
  view_t* view = &terminal->views[terminal->current_view];
  return view->scrolling_region_start == -1 ? 0 : min(view->scrolling_region_start, terminal->lines - 1);
}

static int terminal_region_end(terminal_t* terminal) {
  view_t* view = &terminal->views[terminal->current_view];
  return view->scrolling_region_end == -1 ? terminal->lines : min(view->scrolling_region_end, terminal->lines);
}

// Scrolls up one line: the scrolling region if one is set, else the whole view
// (the normal buffer's top line going to the scrollback).
static void terminal_shift_buffer(terminal_t* terminal) {
  view_t* view = &terminal->views[terminal->current_view];

  if (view->scrolling_region_start != -1 && view->scrolling_region_end != -1) {
    terminal_scroll_rows(terminal, terminal_region_top(terminal), terminal_region_end(terminal), 1);
    return;
  }
  if (terminal->current_view == VIEW_NORMAL_BUFFER) {
    if (terminal->scrollback_total_lines++ > terminal->scrollback_limit) {
      backbuffer_page_t* page = terminal->scrollback_buffer_end;
      if (page->next)
        page->next->prev = NULL;
      terminal->scrollback_buffer_end = page->next;
      terminal->scrollback_total_lines -= page->line;
      free(page);
    }
    if (!terminal->scrollback_buffer_start || terminal->scrollback_buffer_start->columns != terminal->columns || terminal->scrollback_buffer_start->line >= terminal->scrollback_buffer_start->lines) {
      backbuffer_page_t* page = calloc(sizeof(backbuffer_page_t) + LIBTERMINAL_BACKBUFFER_PAGE_LINES*terminal->columns*sizeof(buffer_char_t) + sizeof(int)*LIBTERMINAL_BACKBUFFER_PAGE_LINES, 1);
      if (!terminal->scrollback_buffer_start)
        terminal->scrollback_buffer_end = page;
      backbuffer_page_t* prev = terminal->scrollback_buffer_start;
      page->prev = prev;
      if (prev)
        prev->next = page;
      terminal->scrollback_buffer_start = page;
      page->lines = LIBTERMINAL_BACKBUFFER_PAGE_LINES;
      page->columns = terminal->columns;
      page->line = 0;
    }
    memcpy(&terminal->scrollback_buffer_start->buffer[terminal->scrollback_buffer_start->line * terminal->columns], &view->buffer[0], sizeof(buffer_char_t) * terminal->columns);
    terminal->lines_scrolled++;
    int* backbuffer_overflows = (int*)&terminal->scrollback_buffer_start->buffer[LIBTERMINAL_BACKBUFFER_PAGE_LINES*terminal->scrollback_buffer_start->columns];
    backbuffer_overflows[terminal->scrollback_buffer_start->line] = view->overflows[0];
    terminal->scrollback_buffer_start->line++;
  }
  memmove(&view->buffer[0], &view->buffer[terminal->columns], sizeof(buffer_char_t) * terminal->columns * (terminal->lines - 1));
  memmove(&view->overflows[0], &view->overflows[1], sizeof(int) * (terminal->lines - 1));
  memset(&view->buffer[terminal->columns * (terminal->lines - 1)], 0, sizeof(buffer_char_t) * terminal->columns);
  view->overflows[terminal->lines - 1] = 0;
}

// Switches between the normal and the alternate buffer (the alternate one cleared
// on the way in); switching to the current one does nothing. As in xterm, the
// cursor, its styling and the scrolling region are the terminal's and carry over.
static void terminal_switch_buffer(terminal_t* terminal, view_e to) {
  if (terminal->current_view == to)
    return;
  view_t* from = &terminal->views[terminal->current_view];
  view_t* view = &terminal->views[to];
  view->cursor_x = from->cursor_x;
  view->cursor_y = from->cursor_y;
  view->cursor_styling = from->cursor_styling;
  view->cursor_styling_inversed = from->cursor_styling_inversed;
  view->scrolling_region_start = from->scrolling_region_start;
  view->scrolling_region_end = from->scrolling_region_end;
  terminal->current_view = to;
  if (to == VIEW_ALTERNATE_BUFFER) {
    memset(view->buffer, 0, sizeof(buffer_char_t) * terminal->columns * terminal->lines);
    memset(view->overflows, 0, terminal->lines * sizeof(int));
    for (int i = 0; i < 256; ++i)
      view->palette[i] = indexed_color(i);
  }
}

static int parse_number(const char* seq, int def) {
  if (seq[0] >= '0' && seq[0] <= '9')
    return atoi(seq);
  return def;
}

typedef enum terminal_escape_type_e {
  ESCAPE_TYPE_NONE,
  ESCAPE_TYPE_OPEN,
  ESCAPE_TYPE_CSI,
  ESCAPE_TYPE_OS,
  ESCAPE_TYPE_FIXED_WIDTH,
  ESCAPE_TYPE_UNKNOWN
} terminal_escape_type_e;


static int translate_charset(charset_e charset, int codepoint);

// Line feed: down a line, the region scrolling when the cursor is at its bottom
// margin; below the region, down to the screen's last line, where it stops (as
// in xterm). Returns 1 if it scrolled.
static int terminal_line_feed(terminal_t* terminal) {
  view_t* view = &terminal->views[terminal->current_view];
  if (view->cursor_y == terminal_region_end(terminal) - 1) {
    terminal_shift_buffer(terminal);
    return 1;
  }
  if (view->cursor_y < terminal->lines - 1)
    ++view->cursor_y;
  return 0;
}

// Writes a printable character at the cursor and moves it on. The cursor is left
// past the last column after writing there: the next character wraps (xterm's
// pending wrap), unless a move or an edit puts the cursor back first.
// A wide character takes two cells, the second holding LIBTERMINAL_WIDE_FILLER,
// and wraps early rather than be split. Zero-width ones (combining marks,
// variation selectors) are dropped, as a cell holds one codepoint: the columns
// stay where the program counts them.
static void terminal_put_char(terminal_t* terminal, unsigned int codepoint, int* total_shifts) {
  view_t* view = &terminal->views[terminal->current_view];
  codepoint = translate_charset(view->charset, codepoint);
  int width = min(codepoint_width(codepoint), terminal->columns);
  if (width == 0)
    return;
  if (view->cursor_x + width > terminal->columns) {
    if (terminal->no_autowrap)
      view->cursor_x = terminal->columns - width;
    else {
      view->overflows[view->cursor_y] = 1;
      view->cursor_x = 0;
      *total_shifts += terminal_line_feed(terminal);
    }
  }
  buffer_char_t* row = &view->buffer[view->cursor_y * terminal->columns];
  int x = view->cursor_x;
  // overwriting half of a wide character blanks the other half
  if (x > 0 && row[x].codepoint == LIBTERMINAL_WIDE_FILLER)
    row[x - 1].codepoint = ' ';
  if (x + width < terminal->columns && row[x + width].codepoint == LIBTERMINAL_WIDE_FILLER)
    row[x + width].codepoint = ' ';
  row[x] = (buffer_char_t){ view->cursor_styling, codepoint, terminal->link };
  if (width == 2)
    row[x + 1] = (buffer_char_t){ view->cursor_styling, LIBTERMINAL_WIDE_FILLER, terminal->link };
  view->last_graphical_character = codepoint;
  view->cursor_x += width;
  // without autowrap, no wrap is pending: the cursor stays on the last column
  if (terminal->no_autowrap)
    view->cursor_x = min(view->cursor_x, terminal->columns - 1);
}

// The row a program addresses as 1-based row: in origin mode, counted from the
// scrolling region's top and kept in the region.
static int terminal_address_row(terminal_t* terminal, int row) {
  if (!terminal->origin_mode)
    return max(min(row - 1, terminal->lines - 1), 0);
  return max(min(terminal_region_top(terminal) + row - 1, terminal_region_end(terminal) - 1), terminal_region_top(terminal));
}

static void terminal_save_cursor(terminal_t* terminal, view_t* view) {
  view->saved_origin_mode = terminal->origin_mode;
  view->saved_cursor_x = view->cursor_x;
  view->saved_cursor_y = view->cursor_y;
  view->saved_styling = view->cursor_styling;
  view->saved_styling_inversed = view->cursor_styling_inversed;
  view->saved_charset = view->charset;
}

static void terminal_restore_cursor(terminal_t* terminal, view_t* view) {
  terminal->origin_mode = view->saved_origin_mode;
  view->cursor_x = min(view->saved_cursor_x, terminal->columns);
  view->cursor_y = min(view->saved_cursor_y, terminal->lines - 1);
  view->cursor_styling = view->saved_styling;
  view->cursor_styling_inversed = view->saved_styling_inversed;
  view->charset = view->saved_charset;
}

// The id of a hyperlink to uri: the newest one's if it's the same (a link
// often ends and starts again around styling), else a new one.
static uint32_t terminal_add_link(terminal_t* terminal, const char* uri) {
  char** newest = &terminal->links[terminal->last_link % LIBTERMINAL_LINKS];
  if (terminal->last_link && *newest && strcmp(*newest, uri) == 0)
    return terminal->last_link;
  char* copy = strdup(uri);
  if (!copy)
    return 0;
  // 0 is no link
  if (++terminal->last_link == 0)
    ++terminal->last_link;
  char** slot = &terminal->links[terminal->last_link % LIBTERMINAL_LINKS];
  free(*slot);
  *slot = copy;
  return terminal->last_link;
}

// The URI of hyperlink id; NULL if it's none, or forgotten.
static const char* terminal_get_link(terminal_t* terminal, uint32_t id) {
  if (!id || terminal->last_link - id >= LIBTERMINAL_LINKS)
    return NULL;
  return terminal->links[id % LIBTERMINAL_LINKS];
}

static int terminal_escape_sequence(terminal_t* terminal, terminal_escape_type_e type, const char* seq) {
  #ifdef LIBTERMINAL_DEBUG_ESCAPE
  fprintf(stderr, "ESC");
  for (int i = 1; i < strlen(seq); ++i) {
    fprintf(stderr, "%c", seq[i]);
  }
  fprintf(stderr, "\n");
  #endif
  view_t* view = &terminal->views[terminal->current_view];
  int unhandled = 0;
  int end = (view->scrolling_region_end == -1 ? terminal->lines : view->scrolling_region_end);
  // a cursor past the last column (pending wrap) is back on it for moves and
  // edits, as in xterm: a move up after a full row, then text, doesn't wrap
  if (view->cursor_x >= terminal->columns && (
      (type == ESCAPE_TYPE_CSI && strchr("@ABCDEFGHJKPXbdf", seq[strlen(seq) - 1])) ||
      (type == ESCAPE_TYPE_FIXED_WIDTH && strchr("DEM", seq[1]))))
    view->cursor_x = terminal->columns - 1;
  if (type == ESCAPE_TYPE_CSI) {
    int seq_end = strlen(seq) - 1;
    switch (seq[seq_end]) {
      case '@': {
        int length = parse_number(&seq[2], 1);
        memmove(&view->buffer[terminal->columns * view->cursor_y + view->cursor_x + length], &view->buffer[terminal->columns * view->cursor_y + view->cursor_x], sizeof(buffer_char_t) * max(terminal->columns - (view->cursor_x + length), 0));
        for (int i = view->cursor_x; i < min(view->cursor_x + length, terminal->columns); ++i) {
          view->buffer[terminal->columns * view->cursor_y + i].codepoint = ' ';
          view->buffer[terminal->columns * view->cursor_y + i].link = 0;
        }
      } break;
      // moving up or down stops at the scrolling region's margin when the
      // cursor is in the region, as in xterm
      case 'A':
      case 'F': {
        int top = view->cursor_y >= terminal_region_top(terminal) ? terminal_region_top(terminal) : 0;
        view->cursor_y = max(view->cursor_y - max(parse_number(&seq[2], 1), 1), top);
        if (seq[seq_end] == 'F')
          view->cursor_x = 0;
      } break;
      case 'B':
      case 'E': {
        int bottom = view->cursor_y < end ? end - 1 : terminal->lines - 1;
        view->cursor_y = min(view->cursor_y + max(parse_number(&seq[2], 1), 1), bottom);
        if (seq[seq_end] == 'E')
          view->cursor_x = 0;
      } break;
      case 'C': view->cursor_x = min(view->cursor_x + max(parse_number(&seq[2], 1), 1), terminal->columns - 1); break;
      case 'D': view->cursor_x = max(view->cursor_x - max(parse_number(&seq[2], 1), 1), 0); break;
      case 'G': view->cursor_x = min(max(max(parse_number(&seq[2], 1), 1) - 1, 0), terminal->columns - 1); break;
      case 'f':
      case 'H': {
        int semicolon = -1;
        for (semicolon = 2; semicolon < seq_end && seq[semicolon] != ';'; ++semicolon);
        // either parameter may be left out: CSI 5 H is row 5, column 1
        view->cursor_y = terminal_address_row(terminal, parse_number(&seq[2], 1));
        view->cursor_x = seq[semicolon] != ';' ? 0 :
          max(min(parse_number(&seq[semicolon+1], 1) - 1, terminal->columns - 1), 0);
      } break;
      case 'J': {
        switch (seq[2]) {
          case '1':
            for (int y = 0; y <= view->cursor_y; ++y) {
              int w = y == view->cursor_y ? (view->cursor_x+1) : terminal->columns;
              memset(&view->buffer[terminal->columns * y], 0, sizeof(buffer_char_t) * w);
            }
            // an erased line end doesn't wrap: copied text gets its newline back
            memset(view->overflows, 0, sizeof(int) * view->cursor_y);
          break;
          // the scrollback only, the screen kept (xterm's)
          case '3':
            terminal_clear_scrollback_buffer(terminal);
          break;
          // the whole screen; the cursor stays where it is
          case '2':
            memset(view->buffer, 0, sizeof(buffer_char_t) * (terminal->columns * terminal->lines));
            memset(view->overflows, 0, sizeof(int) * terminal->lines);
          break;
          default:
            for (int y = view->cursor_y; y < terminal->lines; ++y) {
              int x = y == view->cursor_y ? view->cursor_x : 0;
              memset(&view->buffer[terminal->columns * y + x], 0, sizeof(buffer_char_t) * (terminal->columns - x));
              view->overflows[y] = 0;
            }
          break;
        }
      } break;
      case 'K': {
        int s, e;
        switch (seq[2]) {
          case '1': s = 0; e = view->cursor_x + 1; break;
          case '2': s = 0; e = terminal->columns; break;
          default: s = view->cursor_x; e = terminal->columns; break;
        }
        for (int i = s; i < e; ++i)
          view->buffer[view->cursor_y * terminal->columns + i] = (buffer_char_t){ view->cursor_styling, ' ' };
        if (e == terminal->columns)
          view->overflows[view->cursor_y] = 0;
      } break;
      // insert / delete lines at the cursor, within the scrolling region
      case 'L':
      case 'M': {
        int length = max(parse_number(&seq[2], 1), 1);
        if (view->cursor_y >= terminal_region_top(terminal) && view->cursor_y < end) {
          terminal_scroll_rows(terminal, view->cursor_y, end, seq[seq_end] == 'L' ? -length : length);
          view->cursor_x = 0;
        }
      } break;
      // scroll up / down: the scrolling region, or the whole view
      case 'S': {
        int length = min(max(parse_number(&seq[2], 1), 1), terminal->lines);
        for (int i = 0; i < length; ++i)
          terminal_shift_buffer(terminal);
      } break;
      case 'T': {
        if (strchr(seq, ';')) // with more parameters, xterm's mouse highlight tracking
          unhandled = 1;
        else
          terminal_scroll_rows(terminal, terminal_region_top(terminal), end, -max(parse_number(&seq[2], 1), 1));
      } break;
      case 'P': {
        int length = parse_number(&seq[2], 1);
        for (int i = view->cursor_x; i < terminal->columns; ++i) {
          if (i + length < terminal->columns)
            view->buffer[view->cursor_y * terminal->columns + i] = view->buffer[view->cursor_y * terminal->columns + i + length];
          else {
            view->buffer[view->cursor_y * terminal->columns + i].codepoint = ' ';
            view->buffer[view->cursor_y * terminal->columns + i].link = 0;
          }
        }
      } break;
      case 'X': {
        int length = parse_number(&seq[2], 1);
        for (int i = view->cursor_x; i < view->cursor_x + length && i < terminal->columns; ++i)
          view->buffer[view->cursor_y * terminal->columns + i] = (buffer_char_t){ view->cursor_styling, ' ' };
      } break;
      // repeat the last character: written as many more times, moving the cursor on
      case 'b': {
        if (view->last_graphical_character) {
          int length = min(max(parse_number(&seq[2], 1), 1), terminal->columns * terminal->lines);
          unsigned int codepoint = view->last_graphical_character;
          charset_e charset = view->charset;
          view->charset = CHARSET_US; // translated already
          int shifts = 0;
          for (int i = 0; i < length; ++i)
            terminal_put_char(terminal, codepoint, &shifts);
          view->charset = charset;
        }
      } break;
      // save and restore the cursor; with parameters, CSI s is DECSLRM (margins)
      case 's': if (seq_end == 2) terminal_save_cursor(terminal, view); else unhandled = 1; break;
      case 'u': if (seq_end == 2) terminal_restore_cursor(terminal, view); else unhandled = 1; break;
      case 'c': {
        if (seq[2] == '>') // secondary: as xterm 277, the first with SGR mouse (1006)
          terminal_input(terminal, "\033[>0;277;0c", 11);
        else if (seq[2] != '=')
          terminal_input(terminal, "\033[?1;2c", 7);
      } break;
      case 'd': view->cursor_y = terminal_address_row(terminal, parse_number(&seq[2], 1)); break;
      case 'h': {
        if (seq[2] == '?') {
          const char* next = &seq[3];
          while (next) {
            switch (parse_number(next, 0)) {
              case 1: terminal->cursor_keys_mode = KEYS_MODE_APPLICATION; break;
              // origin mode, set or reset, homes the cursor
              case 6: terminal->origin_mode = 1; view->cursor_x = 0; view->cursor_y = terminal_address_row(terminal, 1); break;
              case 7: terminal->no_autowrap = 0; break;
              case 2026: break; // synchronized output: everything is shown as it comes
              case 9: terminal->mouse_tracking_mode = MOUSE_TRACKING_X10; break;
              case 12: view->cursor_mode = CURSOR_BLINKING; break;
              case 25: view->cursor_mode = CURSOR_SOLID; break;
              // normal tracking (presses, releases, the wheel), and with motion
              // while a button is held (1002, button-event) or always (1003, any-event)
              case 1000: case 1002: case 1003:
                terminal->mouse_tracking_mode = MOUSE_TRACKING_NORMAL;
                switch (parse_number(next, 0)) {
                  case 1002: terminal->mouse_motion = 1; break;
                  case 1003: terminal->mouse_motion = 2; break;
                  default: terminal->mouse_motion = 0; break;
                }
              break;
              case 1006: terminal->mouse_sgr = 1; break;
              case 1004: terminal->reporting_focus = 1; break;
              case 1047: terminal_switch_buffer(terminal, VIEW_ALTERNATE_BUFFER); break;
              // as xterm: the cursor saved (in the current buffer), then the switch
              case 1049:
                terminal_save_cursor(terminal, view);
                terminal_switch_buffer(terminal, VIEW_ALTERNATE_BUFFER);
              break;
              case 2004: terminal->paste_mode = PASTE_BRACKETED; ++terminal->paste_mode_count; break;
              default: unhandled = 1; break;
            }
            if ((next = strstr(next, ";")))
              next++;
          }
        }
      } break;
      case 'l': {
        if (seq[2] == '?') {
          const char* next = &seq[3];
          while (next) {
            switch (parse_number(next, 0)) {
              case 1: terminal->cursor_keys_mode = KEYS_MODE_NORMAL; break;
              case 6: terminal->origin_mode = 0; view->cursor_x = 0; view->cursor_y = 0; break;
              case 7: terminal->no_autowrap = 1; break;
              case 2026: break;
              case 9: terminal->mouse_tracking_mode = MOUSE_TRACKING_NONE; break;
              case 12: view->cursor_mode = CURSOR_SOLID; break;
              case 25: view->cursor_mode = CURSOR_HIDDEN; break;
              case 1000: case 1002: case 1003: terminal->mouse_tracking_mode = MOUSE_TRACKING_NONE; terminal->mouse_motion = 0; break;
              case 1006: terminal->mouse_sgr = 0; break;
              case 1004: terminal->reporting_focus = 0; break;
              case 1047: terminal_switch_buffer(terminal, VIEW_NORMAL_BUFFER); break;
              // as xterm: back to the normal buffer, and its saved cursor restored
              case 1049:
                terminal_switch_buffer(terminal, VIEW_NORMAL_BUFFER);
                terminal_restore_cursor(terminal, &terminal->views[VIEW_NORMAL_BUFFER]);
              break;
              case 2004: terminal->paste_mode = PASTE_NORMAL; break;
              default: unhandled = 1; break;
            }
            if (next = strstr(next, ";"))
              next++;
          }
        }
      } break;
      case 'm': {
        int offset = 2;
        enum DisplayState {
          DISPLAY_STATE_NONE,
          DISPLAY_STATE_COLOR_MODE,
          DISPLAY_STATE_COLOR_VALUE_IDX,
          DISPLAY_STATE_COLOR_VALUE_R,
          DISPLAY_STATE_COLOR_VALUE_G,
          DISPLAY_STATE_COLOR_VALUE_B
        };
        enum DisplayState state = DISPLAY_STATE_NONE;
        uint8_t r = 0,g = 0,b = 0;
        int foreground = 0;
        while (1) {
          color_t target_color = UNTARGETED_COLOR;
          int target_foreground = 0;
          switch (state) {
            case DISPLAY_STATE_NONE: {
              int display_number = parse_number(&seq[offset], 0);
              switch (display_number) {
                case 0  : view->cursor_styling = LIBTERMINAL_NO_STYLING; view->cursor_styling_inversed = 0; break;
                case 1  : view->cursor_styling.foreground.attributes |= ATTRIBUTE_BOLD; break;
                case 3  : view->cursor_styling.foreground.attributes |= ATTRIBUTE_ITALIC; break;
                case 4  : view->cursor_styling.foreground.attributes |= ATTRIBUTE_UNDERLINE; break;
                // off again: normal intensity (also ends dim, not drawn), not italic, not underlined
                case 22 : view->cursor_styling.foreground.attributes &= ~ATTRIBUTE_BOLD; break;
                case 23 : view->cursor_styling.foreground.attributes &= ~ATTRIBUTE_ITALIC; break;
                case 24 : view->cursor_styling.foreground.attributes &= ~ATTRIBUTE_UNDERLINE; break;
                case 27:
                case 7  : {
                  int is_inversed = display_number == 7;
                  if (is_inversed != view->cursor_styling_inversed) {
                    view->cursor_styling_inversed = is_inversed;
                    // swap the colors, the styling (bold...) staying on the foreground;
                    // the default colors stand in for each other: UNSET (the default
                    // of its side) <-> INVERSE (the default of the other side)
                    uint8_t styling = view->cursor_styling.foreground.attributes & ATTRIBUTE_STYLING_MASK;
                    color_t colors[2] = { view->cursor_styling.foreground, view->cursor_styling.background };
                    for (int i = 0; i < 2; ++i) {
                      colors[i].attributes &= ~ATTRIBUTE_STYLING_MASK;
                      if (colors[i].value == UNSET_COLOR.value)
                        colors[i] = INVERSE_COLOR;
                      else if (colors[i].value == INVERSE_COLOR.value)
                        colors[i] = UNSET_COLOR;
                    }
                    view->cursor_styling.foreground = colors[1];
                    view->cursor_styling.foreground.attributes |= styling;
                    view->cursor_styling.background = colors[0];
                  }
                } break;
                case 30 : target_foreground = 1; target_color = view->palette[0]; break;
                case 31 : target_foreground = 1; target_color = view->palette[1]; break;
                case 32 : target_foreground = 1; target_color = view->palette[2]; break;
                case 33 : target_foreground = 1; target_color = view->palette[3]; break;
                case 34 : target_foreground = 1; target_color = view->palette[4]; break;
                case 35 : target_foreground = 1; target_color = view->palette[5]; break;
                case 36 : target_foreground = 1; target_color = view->palette[6]; break;
                case 37 : target_foreground = 1; target_color = view->palette[7]; break;
                case 38 : state = DISPLAY_STATE_COLOR_MODE; foreground = 1; break;
                case 39 : target_foreground = 1; target_color = UNSET_COLOR; break;
                case 40 : target_foreground = 0; target_color = view->palette[0]; break;
                case 41 : target_foreground = 0; target_color = view->palette[1]; break;
                case 42 : target_foreground = 0; target_color = view->palette[2]; break;
                case 43 : target_foreground = 0; target_color = view->palette[3]; break;
                case 44 : target_foreground = 0; target_color = view->palette[4]; break;
                case 45 : target_foreground = 0; target_color = view->palette[5]; break;
                case 46 : target_foreground = 0; target_color = view->palette[6]; break;
                case 47 : target_foreground = 0; target_color = view->palette[7]; break;
                case 48 : state = DISPLAY_STATE_COLOR_MODE; foreground = 0; break;
                case 49 : target_foreground = 0; target_color = UNSET_COLOR; break;
                case 90 : target_foreground = 1; target_color = view->palette[8]; break;
                case 91 : target_foreground = 1; target_color = view->palette[9]; break;
                case 92 : target_foreground = 1; target_color = view->palette[10]; break;
                case 93 : target_foreground = 1; target_color = view->palette[11]; break;
                case 94 : target_foreground = 1; target_color = view->palette[12]; break;
                case 95 : target_foreground = 1; target_color = view->palette[13]; break;
                case 96 : target_foreground = 1; target_color = view->palette[14]; break;
                case 97 : target_foreground = 1; target_color = view->palette[15]; break;
                case 100: target_foreground = 0; target_color = view->palette[8]; break;
                case 101: target_foreground = 0; target_color = view->palette[9]; break;
                case 102: target_foreground = 0; target_color = view->palette[10]; break;
                case 103: target_foreground = 0; target_color = view->palette[11]; break;
                case 104: target_foreground = 0; target_color = view->palette[12]; break;
                case 105: target_foreground = 0; target_color = view->palette[13]; break;
                case 106: target_foreground = 0; target_color = view->palette[14]; break;
                case 107: target_foreground = 0; target_color = view->palette[15]; break;
                default: unhandled = 1; break;
              }
            } break;
            case DISPLAY_STATE_COLOR_MODE: state = parse_number(&seq[offset], 0) != 5 ? DISPLAY_STATE_COLOR_VALUE_R : DISPLAY_STATE_COLOR_VALUE_IDX; break;
            case DISPLAY_STATE_COLOR_VALUE_IDX:
              target_foreground = foreground;
              int idx = (parse_number(&seq[offset], 0) & 0xFF);
              target_color = view->palette[idx];
              state = DISPLAY_STATE_NONE;
            break;
            case DISPLAY_STATE_COLOR_VALUE_R: r = (parse_number(&seq[offset], 0) & 0xFF); state = DISPLAY_STATE_COLOR_VALUE_G; break;
            case DISPLAY_STATE_COLOR_VALUE_G: g = (parse_number(&seq[offset], 0) & 0xFF); state = DISPLAY_STATE_COLOR_VALUE_B; break;
            case DISPLAY_STATE_COLOR_VALUE_B: {
              target_foreground = foreground;
              b = parse_number(&seq[offset], 0) & 0xFF;
              target_color = rgb_color(r, g, b);
              state = DISPLAY_STATE_NONE;
            } break;
          }
          if (target_color.value != UNTARGETED_COLOR.value) {
            if (view->cursor_styling_inversed) {
              target_foreground = !target_foreground;
              // the default color of one side, set on the other
              if (target_color.value == UNSET_COLOR.value)
                target_color = INVERSE_COLOR;
            }
            if (target_foreground) {
              uint8_t attributes = view->cursor_styling.foreground.attributes;
              view->cursor_styling.foreground = target_color;
              view->cursor_styling.foreground.attributes |= (attributes & ATTRIBUTE_STYLING_MASK);
            } else
              view->cursor_styling.background = target_color;
          }
          char* next = strchr(&seq[offset], ';');
          if (!next)
            break;
          offset = (next - seq) + 1;
        }
        return 0;
      } break;
      case 'n': {
        if (parse_number(&seq[2], 0) == 6) {
          char buffer[32];
          int length = snprintf(buffer, sizeof(buffer), "\x1B[%d;%dR", view->cursor_y + 1, view->cursor_x + 1);
          terminal_input(terminal, buffer, length);
        } else
          unhandled = 1;
      } break;
      // DECSTBM: either margin may be left out (or 0), CSI r resetting both; the
      // whole screen as the region is none, so lines scroll into the scrollback.
      // An empty region is ignored, as by xterm.
      case 'r': {
        if (seq[2] == '?') { // xterm's restore of private modes
          unhandled = 1;
          break;
        }
        int semicolon = -1;
        for (semicolon = 2; semicolon < seq_end && seq[semicolon] != ';'; ++semicolon);
        int top = max(parse_number(&seq[2], 1), 1);
        int bottom = seq[semicolon] == ';' ? parse_number(&seq[semicolon+1], 0) : 0;
        bottom = min(bottom > 0 ? bottom : terminal->lines, terminal->lines);
        if (top >= bottom)
          break;
        int whole = top == 1 && bottom == terminal->lines;
        view->scrolling_region_start = whole ? -1 : top - 1;
        view->scrolling_region_end = whole ? -1 : bottom;
        view->cursor_x = 0;
        view->cursor_y = terminal_address_row(terminal, 1);
      } break;
      default: unhandled = 1; break;
    }
  } else if (type == ESCAPE_TYPE_OS) {
    switch (seq[2]) {
      case '0':
        if (strlen(seq) >= 5 && seq[3] == ';')
          snprintf(terminal->name, sizeof(terminal->name), "%s", &seq[4]);
      break;
      // hyperlink: ESC ] 8 ; params ; URI, the text written next links to the
      // URI; an empty one ends it
      case '8': {
        const char* uri = seq[3] == ';' ? strchr(&seq[4], ';') : NULL;
        if (uri && uri[1])
          terminal->link = terminal_add_link(terminal, uri + 1);
        else if (uri)
          terminal->link = 0;
        else
          unhandled = 1;
      } break;
      case '4': {
        int idx, r,g,b;
        if (sscanf(&seq[3], ";%d;rgb:%x/%x/%x", &idx, &r, &g, &b) == 4) {
          view->palette[idx] = rgb_color(r, g, b);
        } else
          unhandled = 1;
      } break;
      default: unhandled = 1; break;
    }
  } else if (type == ESCAPE_TYPE_FIXED_WIDTH) {
    switch (seq[1]) {
      case '#': { // Put in, to satisfy vttest.
        switch (seq[2]) {
          case '8':
            for (int y = 0; y < terminal->lines; ++y) {
              for (int x = 0; x < terminal->columns; ++x)
                view->buffer[y * terminal->columns + x] = (buffer_char_t){ view->cursor_styling, 'E' };
            }
          break;
          default: unhandled = 1; break;
        }
      } break;
      // index (and next line): down a line, scrolling at the region's bottom
      case 'D':
      case 'E':
        terminal_line_feed(terminal);
        if (seq[1] == 'E')
          view->cursor_x = 0;
      break;
      case '(':
        switch (seq[2]) {
          case '0': view->charset = CHARSET_DEC; break;
          case 'B': view->charset = CHARSET_US; break;
          default: view->charset = CHARSET_OTHER; break;
        }
      break;
      case '=': terminal->keypad_keys_mode = KEYS_MODE_APPLICATION; break;
      case '7': terminal_save_cursor(terminal, view); break;
      case '8': terminal_restore_cursor(terminal, view); break;
      case '>': terminal->keypad_keys_mode = KEYS_MODE_NORMAL; break;
      // reverse index: up a line, scrolling at the region's top
      case 'M':
        if (view->cursor_y == terminal_region_top(terminal))
          terminal_scroll_rows(terminal, view->cursor_y, end, -1);
        else if (view->cursor_y > 0)
          --view->cursor_y;
      break;
      default: unhandled = 1; break;
    }
  }

  if (unhandled) {
    #ifdef LIBTERMINAL_DEBUG_ESCAPE
      fprintf(stderr, "UNKNOWN ESCAPE SEQUENCE\n");
    #endif
    return -1;
  }
  return 0;
}


static terminal_escape_type_e get_terminal_escape_type(char a, int* fixed_width) {
  switch (a) {
    case '[': return ESCAPE_TYPE_CSI;
    case ']': return ESCAPE_TYPE_OS;
    case 'D':
    case 'E':
    case 'H':
    case 'M':
    case 'Z':
    case 'F':
    case '>':
    case '=':
    case '7':
    case '8':
    case 'c':
    case 'l':
    case 'm':
    case 'n':
    case 'o':
    case '|':
    case '}':
    case '~':
      *fixed_width = 2;
      return ESCAPE_TYPE_FIXED_WIDTH;
    case ' ':
    case '#':
    case '%':
    case '(':
    case ')':
    case '*':
    case '+':
      *fixed_width = 3;
      return ESCAPE_TYPE_FIXED_WIDTH;
  }
  return ESCAPE_TYPE_UNKNOWN;
}

static terminal_escape_type_e parse_partial_sequence(const char* seq, int len, int* fixed_width) {
  if (len == 0)
    return ESCAPE_TYPE_NONE;
  if (len == 1)
    return ESCAPE_TYPE_OPEN;
  return get_terminal_escape_type(seq[1], fixed_width);
}

static int translate_charset(charset_e charset, int codepoint) {
  if (charset == CHARSET_DEC) {
    switch (codepoint) {
      case 0x5F: codepoint = ' '; break;
      case 0x60: codepoint = 0x25C6; break;
      case 0x61: codepoint = 0x2592; break;
      case 0x62: codepoint = '\t'; break;
      case 0x63: codepoint = '\f'; break;
      case 0x64: codepoint = '\r'; break;
      case 0x65: codepoint = '\n'; break;
      case 0x66: codepoint = 0xB0; break;
      case 0x67: codepoint = 0xB1; break;
      case 0x68: codepoint = '\n'; break;
      case 0x69: codepoint = '\v'; break;
      case 0x6A: codepoint = 0x2518; break;
      case 0x6B: codepoint = 0x2510; break;
      case 0x6C: codepoint = 0x250C; break;
      case 0x6D: codepoint = 0x2514; break;
      case 0x6E: codepoint = 0x253C; break;
      case 0x70: codepoint = 0x23BB; break;
      case 0x71: codepoint = 0x2500; break;
      case 0x72: codepoint = 0x23BC; break;
      case 0x73: codepoint = 0x23BD; break;
      case 0x74: codepoint = 0x251C; break;
      case 0x75: codepoint = 0x2524; break;
      case 0x76: codepoint = 0x2534; break;
      case 0x77: codepoint = 0x252C; break;
      case 0x78: codepoint = 0x2502; break;
      case 0x79: codepoint = 0x2264; break;
      case 0x7A: codepoint = 0x2265; break;
      case 0x7B: codepoint = 0x03C0; break;
      case 0x7C: codepoint = 0x2260; break;
      case 0x7D: codepoint = 0x00A3; break;
      case 0x7E: codepoint = 0x00B7; break;
    }
  }
  return codepoint;
}

static int terminal_output_chunk(terminal_t* terminal, const char* str, int len) {
  unsigned int codepoint;
  int total_shifts = 0;
  int offset = 0;
  int buffered_sequence_index = strlen(terminal->buffered_sequence);
  view_t* view = &terminal->views[terminal->current_view];
  int fixed_width = -1;
  terminal_escape_type_e escape_type = parse_partial_sequence(terminal->buffered_sequence, buffered_sequence_index, &fixed_width);
  while (offset < len) {
    if (escape_type != ESCAPE_TYPE_NONE) {
      if (escape_type == ESCAPE_TYPE_OS) {
        // ends with BEL or ST (ESC backslash), seen as they come: either may be in the
        // next chunk. Too long for the buffer, its last byte is overwritten
        // (keeping an ESC there for ST) and the sequence is ignored.
        char c = str[offset];
        int end = 0;
        if (c == '\a') {
          end = 1;
        } else if (c == '\\' && terminal->buffered_sequence[buffered_sequence_index - 1] == 0x1B) {
          --buffered_sequence_index;
          end = 1;
        } else if (buffered_sequence_index < (int)sizeof(terminal->buffered_sequence) - 1) {
          terminal->buffered_sequence[buffered_sequence_index++] = c;
        } else {
          terminal->buffered_sequence[buffered_sequence_index - 1] = c;
          terminal->sequence_overflow = 1;
        }
        if (end) {
          terminal->buffered_sequence[buffered_sequence_index] = 0;
          if (!terminal->sequence_overflow)
            terminal_escape_sequence(terminal, escape_type, terminal->buffered_sequence);
          terminal->sequence_overflow = 0;
          view->last_graphical_character = 0;
          view = &terminal->views[terminal->current_view];
          buffered_sequence_index = 0;
          terminal->buffered_sequence[0] = 0;
          escape_type = ESCAPE_TYPE_NONE;
        }
        ++offset;
        continue;
      }
      // other sequences are short: one too long for the buffer is cut off
      if (buffered_sequence_index < (int)sizeof(terminal->buffered_sequence) - 2)
        terminal->buffered_sequence[buffered_sequence_index++] = str[offset];
      escape_type = parse_partial_sequence(terminal->buffered_sequence, buffered_sequence_index, &fixed_width);
      if (
        (escape_type == ESCAPE_TYPE_CSI && buffered_sequence_index > 2 && str[offset] >= 0x40 && str[offset] <= 0x7E) ||
        (escape_type == ESCAPE_TYPE_UNKNOWN && str[offset] == 0x1B) ||
        (escape_type == ESCAPE_TYPE_FIXED_WIDTH && buffered_sequence_index == fixed_width || str[offset] == 0x1B)
      ) {
        terminal->buffered_sequence[buffered_sequence_index++] = 0;
        terminal_escape_sequence(terminal, escape_type, terminal->buffered_sequence);
        view->last_graphical_character = 0;
        view = &terminal->views[terminal->current_view];
        buffered_sequence_index = 0;
        terminal->buffered_sequence[0] = 0;
        if (str[offset] == 0x1B && (escape_type == ESCAPE_TYPE_UNKNOWN || escape_type == ESCAPE_TYPE_FIXED_WIDTH)) {
          escape_type = ESCAPE_TYPE_OPEN;
          terminal->buffered_sequence[buffered_sequence_index++] = str[offset];
        } else {
          escape_type = ESCAPE_TYPE_NONE;
        }
      }
      ++offset;
    } else {
      offset += utf8_to_codepoint(&str[offset], len - offset, &codepoint);
      if (codepoint != '\033')
        view->last_graphical_character = 0;
      switch (codepoint) {
        case 0x00:
        case 0x01:
        case 0x02:
        case 0x03:
        case 0x04:
        case 0x05:
        case 0x06:
        case 0x07:
        break;
        case '\b': {
          view->cursor_x = min(view->cursor_x, terminal->columns - 1);
          if (view->cursor_x)
            --view->cursor_x;
        } break;
        case '\t': {
          view->cursor_x = (view->cursor_x + view->tab_size) - ((view->cursor_x + view->tab_size) % view->tab_size);
        } break;
        // line feed; vertical tab and form feed are the same, as in xterm
        case '\n':
        case 0x0B:
        case 0x0C: {
          view->cursor_x = min(view->cursor_x, terminal->columns - 1);
          total_shifts += terminal_line_feed(terminal);
        } break;
        case '\r': {
          view->cursor_x = 0;
        } break;
        case 0x0E:
        case 0x0F:
        case 0x11:
        case 0x12:
        case 0x13:
        case 0x14:
        case 0x15:
        case 0x16:
        case 0x17:
        case 0x18:
        case 0x19:
        case 0x1A:
          break;
        case 0x1B: { // escape
          terminal->buffered_sequence[0] = 0x1B;
          escape_type = ESCAPE_TYPE_OPEN;
          buffered_sequence_index = 1;
        } break;
        case 0x1C:
        case 0x1D:
        case 0x1E:
        case 0x1F:
          break;
        default:
          terminal_put_char(terminal, codepoint, &total_shifts);
        break;
      }
    }
  }
  terminal->buffered_sequence[buffered_sequence_index] = 0;
  return total_shifts;
}

#ifdef _WIN32
  // The output is read without a thread: one overlapped read is always under way (or done
  // and not yet taken), whose event, set when it completes, is what watch_source() gives
  // to wait on. Starts the next, unless one is under way; 0 if the output has ended.
  static int windows_start_read(terminal_t* terminal) {
    if (terminal->read_pending)
      return 1;
    // done at once, it's taken as a completion too: the event is set
    if (ReadFile(terminal->frompty, terminal->read_buffer, LIBTERMINAL_WINDOWS_READ_SIZE, NULL, &terminal->read_overlapped) || GetLastError() == ERROR_IO_PENDING) {
      terminal->read_pending = 1;
      return 1;
    }
    return 0;
  }

  // The pseudoconsole's output only ends when it's closed, not when the program exits (its
  // conhost stays): closed then, it writes what's left and ends it, as a pty does on POSIX.
  // watch_source() gives the process to wait on too, until then.
  static void windows_close_on_exit(terminal_t* terminal) {
    if (terminal->hpcon && terminal->process_information.hProcess && WaitForSingleObject(terminal->process_information.hProcess, 0) == WAIT_OBJECT_0) {
      close_pseudo_console(terminal->hpcon);
      terminal->hpcon = NULL;
    }
  }
#endif

// Output from the program, as it's read: a read can end in the middle of a
// character, whose start is kept for the next.
static int terminal_output(terminal_t* terminal, const char* str, int len) {
  if (terminal->debug)  {
    FILE* file = fopen("terminal.log", "ab");
    if (file) {
      fwrite(str, sizeof(char), len, file);
      fclose(file);
    }
  }
  int total_shifts = 0;
  if (terminal->utf8_pending_length > 0) {
    int needed = utf8_sequence_length(terminal->utf8_pending[0]);
    while (terminal->utf8_pending_length < needed && len > 0 && (*str & 0xC0) == 0x80) {
      terminal->utf8_pending[terminal->utf8_pending_length++] = *str++;
      --len;
    }
    if (terminal->utf8_pending_length < needed && len == 0)
      return 0;
    // complete, or cut short by a byte that isn't part of it (then it's U+FFFD)
    int pending_length = terminal->utf8_pending_length;
    terminal->utf8_pending_length = 0;
    total_shifts += terminal_output_chunk(terminal, terminal->utf8_pending, pending_length);
  }
  int tail = utf8_incomplete_tail(str, len);
  total_shifts += terminal_output_chunk(terminal, str, len - tail);
  memcpy(terminal->utf8_pending, &str[len - tail], tail);
  terminal->utf8_pending_length = tail;
  return total_shifts;
}

static int terminal_update(terminal_t* terminal, void (*callback)(char*, int, void*), void* data, int* total_shifts) {
  if (terminal->mode == MODE_DUMMY)
    return 0;
  int at_least_one = 0;
  #ifdef _WIN32
    if (terminal->output_ended || !terminal->frompty)
      return 0;
    windows_close_on_exit(terminal);
    // the reads that have completed, each followed by the next
    for (int reads = 0; terminal->read_pending; ++reads) {
      if (reads == LIBTERMINAL_MAX_CHUNKS_PROCESSED)
        return -1;
      DWORD len;
      if (!GetOverlappedResult(terminal->frompty, &terminal->read_overlapped, &len, FALSE)) {
        if (GetLastError() == ERROR_IO_INCOMPLETE)
          break;   // under way: nothing more yet
        // closed (ERROR_BROKEN_PIPE): the pseudoconsole has been, and written all it had
        terminal->read_pending = 0;
        terminal->output_ended = 1;
        break;
      }
      terminal->read_pending = 0;
      if (len > 0) {
        *total_shifts += terminal_output(terminal, terminal->read_buffer, len);
        if (callback)
          callback(terminal->read_buffer, len, data);
        at_least_one = 1;
      }
      if (!windows_start_read(terminal))
        terminal->output_ended = 1;
    }
    return at_least_one;
  #else
    // once it has ended there's nothing to read (a read would fail again)
    if (terminal->output_ended || !terminal->master)
      return 0;
    char chunk[LIBTERMINAL_CHUNK_SIZE];
    int len, chunks_processed = 0;
    do {
      len = read(terminal->master, chunk, sizeof(chunk));
      if (len == -1 && (errno == EAGAIN || errno == EWOULDBLOCK))
        return at_least_one;
      if (len == -1 && errno == EINTR)
        continue;
      if (len <= 0) {
        terminal->output_ended = 1;
        return at_least_one;
      }
      *total_shifts += terminal_output(terminal, chunk, len);
      if (callback)
        callback(chunk, len, data);
      at_least_one = 1;
    } while (chunks_processed++ < LIBTERMINAL_MAX_CHUNKS_PROCESSED);
  #endif
  return -1;
}

// Records the child's exit status if it has exited; on POSIX it's reaped then,
// so its pid is no longer ours to wait for or signal.
static void terminal_reap(terminal_t* terminal) {
  if (terminal->mode != MODE_PTY || terminal->has_exited)
    return;
  #if _WIN32
    DWORD exit_code;
    if (terminal->process_information.hProcess && GetExitCodeProcess(terminal->process_information.hProcess, &exit_code) && exit_code != STILL_ACTIVE) {
      terminal->has_exited = 1;
      terminal->exit_code = exit_code;
      terminal->exit_signal = -1;
    }
  #else
    int status;
    if (terminal->pid && waitpid(terminal->pid, &status, WNOHANG) > 0) {
      terminal->has_exited = 1;
      terminal->exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
      terminal->exit_signal = WIFSIGNALED(status) ? WTERMSIG(status) : -1;
      terminal->pid = 0;
    }
  #endif
}

// Closes the pty, hanging up on the child if it's still running; the
// buffers stay, so another child can be spawned on them. -1 if the child
// hasn't exited yet.
static int terminal_close_pty(terminal_t* terminal) {
  if (terminal->mode != MODE_PTY)
    return 0;
  #if _WIN32
    if (terminal->process_information.hProcess) {
      terminal_reap(terminal);
      if (!terminal->has_exited)
        TerminateProcess(terminal->process_information.hProcess, 1);
    }
    // Our end of the output is closed first: what the pseudoconsole still writes is unwanted,
    // and before Windows 11 24H2 Windows' own ClosePseudoConsole waits until it has written
    // it, which with no one reading (on this thread) could be forever. A closed pipe fails
    // its writes instead.
    if (terminal->frompty) {
      // the read's buffer and OVERLAPPED are the system's until it has stopped
      if (terminal->read_pending) {
        DWORD len;
        CancelIoEx(terminal->frompty, &terminal->read_overlapped);
        GetOverlappedResult(terminal->frompty, &terminal->read_overlapped, &len, TRUE);
        terminal->read_pending = 0;
      }
      CloseHandle(terminal->frompty);
      terminal->frompty = NULL;
    }
    if (terminal->hpcon) {
      close_pseudo_console(terminal->hpcon);
      terminal->hpcon = NULL;
    }
    if (terminal->topty) {
      CloseHandle(terminal->topty);
      terminal->topty = NULL;
    }
    if (terminal->read_overlapped.hEvent)
      CloseHandle(terminal->read_overlapped.hEvent);
    memset(&terminal->read_overlapped, 0, sizeof(terminal->read_overlapped));
    free(terminal->read_buffer);
    terminal->read_buffer = NULL;
    if (terminal->process_information.hProcess) {
      CloseHandle(terminal->process_information.hProcess);
      CloseHandle(terminal->process_information.hThread);
      terminal->process_information.hProcess = NULL;
      terminal->process_information.hThread = NULL;
    }
  #else
    if (terminal->slave) {
      close(terminal->slave);
      terminal->slave = 0;
    }
    if (terminal->master) {
      close(terminal->master);
      terminal->master = 0;
      if (terminal->pid)
        kill(terminal->pid, SIGHUP);
    }
    terminal_reap(terminal);
    if (terminal->pid)
      return -1;
  #endif
  return 0;
}

static int terminal_close(terminal_t* terminal) {
  terminal_clear_scrollback_buffer(terminal);
  for (int i = 0; i < VIEW_MAX; ++i) {
    if (terminal->views[i].buffer) {
      free(terminal->views[i].buffer);
      free(terminal->views[i].overflows);
    }
    terminal->views[i].buffer = NULL;
    terminal->views[i].overflows = NULL;
  }
  return terminal_close_pty(terminal);
}

static void terminal_free(terminal_t* terminal) {
  terminal_close(terminal);
  for (int i = 0; i < LIBTERMINAL_LINKS; ++i)
    free(terminal->links[i]);
  #ifdef _WIN32
  #else
    if (terminal->pid)
      kill(terminal->pid, SIGKILL);
  #endif
  free(terminal);
}

static void terminal_resize(terminal_t* terminal, int columns, int lines) {
  if (terminal->columns == columns && terminal->lines == lines)
    return;
  if (terminal->mode == MODE_PTY) {
    #ifdef _WIN32
      COORD size = { columns, lines };
      // closed once the program has exited
      if (terminal->hpcon)
        resize_pseudo_console(terminal->hpcon, size);
    #else
      struct winsize size = { .ws_row = lines, .ws_col = columns, .ws_xpixel = 0, .ws_ypixel = 0 };
      ioctl(terminal->master, TIOCSWINSZ, &size);
    #endif
  }
  for (int i = 0; i < VIEW_MAX; ++i) {
    buffer_char_t* buffer = malloc(sizeof(buffer_char_t) * columns * lines);
    memset(buffer, 0, sizeof(buffer_char_t) * columns * lines);
    int* overflows = calloc(lines * sizeof(int), 1);
    if (terminal->views[i].buffer) {
      if (lines < terminal->lines && i == VIEW_NORMAL_BUFFER) {
        for (int j = 0; j < max(0, (terminal->views[i].cursor_y+1) - lines); ++j)
          terminal_shift_buffer(terminal);
      }
      int max_lines = min(terminal->lines, lines);
      for (int y = 0; y < max_lines; ++y)
        memcpy(&buffer[y*columns], &terminal->views[i].buffer[y*terminal->columns], min(terminal->columns, columns)*sizeof(buffer_char_t));
      // rows kept whole still wrap into the next; at another width they're cut or padded
      if (columns == terminal->columns)
        memcpy(overflows, terminal->views[i].overflows, max_lines * sizeof(int));
      free(terminal->views[i].buffer);
      free(terminal->views[i].overflows);
    }
    terminal->views[i].buffer = buffer;
    terminal->views[i].cursor_x = min(terminal->views[i].cursor_x, columns - 1);
    terminal->views[i].cursor_y = min(terminal->views[i].cursor_y, lines - 1);
    // as xterm and tmux do, a resize resets the scrolling region to the whole screen
    terminal->views[i].scrolling_region_start = terminal->views[i].scrolling_region_end = -1;
    terminal->views[i].overflows = overflows;
  }
  terminal->columns = columns;
  terminal->lines = lines;
}

static char error_step[64];
static int set_error_step(const char* step) { strncpy(error_step, step, sizeof(error_step)); return 1; }
#if _WIN32
  long long last_error_code;
  static const char* terminal_get_last_error() {
    static char error_buffer[2048];
    strcpy(error_buffer, error_step);
    int len = strlen(error_buffer);
    error_buffer[len++] = ':';
    error_buffer[len++] = ' ';
    FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, NULL, last_error_code, MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT), (LPSTR)&error_buffer[len], sizeof(error_buffer) - (len + 1), NULL);
    return error_buffer;
  }
#else
  // TODO, non-windows error handling, but less important because windows will be failing lots more, 'cause it's shit.
  static const char* terminal_get_last_error() { return error_step; }
#endif

#ifdef _WIN32
  // `str` (UTF-8) as a new UTF-16 string.
  static wchar_t* utf8_to_wide(const char* str) {
    int len = MultiByteToWideChar(CP_UTF8, 0, str, -1, NULL, 0);
    wchar_t* wide = malloc(sizeof(wchar_t)*(len+1));
    MultiByteToWideChar(CP_UTF8, 0, str, -1, wide, len);
    wide[len] = 0;
    return wide;
  }

  // Appends `arg` to `out` quoted as CommandLineToArgvW and the C runtime split a command line
  // (backslashes are literal except before a quote); returns the new end.
  static char* windows_quote_argument(char* out, const char* arg) {
    if (*arg && !strpbrk(arg, " \t\n\v\"")) {
      strcpy(out, arg);
      return out + strlen(arg);
    }
    *out++ = '"';
    for (const char* c = arg; ; ++c) {
      int backslashes = 0;
      while (*c == '\\') { ++backslashes; ++c; }
      if (!*c) {   // doubled, so the closing quote isn't escaped
        for (int i = 0; i < backslashes * 2; ++i) *out++ = '\\';
        break;
      }
      if (*c == '"')
        backslashes = backslashes * 2 + 1;
      for (int i = 0; i < backslashes; ++i) *out++ = '\\';
      *out++ = *c;
    }
    *out++ = '"';
    return out;
  }

  // The command line CreateProcessW runs: `pathname`, then `argv[1]...`, quoted. A `pathname` with
  // spaces that isn't a file is a command line already (a shell of "cmd.exe /k init.bat"), as
  // before arguments were passed on Windows.
  static wchar_t* windows_command_line(const char* pathname, const char** argv) {
    size_t size = strlen(pathname) + 3;
    for (int i = 1; argv[i]; ++i)
      size += 2 * strlen(argv[i]) + 3;
    char* line = malloc(size);
    char* out = line;
    wchar_t* wide_path = utf8_to_wide(pathname);
    int is_file = GetFileAttributesW(wide_path) != INVALID_FILE_ATTRIBUTES;
    free(wide_path);
    // the program's name has no escapes, only quotes (a path can't contain one)
    if (strpbrk(pathname, " \t") && is_file)
      out += sprintf(out, "\"%s\"", pathname);
    else
      out += sprintf(out, "%s", pathname);
    for (int i = 1; argv[i]; ++i) {
      *out++ = ' ';
      out = windows_quote_argument(out, argv[i]);
    }
    *out = 0;
    wchar_t* commandline = utf8_to_wide(line);
    free(line);
    return commandline;
  }

  // The directory to start in: PWD in the environment block, if it's a directory (else
  // NULL, the editor's), as the child chdirs to $PWD elsewhere.
  static const wchar_t* windows_start_directory(const wchar_t* environment) {
    for (const wchar_t* entry = environment; entry && *entry; entry += wcslen(entry) + 1) {
      if (_wcsnicmp(entry, L"PWD=", 4) == 0) {
        DWORD attributes = GetFileAttributesW(entry + 4);
        return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) ? entry + 4 : NULL;
      }
    }
    return NULL;
  }
#endif

#ifndef _WIN32
  // A new pty's settings: as a terminal emulator's, cooked with echo.
  static void pty_termios(struct termios* term) {
    memset(term, 0, sizeof(*term));
    term->c_cc[VINTR] = 3;
    term->c_cc[VSTART] = '\x13';
    term->c_cc[VSTOP] = '\x11';
    term->c_cc[VSUSP] = 26;
    term->c_cc[VERASE] = '\x7F';
    term->c_cc[VEOL] = 0;
    term->c_cc[VEOF] = 4;
    term->c_lflag |= ISIG | ECHO | ICANON | IEXTEN | ECHOE | ECHOK | ECHOCTL | ECHOKE;
    term->c_cflag |= CS8 | CREAD;
    term->c_iflag |= IUTF8 | ICRNL | IXON;
    term->c_oflag |= OPOST | ONLCR | NL0 | CR0 | TAB0 | BS0 | VT0 | FF0;
  }
#endif

// Starts a child on a new pty (ConPTY on Windows) of `columns` by `lines`.
// 0 on success.
// `continues`: the program's output goes on after what's on the screen (spawned after
// another), which on Windows the pseudoconsole would otherwise repaint from the top.
static int terminal_spawn(terminal_t* terminal, int columns, int lines, const char* term_env, const char* pathname, const char** argv, const char** environment, int continues) {
  terminal->mode = MODE_PTY;
  terminal->has_exited = 0;
  terminal->exit_code = terminal->exit_signal = -1;
  terminal->output_ended = 0;
  #ifdef _WIN32
    last_error_code = 0;
    HRESULT result = S_OK;
    BOOL success = FALSE;
    SECURITY_ATTRIBUTES inheritable = { .nLength = sizeof(SECURITY_ATTRIBUTES), .bInheritHandle = TRUE, .lpSecurityDescriptor = NULL };
    HANDLE out_pipe_pseudo_console_side = INVALID_HANDLE_VALUE, in_pipe_pseudo_console_side = NULL;
    COORD size = { columns, lines };
    #define SPAWN_FAILED(step) do { last_error_code = GetLastError(); set_error_step(step); goto error; } while (0)
    // The output's pipe is a named one, so that our end can be read overlapped (an anonymous
    // pipe's can't) and waited on without a thread. Ours isn't inherited; the
    // pseudoconsole's end is opened as a plain (synchronous) handle.
    static LONG pipe_count;
    wchar_t pipe_name[96];
    _snwprintf(pipe_name, 96, L"\\\\.\\pipe\\lite-xl-terminal-%lu-%ld", (unsigned long)GetCurrentProcessId(), (long)InterlockedIncrement(&pipe_count));
    pipe_name[95] = 0;
    terminal->frompty = CreateNamedPipeW(pipe_name, PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
      PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 0, LIBTERMINAL_WINDOWS_READ_SIZE, 0, NULL);
    if (terminal->frompty == INVALID_HANDLE_VALUE) {
      terminal->frompty = NULL;
      SPAWN_FAILED("create pipes");
    }
    out_pipe_pseudo_console_side = CreateFileW(pipe_name, GENERIC_WRITE, 0, &inheritable, OPEN_EXISTING, 0, NULL);
    if (out_pipe_pseudo_console_side == INVALID_HANDLE_VALUE || !CreatePipe(&in_pipe_pseudo_console_side, &terminal->topty, &inheritable, 0))
      SPAWN_FAILED("create pipes");
    terminal->read_overlapped.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    terminal->read_buffer = malloc(LIBTERMINAL_WINDOWS_READ_SIZE);
    if (!terminal->read_overlapped.hEvent || !terminal->read_buffer)
      SPAWN_FAILED("create event");
    // inheriting the cursor, it asks where it is (DSR 6, answered in parsing the output)
    // and starts there, the rest of the screen kept
    result = create_pseudo_console(size, in_pipe_pseudo_console_side, out_pipe_pseudo_console_side, continues ? PSEUDOCONSOLE_INHERIT_CURSOR : 0, &terminal->hpcon);
    if (FAILED(result)) {
      terminal->hpcon = NULL;
      last_error_code = HRESULT_CODE(result);
      set_error_step("create pseudoconsole");
      goto error;
    }

    HANDLE handles_to_inherit[] = { in_pipe_pseudo_console_side, out_pipe_pseudo_console_side };
    STARTUPINFOEXW si_ex = {0};
    si_ex.StartupInfo.cb = sizeof(STARTUPINFOEXW);
    si_ex.StartupInfo.dwFlags |= STARTF_USESTDHANDLES;
    si_ex.StartupInfo.hStdInput = NULL;
    si_ex.StartupInfo.hStdOutput = NULL;
    si_ex.StartupInfo.hStdError = NULL;
    size_t list_size;
    // Create the appropriately sized thread attribute list
    InitializeProcThreadAttributeList(NULL, 2, 0, &list_size);
    si_ex.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)malloc(list_size);
    success = InitializeProcThreadAttributeList(si_ex.lpAttributeList, 2, 0, (PSIZE_T)&list_size) &&
      UpdateProcThreadAttribute(si_ex.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, terminal->hpcon, sizeof(HPCON), NULL, NULL);
      UpdateProcThreadAttribute(si_ex.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles_to_inherit, sizeof(handles_to_inherit), NULL, NULL);
    if (!success) {
      last_error_code = GetLastError();
      DeleteProcThreadAttributeList(si_ex.lpAttributeList);
      free(si_ex.lpAttributeList);
      set_error_step("update proc attribute list");
      goto error;
    }

    wchar_t* commandline = windows_command_line(pathname, argv);
    success = CreateProcessW(NULL, commandline, NULL, NULL, TRUE, EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT, (void*)environment[0], windows_start_directory((const wchar_t*)environment[0]), &si_ex.StartupInfo, &terminal->process_information);
    if (!success)
      last_error_code = GetLastError();
    DeleteProcThreadAttributeList(si_ex.lpAttributeList);
    free(si_ex.lpAttributeList);
    free(commandline);
    if (!success) {
      set_error_step("create process");
      goto error;
    }
    if (!windows_start_read(terminal)) {
      success = FALSE;
      SPAWN_FAILED("read the output");
    }
    error:
    #undef SPAWN_FAILED
    // the pseudoconsole and the child have their own: ours would keep the output open
    // after they've closed theirs
    if (in_pipe_pseudo_console_side)
      CloseHandle(in_pipe_pseudo_console_side);
    if (out_pipe_pseudo_console_side != INVALID_HANDLE_VALUE)
      CloseHandle(out_pipe_pseudo_console_side);
    if (!success) {
      terminal_close_pty(terminal);
      return -1;
    }
  #else
    struct termios term;
    pty_termios(&term);
    struct winsize size = { .ws_row = lines, .ws_col = columns };
    terminal->pid = forkpty(&terminal->master, NULL, &term, columns > 0 ? &size : NULL);
    if (terminal->pid == -1 && set_error_step("forkpty")) {
      terminal->pid = 0;
      return -1;
    }
    if (!terminal->pid) {
      // the editor's dispositions aren't the program's (it ignores SIGPIPE)
      signal(SIGPIPE, SIG_DFL);
      signal(SIGINT, SIG_DFL);
      signal(SIGTERM, SIG_DFL);
      signal(SIGHUP, SIG_DFL);
      signal(SIGQUIT, SIG_DFL);
      setenv("TERM", term_env, 1);
      for (int i = 0; i < 256 && environment[i]; i += 2) {
        if (environment[i+1])
          setenv(environment[i], environment[i+1], 1);
        else
          unsetenv(environment[i]);
      }
      // start in $PWD (shells trust PWD only if it names the current directory)
      const char* pwd = getenv("PWD");
      if (pwd && chdir(pwd)) {}
      execvp(pathname,  (char** const)argv);
      // as a shell reports it, on the pty; not exit(), which would run the editor's atexit handlers
      fprintf(stderr, "%s: %s\r\n", pathname, strerror(errno));
      _exit(127);
    }
    int flags = fcntl(terminal->master, F_GETFD, 0);
    fcntl(terminal->master, F_SETFL, flags | O_NONBLOCK);
  #endif
  return 0;
}

static terminal_t* terminal_new(int columns, int lines, int scrollback_limit, const char* term_env, const char* pathname, const char** argv, const char** environment) {
  terminal_t* terminal = calloc(sizeof(terminal_t), 1);
  for (int i = 0; i < VIEW_MAX; ++i) {
    for (int j = 0; j < 256; ++j)
      terminal->views[i].palette[j] = indexed_color(j);
    terminal->views[i].scrolling_region_end = -1;
    terminal->views[i].scrolling_region_start = -1;
    terminal->views[i].cursor_styling = LIBTERMINAL_NO_STYLING;
    terminal->views[i].tab_size = LIBTERMINAL_DEFAULT_TAB_SIZE;
  }
  terminal->scrollback_limit = scrollback_limit;
  terminal->mode = pathname && strcmp(pathname, "DUMMY") != 0 ? MODE_PTY : MODE_DUMMY;
  if (terminal->mode == MODE_PTY && terminal_spawn(terminal, columns, lines, term_env, pathname, argv, environment, 0)) {
    free(terminal);
    return NULL;
  }
  terminal_resize(terminal, columns, lines);
  return terminal;
}


static void output_line(lua_State* L, buffer_char_t* start, buffer_char_t* end, int overflows) {
  lua_newtable(L);
  int block_size = 0;
  int last_nonzero_codepoint = 0;
  int group = 0;
  char text_buffer[LIBTERMINAL_MAX_LINE_WIDTH] = {0};
  buffer_styling_t style = start->styling;
  while (1) {
    if (start >= end || start->styling.value != style.value) {
      uint64_t packed = (
        ((uint64_t)style.foreground.attributes << 56) |
        ((uint64_t)style.foreground.r << 48) |
        ((uint64_t)style.foreground.g << 40) |
        ((uint64_t)style.foreground.b << 32) |
        ((uint64_t)style.background.attributes << 24) |
        ((uint64_t)style.background.r << 16) |
        ((uint64_t)style.background.g << 8) |
        ((uint64_t)style.background.b << 0)
      );
      lua_pushinteger(L, packed);
      lua_rawseti(L, -2, ++group);
      // cells never written to are spaces, trimmed only at the end of the line:
      // a later run (e.g. after a cursor move) starts where its cells are
      lua_pushlstring(L, text_buffer, start >= end ? last_nonzero_codepoint : block_size);
      if (!overflows && start >= end) {
        lua_pushliteral(L, "\n");
        lua_concat(L, 2);
      }
      lua_rawseti(L, -2, ++group);
      block_size = 0;
      last_nonzero_codepoint = 0;
      if (start >= end)
        break;
      style = start->styling;
    }
    block_size += codepoint_to_utf8(start->codepoint != 0 ? start->codepoint : ' ', &text_buffer[block_size]);
    if (start->codepoint != 0)
      last_nonzero_codepoint = block_size;
    ++start;
  }
}


static terminal_t* lua_toterminal(lua_State* L, int index) {
  lua_getfield(L, index, "__terminal");
  terminal_t* terminal = (terminal_t*)lua_touserdata(L, -1);
  lua_pop(L, 1);
  return terminal;
}

static int f_terminal_lines(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  int start = -terminal->scrollback_position;
  if (lua_gettop(L) >= 2)
    start = luaL_checkinteger(L, 2);
  int end = start + terminal->lines;
  if (lua_gettop(L) >= 3)
    end = luaL_checkinteger(L, 3) + 1;
  lua_newtable(L);

  int total_lines = 0;
  int remaining_lines = end - start;
  view_t* view = &terminal->views[terminal->current_view];
  if (terminal->current_view == VIEW_NORMAL_BUFFER && start < 0) {
    int top_offset = terminal->scrollback_target_top_offset;
    int offset = -start;
    backbuffer_page_t* current_backbuffer = terminal_find_scrollback_page(terminal, terminal->scrollback_target, &offset, &top_offset);
    int lines_into_buffer = top_offset - offset;
    while (current_backbuffer && remaining_lines > 0) {
      int* backbuffer_overflows = (int*)&current_backbuffer->buffer[LIBTERMINAL_BACKBUFFER_PAGE_LINES*current_backbuffer->columns];
      for (int y = lines_into_buffer; y < current_backbuffer->line; ++y) {
        output_line(L, &current_backbuffer->buffer[y * current_backbuffer->columns], &current_backbuffer->buffer[(y+1) * current_backbuffer->columns], backbuffer_overflows[y]);
        lua_rawseti(L, -2, ++total_lines);
        if (--remaining_lines == 0)
          break;
      }
      current_backbuffer = current_backbuffer->next;
      lines_into_buffer = 0;
    }
    start = 0;
  }
  // the alternate buffer has no scrollback: rows above it are left out
  if (start < 0) {
    remaining_lines += start;
    start = 0;
  }
  if (remaining_lines > 0) {
    remaining_lines = min(remaining_lines, terminal->lines - start);
    for (int y = 0; y < remaining_lines; ++y) {
      output_line(L, &view->buffer[(y + start) * terminal->columns], &view->buffer[(y + start + 1) * terminal->columns], view->overflows[y + start]);
      lua_rawseti(L, -2, ++total_lines);
    }
  }
  return 1;
}


#if _WIN32
// Converts the utf8len bytes at str, embedded NULs included (an environment block is a list
// of NUL-terminated strings), to UTF-16 and pushes them as a Lua string, with a UTF-16 NUL
// after them: a Lua string has only a one-byte NUL.  Returns the pushed string, or NULL.
static LPCWSTR lua_tolutf16(lua_State* L, const char* str, size_t utf8len) {
  int len = utf8len ? MultiByteToWideChar(CP_UTF8, 0, str, (int)utf8len, NULL, 0) : 0;
  if (len < 0 || (len == 0 && utf8len))
    return NULL;
  LPWSTR output = (LPWSTR) malloc(sizeof(WCHAR) * (len + 1));
  if (!output)
    return NULL;
  if (len && !MultiByteToWideChar(CP_UTF8, 0, str, (int)utf8len, output, len)) {
    free(output);
    return NULL;
  }
  output[len] = 0;
  lua_pushlstring(L, (char*)output, sizeof(WCHAR) * (len + 1));
  free(output);
  return (LPCWSTR)lua_tostring(L, -1);
}

static const char* lua_toutf8(lua_State* L, LPCWSTR str) {
  int len = WideCharToMultiByte(CP_UTF8, 0, str, -1, NULL, 0, NULL, NULL);
  if (len > 0) {
    char* output = (char *) malloc(sizeof(char) * len);
    if (output) {
      len = WideCharToMultiByte(CP_UTF8, 0, str, -1, output, len, NULL, NULL);
      if (len) {
        lua_pushlstring(L, output, len - 1);
        free(output);
        return lua_tostring(L, -1);
      }
      free(output);
    }
  }
  return NULL;
}
#endif

// Raises an error for what lua_tospawnargs can't take, before it copies anything (so that
// nothing copied is left behind): an argument that isn't a string or a number; a variable
// whose name isn't a string, or whose value isn't a string, a number or false.
static void check_spawnargs(lua_State* L, int index) {
  if (lua_type(L, index) == LUA_TTABLE) {
    for (int i = 1; i <= 254; ++i) {
      int type = lua_rawgeti(L, index, i);
      lua_pop(L, 1);
      if (type == LUA_TNIL)
        break;
      if (type != LUA_TSTRING && type != LUA_TNUMBER)
        luaL_error(L, "argument %d: a string expected, got %s", i, lua_typename(L, type));
    }
  }
  #if _WIN32
    luaL_checktype(L, index + 1, LUA_TSTRING);
  #else
    luaL_checktype(L, index + 1, LUA_TTABLE);
    lua_pushnil(L);
    while (lua_next(L, index + 1) != 0) {
      // not lua_tostring on the name: it would make a number key a string, which
      // lua_next can't go on from
      if (lua_type(L, -2) != LUA_TSTRING)
        luaL_error(L, "environment: a variable's name must be a string, got %s", luaL_typename(L, -2));
      int type = lua_type(L, -1);
      if (type != LUA_TSTRING && type != LUA_TNUMBER && !(type == LUA_TBOOLEAN && !lua_toboolean(L, -1)))
        luaL_error(L, "environment: %s: a string or false expected, got %s", lua_tostring(L, -2), lua_typename(L, type));
      lua_pop(L, 1);
    }
  #endif
}

// Reads a program's arguments (a list at `index`) and environment (at
// `index` + 1: a table of variables, false unsetting one; on Windows a
// block of "NAME=value\0" strings) for spawning `path`.
static void lua_tospawnargs(lua_State* L, int index, const char* path, char** arguments, char** environment) {
  check_spawnargs(L, index);
  arguments[0] = (char*)path;
  arguments[1] = NULL;
  if (lua_type(L, index) == LUA_TTABLE) {
    for (int i = 0; i < 254; ++i) {
      lua_rawgeti(L, index, i+1);
      if (!lua_isnil(L, -1)) {
        const char* str = luaL_checkstring(L, -1);
        arguments[i+1] = strdup(str);
        lua_pop(L, 1);
      } else {
        lua_pop(L, 1);
        arguments[i+1] = NULL;
        break;
      }
    }
  }
  #if _WIN32
    size_t envlen;
    const char* env = luaL_checklstring(L, index + 1, &envlen);
    if (lua_tolutf16(L, env, envlen)) {
      size_t utf16len;
      const char* utf16 = lua_tolstring(L, -1, &utf16len);
      environment[0] = malloc(utf16len);
      memcpy(environment[0], utf16, utf16len);
      lua_pop(L, 1);
    }
  #else
    lua_pushnil(L);
    int i = 0;
    // to the end (past 127 variables, the rest aren't kept), so lua_next leaves nothing
    while (lua_next(L, index + 1) != 0) {
      if (i < 254) {
        environment[i] = strdup(lua_tostring(L, -2));
        // false unsets the variable
        environment[i+1] = lua_isboolean(L, -1) ? NULL : strdup(lua_tostring(L, -1));
        i = i + 2;
      }
      lua_pop(L, 1);
    }
  #endif
}

static void free_spawnargs(char** arguments, char** environment) {
  for (int i = 1; i < 256 && arguments[i]; ++i)
    free(arguments[i]);
  #if _WIN32
    free(environment[0]);
  #else
    for (int i = 0; i < 256 && environment[i]; i += 2) {
      free(environment[i]);
      free(environment[i+1]);
    }
  #endif
}

static int f_terminal_new(lua_State* L) {
  int x = luaL_checkinteger(L, 1);
  int y = luaL_checkinteger(L, 2);
  int scrollback_limit = luaL_checkinteger(L, 3);
  const char* term_env = luaL_checkstring(L, 4);
  const char* path = luaL_checkstring(L, 5);
  char* arguments[256] = {0};
  char* environment[256] = {0};
  lua_tospawnargs(L, 6, path, arguments, environment);
  int debug = lua_toboolean(L, 8);
  terminal_t* terminal = terminal_new(x, y, scrollback_limit, term_env, path, (const char**)arguments, (const char**)environment);
  free_spawnargs(arguments, environment);
  if (!terminal)
    return luaL_error(L, "error creating terminal: %s", terminal_get_last_error());
  terminal->debug = debug;
  lua_newtable(L);
  lua_pushlightuserdata(L, terminal);
  lua_setfield(L, -2, "__terminal");
  luaL_setmetatable(L, "libterminal");
  return 1;
}

// Back to the normal buffer, with the modes a program set reset, for the next one.
static void terminal_reset_modes(terminal_t* terminal) {
  terminal->utf8_pending_length = 0;
  if (terminal->current_view != VIEW_NORMAL_BUFFER)
    terminal_switch_buffer(terminal, VIEW_NORMAL_BUFFER);
  view_t* view = &terminal->views[VIEW_NORMAL_BUFFER];
  view->cursor_styling = LIBTERMINAL_NO_STYLING;
  view->cursor_styling_inversed = 0;
  view->cursor_mode = CURSOR_SOLID;
  view->scrolling_region_start = view->scrolling_region_end = -1;
  terminal->cursor_keys_mode = terminal->keypad_keys_mode = KEYS_MODE_NORMAL;
  terminal->mouse_tracking_mode = MOUSE_TRACKING_NONE;
  terminal->mouse_sgr = 0;
  terminal->mouse_motion = 0;
  terminal->reporting_focus = 0;
  terminal->no_autowrap = terminal->origin_mode = 0;
  terminal->paste_mode = PASTE_NORMAL;
  terminal->buffered_sequence[0] = 0;
}

// terminal:open_pty(): a new pty with no program of the terminal's on it, for
// another process to open by the path returned (a debugger's program, through
// gdb's -inferior-tty-set): what's written to it shows as a program's output,
// and input goes to it. The terminal holds the slave open, so its output
// doesn't end when a program on it exits, and another can open it; it closes
// with the pty (terminal:close, or spawn). exited() is -1, -1: there's no
// program of its own. As spawn, after the last program exited. nil on Windows.
static int f_terminal_open_pty(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  #if _WIN32
    return 0;
  #else
    terminal_reap(terminal);
    if (terminal->mode == MODE_PTY && !terminal->has_exited)
      return luaL_error(L, "the terminal's program is still running");
    terminal_close_pty(terminal);
    terminal_reset_modes(terminal);
    int master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    const char* name = NULL;
    int slave = -1;
    if (master != -1 && grantpt(master) == 0 && unlockpt(master) == 0 && (name = ptsname(master)))
      slave = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave == -1) {
      int error = errno;
      if (master != -1)
        close(master);
      terminal->mode = MODE_DUMMY;
      return luaL_error(L, "can't open a pty: %s", strerror(error));
    }
    struct termios term;
    pty_termios(&term);
    tcsetattr(slave, TCSANOW, &term);
    struct winsize size = { .ws_row = terminal->lines, .ws_col = terminal->columns };
    ioctl(master, TIOCSWINSZ, &size);
    fcntl(master, F_SETFL, fcntl(master, F_GETFL, 0) | O_NONBLOCK);
    terminal->mode = MODE_PTY;
    terminal->master = master;
    terminal->slave = slave;
    terminal->pid = 0;
    terminal->output_ended = 0;
    terminal->has_exited = 1;
    terminal->exit_code = terminal->exit_signal = -1;
    lua_pushstring(L, name);
    return 1;
  #endif
}

// terminal:spawn(term, path, arguments, environment): runs another program
// in the terminal, after the last one exited (or in a "DUMMY" one), on a new
// pty: its output goes on after what's there. Modes the last one set are reset.
static int f_terminal_spawn(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  const char* term_env = luaL_checkstring(L, 2);
  const char* path = luaL_checkstring(L, 3);
  terminal_reap(terminal);
  if (terminal->mode == MODE_PTY && !terminal->has_exited)
    return luaL_error(L, "the terminal's program is still running");
  terminal_close_pty(terminal);
  terminal_reset_modes(terminal);
  char* arguments[256] = {0};
  char* environment[256] = {0};
  lua_tospawnargs(L, 4, path, arguments, environment);
  int failed = terminal_spawn(terminal, terminal->columns, terminal->lines, term_env, path, (const char**)arguments, (const char**)environment, 1);
  free_spawnargs(arguments, environment);
  if (failed) {
    terminal->mode = MODE_DUMMY;
    return luaL_error(L, "error spawning %s: %s", path, terminal_get_last_error());
  }
  return 0;
}

// terminal:output(text): text shown as if the program wrote it, escape
// sequences included; returns the lines it scrolled.
static int f_terminal_output(lua_State* L) {
  size_t len;
  const char* str = luaL_checklstring(L, 2, &len);
  lua_pushinteger(L, terminal_output(lua_toterminal(L, 1), str, (int)len));
  return 1;
}

// terminal:scrolled(): how many lines have scrolled off the top of the screen
// into the scrollback, ever: row + scrolled numbers a line for good, as
// scrolling, resizing and the scrollback limit dropping lines don't change it.
static int f_terminal_scrolled(lua_State* L) {
  lua_pushinteger(L, lua_toterminal(L, 1)->lines_scrolled);
  return 1;
}

// terminal:kill([signal]): signals the program and its process group
// (default SIGTERM); on Windows it's terminated.
static int f_terminal_kill(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  terminal_reap(terminal);
  if (terminal->mode != MODE_PTY || terminal->has_exited)
    return 0;
  #if _WIN32
    if (terminal->process_information.hProcess)
      TerminateProcess(terminal->process_information.hProcess, 1);
  #else
    // the program leads its session (forkpty), so its group's id is its pid;
    // just after the fork it may not lead it yet
    int sig = luaL_optinteger(L, 2, SIGTERM);
    if (terminal->pid && kill(-terminal->pid, sig))
      kill(terminal->pid, sig);
  #endif
  return 0;
}

#if _WIN32
static int f_terminal_getenv(lua_State* L) {
  LPWCH system_env = GetEnvironmentStringsW(), envp = system_env;
  lua_newtable(L);
  int table = lua_gettop(L);
  while (wcslen(envp) > 0) {
    const char* str = lua_toutf8(L, envp);
    if (str) {
      const char* equal = strstr(str, "=");
      lua_pushlstring(L, str, equal - str);
      lua_pushstring(L, equal + 1);
      lua_rawset(L, table);
      lua_pop(L, 1);
    }
    envp += wcslen(envp) + 1;
  }
  FreeEnvironmentStringsW(system_env);
  return 1;
}
#endif


static int f_terminal_gc(lua_State* L) {
  terminal_free(lua_toterminal(L, 1));
  return 0;
}

static int f_terminal_close(lua_State* L) {
  lua_pushinteger(L, terminal_close(lua_toterminal(L, 1)));
  return 1;
}

static void chunk_update(char* buf, int len, void* L) {
  lua_pushvalue(L, 2);
  lua_pushlstring(L, buf, len);
  lua_call(L, 1, 0);
}
static int f_terminal_update(lua_State* L){
  int status, total_shifts = 0;
  if (lua_type(L, 2) == LUA_TFUNCTION)
    status = terminal_update(lua_toterminal(L, 1), chunk_update, L, &total_shifts);
  else
    status = terminal_update(lua_toterminal(L, 1), NULL, NULL, &total_shifts);
  if (status != 0)
    lua_pushinteger(L, total_shifts);
  else
    lua_pushboolean(L, 0);
  return 1;
}

static int f_terminal_input(lua_State* L) {
  size_t len;
  const char* str = luaL_checklstring(L, 2, &len);
  terminal_input(lua_toterminal(L, 1), str, (int)len);
  return 0;
}

static int f_terminal_size(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  if (lua_gettop(L) > 1) {
    int x = luaL_checkinteger(L, 2), y = luaL_checkinteger(L, 3);
    terminal_resize(terminal, x, y);
  }
  lua_pushinteger(L, terminal->columns);
  lua_pushinteger(L, terminal->lines);
  return 2;
}


// What system.watch_readable() takes to wake when the pty has output: its fd, or on
// Windows the event of the read under way; nil once the output has ended. On Windows
// also, as a second value, the program's process while the pseudoconsole is open: when
// it exits, update() closes the pseudoconsole, which ends the output, so wait on both.
static int f_terminal_watch_source(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  if (terminal->mode != MODE_PTY)
    return 0;
  #if _WIN32
    if (terminal->output_ended || !terminal->frompty)
      return 0;
    lua_pushinteger(L, (lua_Integer)(intptr_t)terminal->read_overlapped.hEvent);
    if (terminal->hpcon && terminal->process_information.hProcess) {
      lua_pushinteger(L, (lua_Integer)(intptr_t)terminal->process_information.hProcess);
      return 2;
    }
  #else
    if (terminal->output_ended || !terminal->master)
      return 0;
    lua_pushinteger(L, terminal->master);
  #endif
  return 1;
}

// The program's exit code and the signal that killed it (-1 if none), once
// it has exited; false while it runs, and in a "DUMMY" terminal.
static int f_terminal_exited(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  terminal_reap(terminal);
  if (!terminal->has_exited) {
    lua_pushboolean(L, 0);
    return 1;
  }
  lua_pushinteger(L, terminal->exit_code);
  lua_pushinteger(L, terminal->exit_signal);
  return 2;
}

static int f_terminal_cursor(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  lua_pushinteger(L, terminal->views[terminal->current_view].cursor_x);
  lua_pushinteger(L, terminal->views[terminal->current_view].cursor_y);
  switch (terminal->views[terminal->current_view].cursor_mode) {
    case CURSOR_SOLID: lua_pushliteral(L, "solid"); break;
    case CURSOR_HIDDEN: lua_pushliteral(L, "hidden"); break;
    case CURSOR_BLINKING: lua_pushliteral(L, "blinking"); break;
  }
  return 3;
}

static int f_terminal_cursor_keys_mode(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  switch (terminal->cursor_keys_mode) {
    case KEYS_MODE_NORMAL: lua_pushliteral(L, "normal"); break;
    case KEYS_MODE_APPLICATION: lua_pushliteral(L, "application"); break;
  }
  return 1;
}

static int f_terminal_keypad_keys_mode(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  switch (terminal->keypad_keys_mode) {
    case KEYS_MODE_NORMAL: lua_pushliteral(L, "normal"); break;
    case KEYS_MODE_APPLICATION: lua_pushliteral(L, "application"); break;
  }
  return 1;
}

static int f_terminal_scrollback(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  if (terminal->current_view == VIEW_NORMAL_BUFFER) {
    if (lua_gettop(L) >= 2)
      terminal_scrollback(terminal, luaL_checkinteger(L, 2));
    lua_pushinteger(L, terminal->scrollback_position);
    lua_pushinteger(L, terminal->scrollback_total_lines);
  } else {
    lua_pushinteger(L, 0);
    lua_pushinteger(L, 0);
  }
  return 2;
}

static int f_terminal_focused(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  if (terminal->reporting_focus)
    terminal_input(terminal, lua_toboolean(L, 2) ? "\x1B[" : "\x1B[O", 3);
  return 0;
}

// terminal:paste_mode(): "bracketed" or "normal"; and how many times bracketed
// paste has been turned on, ever: a shell or REPL turns it on for each prompt,
// so a new count says a new prompt is up (a cells add-on sends the next cell then)
static int f_terminal_paste_mode(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  lua_pushstring(L, terminal->paste_mode == PASTE_BRACKETED ? "bracketed" : "normal");
  lua_pushinteger(L, terminal->paste_mode_count);
  return 2;
}

// whether a full-screen program (vim, less, tmux, ...) has switched to the alternate buffer
static int f_terminal_alternate_screen(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  lua_pushboolean(L, terminal->current_view == VIEW_ALTERNATE_BUFFER);
  return 1;
}

static int f_terminal_name(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  if (terminal->name[0])
    lua_pushstring(L, terminal->name);
  else
    lua_pushnil(L);
  return 1;
}

// terminal:pid(): the program's process id; nil once it has exited, or with no
// program (a pty opened for another process, a terminal fed with output)
static int f_terminal_pid(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  terminal_reap(terminal);
  if (terminal->mode != MODE_PTY || terminal->has_exited)
    return 0;
  #if _WIN32
    if (!terminal->process_information.dwProcessId)
      return 0;
    lua_pushinteger(L, terminal->process_information.dwProcessId);
  #else
    if (!terminal->pid)
      return 0;
    lua_pushinteger(L, terminal->pid);
  #endif
  return 1;
}

// The cells of a row as lines() numbers them (0: the screen's top, negative:
// the scrollback's), and how many; NULL for a row there isn't.
static buffer_char_t* terminal_row(terminal_t* terminal, int row, int* columns) {
  view_t* view = &terminal->views[terminal->current_view];
  if (row >= 0) {
    if (row >= terminal->lines)
      return NULL;
    *columns = terminal->columns;
    return &view->buffer[row * terminal->columns];
  }
  if (terminal->current_view != VIEW_NORMAL_BUFFER)
    return NULL;
  int top_offset = terminal->scrollback_target_top_offset;
  int offset = -row;
  backbuffer_page_t* page = terminal_find_scrollback_page(terminal, terminal->scrollback_target, &offset, &top_offset);
  int y = top_offset - offset;
  if (!page || offset != -row || y < 0 || y >= page->line)
    return NULL;
  *columns = page->columns;
  return &page->buffer[y * page->columns];
}

// terminal:link(col, row): the URI of the hyperlink (OSC 8) at a cell (from 0;
// rows as lines() numbers them), and the columns of the row it spans there,
// from col1 to col2 (exclusive); nil if none
static int f_terminal_link(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  int col = luaL_checkinteger(L, 2), row = luaL_checkinteger(L, 3), columns;
  buffer_char_t* cells = terminal_row(terminal, row, &columns);
  if (!cells || col < 0 || col >= columns)
    return 0;
  uint32_t id = cells[col].link;
  const char* uri = terminal_get_link(terminal, id);
  if (!uri)
    return 0;
  int col1 = col, col2 = col + 1;
  while (col1 > 0 && cells[col1 - 1].link == id)
    --col1;
  while (col2 < columns && cells[col2].link == id)
    ++col2;
  lua_pushstring(L, uri);
  lua_pushinteger(L, col1);
  lua_pushinteger(L, col2);
  return 3;
}

static int f_terminal_clear(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  terminal_clear_scrollback_buffer(terminal);
  view_t* view = &terminal->views[terminal->current_view];
  memset(view->buffer, 0, sizeof(buffer_char_t) * (terminal->columns * terminal->lines));
  view->cursor_x = 0;
  view->cursor_y = 0;
  return 0;
}

// terminal:mouse_tracking_mode(): nil, "x10", "normal" or "sgr" (the encoding);
// and which motion is reported: nil, "button" (while a button is held) or "any"
static int f_terminal_mouse_tracking_mode(lua_State* L) {
  terminal_t* terminal = lua_toterminal(L, 1);
  switch (terminal->mouse_tracking_mode) {
    case MOUSE_TRACKING_NONE: lua_pushnil(L); return 1;
    case MOUSE_TRACKING_X10: lua_pushliteral(L, "x10"); return 1;
    case MOUSE_TRACKING_NORMAL:
      if (terminal->mouse_sgr)
        lua_pushliteral(L, "sgr");
      else
        lua_pushliteral(L, "normal");
    break;
  }
  switch (terminal->mouse_motion) {
    case 1: lua_pushliteral(L, "button"); break;
    case 2: lua_pushliteral(L, "any"); break;
    default: lua_pushnil(L); break;
  }
  return 2;
}

static const luaL_Reg terminal_api[] = {
  { "__gc",                f_terminal_gc                     },
  { "new",                 f_terminal_new                    },
  { "close",               f_terminal_close                  },
  { "input",               f_terminal_input                  },
  { "clear",               f_terminal_clear                  },
  { "lines",               f_terminal_lines                  },
  { "size",                f_terminal_size                   },
  { "update",              f_terminal_update                 },
  { "exited",              f_terminal_exited                 },
  { "spawn",               f_terminal_spawn                  },
  { "open_pty",            f_terminal_open_pty               },
  { "output",              f_terminal_output                 },
  { "scrolled",            f_terminal_scrolled               },
  { "kill",                f_terminal_kill                   },
  { "watch_source",        f_terminal_watch_source           },
  #if _WIN32
  { "getenv",              f_terminal_getenv                 },
  #endif
  { "cursor",              f_terminal_cursor                 },
  { "focused",             f_terminal_focused                },
  { "mouse_tracking_mode", f_terminal_mouse_tracking_mode    },
  { "cursor_keys_mode",    f_terminal_cursor_keys_mode       },
  { "keypad_keys_mode",    f_terminal_keypad_keys_mode       },
  { "paste_mode",          f_terminal_paste_mode             },
  { "scrollback",          f_terminal_scrollback             },
  { "name",                f_terminal_name                   },
  { "pid",                 f_terminal_pid                    },
  { "link",                f_terminal_link                   },
  { "alternate_screen",    f_terminal_alternate_screen       },
  { NULL,                  NULL                              }
};


#ifndef LIBTERMINAL_VERSION
  #define LIBTERMINAL_VERSION "unknown"
#endif

#ifndef LIBTERMINAL_STANDALONE
int luaopen_lite_xl_libterminal(lua_State* L, void* XL) {
  lite_xl_plugin_init(XL);
#else
int luaopen_libterminal(lua_State* L) {
#endif
  luaL_newmetatable(L, "libterminal");
  luaL_setfuncs(L, terminal_api, 0);
  lua_pushliteral(L, LIBTERMINAL_VERSION);
  lua_setfield(L, -2, "version");
  #if _WIN32
    // libterminal.conpty: the path of the conpty.dll in use, nil when it's Windows' own
    load_conpty();
    if (conpty_path[0]) {
      lua_pushstring(L, conpty_path);
      lua_setfield(L, -2, "conpty");
    }
  #endif
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");
  return 1;
}
