#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <stddef.h>
#include <assert.h>
#include <math.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_BBOX_H
#include FT_LCD_FILTER_H
#include FT_OUTLINE_H
#include FT_STROKER_H
#include FT_SYSTEM_H

#include "renderer.h"
#include "renwindow.h"

// uncomment the line below for more debugging information through printf
// #define RENDERER_DEBUG

RenWindow window_renderer = {0};
static FT_Library library;

static FT_Library library = NULL;

#define check_alloc(P) _check_alloc(P, __FILE__, __LINE__)
static void* _check_alloc(void *ptr, const char *const file, size_t ln) {
  if (!ptr) {
    fprintf(stderr, "%s:%zu: memory allocation failed\n", file, ln);
    exit(EXIT_FAILURE);
  }
  return ptr;
}

// getting freetype error messages (https://freetype.org/freetype2/docs/reference/ft2-error_enumerations.html)
static const char *const get_ft_error(FT_Error err) {
#undef FTERRORS_H_
#define FT_ERROR_START_LIST switch (FT_ERROR_BASE(err)) {
#define FT_ERRORDEF(e, v, s) case v: return s;
#define FT_ERROR_END_LIST }
#include FT_ERRORS_H
  return "unknown error";
}

/************************* Fonts *************************/

// approximate number of glyphs per atlas surface
#define GLYPHS_PER_ATLAS 96
// some padding to add to atlas surface to store more glyphs
#define FONT_HEIGHT_OVERFLOW_PX 0
#define FONT_WIDTH_OVERFLOW_PX 9

// maximum unicode codepoint supported (https://stackoverflow.com/a/52203901)
#define MAX_UNICODE 0x10FFFF
// number of rows and columns in the codepoint map
#define CHARMAP_ROW 128
#define CHARMAP_COL ((unsigned int)ceil((float)MAX_UNICODE / CHARMAP_ROW))

// the maximum number of glyphs for OpenType
#define MAX_GLYPHS 65535
// number of rows and columns in the glyph map
#define GLYPHMAP_ROW 128
#define GLYPHMAP_COL ((unsigned int)ceil((float)MAX_GLYPHS / GLYPHMAP_ROW))

// number of subpixel bitmaps
#define SUBPIXEL_BITMAPS_CACHED 3

// the bitmap format of the glyph
typedef enum {
  EGlyphFormatGrayscale, // 8bit graysclae
  EGlyphFormatSubpixel,  // 24bit subpixel
  EGlyphFormatSize
} ERenGlyphFormat;

// extra flags to store glyph info
typedef enum {
  EGlyphNone = 0,             // glyph is not loaded
  EGlyphXAdvance = (1 << 0L), // xadvance is loaded
  EGlyphBitmap = (1 << 1L),   // bitmap is loaded
  EGlyphNoBitmap = (1 << 2L)  // bitmap is rendered, and empty (whitespace) or unsupported
} ERenGlyphFlags;

// metrics for a loaded glyph
typedef struct {
  float xadvance;
  unsigned short atlas_idx, surface_idx;
  int bitmap_left, bitmap_top;
  unsigned int x1, y0, y1;
  unsigned short flags;
  unsigned char format;
} GlyphMetric;

// maps codepoints -> glyph IDs
typedef struct {
  unsigned int *rows[CHARMAP_ROW];
} CharMap;

// a bitmap atlas with a fixed width, each surface acting as a bump allocator
typedef struct {
  SDL_Surface **surfaces;
  unsigned int width, nsurface;
} GlyphAtlas;

// maps glyph IDs -> glyph metrics
typedef struct {
  // accessed with metrics[bitmap_idx][glyph_id / nrow][glyph_id - (row * ncol)]
  GlyphMetric *metrics[SUBPIXEL_BITMAPS_CACHED][GLYPHMAP_ROW];
  // accessed by atlas[glyph_format][atlas_idx].surfaces[surface_idx]
  GlyphAtlas *atlas[EGlyphFormatSize];
  size_t natlas[EGlyphFormatSize];
  size_t bytesize;
} GlyphMap;

typedef struct RenFont {
  struct RenFont *prev, *next; // in all_fonts
  FT_Face face;
  CharMap charmap;
  GlyphMap glyphs;
#ifdef LITE_USE_SDL_RENDERER
  int scale;
#endif
  float size, space_advance; // size: logical, rasterized at font_pixel_size()
  bool zoomable; // also scaled by font_zoom (the editor fonts)
  float letter_spacing, letter_spacing_px; // extra advance per character: em, and in pixels at this size
  unsigned short baseline, height, tab_size;
  unsigned short underline_thickness;
  ERenFontAntialiasing antialiasing;
  ERenFontHinting hinting;
  unsigned char style;
  char path[];
} RenFont;

// Every font loaded, so that a change of font_scale reaches them all
static RenFont *all_fonts;
// Fonts are rasterized at their size times this (the UI scale, SCALE in Lua), so
// sizes are given unscaled, and a change of scale needs no font to be reloaded
static float font_scale = 1;
// The editor font zoom: zoomable fonts (the code and syntax fonts, and copies of them)
// are rasterized at their size times font_scale times this
static float font_zoom = 1;

// a font's size in window coordinates
static float font_pixel_size(RenFont *font) {
  return font->size * font_scale * (font->zoomable ? font_zoom : 1);
}

#ifdef LITE_USE_SDL_RENDERER
void update_font_scale(RenWindow *window_renderer, RenFont **fonts) {
  const int surface_scale = renwin_get_surface(window_renderer).scale;
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; ++i) {
    if (fonts[i]->scale != surface_scale) {
      ren_font_group_set_size(window_renderer, fonts, fonts[0]->size);
      return;
    }
  }
}
#endif

// Decodes the character at p, never reading at or past endp. A character is an
// ASCII byte, or a lead byte (0xC2-0xF4) followed by as many continuation bytes
// as it announces; any other byte is a character of its own, U+FFFD. Overlong
// forms, surrogates and values above U+10FFFF are one character, also U+FFFD.
// common.utf8_char_len (data/core/common.lua) splits text the same way, so
// widths measured per character there add up to what's drawn here.
static const char* utf8_to_codepoint(const char *p, const char *endp, unsigned *dst) {
  static const unsigned min_value[] = { 0, 0x80, 0x800, 0x10000 };
  const unsigned char *up = (const unsigned char*)p;
  unsigned c = *up, res, n;
  if (c < 0x80) { *dst = c; return p + 1; }
  if (c >= 0xc2 && c <= 0xdf)      { res = c & 0x1f; n = 1; }
  else if (c >= 0xe0 && c <= 0xef) { res = c & 0x0f; n = 2; }
  else if (c >= 0xf0 && c <= 0xf4) { res = c & 0x07; n = 3; }
  else { *dst = 0xFFFD; return p + 1; }
  if (endp - p <= (ptrdiff_t)n) { *dst = 0xFFFD; return p + 1; }
  for (unsigned i = 1; i <= n; i++) {
    if ((up[i] & 0xc0) != 0x80) { *dst = 0xFFFD; return p + 1; }
    res = (res << 6) | (up[i] & 0x3f);
  }
  if (res < min_value[n] || (res >= 0xd800 && res <= 0xdfff) || res > 0x10ffff)
    res = 0xFFFD;
  *dst = res;
  return p + n + 1;
}

unsigned ren_utf8_codepoint(const char *text, size_t len) {
  unsigned codepoint = 0;
  if (len > 0) utf8_to_codepoint(text, text + len, &codepoint);
  return codepoint;
}

static int font_set_load_options(RenFont* font) {
  int load_target = font->antialiasing == FONT_ANTIALIASING_NONE ? FT_LOAD_TARGET_MONO
    : (font->hinting == FONT_HINTING_SLIGHT ? FT_LOAD_TARGET_LIGHT : FT_LOAD_TARGET_NORMAL);
  int hinting = font->hinting == FONT_HINTING_NONE ? FT_LOAD_NO_HINTING : FT_LOAD_FORCE_AUTOHINT;
  return load_target | hinting;
}

static int font_set_render_options(RenFont* font) {
  if (font->antialiasing == FONT_ANTIALIASING_NONE)
    return FT_RENDER_MODE_MONO;
  if (font->antialiasing == FONT_ANTIALIASING_SUBPIXEL) {
    unsigned char weights[] = { 0x10, 0x40, 0x70, 0x40, 0x10 } ;
    switch (font->hinting) {
      case FONT_HINTING_NONE: FT_Library_SetLcdFilter(library, FT_LCD_FILTER_NONE); break;
      case FONT_HINTING_SLIGHT:
      case FONT_HINTING_FULL: FT_Library_SetLcdFilterWeights(library, weights); break;
    }
    return FT_RENDER_MODE_LCD;
  } else {
    switch (font->hinting) {
      case FONT_HINTING_NONE:   return FT_RENDER_MODE_NORMAL; break;
      case FONT_HINTING_SLIGHT: return FT_RENDER_MODE_LIGHT; break;
      case FONT_HINTING_FULL:   return FT_RENDER_MODE_LIGHT; break;
    }
  }
  return 0;
}

static int font_set_style(FT_Outline* outline, int x_translation, unsigned char style) {
  FT_Outline_Translate(outline, x_translation, 0 );
  if (style & FONT_STYLE_SMOOTH)
    FT_Outline_Embolden(outline, 1 << 5);
  if (style & FONT_STYLE_BOLD)
    FT_Outline_EmboldenXY(outline, 1 << 5, 0);
  if (style & FONT_STYLE_ITALIC) {
    FT_Matrix matrix = { 1 << 16, 1 << 14, 0, 1 << 16 };
    FT_Outline_Transform(outline, &matrix);
  }
  return 0;
}

static unsigned int font_get_glyph_id(RenFont *font, unsigned int codepoint) {
  if (codepoint > MAX_UNICODE) return 0;
  size_t row = codepoint / CHARMAP_COL;
  size_t col = codepoint - (row * CHARMAP_COL);
  if (!font->charmap.rows[row]) font->charmap.rows[row] = check_alloc(SDL_calloc(sizeof(unsigned int), CHARMAP_COL));
  if (font->charmap.rows[row][col] == 0) {
    unsigned int glyph_id = FT_Get_Char_Index(font->face, codepoint);
    // use -1 as a sentinel value for "glyph not available", a bit risky, but OpenType
    // uses uint16 to store glyph IDs. In theory this cannot ever be reached
    font->charmap.rows[row][col] = glyph_id ? glyph_id : (unsigned int) -1;
  }
  return font->charmap.rows[row][col] == (unsigned int) -1 ? 0 : font->charmap.rows[row][col];
}

#define FONT_IS_SUBPIXEL(F) ((F)->antialiasing == FONT_ANTIALIASING_SUBPIXEL)
#define FONT_BITMAP_COUNT(F) ((F)->antialiasing == FONT_ANTIALIASING_SUBPIXEL ? SUBPIXEL_BITMAPS_CACHED : 1)
#define SLOT_BITMAP_TYPE(B) ((B).pixel_mode == FT_PIXEL_MODE_LCD ? EGlyphFormatSubpixel : EGlyphFormatGrayscale)

static inline SDL_PixelFormat glyphformat_to_pixelformat(ERenGlyphFormat format, int *depth) {
  switch (format) {
    case EGlyphFormatSubpixel:  *depth = 24; return SDL_PIXELFORMAT_RGB24;
    case EGlyphFormatGrayscale: *depth = 8;  return SDL_PIXELFORMAT_INDEX8;
    default: return SDL_PIXELFORMAT_UNKNOWN;
  }
}

static SDL_Surface *font_allocate_glyph_surface(RenFont *font, FT_GlyphSlot slot, int bitmap_idx, GlyphMetric *metric) {
  // get an atlas with the correct width
  ERenGlyphFormat glyph_format = SLOT_BITMAP_TYPE(slot->bitmap);
  int atlas_idx = -1;
  for (int i = 0; i < font->glyphs.natlas[glyph_format]; i++) {
    if (font->glyphs.atlas[glyph_format][i].width >= metric->x1) {
      atlas_idx = i;
      break;
    }
  }
  if (atlas_idx < 0) {
    font->glyphs.atlas[glyph_format] = check_alloc(
      SDL_realloc(font->glyphs.atlas[glyph_format], sizeof(GlyphAtlas) * (font->glyphs.natlas[glyph_format] + 1))
    );
    font->glyphs.atlas[glyph_format][font->glyphs.natlas[glyph_format]] = (GlyphAtlas) {
      .width = metric->x1 + FONT_WIDTH_OVERFLOW_PX, .nsurface = 0,
      .surfaces = NULL,
    };
    font->glyphs.bytesize += sizeof(GlyphAtlas);
    atlas_idx = font->glyphs.natlas[glyph_format]++;
  }
  metric->atlas_idx = atlas_idx;
  GlyphAtlas *atlas = &font->glyphs.atlas[glyph_format][atlas_idx];
  SDL_PropertiesID userdata;

  // find the surface with the minimum height that can fit the glyph (limited to last 100 surfaces)
  int surface_idx = -1, max_surface_idx = (int) atlas->nsurface - 100, min_waste = INT_MAX;
  for (int i = atlas->nsurface - 1; i >= 0 && i > max_surface_idx; i--) {
    userdata = SDL_GetSurfaceProperties(atlas->surfaces[i]);
    assert(SDL_HasProperty(userdata, "metric"));
    GlyphMetric *m = (GlyphMetric *) SDL_GetPointerProperty(userdata, "metric", NULL);
    int new_min_waste = (int) atlas->surfaces[i]->h - (int) m->y1;
    if (new_min_waste >= metric->y1 && new_min_waste < min_waste) {
      surface_idx = i;
      min_waste = new_min_waste;
    }
  }
  if (surface_idx < 0) {
    // allocate a new surface array, and a surface
    int h = FONT_HEIGHT_OVERFLOW_PX + (double) font->face->size->metrics.height / 64.0f;
    if (h <= FONT_HEIGHT_OVERFLOW_PX) h += slot->bitmap.rows;
    if (h <= FONT_HEIGHT_OVERFLOW_PX) h += font_pixel_size(font);
    int depth = 0;
    SDL_PixelFormat format = glyphformat_to_pixelformat(glyph_format, &depth);
    atlas->surfaces = check_alloc(SDL_realloc(atlas->surfaces, sizeof(SDL_Surface *) * (atlas->nsurface + 1)));
    atlas->surfaces[atlas->nsurface] = check_alloc(SDL_CreateSurface(atlas->width, GLYPHS_PER_ATLAS * h, format));
    userdata = SDL_GetSurfaceProperties(atlas->surfaces[atlas->nsurface]);
    SDL_SetPointerProperty(userdata, "metric", NULL);
    surface_idx = atlas->nsurface++;
    font->glyphs.bytesize += (sizeof(SDL_Surface *) + sizeof(SDL_Surface) + atlas->width * GLYPHS_PER_ATLAS * h * glyph_format);
  }
  metric->surface_idx = surface_idx;
  userdata = SDL_GetSurfaceProperties(atlas->surfaces[surface_idx]);
  if (SDL_HasProperty(userdata, "metric")) {
    GlyphMetric *last_metric = (GlyphMetric *) SDL_GetPointerProperty(userdata, "metric", NULL);
    metric->y0 = last_metric->y1; metric->y1 += last_metric->y1;
  }
  SDL_SetPointerProperty(userdata, "metric", (void *) metric);
  return atlas->surfaces[surface_idx];
}

static GlyphMetric *font_load_glyph_metric(RenFont *font, unsigned int glyph_id, unsigned int bitmap_idx) {
  unsigned int load_option = font_set_load_options(font);
  int row = glyph_id / GLYPHMAP_COL, col = glyph_id - (row * GLYPHMAP_COL);
  int bitmaps = FONT_BITMAP_COUNT(font);

  // we set all 3 subpixel bitmaps at once, so if either of them are missing we should load it with freetype
  if (!font->glyphs.metrics[0][row] || !(font->glyphs.metrics[0][row][col].flags & EGlyphXAdvance)) {
    // load the font without hinting to fix an issue with monospaced fonts,
    // because freetype doesn't report the correct LSB and RSB delta. Transformation & subpixel positioning don't affect
    // the xadvance, so we can save some time by not doing this step multiple times
    if (FT_Load_Glyph(font->face, glyph_id, (load_option | FT_LOAD_BITMAP_METRICS_ONLY | FT_LOAD_NO_HINTING) & ~FT_LOAD_FORCE_AUTOHINT) != 0)
      return NULL;
    for (int i = 0; i < bitmaps; i++) {
      // save the metrics for all subpixel indexes
      if (!font->glyphs.metrics[i][row]) {
        font->glyphs.metrics[i][row] = check_alloc(SDL_calloc(sizeof(GlyphMetric), GLYPHMAP_COL));
        font->glyphs.bytesize += sizeof(GlyphMetric) * GLYPHMAP_COL;
      }
      GlyphMetric *metric = &font->glyphs.metrics[i][row][col];
      metric->flags |= EGlyphXAdvance;
      metric->xadvance = font->face->glyph->advance.x / 64.0f;
    }
  }
  return &font->glyphs.metrics[bitmap_idx][row][col];
}

static SDL_Surface *font_load_glyph_bitmap(RenFont *font, unsigned int glyph_id, unsigned int bitmap_idx) {
  GlyphMetric *metric = font_load_glyph_metric(font, glyph_id, bitmap_idx);
  if (!metric) return NULL;
  if (metric->flags & EGlyphBitmap) return font->glyphs.atlas[metric->format][metric->atlas_idx].surfaces[metric->surface_idx];
  if (metric->flags & EGlyphNoBitmap) return NULL;

  // render the glyph for a bitmap_idx
  unsigned int load_option = font_set_load_options(font), render_option = font_set_render_options(font);
  FT_GlyphSlot slot = font->face->glyph;
  if (FT_Load_Glyph(font->face, glyph_id, load_option | FT_LOAD_BITMAP_METRICS_ONLY) != 0
      || font_set_style(&slot->outline, bitmap_idx * (64 / SUBPIXEL_BITMAPS_CACHED), font->style) != 0
      || FT_Render_Glyph(slot, render_option) != 0)
    return NULL;

  // if this bitmap is empty, or has a format we don't support, just store the xadvance
  // (and that there's no bitmap: else each draw of a space renders it again)
  if (!slot->bitmap.width || !slot->bitmap.rows || !slot->bitmap.buffer ||
      (slot->bitmap.pixel_mode != FT_PIXEL_MODE_MONO
        && slot->bitmap.pixel_mode != FT_PIXEL_MODE_GRAY
        && slot->bitmap.pixel_mode != FT_PIXEL_MODE_LCD)) {
    metric->flags |= EGlyphNoBitmap;
    return NULL;
  }

  unsigned int glyph_width = slot->bitmap.width / FONT_BITMAP_COUNT(font);
  // FT_PIXEL_MODE_MONO uses 1 bit per pixel packed bitmap
  if (slot->bitmap.pixel_mode == FT_PIXEL_MODE_MONO) glyph_width *= 8;

  metric->x1 = glyph_width;
  metric->y1 = slot->bitmap.rows;
  metric->bitmap_left = slot->bitmap_left;
  metric->bitmap_top = slot->bitmap_top;
  metric->flags |= EGlyphBitmap;
  metric->format = SLOT_BITMAP_TYPE(slot->bitmap);

  // find the best surface to copy the glyph over, and copy it
  SDL_Surface *surface = font_allocate_glyph_surface(font, slot, bitmap_idx, metric);
  uint8_t* pixels = surface->pixels;
  for (unsigned int line = 0; line < slot->bitmap.rows; ++line) {
    int target_offset = surface->pitch * (line + metric->y0); // x0 is always assumed to be 0
    int source_offset = line * slot->bitmap.pitch;
    if (font->antialiasing == FONT_ANTIALIASING_NONE) {
      for (unsigned int column = 0; column < slot->bitmap.width; ++column) {
        int current_source_offset = source_offset + (column / 8);
        int source_pixel = slot->bitmap.buffer[current_source_offset];
        pixels[++target_offset] = ((source_pixel >> (7 - (column % 8))) & 0x1) * 0xFF;
      }
    } else {
      memcpy(&pixels[target_offset], &slot->bitmap.buffer[source_offset], slot->bitmap.width);
    }
  }
  return surface;
}

// https://en.wikipedia.org/wiki/Whitespace_character
static inline int is_whitespace(unsigned int codepoint) {
  switch (codepoint) {
    case 0x20: case 0x85: case 0xA0: case 0x1680: case 0x2028: case 0x2029: case 0x202F: case 0x205F: case 0x3000: return 1;
  }
  return (codepoint >= 0x9 && codepoint <= 0xD) || (codepoint >= 0x2000 && codepoint <= 0x200A);
}

// codepoints that take no space and draw nothing: the byte order mark (U+FEFF)
static inline int is_invisible(unsigned int codepoint) {
  return codepoint == 0xFEFF;
}

static RenFont *font_group_get_glyph(RenFont **fonts, unsigned int codepoint, int subpixel_idx, SDL_Surface **surface, GlyphMetric **metric) {
  if (subpixel_idx < 0) subpixel_idx += SUBPIXEL_BITMAPS_CACHED;
  RenFont *font = NULL;
  unsigned int glyph_id = 0;
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; i++) {
    font = fonts[i]; glyph_id = font_get_glyph_id(fonts[i], codepoint);
    // use the first font that has representation for the glyph ID, but for whitespaces always use the first font
    if (glyph_id || is_whitespace(codepoint)) break;
  }
  // load the glyph if it is not loaded
  subpixel_idx = FONT_IS_SUBPIXEL(font) ? subpixel_idx : 0;
  GlyphMetric *m = font_load_glyph_metric(font, glyph_id, subpixel_idx);
  // try the box drawing character (0x25A1) if the requested codepoint is not a whitespace, and we cannot load the .notdef glyph
  if ((!m || !m->flags) && codepoint != 0x25A1 && !is_whitespace(codepoint))
    return font_group_get_glyph(fonts, 0x25A1, subpixel_idx, surface, metric);
  if (metric && m) *metric = m;
  if (surface && m) *surface = font_load_glyph_bitmap(font, glyph_id, subpixel_idx);
  return font;
}

static void font_clear_glyph_cache(RenFont* font) {
  for (int glyph_format_idx = 0; glyph_format_idx < EGlyphFormatSize; glyph_format_idx++) {
    for (int atlas_idx = 0; atlas_idx < font->glyphs.natlas[glyph_format_idx]; atlas_idx++) {
      GlyphAtlas *atlas = &font->glyphs.atlas[glyph_format_idx][atlas_idx];
      for (int surface_idx = 0; surface_idx < atlas->nsurface; surface_idx++) {
        SDL_DestroySurface(atlas->surfaces[surface_idx]);
      }
      SDL_free(atlas->surfaces);
    }
    SDL_free(font->glyphs.atlas[glyph_format_idx]);
    font->glyphs.atlas[glyph_format_idx] = NULL;
    font->glyphs.natlas[glyph_format_idx] = 0;
  }
  // clear glyph metric
  for (int subpixel_idx = 0; subpixel_idx < FONT_BITMAP_COUNT(font); subpixel_idx++) {
    for (int glyphmap_row = 0; glyphmap_row < GLYPHMAP_ROW; glyphmap_row++) {
      SDL_free(font->glyphs.metrics[subpixel_idx][glyphmap_row]);
      font->glyphs.metrics[subpixel_idx][glyphmap_row] = NULL;
    }
  }
  font->glyphs.bytesize = 0;
}

// based on https://github.com/libsdl-org/SDL_ttf/blob/2a094959055fba09f7deed6e1ffeb986188982ae/SDL_ttf.c#L1735
static unsigned long font_file_read(FT_Stream stream, unsigned long offset, unsigned char *buffer, unsigned long count) {
  uint64_t amount;
  SDL_IOStream *file = (SDL_IOStream *) stream->descriptor.pointer;
  SDL_SeekIO(file, (int) offset, SDL_IO_SEEK_SET);
  if (count == 0)
    return 0;
  amount = SDL_ReadIO(file, buffer, sizeof(char) * count);
  if (amount <= 0)
    return 0;
  return (unsigned long) amount;
}

static void font_file_close(FT_Stream stream) {
  if (stream && stream->descriptor.pointer)
    SDL_CloseIO((SDL_IOStream *) stream->descriptor.pointer);
  SDL_free(stream);
}

static int font_set_face_metrics(RenFont *font, FT_Face face) {
  FT_Error err;
  const float size = font_pixel_size(font); // in window coordinates
  float pixel_size = size;
  #ifdef LITE_USE_SDL_RENDERER
  pixel_size *= font->scale;
  #endif
  // truncated to whole pixels, but not below a product of size and scale that
  // lands a rounding error short of one (20 * 1.15 is 22.99999...)
  if ((err = FT_Set_Pixel_Sizes(face, 0, (int) (pixel_size + 0.001f))) != 0)
    return err;

  font->face = face;
  if(FT_IS_SCALABLE(face)) {
    font->height = (short)((face->height / (float)face->units_per_EM) * size);
    font->baseline = (short)((face->ascender / (float)face->units_per_EM) * size);
    font->underline_thickness = (unsigned short)((face->underline_thickness / (float)face->units_per_EM) * size);
  } else {
    font->height = (short) font->face->size->metrics.height / 64.0f;
    font->baseline = (short) font->face->size->metrics.ascender / 64.0f;
  }
  if(!font->underline_thickness)
    font->underline_thickness = ceil((double) font->height / 14.0);

  if ((err = FT_Load_Char(face, ' ', (font_set_load_options(font) | FT_LOAD_BITMAP_METRICS_ONLY | FT_LOAD_NO_HINTING) & ~FT_LOAD_FORCE_AUTOHINT)) != 0)
    return err;
  font->space_advance = face->glyph->advance.x / 64.0f;
  // in 1/64 px, as FreeType's advances: an advance plus the spacing is then exact, so
  // spacing chosen for whole-pixel cells (the terminal's) doesn't land a rounding
  // error short of one, which would draw every glyph at a different subpixel offset
  font->letter_spacing_px = roundf(font->letter_spacing * pixel_size * 64) / 64;
  return 0;
}

RenFont* ren_font_load(RenWindow *window_renderer, const char* path, float size, ERenFontAntialiasing antialiasing, ERenFontHinting hinting, unsigned char style) {
  FT_Error err = FT_Err_Ok;
  SDL_IOStream *file = NULL; RenFont *font = NULL;
  FT_Face face = NULL; FT_Stream stream = NULL;

  file = SDL_IOFromFile(path, "rb");
  if (!file) return NULL; // error set by SDL_IOFromFile
  
  int len = strlen(path);
  font = check_alloc(SDL_calloc(1, sizeof(RenFont) + len + 1));
  strcpy(font->path, path);
  font->size = size;
  font->antialiasing = antialiasing;
  font->hinting = hinting;
  font->style = style;
  font->tab_size = 2;
#ifdef LITE_USE_SDL_RENDERER
  font->scale = 1;
#endif

  stream = check_alloc(SDL_calloc(1, sizeof(FT_StreamRec)));
  if (!stream) goto stream_failure;
  stream->read = &font_file_read;
  stream->close = &font_file_close;
  stream->descriptor.pointer = file;
  stream->pos = 0;
  stream->size = (unsigned long) SDL_GetIOSize(file);

  if ((err = FT_Open_Face(library, &(FT_Open_Args) { .flags = FT_OPEN_STREAM, .stream = stream }, 0, &face)) != 0)
    goto failure;
  if ((err = font_set_face_metrics(font, face)) != 0)
    goto failure;
  font->next = all_fonts;
  if (all_fonts) all_fonts->prev = font;
  all_fonts = font;
  return font;

stream_failure:
  if (file) SDL_CloseIO(file);
failure:
  if (err != FT_Err_Ok) SDL_SetError("%s", get_ft_error(err));
  if (face) FT_Done_Face(face);
  if (font) SDL_free(font);
  return NULL;
}

RenFont* ren_font_copy(RenWindow *window_renderer, RenFont* font, float size, ERenFontAntialiasing antialiasing, ERenFontHinting hinting, int style) {
  antialiasing = antialiasing == -1 ? font->antialiasing : antialiasing;
  hinting = hinting == -1 ? font->hinting : hinting;
  style = style == -1 ? font->style : style;

  RenFont *copy = ren_font_load(window_renderer, font->path, size, antialiasing, hinting, style); // SDL_SetError() will be called appropriately
  if (copy && (font->letter_spacing != 0 || font->zoomable)) {
    copy->letter_spacing = font->letter_spacing;
    copy->zoomable = font->zoomable; // a copy of an editor font is one too
    font_set_face_metrics(copy, copy->face);
  }
  return copy;
}

const char* ren_font_get_path(RenFont *font) {
  return font->path;
}

void ren_font_free(RenFont* font) {
  if (font->prev) font->prev->next = font->next;
  else all_fonts = font->next;
  if (font->next) font->next->prev = font->prev;
  font_clear_glyph_cache(font);
  // free codepoint cache as well
  for (int i = 0; i < CHARMAP_ROW; i++) {
    SDL_free(font->charmap.rows[i]);
  }
  FT_Done_Face(font->face);
  SDL_free(font);
}

void ren_font_group_set_tab_size(RenFont **fonts, int n) {
  for (int j = 0; j < FONT_FALLBACK_MAX && fonts[j]; ++j) {
    fonts[j]->tab_size = n;
  }
}

void ren_font_group_set_letter_spacing(RenFont **fonts, float em) {
  for (int j = 0; j < FONT_FALLBACK_MAX && fonts[j]; ++j) {
    fonts[j]->letter_spacing = em;
    font_set_face_metrics(fonts[j], fonts[j]->face);
  }
}

float ren_font_group_get_letter_spacing(RenFont **fonts) {
  return fonts[0]->letter_spacing;
}

int ren_font_group_get_tab_size(RenFont **fonts) {
  return fonts[0]->tab_size;
}

float ren_font_group_get_size(RenFont **fonts) {
  return fonts[0]->size;
}

void ren_font_group_set_size(RenWindow *window_renderer, RenFont **fonts, float size) {
  const int surface_scale = renwin_get_surface(window_renderer).scale;
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; ++i) {
    font_clear_glyph_cache(fonts[i]);
    fonts[i]->size = size;
    fonts[i]->tab_size = 2;
    #ifdef LITE_USE_SDL_RENDERER
    fonts[i]->scale = surface_scale;
    #endif
    font_set_face_metrics(fonts[i], fonts[i]->face);
  }
}

float ren_get_font_scale(void) {
  return font_scale;
}

void ren_set_font_scale(float scale) {
  if (scale == font_scale) return;
  font_scale = scale;
  for (RenFont *font = all_fonts; font; font = font->next) {
    font_clear_glyph_cache(font);
    font_set_face_metrics(font, font->face);
  }
}

float ren_get_font_zoom(void) {
  return font_zoom;
}

void ren_set_font_zoom(float zoom) {
  if (zoom == font_zoom) return;
  font_zoom = zoom;
  for (RenFont *font = all_fonts; font; font = font->next) {
    if (!font->zoomable) continue;
    font_clear_glyph_cache(font);
    font_set_face_metrics(font, font->face);
  }
}

bool ren_font_group_is_zoomable(RenFont **fonts) {
  return fonts[0]->zoomable;
}

void ren_font_group_set_zoomable(RenFont **fonts, bool zoomable) {
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; ++i) {
    if (fonts[i]->zoomable == zoomable) continue;
    fonts[i]->zoomable = zoomable;
    if (font_zoom != 1) {
      font_clear_glyph_cache(fonts[i]);
      font_set_face_metrics(fonts[i], fonts[i]->face);
    }
  }
}

float ren_font_group_get_pixel_size(RenFont **fonts) {
  return font_pixel_size(fonts[0]);
}

int ren_font_group_get_height(RenFont **fonts) {
  return fonts[0]->height;
}

// some fonts provide xadvance for whitespaces (e.g. Unifont), which we need to ignore
#define FONT_GET_XADVANCE(F, C, M) ((is_whitespace((C)) || !(M) || !(M)->xadvance \
  ? (F)->space_advance * (float) ((C) == '\t' ? (F)->tab_size : 1) \
  : (M)->xadvance) + (F)->letter_spacing_px)

double ren_font_group_get_width(RenWindow *window_renderer, RenFont **fonts, const char *text, size_t len, int *x_offset) {
  double width = 0;
  const char* end = text + len;

  bool set_x_offset = x_offset == NULL;
  while (text < end) {
    unsigned int codepoint;
    text = utf8_to_codepoint(text, end, &codepoint);
    if (is_invisible(codepoint)) continue;
    GlyphMetric *metric = NULL;
    font_group_get_glyph(fonts, codepoint, 0, NULL, &metric);
    width += FONT_GET_XADVANCE(fonts[0], codepoint, metric);
    if (!set_x_offset && metric) {
      set_x_offset = true;
      *x_offset = metric->bitmap_left; // TODO: should this be scaled by the surface scale?
    }
  }
  const int surface_scale = renwin_get_surface(window_renderer).scale;
  if (!set_x_offset)
    *x_offset = 0;
  return width / surface_scale;
}

#ifdef RENDERER_DEBUG
// this function can be used to debug font atlases, it is not public
void ren_font_dump(RenFont *font) {
  char filename[1024];
  for (int glyph_format_idx = 0; glyph_format_idx < EGlyphFormatSize; glyph_format_idx++) {
    for (int atlas_idx = 0; atlas_idx < font->glyphs.natlas[glyph_format_idx]; atlas_idx++) {
      GlyphAtlas *atlas = &font->glyphs.atlas[glyph_format_idx][atlas_idx];
      for (int surface_idx = 0; surface_idx < atlas->nsurface; surface_idx++) {
        snprintf(filename, 1024, "%s-%d-%d-%d.bmp", font->face->family_name, glyph_format_idx, atlas_idx, surface_idx);
        SDL_SaveBMP(atlas->surfaces[surface_idx], filename);
      }
    }
  }
  fprintf(stderr, "%s: %zu bytes\n", font->face->family_name, font->glyphs.bytesize);
}
#endif

// Text lighter than its background is blended in linear light (FreeType's coverage, and its
// LCD filter, assume that), other text in sRGB as before: linear blending is right for
// light-on-dark text (sRGB blending gives it color fringes) but makes dark-on-light text look
// too light. The autohinter's stem darkening, meant to make up for that, isn't used: it
// thickens all text, so light-on-dark text came out too heavy. srgb_to_linear: 8-bit sRGB ->
// 16-bit linear; linear_to_srgb: 12-bit linear (16-bit >> 4) -> 8-bit sRGB.
static uint16_t srgb_to_linear[256];
static uint8_t linear_to_srgb[4096];

static void init_linear_tables(void) {
  for (int i = 0; i < 256; i++) {
    double c = i / 255.0;
    c = c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
    srgb_to_linear[i] = (uint16_t)(c * 65535.0 + 0.5);
  }
  for (int i = 0; i < 4096; i++) {
    double l = (i + 0.5) / 4096.0;
    l = l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055;
    linear_to_srgb[i] = (uint8_t)(l * 255.0 + 0.5);
  }
}

// One channel: c, d are 16-bit linear, k = coverage * alpha (0..65025).
static inline unsigned blend_linear(unsigned c, unsigned d, unsigned k) {
  return linear_to_srgb[(unsigned)(((uint64_t)c * k + (uint64_t)d * (65025 - k)) / 65025) >> 4];
}

// One channel: c, d are sRGB, c_lin is c in linear, k = coverage * alpha (0..65025).
static inline unsigned blend_text(unsigned c, unsigned c_lin, unsigned d, unsigned k, bool linear) {
  if (k == 0) return d;
  if (k == 65025) return c;
  return linear ? blend_linear(c_lin, srgb_to_linear[d], k) : (c * k + d * (65025 - k) + 32767) / 65025;
}

// Lightness (Rec. 709 weights on the sRGB values), 0..255.
static inline unsigned lightness(unsigned r, unsigned g, unsigned b) {
  return (54 * r + 183 * g + 19 * b) >> 8;
}

// Whether text is lighter than its background, taken as the pixel at the top left of the
// text's box (within the clip rect, which is drawn this frame): the background is drawn
// before the text, and a line's top row is rarely touched by glyphs.
static bool text_on_darker_background(SDL_Surface *surface, const SDL_Rect *clip, int x, int y, RenColor color) {
  if (clip->w <= 0 || clip->h <= 0) return false;
  x = x < clip->x ? clip->x : (x >= clip->x + clip->w ? clip->x + clip->w - 1 : x);
  y = y < clip->y ? clip->y : (y >= clip->y + clip->h ? clip->y + clip->h - 1 : y);
  const SDL_PixelFormatDetails *format = SDL_GetPixelFormatDetails(surface->format);
  uint32_t pixel = *(uint32_t*)((uint8_t*)surface->pixels + surface->pitch * y + x * format->bytes_per_pixel);
  uint8_t r, g, b;
  SDL_GetRGB(pixel, format, NULL, &r, &g, &b);
  return lightness(color.r, color.g, color.b) > lightness(r, g, b);
}

double ren_draw_text(RenSurface *rs, RenFont **fonts, const char *text, size_t len, float x, int y, RenColor color) {
  const unsigned lin_r = srgb_to_linear[color.r], lin_g = srgb_to_linear[color.g], lin_b = srgb_to_linear[color.b];
  SDL_Surface *surface = rs->surface;
  SDL_Rect clip;
  SDL_GetSurfaceClipRect(surface, &clip);

  const int surface_scale = rs->scale;
  double pen_x = x * surface_scale;
  y *= surface_scale;
  const char* end = text + len;
  uint8_t* destination_pixels = surface->pixels;
  int clip_end_x = clip.x + clip.w, clip_end_y = clip.y + clip.h;
  const bool linear = text_on_darker_background(surface, &clip, (int)floor(pen_x), y, color);

  RenFont* last = NULL;
  double last_pen_x = x;
  bool underline = fonts[0]->style & FONT_STYLE_UNDERLINE;
  bool strikethrough = fonts[0]->style & FONT_STYLE_STRIKETHROUGH;

  while (text < end) {
    unsigned int codepoint, r, g, b;
    text = utf8_to_codepoint(text, end,  &codepoint);
    SDL_Surface *font_surface = NULL; GlyphMetric *metric = NULL;
    // an invisible codepoint has no glyph and no advance, but still ends an underline run
    static GlyphMetric no_metric;
    const bool invisible = is_invisible(codepoint);
    RenFont* font = invisible ? (last ? last : fonts[0])
      : font_group_get_glyph(fonts, codepoint, (int)(fmod(pen_x, 1.0) * SUBPIXEL_BITMAPS_CACHED), &font_surface, &metric);
    if (invisible) metric = &no_metric;
    if (!metric)
      break;
    int start_x = floor(pen_x) + metric->bitmap_left;
    int end_x = metric->x1 + start_x; // x0 is assumed to be 0
    int glyph_end = metric->x1, glyph_start = 0;
    if (!font_surface && !is_whitespace(codepoint) && !invisible)
      // start_x, y and space_advance are in surface pixels; ren_draw_rect takes window coordinates
      ren_draw_rect(rs, (RenRect){ (start_x + 1) / surface_scale, y / surface_scale,
                                   (font->space_advance - 1) / surface_scale, ren_font_group_get_height(fonts) }, color);
    if (!is_whitespace(codepoint) && font_surface && color.a > 0 && end_x >= clip.x && start_x < clip_end_x) {
      uint8_t* source_pixels = font_surface->pixels;
      for (int line = metric->y0; line < metric->y1; ++line) {
        int target_y = line - metric->y0 + y - metric->bitmap_top + (fonts[0]->baseline * surface_scale);
        if (target_y < clip.y)
          continue;
        if (target_y >= clip_end_y)
          break;
        if (start_x + (glyph_end - glyph_start) >= clip_end_x)
          glyph_end = glyph_start + (clip_end_x - start_x);
        if (start_x < clip.x) {
          int offset = clip.x - start_x;
          start_x += offset;
          glyph_start += offset;
        }
        
        const SDL_PixelFormatDetails* surface_format = SDL_GetPixelFormatDetails(surface->format);
        const SDL_PixelFormatDetails* font_surface_format = SDL_GetPixelFormatDetails(font_surface->format);

        uint32_t* destination_pixel = (uint32_t*)&(destination_pixels[surface->pitch * target_y + start_x * surface_format->bytes_per_pixel]);
        uint8_t* source_pixel = &source_pixels[line * font_surface->pitch + glyph_start * font_surface_format->bytes_per_pixel];
        for (int x = glyph_start; x < glyph_end; ++x) {
          uint32_t destination_color = *destination_pixel;
          // the standard way of doing this would be SDL_GetRGBA, but that introduces a performance regression. needs to be investigated
          SDL_Color dst = {
            (destination_color & surface_format->Rmask) >> surface_format->Rshift,
            (destination_color & surface_format->Gmask) >> surface_format->Gshift,
            (destination_color & surface_format->Bmask) >> surface_format->Bshift,
            (destination_color & surface_format->Amask) >> surface_format->Ashift};
          SDL_Color src;

          if (metric->format == EGlyphFormatSubpixel) {
            src.r = *(source_pixel++);
            src.g = *(source_pixel++);
          } else {
            src.r = *(source_pixel);
            src.g = *(source_pixel);
          }

          src.b = *(source_pixel++);
          src.a = 0xFF;

          if (src.r == 0 && src.g == 0 && src.b == 0) {
            destination_pixel++;
            continue;
          }
          r = blend_text(color.r, lin_r, dst.r, src.r * color.a, linear);
          g = blend_text(color.g, lin_g, dst.g, src.g * color.a, linear);
          b = blend_text(color.b, lin_b, dst.b, src.b * color.a, linear);
          // the standard way of doing this would be SDL_GetRGBA, but that introduces a performance regression. needs to be investigated
          *destination_pixel++ = (unsigned int) dst.a << surface_format->Ashift | r << surface_format->Rshift | g << surface_format->Gshift | b << surface_format->Bshift;
        }
      }
    }

    float adv = invisible ? 0 : FONT_GET_XADVANCE(fonts[0], codepoint, metric);

    if(!last) last = font;
    else if(font != last || text == end) {
      double local_pen_x = text == end ? pen_x + adv : pen_x;
      if (underline)
        ren_draw_rect(rs, (RenRect){last_pen_x, y / surface_scale + last->height - 1, (local_pen_x - last_pen_x) / surface_scale, last->underline_thickness * surface_scale}, color);
      if (strikethrough)
        ren_draw_rect(rs, (RenRect){last_pen_x, y / surface_scale + last->height / 2, (local_pen_x - last_pen_x) / surface_scale, last->underline_thickness * surface_scale}, color);
      last = font;
      last_pen_x = pen_x;
    }

    pen_x += adv;
  }
  return pen_x / surface_scale;
}

/******************* Rectangles **********************/
static inline RenColor blend_pixel(RenColor dst, RenColor src) {
  int ia = 0xff - src.a;
  dst.r = ((src.r * src.a) + (dst.r * ia)) >> 8;
  dst.g = ((src.g * src.a) + (dst.g * ia)) >> 8;
  dst.b = ((src.b * src.a) + (dst.b * ia)) >> 8;
  return dst;
}

void ren_draw_rect(RenSurface *rs, RenRect rect, RenColor color) {
  if (color.a == 0) { return; }

  SDL_Surface *surface = rs->surface;
  const int surface_scale = rs->scale;

  SDL_Rect dest_rect = { rect.x * surface_scale,
                         rect.y * surface_scale,
                         rect.width * surface_scale,
                         rect.height * surface_scale };

  if (color.a == 0xff) {
    uint32_t translated = SDL_MapSurfaceRGB(surface, color.r, color.g, color.b);
    SDL_FillSurfaceRect(surface, &dest_rect, translated);
  } else {
    // Blended here: SDL's scaled blit of a 1x1 surface (as upstream does) first
    // stretches it into a temporary surface the size of the rect, allocated and
    // freed on every draw (36 MB for NagView's full-window dim at 4K).
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(surface, &clip);
    if (!SDL_GetRectIntersection(&clip, &dest_rect, &dest_rect)) return;

    const SDL_PixelFormatDetails *f = SDL_GetPixelFormatDetails(surface->format);
    if (!f) return;
    const unsigned ia = 0xff - color.a;
    const unsigned r0 = color.r * color.a + 127, g0 = color.g * color.a + 127, b0 = color.b * color.a + 127;
    for (int y = 0; y < dest_rect.h; y++) {
      uint32_t *p = (uint32_t *)((uint8_t *)surface->pixels + (size_t) (dest_rect.y + y) * surface->pitch) + dest_rect.x;
      for (int x = 0; x < dest_rect.w; x++, p++) {
        uint32_t d = *p;
        unsigned r = (((d & f->Rmask) >> f->Rshift) * ia + r0) / 255;
        unsigned g = (((d & f->Gmask) >> f->Gshift) * ia + g0) / 255;
        unsigned b = (((d & f->Bmask) >> f->Bshift) * ia + b0) / 255;
        *p = (d & f->Amask) | r << f->Rshift | g << f->Gshift | b << f->Bshift;
      }
    }
  }
}

/******************* Paths **********************/
// Antialiased fill or stroke of a path: FreeType builds the outline (FT_Stroker for
// strokes) and its smooth rasterizer reports the coverage of each pixel span, which
// is blended into the surface.
//
// The rasterizer keeps each scanline's cells in a list sorted by x and walks it to
// insert every new cell, so a wide shape with many edges per scanline (a long
// squiggly underline) costs quadratically in its width; it also re-processes the
// whole outline whenever a band overflows its small cell pool. So shapes wider than
// tall are rendered transposed: scanlines become columns of the surface.

static FT_Stroker stroker = NULL;

typedef struct {
  SDL_Surface *surface;
  const SDL_PixelFormatDetails *format;
  SDL_Rect clip;
  RenColor color;
  bool transposed;  // raster scanlines are surface columns, raster x is surface y
} PathTarget;

static int path_cmd_ncoords(char cmd) {
  switch (cmd) {
    case 'M': case 'L': return 2;
    case 'Q': return 4;
    case 'C': return 6;
    case 'Z': return 0;
    default:  return -1;
  }
}

static inline void path_blend(uint32_t *pixel, const PathTarget *t, unsigned a) {
  const SDL_PixelFormatDetails *f = t->format;
  uint32_t d = *pixel;
  unsigned r = (d & f->Rmask) >> f->Rshift, g = (d & f->Gmask) >> f->Gshift, b = (d & f->Bmask) >> f->Bshift;
  r = (t->color.r * a + r * (65025 - a) + 32767) / 65025;
  g = (t->color.g * a + g * (65025 - a) + 32767) / 65025;
  b = (t->color.b * a + b * (65025 - a) + 32767) / 65025;
  *pixel = (d & f->Amask) | r << f->Rshift | g << f->Gshift | b << f->Bshift;
}

static void path_spans(int y, int count, const FT_Span *spans, void *user) {
  PathTarget *t = user;
  SDL_Surface *s = t->surface;
  // raster y points up, surface y down: raster line y is surface row (or column) -y-1
  int line = -y - 1, lo = t->transposed ? t->clip.y : t->clip.x;
  int hi = lo + (t->transposed ? t->clip.h : t->clip.w);
  if (t->transposed ? line < t->clip.x || line >= t->clip.x + t->clip.w
                    : line < t->clip.y || line >= t->clip.y + t->clip.h) return;
  for (int i = 0; i < count; i++) {
    int p1 = spans[i].x > lo ? spans[i].x : lo;
    int p2 = spans[i].x + spans[i].len < hi ? spans[i].x + spans[i].len : hi;
    unsigned a = spans[i].coverage * t->color.a;  // 0..65025
    for (int p = p1; p < p2; p++) {
      int row = t->transposed ? p : line, col = t->transposed ? line : p;
      path_blend((uint32_t*)((uint8_t*)s->pixels + row * s->pitch) + col, t, a);
    }
  }
}

static FT_Vector path_point(const float *c, int scale) {
  return (FT_Vector){ lroundf(c[0] * scale * 64), -lroundf(c[1] * scale * 64) };
}

// fill: one closed contour per subpath, nonzero winding
static FT_Error path_fill_outline(const char *cmds, int ncmds, const float *coords, int scale, FT_Outline *outline) {
  int npoints = 0, ncontours = 0;
  for (int i = 0; i < ncmds; i++) {
    npoints += path_cmd_ncoords(cmds[i]) / 2;
    if (cmds[i] == 'M') ncontours++;
  }
  FT_Error err = FT_Outline_New(library, npoints, ncontours, outline);
  if (err) return err;
  int p = 0, c = -1;
  for (int i = 0; i < ncmds; i++) {
    int n = path_cmd_ncoords(cmds[i]) / 2;
    char ctrl = cmds[i] == 'Q' ? FT_CURVE_TAG_CONIC : FT_CURVE_TAG_CUBIC;
    for (int k = 0; k < n; k++, p++, coords += 2) {
      outline->points[p] = path_point(coords, scale);
      outline->tags[p] = k == n - 1 ? FT_CURVE_TAG_ON : ctrl;
    }
    if (cmds[i] == 'M') c++;
    if (c >= 0) outline->contours[c] = p - 1;
  }
  return 0;
}

// stroke: subpaths ending in Z are closed, the others open. FT_Stroker crashes on a
// subpath without segments, so each is begun at its first segment of nonzero length.
static FT_Error path_stroke_outline(const char *cmds, int ncmds, const float *coords, int scale, float width, FT_Outline *outline) {
  FT_Error err;
  if (!stroker && (err = FT_Stroker_New(library, &stroker))) return err;
  FT_Stroker_Set(stroker, lroundf(width * scale * 32), FT_STROKER_LINECAP_BUTT, FT_STROKER_LINEJOIN_ROUND, 0);
  FT_Vector start = {0}, cur = {0};
  bool open = true, begun = false;
  for (int i = 0; i < ncmds; i++) {
    int n = path_cmd_ncoords(cmds[i]) / 2;
    FT_Vector v[3];
    bool moves = false;
    for (int k = 0; k < n; k++) {
      v[k] = path_point(coords + 2 * k, scale);
      moves = moves || v[k].x != cur.x || v[k].y != cur.y;
    }
    coords += 2 * n;
    if (cmds[i] == 'M' || cmds[i] == 'Z') {
      if (begun) FT_Stroker_EndSubPath(stroker);
      begun = false;
      if (cmds[i] == 'M') {
        int j = i + 1;
        while (j < ncmds && cmds[j] != 'M' && cmds[j] != 'Z') j++;
        open = j >= ncmds || cmds[j] != 'Z';
        start = cur = v[0];
      }
      continue;
    }
    if (!moves) continue;
    if (!begun) { FT_Stroker_BeginSubPath(stroker, &start, open); begun = true; }
    switch (cmds[i]) {
      case 'L': FT_Stroker_LineTo(stroker, &v[0]); break;
      case 'Q': FT_Stroker_ConicTo(stroker, &v[0], &v[1]); break;
      case 'C': FT_Stroker_CubicTo(stroker, &v[0], &v[1], &v[2]); break;
    }
    cur = v[n - 1];
  }
  if (begun) FT_Stroker_EndSubPath(stroker);
  FT_UInt npoints, ncontours;
  if ((err = FT_Stroker_GetCounts(stroker, &npoints, &ncontours))) return err;
  if ((err = FT_Outline_New(library, npoints, ncontours, outline))) return err;
  outline->n_points = outline->n_contours = 0;
  FT_Stroker_Export(stroker, outline);
  return 0;
}

// rasterizes the outline (26.6 surface pixels, raster y up) into the surface, then frees it
static void path_render(RenSurface *rs, FT_Outline *outline, RenColor color) {
  PathTarget target = { rs->surface, SDL_GetPixelFormatDetails(rs->surface->format), {0}, color, false };
  SDL_GetSurfaceClipRect(rs->surface, &target.clip);
  if (target.clip.w > 0 && target.clip.h > 0) {
    FT_BBox cbox;
    FT_Outline_Get_CBox(outline, &cbox);
    target.transposed = cbox.xMax - cbox.xMin > cbox.yMax - cbox.yMin;
    if (target.transposed) {
      // (x, y) -> (-y, -x): raster x becomes surface y, raster y minus surface x
      for (int i = 0; i < outline->n_points; i++) {
        FT_Pos x = outline->points[i].x;
        outline->points[i].x = -outline->points[i].y;
        outline->points[i].y = -x;
      }
    }
    FT_Raster_Params params = {0};
    params.flags = FT_RASTER_FLAG_AA | FT_RASTER_FLAG_DIRECT | FT_RASTER_FLAG_CLIP;
    params.gray_spans = path_spans;
    params.user = &target;
    SDL_Rect c = target.clip;
    params.clip_box = target.transposed
      ? (FT_BBox){ c.y, -(c.x + c.w), c.y + c.h, -c.x }
      : (FT_BBox){ c.x, -(c.y + c.h), c.x + c.w, -c.y };
    FT_Outline_Render(library, outline, &params);
  }
  FT_Outline_Done(library, outline);
}

void ren_draw_path(RenSurface *rs, const char *cmds, int ncmds, const float *coords, float stroke_width, RenColor color) {
  if (color.a == 0 || ncmds == 0) return;
  FT_Outline outline;
  FT_Error err = stroke_width > 0
    ? path_stroke_outline(cmds, ncmds, coords, rs->scale, stroke_width, &outline)
    : path_fill_outline(cmds, ncmds, coords, rs->scale, &outline);
  if (err) {
    fprintf(stderr, "ren_draw_path: %s\n", get_ft_error(err));
    return;
  }
  path_render(rs, &outline, color);
}

// A box blurred with a Gaussian of sigma = blur / 3 has the closed form
// A * Fx(x) * Fy(y), F the difference of two erf: one erf pair per column and per
// row, then a multiply and a blend per pixel. Only the clip rect's part is drawn,
// and the box inset by blur (fully shadowed, under the box drawn over it) is
// skipped, so a popup's shadow costs about its perimeter times 2 * blur pixels.
void ren_draw_shadow(RenSurface *rs, float x, float y, float w, float h, float blur, RenColor color) {
  if (color.a == 0 || w <= 0 || h <= 0 || blur <= 0) return;
  const int s = rs->scale;
  x *= s; y *= s; w *= s; h *= s; blur *= s;
  PathTarget t = { rs->surface, SDL_GetPixelFormatDetails(rs->surface->format), {0}, color, false };
  SDL_GetSurfaceClipRect(rs->surface, &t.clip);
  int x1 = (int)floorf(x - blur), x2 = (int)ceilf(x + w + blur);
  int y1 = (int)floorf(y - blur), y2 = (int)ceilf(y + h + blur);
  if (x1 < t.clip.x) x1 = t.clip.x;
  if (y1 < t.clip.y) y1 = t.clip.y;
  if (x2 > t.clip.x + t.clip.w) x2 = t.clip.x + t.clip.w;
  if (y2 > t.clip.y + t.clip.h) y2 = t.clip.y + t.clip.h;
  if (x1 >= x2 || y1 >= y2) return;
  // the skipped inside, in pixels wholly within it
  int hx1 = (int)ceilf(x + blur), hx2 = (int)floorf(x + w - blur);
  int hy1 = (int)ceilf(y + blur), hy2 = (int)floorf(y + h - blur);
  float *fx = malloc(sizeof(float) * ((x2 - x1) + (y2 - y1)));
  if (!fx) return;
  float *fy = fx + (x2 - x1);
  const float k = 3.0f / (blur * sqrtf(2.0f));  // 1 / (sigma * sqrt(2))
  for (int i = x1; i < x2; i++) {
    float px = i + 0.5f;
    fx[i - x1] = 0.5f * (erff((px - x) * k) - erff((px - x - w) * k));
  }
  for (int j = y1; j < y2; j++) {
    float py = j + 0.5f;
    fy[j - y1] = 0.5f * (erff((py - y) * k) - erff((py - y - h) * k));
  }
  const float amax = color.a * 255.0f;  // path_blend's alpha is 0..65025
  SDL_Surface *surface = rs->surface;
  for (int j = y1; j < y2; j++) {
    uint32_t *row = (uint32_t*)((uint8_t*)surface->pixels + j * surface->pitch);
    bool in_hole_rows = j >= hy1 && j < hy2;
    float ay = fy[j - y1] * amax;
    for (int i = x1; i < x2; i++) {
      if (in_hole_rows && i >= hx1 && i < hx2) { i = hx2 - 1; continue; }
      unsigned a = (unsigned)(fx[i - x1] * ay + 0.5f);
      if (a > 0) path_blend(row + i, &t, a);
    }
  }
  free(fx);
}

// The glyph's unhinted outline, scaled to fit its ink box in the rect (keeping its
// aspect ratio) and centered there, filled like a path. The first font of the group
// that has the glyph is used; synthesized bold/italic are not applied.
void ren_draw_glyph(RenSurface *rs, RenFont **fonts, unsigned codepoint, float x, float y, float w, float h, RenColor color) {
  if (color.a == 0 || w <= 0 || h <= 0) return;
  FT_Face face = NULL;
  FT_UInt index = 0;
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i] && !index; i++)
    if ((index = FT_Get_Char_Index(fonts[i]->face, codepoint))) face = fonts[i]->face;
  if (!index) return;
  FT_Error err = FT_Load_Glyph(face, index, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP);
  if (err || face->glyph->format != FT_GLYPH_FORMAT_OUTLINE) {
    if (err) fprintf(stderr, "ren_draw_glyph: %s\n", get_ft_error(err));
    return;
  }
  FT_Outline *src = &face->glyph->outline;
  FT_BBox b;
  if (src->n_points == 0 || FT_Outline_Get_BBox(src, &b) || b.xMax <= b.xMin || b.yMax <= b.yMin) return;
  FT_Outline outline;
  if ((err = FT_Outline_New(library, src->n_points, src->n_contours, &outline))) {
    fprintf(stderr, "ren_draw_glyph: %s\n", get_ft_error(err));
    return;
  }
  FT_Outline_Copy(src, &outline);
  // font units (y up) -> 26.6 surface pixels (raster y up = -surface y)
  double s = fmin(w / (b.xMax - b.xMin), h / (b.yMax - b.yMin)) * rs->scale * 64;
  double cx = (b.xMin + b.xMax) / 2.0, cy = (b.yMin + b.yMax) / 2.0;
  double tx = (x + w / 2) * rs->scale * 64, ty = -(y + h / 2) * rs->scale * 64;
  for (int i = 0; i < outline.n_points; i++) {
    outline.points[i].x = lround((src->points[i].x - cx) * s + tx);
    outline.points[i].y = lround((src->points[i].y - cy) * s + ty);
  }
  path_render(rs, &outline, color);
}

/*************** Window Management ****************/
void ren_free_window_resources(RenWindow *window_renderer) {
  renwin_free(window_renderer);
  if (stroker) { FT_Stroker_Done(stroker); stroker = NULL; }
  SDL_free(window_renderer->command_buf);
  window_renderer->command_buf = NULL;
  window_renderer->command_buf_size = 0;
}

// TODO remove global and return RenWindow*
int ren_init(SDL_Window *win) {
  FT_Error err;
  SDL_ClearError();
  assert(win);

  if ((err = FT_Init_FreeType(&library)) != 0)
    return SDL_SetError("%s", get_ft_error(err));
  init_linear_tables();

  window_renderer.window = win;
  renwin_init_surface(&window_renderer);
  renwin_init_command_buf(&window_renderer);
  renwin_clip_to_surface(&window_renderer);
  return 0;
}


void ren_resize_window(RenWindow *window_renderer) {
  renwin_resize_surface(window_renderer);
  renwin_update_scale(window_renderer);
}


void ren_update_rects(RenWindow *window_renderer, RenRect *rects, int count) {
  static bool initial_frame = true;
  if (initial_frame) {
    renwin_show_window(window_renderer);
    initial_frame = false;
  }
  renwin_update_rects(window_renderer, rects, count);
}


void ren_set_clip_rect(RenWindow *window_renderer, RenRect rect) {
  renwin_set_clip_rect(window_renderer, rect);
}


void ren_get_size(RenWindow *window_renderer, int *x, int *y) {
  RenSurface rs = renwin_get_surface(window_renderer);
  *x = rs.surface->w / rs.scale;
  *y = rs.surface->h / rs.scale;
}
