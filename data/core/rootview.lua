local core = require "core"
local common = require "core.common"
local style = require "core.style"
local Node = require "core.node"
local View = require "core.view"
local DocView = require "core.docview"
local EmptyView = require "core.emptyview"
local ContextMenu = require "core.contextmenu"
local tooltip = require "core.tooltip"
local panel = require "core.panel"
local reusable = require "core.reusable"
local config = require "core.config"

---@class core.rootview : core.view
---@field super core.view
---@field root_node core.node
---@field mouse core.view.position
---@field tab_menu core.rootview.tabmenu
local RootView = View:extend()

---The context menu of a tab.
---@class core.rootview.tabmenu : core.contextmenu
---@field node core.node? The node of the tab it was opened on
---@field view core.view? The tab's view
local TabMenu = ContextMenu:extend()

function RootView:__tostring() return "RootView" end

function RootView:new()
  RootView.super.new(self)
  self.root_node = Node()
  self.deferred_draws = {}
  -- where the mouse is; `pressed`: where the press of the buttons held went
  -- down ({ button, x, y }: the first of them), nil with none held. Views
  -- tell from it a drag that started elsewhere in them (no hover feedback for
  -- it; one from another view doesn't reach them, see mouse_capture).
  self.mouse = { x = 0, y = 0, pressed = nil, held = {} }
  -- Mouse capture: the view a press went to gets the mouse's moves until no
  -- button is held, wherever the pointer goes, and the others get none (no
  -- hover in them while a drag passes over). Presses the root view handles
  -- (dividers, tabs, menus) capture nothing: those drags keep moves from the
  -- views themselves.
  ---@type core.view?
  self.mouse_capture = nil
  self.drag_overlay = { x = 0, y = 0, w = 0, h = 0, visible = false, opacity = 0,
                        base_color = style.drag_overlay,
                        color = { table.unpack(style.drag_overlay) } }
  self.drag_overlay.to = { x = 0, y = 0, w = 0, h = 0 }
  self.drag_overlay_tab = { x = 0, y = 0, w = 0, h = 0, visible = false, opacity = 0,
                            base_color = style.drag_overlay_tab,
                            color = { table.unpack(style.drag_overlay_tab) } }
  self.drag_overlay_tab.to = { x = 0, y = 0, w = 0, h = 0 }
  self.first_dnd_processed = false
  self.tab_menu = TabMenu()
  -- the tab under the mouse and since when; dismissed by a click until it changes
  self.tab_tooltip = { view = nil, node = nil }
end


function RootView:defer_draw(fn, ...)
  table.insert(self.deferred_draws, 1, { fn = fn, ... })
end


---The node of the active view, or of the attachment the focus is in
---(Node:attach), else the primary node.
---@return core.node
function RootView:get_active_node()
  local node = self.root_node:get_node_for_view(core.active_view)
    or self.root_node:get_node_for_attachment(core.active_view)
  if not node then node = self:get_primary_node() end
  return node
end


---@return core.node
local function get_primary_node(node)
  if node.is_primary_node then
    return node
  end
  if node.type ~= "leaf" then
    return get_primary_node(node.a) or get_primary_node(node.b)
  end
end


---The unlocked node in `node` whose active view was visited last, preferring
---one showing a session's doc (not a help or a results split, say): of the
---editor's, or with `panel`, of the bottom panel's (core.panel); nil if none was.
---@param node core.node
---@param panel? boolean
---@return core.node?
function RootView:get_last_visited_node(node, panel)
  local best, best_visit, best_doc
  local function visit(n)
    if n.type ~= "leaf" then
      visit(n.a)
      visit(n.b)
    elseif not n.locked and not n.is_panel == not panel and n.active_view then
      local v = core.view_visit_order[n.active_view]
      local doc = n.active_view:is(DocView) and n.active_view.context == "session"
      if v and (not best or (doc and not best_doc)
         or (doc == best_doc and v > best_visit)) then
        best, best_visit, best_doc = n, v, doc
      end
    end
  end
  visit(node)
  return best
end


---The unlocked node used last, preferring one showing a session's doc, else the
---primary node: where a doc picked from a panel opens. Doesn't change focus.
---@return core.node
function RootView:get_last_used_node()
  return self:get_last_visited_node(self.root_node) or self:get_primary_node()
end


---Whether a view (a panel, or a tab) can show results with peek_file()
---without hiding itself: not when it's in the node they'd open in.
---@param view core.view
---@return boolean
function RootView:can_peek(view)
  return self:get_last_used_node() ~= self.root_node:get_node_for_view(view)
end


---Shows a range of a file in a preview tab of get_last_used_node(), selected
---(an unfocused view draws the selection, not the caret) and scrolled into
---view, leaving the focus as it is: for a panel showing its results.
---@param filename string
---@param line1 integer
---@param col1 integer
---@param line2? integer
---@param col2? integer
---@return core.docview? view nil on an error (logged)
function RootView:peek_file(filename, line1, col1, line2, col2)
  local av = core.active_view
  local ok, dv = core.try(function()
    core.set_active_view(self:get_last_used_node().active_view)
    local dv = self:open_doc(core.open_doc(filename), { preview = true })
    -- a tab just brought to the front has its size from when it last was:
    -- scrolling needs the current one
    self.root_node:get_node_for_view(dv):update_layout()
    dv.doc:set_selection(line2 or line1, col2 or col1, line1, col1)
    dv:scroll_to_line(line1, true)
    return dv
  end)
  core.set_active_view(av)
  return ok and dv or nil
end


---The active node, or, when that's locked (a panel like the tree view's) or
---the bottom panel (core.panel), get_last_used_node(), which then becomes active.
---@return core.node
function RootView:get_active_node_default()
  local node = self:get_active_node()
  if node.locked or node.is_panel then
    node = self:get_last_used_node()
    local default_view = node.active_view or node.views[1]
    assert(default_view, "internal error: cannot find original document node.")
    core.set_active_view(default_view)
    node = self:get_active_node()
  end
  return node
end


---@return core.node
function RootView:get_primary_node()
  return get_primary_node(self.root_node)
end


local function has_no_locked_children(node)
  if node.locked then return false end
  if node.type == "leaf" then return true end
  return has_no_locked_children(node.a) and has_no_locked_children(node.b)
end

local function get_unlocked_root(node)
  if node.type == "leaf" then
    return not node.locked and node
  end
  if has_no_locked_children(node) then
    return node
  end
  return get_unlocked_root(node.a) or get_unlocked_root(node.b)
end

---The largest node with no locked nodes in it: the editor area, with the bottom
---panel (core.panel) if it's shown, without the tree view and other locked panels.
---@return core.node
function RootView:get_unlocked_root()
  return get_unlocked_root(self.root_node)
end


-- the kind of split along a direction, and the side of it the direction points to
local split_kind = { left = "hsplit", right = "hsplit", up = "vsplit", down = "vsplit" }
local split_side = { left = "a", up = "a", right = "b", down = "b" }

-- what a node's outer splits and moves stay within: the bottom panel's region
-- for a node of it, else the editor area (with the panel)
local function get_area(self, node)
  return panel.is_region(node) and panel.get_region() or self:get_unlocked_root()
end

---The outermost node whose edge in direction `dir` is `node`'s own, within the
---editor area (with the bottom panel), or the panel for a node of it: what an
---outer split of `node` splits (root:split-<dir>-outer, a tab dropped at a
---node's edge). Splitting it gives a node as long as the area along that edge
---allows: from a split above the panel, a column of the area's full height.
---@param node core.node
---@param dir "left"|"right"|"up"|"down"
---@return core.node
function RootView:get_outer_node(node, dir)
  local area = get_area(self, node)
  local outer = node
  while outer ~= area do
    local parent = outer:get_parent_node(self.root_node)
    if not parent or parent.type == split_kind[dir] and parent[split_side[dir]] ~= outer then
      break
    end
    outer = parent
  end
  return outer
end

-- the node at the edge `dir` of a node's area (get_area) that moving a view
-- there splits; for an editor node, the panel's region stays at its edge
local function get_edge_node(self, node, dir)
  local edge = get_area(self, node)
  while not panel.is_region(node) and edge.type == split_kind[dir]
    and panel.is_region(edge[split_side[dir]]) do
    edge = edge[split_side[dir] == "a" and "b" or "a"]
  end
  return edge
end

---Moves a view to a new node along the edge `dir` of the editor area, as long
---as the area (Vim's ctrl+w H/J/K/L): a column of its full height, or a row
---of its full width, staying above the bottom panel; or of the panel, for a
---view in it. Does nothing if its node is all of the area and it's the only view.
---@param view core.view
---@param dir "left"|"right"|"up"|"down"
function RootView:move_view_to_edge(view, dir)
  local root = self.root_node
  local node = root:get_node_for_view(view)
  if not node or view:is(EmptyView) then return end
  if #node.views == 1 and get_edge_node(self, node, dir) == node then return end
  local in_panel = node.is_panel
  node:remove_view(root, view)
  -- removing it may have taken its node out: where it goes, as the tree is now
  local area_node = in_panel and panel.get_region() or self:get_last_used_node()
  local new_node = get_edge_node(self, area_node, dir):split(dir)
  new_node:add_view(view)
  new_node:set_active_view(view)
  if not new_node.is_panel then reusable.keep(view) end
  root:update_layout()
end


---@param node core.node
---@return core.node
local function select_next_primary_node(node)
  if node.is_primary_node then return end
  if node.type ~= "leaf" then
    return select_next_primary_node(node.a) or select_next_primary_node(node.b)
  else
    local lx, ly = node:get_locked_size()
    if not lx and not ly and not node.is_panel then
      return node
    end
  end
end


---@return core.node
function RootView:select_next_primary_node()
  return select_next_primary_node(self.root_node)
end


---@param doc core.doc
---@param opts? { preview?: boolean, beside?: boolean } preview: opened while
---browsing (following a link, jumping to a location) rather than chosen by the
---user: shown in a preview tab (core.reusable), which the node's next preview
---replaces, unless config.preview_tabs is false. Opening the doc otherwise keeps
---its preview. beside: a new tab goes right after the active one (a file's
---counterpart, e.g. its header), rather than last.
---@return core.docview
function RootView:open_doc(doc, opts)
  local preview = opts and opts.preview and config.preview_tabs
  local node = self:get_active_node_default()
  for i, view in ipairs(node.views) do
    if view.doc == doc then
      node:set_active_view(node.views[i])
      if not preview then reusable.keep(view) end
      return view
    end
  end
  local view = core.get_doc_view_class(doc)(doc)
  local old = preview and reusable.current(node)
  -- marked before it's added, which makes it active: a preview's file isn't
  -- recent (core.set_active_view skips transient views) until it's kept
  if preview then reusable.set_current(view, node) end
  local idx = opts and opts.beside
    and (node:get_view_idx(core.active_view) or node:get_view_idx(node.active_view))
  node:add_view(view, idx and idx + 1)
  -- closed after: the node would go away with its last view
  if old and node:get_view_idx(old) then node:close_view(self.root_node, old) end
  self.root_node:update_layout()
  view:scroll_to_line(view.doc:get_selection(), true, true)
  return view
end


---@param keep_active boolean
function RootView:close_all_docviews(keep_active)
  self.root_node:close_all_docviews(keep_active)
end


---Function to intercept mouse pressed events on the active view.
---Do nothing by default.
---@param button core.view.mousebutton
---@param x number
---@param y number
---@param clicks integer
function RootView.on_view_mouse_pressed(button, x, y, clicks)
end


---@param button core.view.mousebutton
---@param x number
---@param y number
---@param clicks integer
---@return boolean
function RootView:on_mouse_pressed(button, x, y, clicks)
  tooltip.dismiss()
  local mouse = self.mouse
  if not next(mouse.held) then mouse.pressed = { button = button, x = x, y = y } end
  mouse.held[button] = true
  -- a context menu shown (modal: the tab menu, the editor's, the tree view's,
  -- the status bar's) gets clicks first: a click anywhere closes it, choosing
  -- the row under the mouse, if any. Not the view, tab or divider under it,
  -- where the menu is drawn over them, nor the view clicked made active (the
  -- menu's command is for the view it was opened on)
  local menu = core.context_menu
  if menu and menu.show_context_menu then
    local mx, my = menu.position.x, menu.position.y
    if x < mx or x >= mx + menu.items.width or y < my or y >= my + menu.items.height then
      menu.selected = -1
    end
    return menu:on_mouse_pressed(button, x, y, clicks)
  end
  -- the command view's suggestions are drawn over the node above it
  if core.command_view:suggestions_overlap_point(x, y) then
    core.command_view:on_suggestions_mouse_pressed(button, x, y)
    return true
  end
  -- and its input line too
  if core.command_view:input_overlaps_point(x, y) then
    self.mouse_capture = self.mouse_capture or core.command_view
    return core.command_view:on_mouse_pressed(button, x, y, clicks)
  end
  local div = self.root_node:get_divider_overlapping_point(x, y)
  local node = self.root_node:get_child_overlapping_point(x, y)
  if div and (node and not node:get_view_overlapping_point(x, y):scrollbar_overlaps_point(x, y)) then
    self.dragged_divider = div
    return true
  end
  if node.hovered_tab_button > 0 then
    node:click_tab_button(node.hovered_tab_button)
    return true
  end
  local idx = node:get_tab_overlapping_point(x, y)
  if idx then
    if button == "middle" or node.hovered_close == idx then
      node:close_view(self.root_node, node.views[idx])
      return true
    elseif button == "right" then
      self:show_tab_menu(node, node.views[idx], x, y)
      return true
    else
      if button == "left" then
        self.dragged_node = { node = node, idx = idx, dragging = false, drag_start_x = x, drag_start_y = y}
        -- double-click: keeps a reusable view (a preview, or the view the next
        -- search would reuse; core.reusable)
        if clicks > 1 then reusable.keep(node.views[idx]) end
      end
      node:set_active_view(node.views[idx])
      return true
    end
  elseif not self.dragged_node then -- avoid sending on_mouse_pressed events when dragging tabs
    local view = node:get_view_overlapping_point(x, y)
    core.set_active_view(view)
    self.mouse_capture = self.mouse_capture or view
    return self.on_view_mouse_pressed(button, x, y, clicks) or view:on_mouse_pressed(button, x, y, clicks)
  end
end


---No mouse button is held anymore: the press ends, and its capture, after
---which the views see where the pointer is (the hover the capture kept from
---them, the mouse leaving the view that had it).
function RootView:end_mouse_press()
  local mouse = self.mouse
  mouse.held, mouse.pressed = {}, nil
  if self.mouse_capture then
    self.mouse_capture = nil
    self.pointer_recheck = true
  end
end


function RootView:get_overlay_base_color(overlay)
  if overlay == self.drag_overlay then
    return style.drag_overlay
  else
    return style.drag_overlay_tab
  end
end


function RootView:set_show_overlay(overlay, status)
  overlay.visible = status
  if status then -- reset colors
    -- reload base_color
    overlay.base_color = self:get_overlay_base_color(overlay)
    overlay.color[1] = overlay.base_color[1]
    overlay.color[2] = overlay.base_color[2]
    overlay.color[3] = overlay.base_color[3]
    overlay.color[4] = overlay.base_color[4]
    overlay.opacity = 0
  end
end


---@param button core.view.mousebutton
---@param x number
-- a doc's tab dropped on another node replaces its tab of that doc there, if
-- it has one: a node has one tab per doc, as open_doc() keeps it (the node
-- looked up: the one dropped on may have been moved into its parent, when the
-- dragged tab's node went away)
local function close_other_views_of_doc(root, view)
  if not view:is(DocView) then return end
  local node = root:get_node_for_view(view)
  for i = #node.views, 1, -1 do
    local other = node.views[i]
    if other ~= view and other:is(DocView) and other.doc == view.doc then
      node:close_view(root, other)
    end
  end
end

---@param y number
function RootView:on_mouse_released(button, x, y, ...)
  if self.dragged_divider then
    self.dragged_divider = nil
  end
  if self.dragged_node then
    if button == "left" then
      if self.dragged_node.dragging then
        local node, split_node, split_type = self:get_drop_target(self.mouse.x, self.mouse.y)
        local dragged_node = self.dragged_node.node

        if node
           -- don't do anything if dragging onto own node, with only one view
           and (node ~= dragged_node or #node.views > 1 or split_node ~= node) then
          local view = dragged_node.views[self.dragged_node.idx]

          if split_type ~= "middle" and split_type ~= "tab" then -- needs splitting
            local new_node = split_node:split(split_type)
            self.root_node:get_node_for_view(view):remove_view(self.root_node, view)
            new_node:add_view(view)
          elseif split_type == "middle" and node ~= dragged_node then -- move to other node
            dragged_node:remove_view(self.root_node, view)
            node:add_view(view)
            close_other_views_of_doc(self.root_node, view)
            self.root_node:get_node_for_view(view):set_active_view(view)
          elseif split_type == "tab" then -- move besides other tabs
            local tab_index = node:get_drag_overlay_tab_position(self.mouse.x, self.mouse.y, dragged_node, self.dragged_node.idx)
            dragged_node:remove_view(self.root_node, view)
            node:add_view(view, tab_index)
            if node ~= dragged_node then close_other_views_of_doc(self.root_node, view) end
            self.root_node:get_node_for_view(view):set_active_view(view)
          end
          -- a reusable view dragged out of the panel, or within the editor, is
          -- kept: its kind's next view opens where they do, rather than replacing it
          if not self.root_node:get_node_for_view(view).is_panel then reusable.keep(view) end
          self.root_node:update_layout()
          core.redraw = true
        end
      end
      self:set_show_overlay(self.drag_overlay, false)
      self:set_show_overlay(self.drag_overlay_tab, false)
      if self.dragged_node and self.dragged_node.dragging then
        core.request_cursor("arrow")
      end
      self.dragged_node = nil
    end
  else -- avoid sending on_mouse_released events when dragging tabs
    self.root_node:on_mouse_released(button, x, y, ...)
  end
  -- after the views' releases, which still see the press
  self.mouse.held[button] = nil
  if not next(self.mouse.held) then self:end_mouse_press() end
end


local function resize_child_node(node, axis, value, delta)
  local accept_resize = node.a:resize(axis, value)
  if not accept_resize then
    accept_resize = node.b:resize(axis, node.size[axis] - value)
  end
  if not accept_resize then
    node.divider = node.divider + delta / node.size[axis]
  end
end


---@param x number
---@param y number
---@param dx number
---@param dy number
function RootView:on_mouse_moved(x, y, dx, dy)
  -- the system can move the pointer along with a finger (VMware does)
  if self.touch then return end
  if core.active_view == core.nag_view then
    core.request_cursor("arrow")
    core.active_view:on_mouse_moved(x, y, dx, dy)
    return
  end

  if self.dragged_divider then
    local node = self.dragged_divider
    if node.type == "hsplit" then
      x = common.clamp(x - node.position.x, 0, self.root_node.size.x * 0.95)
      resize_child_node(node, "x", x, dx)
    elseif node.type == "vsplit" then
      y = common.clamp(y - node.position.y, 0, self.root_node.size.y * 0.95)
      resize_child_node(node, "y", y, dy)
    end
    node.divider = common.clamp(node.divider, 0.01, 0.99)
    return
  end

  self.mouse.x, self.mouse.y = x, y
  if self.tab_menu:on_mouse_moved(x, y) then return end

  local dn = self.dragged_node
  if dn and not dn.dragging then
    -- start dragging only after enough movement
    dn.dragging = common.distance(x, y, dn.drag_start_x, dn.drag_start_y) > style.tab_width * .05
    if dn.dragging then
      core.request_cursor("hand")
    end
  end

  -- avoid sending on_mouse_moved events when dragging tabs
  if dn then return end

  -- a view's drag: its moves are its alone (overlapping_node stays its node
  -- until the press ends)
  local captured = self.mouse_capture
  if captured then
    captured:on_mouse_moved(x, y, dx, dy)
    core.request_cursor(captured.cursor)
    return
  end

  -- hovering a suggestion selects it, and the views under the box (or the
  -- input line) don't see the mouse
  local cv = core.command_view
  local over_suggestions = cv:suggestions_overlap_point(x, y)
  if over_suggestions or cv:input_overlaps_point(x, y) then
    if over_suggestions then
      cv.suggestion_idx = cv:get_suggestion_at(x, y) or cv.suggestion_idx
      core.request_cursor("arrow")
    else
      cv:on_mouse_moved(x, y, dx, dy)
      core.request_cursor(cv.cursor)
    end
    if self.overlapping_node then
      self.overlapping_node:on_mouse_left()
      self.overlapping_node = nil
    end
    return
  end

  self.root_node:on_mouse_moved(x, y, dx, dy)

  local last_overlapping_node = self.overlapping_node
  self.overlapping_node = self.root_node:get_child_overlapping_point(x, y)

  if last_overlapping_node and last_overlapping_node ~= self.overlapping_node then
    last_overlapping_node:on_mouse_left()
  end

  local div = self.root_node:get_divider_overlapping_point(x, y)
  local tab_index = self.overlapping_node and self.overlapping_node:get_tab_overlapping_point(x, y)
  if self.overlapping_node and self.overlapping_node:get_tab_button_index(x, y) then
    core.request_cursor("arrow")
  elseif div and (self.overlapping_node and not self.overlapping_node:get_view_overlapping_point(x, y):scrollbar_overlaps_point(x, y)) then
    core.request_cursor(div.type == "hsplit" and "sizeh" or "sizev")
  elseif tab_index then
    core.request_cursor("arrow")
  elseif self.overlapping_node then
    core.request_cursor(self.overlapping_node:get_view_overlapping_point(x, y).cursor)
  end
end


function RootView:on_mouse_left()
  tooltip.clear()
  if self.overlapping_node then
    self.overlapping_node:on_mouse_left()
  end
end


---@param filename string
---@param x number
---@param y number
---@return boolean
function RootView:on_file_dropped(filename, x, y)
  local node = self.root_node:get_child_overlapping_point(x, y)
  local result = node and node:get_view_overlapping_point(x, y):on_file_dropped(filename, x, y)
  if result then return result end
  local info = system.get_file_info(filename)
  if info and info.type == "dir" then
    if self.first_dnd_processed then
      -- first update done, open in new window
      system.exec(string.format("%q %q", EXEFILE, filename))
    else
      -- DND event before first update, this is sent by macOS when folder is dropped into the dock
      core.confirm_close_docs(core.docs, function(dirpath)
        core.open_folder_project(dirpath)
      end, system.absolute_path(filename))
      self.first_dnd_processed = true
    end
  else
    local ok, doc = core.try(core.open_doc, filename)
    if ok then
      local node = core.root_view.root_node:get_child_overlapping_point(x, y)
      node:set_active_view(node.active_view)
      core.root_view:open_doc(doc)
    end
  end
  return true
end


-- Touch, one finger at a time (others are ignored): a tap clicks, as the left
-- mouse button (quick taps in one place count as double and triple clicks); a
-- drag scrolls what's under the finger, a tab bar's tabs or the view, locked to
-- one axis when it starts mostly along it.
local TOUCH_DRAG_DISTANCE = 8   -- moving less than this (scaled) is still a tap
local TAP_INTERVAL = 0.4        -- seconds between taps of a double tap

function RootView:on_touch_pressed(x, y, id)
  if self.touch then return end
  self.touch = { id = id, x = x, y = y }
  -- no hover effects from touch (a tap's click moves the mouse there itself)
  self.root_node:on_mouse_left()
end


local function start_touch_scroll(self, t, x, y)
  t.scrolling = true
  t.node = self.root_node:get_child_overlapping_point(t.x, t.y)
  t.on_tabs = t.node:tab_bar_overlaps_point(t.x, t.y)
  local dx, dy = math.abs(x - t.x), math.abs(y - t.y)
  t.lock_x = t.on_tabs or dx > dy * 2   -- horizontal only
  t.lock_y = not t.on_tabs and dy > dx * 2
end


function RootView:on_touch_moved(x, y, dx, dy, id)
  local t = self.touch
  if not t or t.id ~= id then return end
  if not t.scrolling then
    if common.distance(x, y, t.x, t.y) < TOUCH_DRAG_DISTANCE * SCALE then return end
    start_touch_scroll(self, t, x, y)
    dx, dy = x - t.x, y - t.y   -- include the movement before it counted as a drag
  end
  if t.lock_y then dx = 0 end
  if t.lock_x then dy = 0 end
  local node = t.node
  if t.on_tabs then
    node:scroll_tabs_freely(-dx)
    node.tab_shift = node.tab_scroll   -- follow the finger, no animation
  else
    local view = node:get_view_overlapping_point(t.x, t.y)
    view.scroll.to.x = view.scroll.to.x - dx
    view.scroll.to.y = view.scroll.to.y - dy
    view:clamp_scroll_position()
    view.scroll.x, view.scroll.y = view.scroll.to.x, view.scroll.to.y
  end
  core.redraw = true
end


function RootView:on_touch_released(x, y, id)
  local t = self.touch
  if not t or t.id ~= id then return end
  self.touch = nil
  if t.scrolling then return end
  local now, last = system.get_time(), self.last_tap
  local clicks = 1
  if last and now - last.time < TAP_INTERVAL
     and common.distance(x, y, last.x, last.y) < TOUCH_DRAG_DISTANCE * SCALE then
    clicks = last.clicks % 3 + 1
  end
  self.last_tap = { time = now, x = x, y = y, clicks = clicks }
  -- through core.on_event, so it goes where a real click would (keymap included)
  core.on_event("mousemoved", x, y, 0, 0)
  core.on_event("mousepressed", "left", x, y, clicks)
  core.on_event("mousereleased", "left", x, y)
end


-- a touch the system took (no release comes): it ends, no tap
function RootView:on_touch_canceled(x, y, id)
  if self.touch and self.touch.id == id then self.touch = nil end
end


-- a touch whose release never came (the finger left the screen past the
-- window's edge) ends when a mouse button is pressed (touches don't send mouse
-- events, so no finger is down) or the window loses focus; till then pointer
-- moves were ignored, so hover catches up with the pointer at x, y
function RootView:end_stale_touch(x, y)
  if not self.touch then return end
  self.touch = nil
  if x then self:on_mouse_moved(x, y, 0, 0) end
end


function RootView:on_mouse_wheel(dy, dx)
  local x, y = self.mouse.x, self.mouse.y
  -- the command view's suggestions are drawn over the node above it
  if core.command_view:suggestions_overlap_point(x, y) then
    core.command_view:scroll_suggestions(dy)
    return true
  end
  if core.command_view:input_overlaps_point(x, y) then return true end
  local node = self.root_node:get_child_overlapping_point(x, y)
  -- over a tab bar: one notch scrolls one tab if its tabs scroll, else nothing
  if node:tab_bar_overlaps_point(x, y) then
    if node:tabs_overflow() then
      node:scroll_tabs_freely(-(dy + (dx or 0)) * node:target_tab_width())
    end
    return true
  end
  return node:get_view_overlapping_point(x, y):on_mouse_wheel(dy, dx)
end


function RootView:on_text_input(...)
  core.active_view:on_text_input(...)
end

function RootView:on_ime_text_editing(...)
  core.active_view:on_ime_text_editing(...)
end

function RootView:on_focus_lost(...)
  -- an open menu closes, as menus do elsewhere
  if core.context_menu then core.context_menu:hide() end
  self:end_stale_touch()
  -- We force a redraw so documents can redraw without the cursor.
  core.redraw = true
end


---Another program took the keyboard while the window has focus (X11: the
---window manager's Alt+Tab): keys held now are released elsewhere, and their
---releases reported to us late, so a held key's release isn't a tap.
function RootView:on_keyboard_grabbed() end


function RootView:interpolate_drag_overlay(overlay)
  self:move_towards(overlay, "x", overlay.to.x, nil, "tab_drag")
  self:move_towards(overlay, "y", overlay.to.y, nil, "tab_drag")
  self:move_towards(overlay, "w", overlay.to.w, nil, "tab_drag")
  self:move_towards(overlay, "h", overlay.to.h, nil, "tab_drag")

  self:move_towards(overlay, "opacity", overlay.visible and 100 or 0, nil, "tab_drag")
  overlay.color[4] = overlay.base_color[4] * overlay.opacity / 100
end


function RootView:update()
  Node.copy_position_and_size(self.root_node, self)
  self.root_node:update()
  self.root_node:update_layout()

  self:update_drag_overlay()
  self:interpolate_drag_overlay(self.drag_overlay)
  self:interpolate_drag_overlay(self.drag_overlay_tab)
  -- set this to true because at this point there are no dnd requests
  -- that are caused by the initial dnd into dock user action
  self.first_dnd_processed = true
  self:update_tab_tooltip()
  self.tab_menu:update()
  if self.pointer_recheck then
    self.pointer_recheck = false
    self:on_mouse_moved(self.mouse.x, self.mouse.y, 0, 0)
  end
end


---Tells the views where the pointer is on the next update, for when what's under
---it changes without it moving (a popup closing, scrolling): their hover state
---is from the last move. Deferred, so it never runs inside an event's handling.
function RootView:recheck_pointer()
  self.pointer_recheck = true
  core.redraw = true
end


function RootView:set_drag_overlay(overlay, x, y, w, h, immediate)
  overlay.to.x = x
  overlay.to.y = y
  overlay.to.w = w
  overlay.to.h = h
  if immediate then
    overlay.x = x
    overlay.y = y
    overlay.w = w
    overlay.h = h
  end
  if not overlay.visible then
    self:set_show_overlay(overlay, true)
  end
end


local function get_split_sizes(split_type, x, y, w, h)
  if split_type == "left" then
    w = w * .5
  elseif split_type == "right" then
    x = x + w * .5
    w = w * .5
  elseif split_type == "up" then
    h = h * .5
  elseif split_type == "down" then
    y = y + h * .5
    h = h * .5
  end
  return x, y, w, h
end


---Where a tab dropped at (x, y) goes: the unlocked node under it, the node to
---split (that one, or at its very edge, the outermost with that edge:
---get_outer_node) and how (Node:get_split_type); nil if not on an unlocked node.
---@param x number
---@param y number
---@return core.node? over
---@return core.node? split_node
---@return string? split_type
function RootView:get_drop_target(x, y)
  local over = self.root_node:get_child_overlapping_point(x, y)
  if not over or over.locked then return end
  local split_type = over:get_split_type(x, y)
  if not split_kind[split_type] then return over, over, split_type end
  local px, py, w, h = over.position.x, over.position.y, over.size.x, over.size.y
  local tab_h = over:get_tab_bar_height()
  local dist = split_type == "left" and x - px
    or split_type == "right" and px + w - x
    or split_type == "up" and y - py - tab_h
    or py + h - y
  local extent = split_kind[split_type] == "hsplit" and w or h - tab_h
  local band = math.min(32 * SCALE, extent * 0.15)
  if dist < band then return over, self:get_outer_node(over, split_type), split_type end
  return over, over, split_type
end


function RootView:update_drag_overlay()
  if not (self.dragged_node and self.dragged_node.dragging) then return end
  local over, split_node, split_type = self:get_drop_target(self.mouse.x, self.mouse.y)
  if over then
    local tab_h = over:get_tab_bar_height()
    local x, y = over.position.x, over.position.y
    local w, h = over.size.x, over.size.y

    if split_type == "tab" and (over ~= self.dragged_node.node or #over.views > 1) then
      local tab_index, tab_x, tab_y, tab_w, tab_h = over:get_drag_overlay_tab_position(self.mouse.x, self.mouse.y)
      self:set_drag_overlay(self.drag_overlay_tab,
        tab_x + (tab_index and 0 or tab_w), tab_y,
        style.caret_width, tab_h,
        -- avoid showing tab overlay moving between nodes
        over ~= self.drag_overlay_tab.last_over)
      self:set_show_overlay(self.drag_overlay, false)
      self.drag_overlay_tab.last_over = over
    else
      if split_node ~= over then
        -- an outer split: half of the node split, tab bars and all
        x, y = split_node.position.x, split_node.position.y
        w, h = split_node.size.x, split_node.size.y
        x, y, w, h = get_split_sizes(split_type, x, y, w, h)
      elseif (over ~= self.dragged_node.node or #over.views > 1) then
        y = y + tab_h
        h = h - tab_h
        x, y, w, h = get_split_sizes(split_type, x, y, w, h)
      end
      self:set_drag_overlay(self.drag_overlay, x, y, w, h)
      self:set_show_overlay(self.drag_overlay_tab, false)
    end
  else
    self:set_show_overlay(self.drag_overlay, false)
    self:set_show_overlay(self.drag_overlay_tab, false)
  end
end


function RootView:draw_grabbed_tab()
  local dn = self.dragged_node
  local _,_, w, h = dn.node:get_tab_rect(dn.idx)
  local x = self.mouse.x - w / 2
  local y = self.mouse.y - h / 2
  local view = dn.node.views[dn.idx]
  self.root_node:draw_tab(view, true, true, false, x, y, w, h, true)
end


function RootView:draw_drag_overlay(ov)
  if ov.opacity > 0 then
    renderer.draw_rect(ov.x, ov.y, ov.w, ov.h, ov.color)
  end
end


function RootView:draw()
  self.root_node:draw()
  self:draw_tab_tooltip()
  self.tab_menu:draw()
  while #self.deferred_draws > 0 do
    local t = table.remove(self.deferred_draws)
    t.fn(table.unpack(t))
  end

  self:draw_drag_overlay(self.drag_overlay)
  self:draw_drag_overlay(self.drag_overlay_tab)
  if self.dragged_node and self.dragged_node.dragging then
    self:draw_grabbed_tab()
  end
  if core.cursor_change_req then
    system.set_cursor(core.cursor_change_req)
    core.cursor_change_req = nil
  end
end


-- Tab tooltips: a view's get_filename() (a doc's full path), when it says more
-- than the tab's title, else the title when the tab cuts it short; and a line of
-- facts about the view (get_tab_tooltip_info), timed by core.tooltip

local get_tab_tooltip

function RootView:update_tab_tooltip()
  local node = self.overlapping_node
  local view = node and node.hovered_tab and node.views[node.hovered_tab]
  if self.dragged_node or self.tab_menu.show_context_menu then view = nil end
  local tt = self.tab_tooltip
  if view ~= tt.view then
    tt.view, tt.node = view, node
    local has_tooltip = view and (get_tab_tooltip(view, node)
      or #self:get_tab_tooltip_info(view) > 0)
    tooltip.hover(tt, has_tooltip and view or nil)
  end
end


---The tooltip's text and, for a file in a project directory, that directory's
---part of it (drawn dimmed, so files outside the project stand out).
---@param view core.view
---@param node core.node The view's
---@return string? text, string? project_part
function get_tab_tooltip(view, node)
  local text = view.get_filename and view:get_filename()
  if not text or text == "" or text == view:get_name() then
    local idx = node:get_view_idx(view)
    if idx and node:get_tab_width(idx) < node:get_tab_fit_width(view) - 0.5 then
      return view:get_name()
    end
    return
  end
  local abs = view.doc and view.doc.abs_filename
  for _, dir in ipairs(core.project_directories) do
    if abs and common.path_belongs_to(abs, dir.name) then
      local part = common.home_encode(dir.name) .. PATHSEP
      if text:sub(1, #part) == part then return text, part end
    end
  end
  return text
end


---Facts about a tab's view for its tooltip: for a doc's file, its size and
---age on disk, and whether it has unsaved changes; then the view's own
---(View:get_tab_tooltip_info). Plugins can add to them.
---@param view core.view
---@return string[]
function RootView:get_tab_tooltip_info(view)
  local t = {}
  local doc = view.doc
  local info = doc and doc.abs_filename and system.get_file_info(doc.abs_filename)
  if info then
    t = { common.format_size(info.size), "modified " .. common.format_age(info.modified) }
    if doc:is_dirty() then table.insert(t, "unsaved changes") end
  end
  for _, fact in ipairs(view:get_tab_tooltip_info()) do table.insert(t, fact) end
  return t
end


function RootView:draw_tab_tooltip()
  local tt = self.tab_tooltip
  if not tt.view or not tooltip.shown(tt, tt.view) then return end
  local idx = tt.node:get_view_idx(tt.view)
  if not idx then return end
  local text, project_part = get_tab_tooltip(tt.view, tt.node)
  local info = table.concat(self:get_tab_tooltip_info(tt.view), " · ")
  if not text and info == "" then return end
  local tx, ty, _, th = tt.node:get_tab_rect(idx)
  self:defer_draw(function()
    local font = style.font
    local lh = font:get_height()
    local lines = (text and 1 or 0) + (info ~= "" and 1 or 0)
    local w = math.max(text and font:get_width(text) or 0, font:get_width(info))
      + style.padding.x * 2
    local h = lh * lines + style.padding.y
    local x = common.clamp(math.max(tx, tt.node.position.x), 0, self.size.x - w - 1)
    local y = ty + th + 1
    common.draw_popup_box(x, y, w, h)
    local tx = x + style.padding.x
    local ty = y + style.padding.y / 2
    if text then
      local px = tx
      if project_part then
        px = renderer.draw_text(font, project_part, px, ty, common.lerp(style.text, style.dim, 0.5))
        text = text:sub(#project_part + 1)
      end
      renderer.draw_text(font, text, px, ty, style.text)
      ty = ty + lh
    end
    if info ~= "" then renderer.draw_text(font, info, tx, ty, style.dim) end
  end)
end


-- Tab context menu

---Closes a node's views, after one confirmation for those with unsaved changes.
---@param node core.node
---@param views core.view[]
local function close_views(node, views)
  local closing = {}
  for _, view in ipairs(views) do closing[view] = true end
  local docs, seen = {}, {}
  for _, view in ipairs(views) do
    local doc = view.doc
    if doc and not seen[doc] then
      seen[doc] = true
      -- no need to ask about a doc that stays open in another view
      local kept = false
      for _, other in ipairs(core.get_views_referencing_doc(doc)) do
        if not closing[other] then kept = true end
      end
      if not kept then table.insert(docs, doc) end
    end
  end
  core.confirm_close_docs(docs, function()
    for _, view in ipairs(views) do
      if node:get_view_idx(view) then node:remove_view(core.root_view.root_node, view) end
    end
  end)
end

local function has_file(_, view)
  return view.doc and view.doc.abs_filename
end

---Rows of the tab context menu: `core.contextmenu` items (or `ContextMenu.DIVIDER`)
---whose `command` is called with the tab's node and view, listed if their
---optional `show(node, view)` returns true. Plugins may add rows.
RootView.tab_menu_items = {
  { text = "Close", command = function(node, view)
      node:close_view(core.root_view.root_node, view)
    end },
  { text = "Close Others",
    show = function(node) return #node.views > 1 end,
    command = function(node, view)
      local views = {}
      for _, v in ipairs(node.views) do
        if v ~= view then table.insert(views, v) end
      end
      close_views(node, views)
    end },
  { text = "Close to the Right",
    show = function(node, view) return node:get_view_idx(view) < #node.views end,
    command = function(node, view)
      close_views(node, { table.unpack(node.views, node:get_view_idx(view) + 1) })
    end },
  { text = "Close All",
    show = function(node) return #node.views > 1 end,
    command = function(node)
      close_views(node, { table.unpack(node.views) })
    end },
  ContextMenu.DIVIDER,
  { text = "Move to Panel",
    show = function(node, view)
      return not node.is_panel and not view:is(DocView) and not view:is(EmptyView)
    end,
    command = function(_, view) panel.move_to_panel(view) end },
  { text = "Move to Editor",
    show = function(node) return node.is_panel end,
    command = function(_, view) panel.move_to_editor(view) end },
  ContextMenu.DIVIDER,
  { text = "Copy Path", show = has_file,
    command = function(_, view) system.set_clipboard(view.doc.abs_filename) end },
  { text = "Copy Relative Path",
    show = function(_, view)
      return has_file(nil, view) and not common.is_absolute_path(view.doc.filename)
    end,
    command = function(_, view) system.set_clipboard(view.doc.filename) end },
}


---Shows the context menu of a tab at x, y.
---@param node core.node
---@param view core.view
---@param x number
---@param y number
function RootView:show_tab_menu(node, view, x, y)
  local rows = {}
  for _, item in ipairs(RootView.tab_menu_items) do
    if item == ContextMenu.DIVIDER then
      -- no leading or doubled dividers
      if #rows > 0 and rows[#rows] ~= ContextMenu.DIVIDER then table.insert(rows, item) end
    elseif not item.show or item.show(node, view) then
      table.insert(rows, setmetatable({
        command = function() item.command(node, view) end
      }, { __index = item }))
    end
  end
  if rows[#rows] == ContextMenu.DIVIDER then table.remove(rows) end
  local menu = self.tab_menu
  menu.itemset = {}
  menu:register(nil, rows)
  if menu:show(x, y) then
    menu.node, menu.view = node, view
  end
end


function TabMenu:hide()
  TabMenu.super.hide(self)
  self.node, self.view = nil, nil
end


return RootView
