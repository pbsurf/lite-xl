/* The macOS menu bar's menus for the menubar plugin: system.set_native_menu(titles, refresh).
**
** The menus are NSMenus inserted after the application menu. Each is filled when it opens
** (menuNeedsUpdate:), by calling refresh(index), which returns the rows as a list of
** { text, info (the shortcut shown at the right), checked, disabled, id, rows (a submenu's) },
** or "-" for a divider. Choosing a row posts an SDL event with its id (system.poll_event
** returns "menuitem", id), so the command runs from the editor's loop, not from the menu's. */
#import <Cocoa/Cocoa.h>
#include <SDL3/SDL.h>
#include <lua.h>
#include <lauxlib.h>

extern Uint32 MACOS_MENU_EVENT_TYPE;

static lua_State *main_L;                 /* the state menuNeedsUpdate: calls refresh in */
static int refresh_ref = LUA_NOREF;
static NSMutableArray *top_items;         /* the menu bar's items we added */
static NSMutableArray *top_menus;         /* and their menus, in order */

static void fill_menu(lua_State *L, int idx, NSMenu *menu);

@interface LiteMenuController : NSObject <NSMenuDelegate>
- (void)itemChosen:(NSMenuItem *)sender;
@end

static LiteMenuController *controller;

@implementation LiteMenuController

- (void)itemChosen:(NSMenuItem *)sender {
  /* A key equivalent: SDL gave the editor the key press before AppKit tried the menu (SDL3's
  ** application sendEvent:), so its keymap has it; running the row too would do it twice.
  ** (Return in an open menu, to choose a row, is a key press too, but not its shortcut.) */
  NSEvent *current = [NSApp currentEvent];
  if (current && [current type] == NSEventTypeKeyDown && [[sender keyEquivalent] length] > 0) {
    const NSEventModifierFlags relevant = NSEventModifierFlagShift | NSEventModifierFlagControl |
      NSEventModifierFlagOption | NSEventModifierFlagCommand;
    if (([current modifierFlags] & relevant) == ([sender keyEquivalentModifierMask] & relevant) &&
        [[current charactersIgnoringModifiers] caseInsensitiveCompare:[sender keyEquivalent]] == NSOrderedSame)
      return;
  }
  SDL_Event e;
  SDL_zero(e);
  e.type = MACOS_MENU_EVENT_TYPE;
  e.user.code = (Sint32) [sender tag];
  SDL_PushEvent(&e);
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
  NSUInteger i = [top_menus indexOfObjectIdenticalTo:menu];
  lua_State *L = main_L;
  if (i == NSNotFound || !L || refresh_ref == LUA_NOREF) return;
  int top = lua_gettop(L);
  lua_rawgeti(L, LUA_REGISTRYINDEX, refresh_ref);
  lua_pushinteger(L, (lua_Integer) i + 1);
  if (lua_pcall(L, 1, 1, 0) == LUA_OK && lua_istable(L, -1)) {
    [menu removeAllItems];
    fill_menu(L, lua_gettop(L), menu);
  } else {
    fprintf(stderr, "menu refresh failed: %s\n", lua_tostring(L, -1));
  }
  lua_settop(L, top);
}

/* Saying there's no key equivalent here also keeps AppKit from refilling the menu
** (menuNeedsUpdate:) on every key press. The keys are the editor's. */
- (BOOL)menuHasKeyEquivalent:(NSMenu *)menu forEvent:(NSEvent *)event target:(id *)target action:(SEL *)action {
  return NO;
}

@end

static NSString *field_string(lua_State *L, int idx, const char *name) {
  lua_getfield(L, idx, name);
  NSString *s = lua_isstring(L, -1) ? [NSString stringWithUTF8String:lua_tostring(L, -1)] : nil;
  lua_pop(L, 1);
  return s;
}

static BOOL field_bool(lua_State *L, int idx, const char *name) {
  lua_getfield(L, idx, name);
  BOOL b = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return b;
}

/* The key equivalent for a key name of the editor's ("z", "return", "f3", "up"), or nil. */
static NSString *key_equivalent(NSString *key) {
  static NSDictionary *named;
  if (!named) {
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
      @"return": @"\r", @"tab": @"\t", @"escape": @"\x1b", @"space": @" ",
      @"backspace": [NSString stringWithFormat:@"%C", (unichar) NSBackspaceCharacter],
      @"delete": [NSString stringWithFormat:@"%C", (unichar) NSDeleteFunctionKey],
      @"up": [NSString stringWithFormat:@"%C", (unichar) NSUpArrowFunctionKey],
      @"down": [NSString stringWithFormat:@"%C", (unichar) NSDownArrowFunctionKey],
      @"left": [NSString stringWithFormat:@"%C", (unichar) NSLeftArrowFunctionKey],
      @"right": [NSString stringWithFormat:@"%C", (unichar) NSRightArrowFunctionKey],
      @"home": [NSString stringWithFormat:@"%C", (unichar) NSHomeFunctionKey],
      @"end": [NSString stringWithFormat:@"%C", (unichar) NSEndFunctionKey],
      @"pageup": [NSString stringWithFormat:@"%C", (unichar) NSPageUpFunctionKey],
      @"pagedown": [NSString stringWithFormat:@"%C", (unichar) NSPageDownFunctionKey],
    }];
    for (int i = 1; i <= 12; i++)
      d[[NSString stringWithFormat:@"f%d", i]] = [NSString stringWithFormat:@"%C", (unichar) (NSF1FunctionKey + i - 1)];
    named = [d copy];
  }
  if (named[key]) return named[key];
  if ([key length] == 1) return [key lowercaseString];
  return nil;
}

/* Gives an item with a shortcut (or dimmed) the attributed title its representedObject
** says ({ text, info, disabled }): the info right aligned at tab_x. */
static void style_item(NSMenuItem *item, CGFloat tab_x) {
  NSArray *d = [item representedObject];
  NSString *text = d[0], *info = d[1];
  BOOL disabled = [d[2] boolValue];
  NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
  NSTextTab *tab = [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentRight
                                                   location:tab_x options:@{}];
  [style setTabStops:@[ tab ]];
  [tab release];
  NSMutableDictionary *attrs = [NSMutableDictionary dictionaryWithObjectsAndKeys:
    [NSFont menuFontOfSize:0], NSFontAttributeName, style, NSParagraphStyleAttributeName, nil];
  if (disabled) attrs[NSForegroundColorAttributeName] = [NSColor disabledControlTextColor];
  [style release];
  NSString *line = info.length > 0 ? [NSString stringWithFormat:@"%@\t%@", text, info] : text;
  NSAttributedString *as = [[NSAttributedString alloc] initWithString:line attributes:attrs];
  [item setAttributedTitle:as];
  [as release];
}

/* What a menu adds right of a right aligned tab stop: measured once, on a menu of one row. */
static CGFloat right_padding(void) {
  static CGFloat pad = -1;
  if (pad < 0) {
    NSMenu *probe = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"x" action:NULL keyEquivalent:@""];
    [item setRepresentedObject:@[ @"x", @"y", @NO ]];
    style_item(item, 100);
    [probe addItem:item];
    pad = [probe size].width - 100;
    [item release];
    [probe release];
  }
  return pad;
}

/* The rows of the table at idx, as the items of menu. */
static void fill_menu(lua_State *L, int idx, NSMenu *menu) {
  [menu setAutoenablesItems:NO];   /* the rows say which apply */
  NSFont *font = [NSFont menuFontOfSize:0];
  NSDictionary *font_attrs = @{ NSFontAttributeName: font };
  int n = (int) lua_rawlen(L, idx);

  /* the shortcuts line up at the right, past the widest title and, in a row with
  ** both, the room it and its shortcut (or directory) need with a gap between */
  CGFloat widest = 0, needed = 0;
  for (int i = 1; i <= n; i++) {
    lua_rawgeti(L, idx, i);
    if (lua_istable(L, -1)) {
      NSString *text = field_string(L, lua_gettop(L), "text");
      NSString *info = field_string(L, lua_gettop(L), "info");
      NSString *key = field_string(L, lua_gettop(L), "key");
      if (key) info = nil;   /* (a key equivalent, unless it types: a rare row; the stop is wide enough) */
      lua_getfield(L, -1, "rows");
      BOOL submenu = lua_istable(L, -1);
      lua_pop(L, 1);
      if (text) {
        CGFloat w = [text sizeWithAttributes:font_attrs].width;
        if (w > widest) widest = w;
        if (!submenu && info.length > 0) {
          CGFloat both = w + 24 + [info sizeWithAttributes:font_attrs].width;
          if (both > needed) needed = both;
        }
      }
    }
    lua_pop(L, 1);
  }
  CGFloat tab_x = widest + 32;
  if (needed > tab_x) tab_x = needed;
  NSMutableArray *styled = [NSMutableArray array];

  for (int i = 1; i <= n; i++) {
    lua_rawgeti(L, idx, i);
    int item_idx = lua_gettop(L);
    if (!lua_istable(L, item_idx)) {
      [menu addItem:[NSMenuItem separatorItem]];
      lua_pop(L, 1);
      continue;
    }
    NSString *text = field_string(L, item_idx, "text") ?: @"";
    NSString *info = field_string(L, item_idx, "info");
    BOOL disabled = field_bool(L, item_idx, "disabled");

    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:text action:NULL keyEquivalent:@""];
    lua_getfield(L, item_idx, "rows");
    if (lua_istable(L, -1)) {
      NSMenu *sub = [[NSMenu alloc] initWithTitle:text];
      fill_menu(L, lua_gettop(L), sub);
      [item setSubmenu:sub];
      [sub release];
    } else {
      lua_getfield(L, item_idx, "id");
      [item setTag:(NSInteger) lua_tointeger(L, -1)];
      lua_pop(L, 1);
      [item setTarget:controller];
      [item setAction:@selector(itemChosen:)];
      [item setEnabled:!disabled];
      [item setState:field_bool(L, item_idx, "checked") ? NSControlStateValueOn : NSControlStateValueOff];
      /* The shortcut as a key equivalent, which AppKit lays out against the arrows of
      ** submenus (itemChosen: ignores it as a key press). Keys that type text (a letter
      ** with no Command, Control or Option: the editor's keymap has Option's) are left
      ** to the editor, and shown as text. */
      NSString *key = field_string(L, item_idx, "key");
      NSString *equiv = key ? key_equivalent(key) : nil;
      const BOOL cmd = field_bool(L, item_idx, "cmd"), ctrl = field_bool(L, item_idx, "ctrl"),
                 alt = field_bool(L, item_idx, "alt"), shift = field_bool(L, item_idx, "shift");
      if (equiv && !(cmd || ctrl || alt) && [key length] == 1) equiv = nil;
      if (equiv) {
        [item setKeyEquivalent:equiv];
        [item setKeyEquivalentModifierMask:(cmd ? NSEventModifierFlagCommand : 0) |
          (ctrl ? NSEventModifierFlagControl : 0) | (alt ? NSEventModifierFlagOption : 0) |
          (shift ? NSEventModifierFlagShift : 0)];
      } else if (info.length > 0) {
        [item setRepresentedObject:@[ text, info, @(disabled) ]];
        style_item(item, tab_x);
        [styled addObject:item];
      }
    }
    lua_pop(L, 1);   /* rows */
    [menu addItem:item];
    [item release];
    lua_pop(L, 1);   /* the row */
  }

  /* AppKit makes a menu wider than its text where it has to (the arrows of submenus):
  ** the shortcuts then go at its right edge */
  if (styled.count > 0) {
    CGFloat edge = [menu size].width - right_padding();
    if (edge > tab_x + 1) {
      for (NSMenuItem *item in styled) style_item(item, edge);
    }
  }
}

static void remove_menus(void) {
  NSMenu *main_menu = [NSApp mainMenu];
  for (NSMenuItem *old in top_items) [main_menu removeItem:old];
  [top_items removeAllObjects];
  [top_menus removeAllObjects];
}

/* Before main.c closes the Lua state (a restart, or quitting): main_L and refresh_ref
** belong to it, and the process, with these statics, outlives it. A stale refresh_ref
** unref'd in the next state would overwrite whatever that state holds in its slot of
** the registry. The menus go too: their rows' ids and refresh are the closed state's. */
void macos_reset_native_menu(void) { @autoreleasepool {
  remove_menus();
  main_L = NULL;
  refresh_ref = LUA_NOREF;
}}

/* system.set_native_menu(titles, refresh): the menu bar's menus (replacing earlier
** ones), titled by the list `titles`, each filled by refresh(index) when it opens. */
int macos_set_native_menu(lua_State *L) { @autoreleasepool {
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  NSMenu *main_menu = [NSApp mainMenu];
  if (!main_menu) return luaL_error(L, "no main menu");

  if (!controller) controller = [[LiteMenuController alloc] init];
  if (!top_items) {
    top_items = [[NSMutableArray alloc] init];
    top_menus = [[NSMutableArray alloc] init];
  }
  remove_menus();

  lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_MAINTHREAD);
  lua_State *current = lua_tothread(L, -1);
  lua_pop(L, 1);
  if (current != main_L) refresh_ref = LUA_NOREF;   /* another state's: not ours to unref */
  main_L = current;
  luaL_unref(L, LUA_REGISTRYINDEX, refresh_ref);
  lua_pushvalue(L, 2);
  refresh_ref = luaL_ref(L, LUA_REGISTRYINDEX);

  int n = (int) lua_rawlen(L, 1);
  NSInteger at = 1;   /* after the application menu, before Window */
  for (int i = 1; i <= n; i++) {
    lua_rawgeti(L, 1, i);
    NSString *title = [NSString stringWithUTF8String:luaL_optstring(L, -1, "")];
    lua_pop(L, 1);
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    [menu setAutoenablesItems:NO];
    [menu setDelegate:controller];
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:NULL keyEquivalent:@""];
    [item setSubmenu:menu];
    if (at > (NSInteger) [main_menu numberOfItems]) at = [main_menu numberOfItems];
    [main_menu insertItem:item atIndex:at++];
    [top_items addObject:item];
    [top_menus addObject:menu];
    [item release];
    [menu release];
  }
  return 0;
}}
