-- mod-version:3
local core = require "core"
local common = require "core.common"
local DocView = require "core.docview"
local LogView = require "core.logview"
local panel = require "core.panel"


local function workspace_files_for(project_dir)
  local basename = common.basename(project_dir)
  local workspace_dir = USERDIR .. PATHSEP .. "ws"
  local info_wsdir = system.get_file_info(workspace_dir)
  if not info_wsdir then
    local ok, err = system.mkdir(workspace_dir)
    if not ok then
      error("cannot create workspace directory: \"" .. err .. "\"")
    end
  end
  return coroutine.wrap(function()
    local files = system.list_dir(workspace_dir) or {}
    local n = #basename
    for _, file in ipairs(files) do
      if common.path_equal(file:sub(1, n), basename) then
        local id = tonumber(file:sub(n + 1):match("^-(%d+)$"))
        if id then
          coroutine.yield(workspace_dir .. PATHSEP .. file, id)
        end
      end
    end
  end)
end


local function consume_workspace_file(project_dir)
  -- the newest of those for the project: there can be more than one, saved when
  -- paths differing in case on Windows were different projects
  local newest, newest_filename, newest_modified
  for filename, id in workspace_files_for(project_dir) do
    local load_f = loadfile(filename)
    local workspace = load_f and load_f()
    local info = system.get_file_info(filename)
    if workspace and info and common.path_equal(workspace.path, project_dir)
    and (not newest or info.modified > newest_modified) then
      newest, newest_filename, newest_modified = workspace, filename, info.modified
    end
  end
  if newest then
    -- kept as a backup, not loaded by itself (it might be what crashes): if
    -- the editor dies before saving anew, renaming it back restores this
    os.remove(newest_filename .. ".bak")
    os.rename(newest_filename, newest_filename .. ".bak")
    return newest
  end
end


local function get_workspace_filename(project_dir)
  local id_list = {}
  for filename, id in workspace_files_for(project_dir) do
    id_list[id] = true
  end
  local id = 1
  while id_list[id] do
    id = id + 1
  end
  local basename = common.basename(project_dir)
  return USERDIR .. PATHSEP .. "ws" .. PATHSEP .. basename .. "-" .. tostring(id)
end


local function save_view(view)
  local mt = getmetatable(view)
  if mt == DocView then
    return {
      type = "doc",
      active = (core.active_view == view),
      -- absolute: a name relative to the project is relative to the one the doc
      -- was opened in (saves made before were relative, and still load)
      filename = view.doc.abs_filename,
      selection = { view.doc:get_selection() },
      scroll = { x = view.scroll.to.x, y = view.scroll.to.y },
      crlf = view.doc.crlf,
      text = view.doc.new_file and view.doc:get_text(1, 1, math.huge, math.huge)
    }
  end
  if mt == LogView then return end
  for name, mod in pairs(package.loaded) do
    if mod == mt then
      return {
        type = "view",
        active = (core.active_view == view),
        module = name,
        -- a view can save what it needs to be recreated (a table of plain values),
        -- given back to view_class:from_workspace_state(state)
        state = view.get_workspace_state and view:get_workspace_state(),
        scroll ={ x = view.scroll.to.x, y = view.scroll.to.y, to = { x = view.scroll.to.x, y = view.scroll.to.y } },
      }
    end
  end
end


local function load_view(t)
  if t.type == "doc" then
    local dv
    if not t.filename then
      -- document not associated to a file
      dv = DocView(core.open_doc())
    elseif not system.get_file_info(t.filename) and (t.text or "") == "" then
      -- deleted or moved since: no tab for it (it would open as a new empty
      -- file); a named file never saved keeps its tab if it had text
      core.warn("Not reopening \"%s\": file not found", t.filename)
    else
      -- we have a filename, try to read the file
      local ok, doc = pcall(core.open_doc, t.filename)
      if ok then
        dv = core.get_doc_view_class(doc)(doc)
      end
    end
    if dv and dv.doc then
      if dv.doc.new_file and t.text then
        dv.doc:insert(1, 1, t.text)
        dv.doc.crlf = t.crlf
      end
      dv.doc:set_selection(table.unpack(t.selection))
      dv.last_line1, dv.last_col1, dv.last_line2, dv.last_col2 = dv.doc:get_selection()
      dv.scroll.x, dv.scroll.to.x = t.scroll.x, t.scroll.x
      dv.scroll.y, dv.scroll.to.y = t.scroll.y, t.scroll.y
    end
    return dv
  end
  -- skip views of plugins no longer loaded, rather than failing the whole restore
  local ok, view_class = pcall(require, t.module)
  if ok then
    if t.state and view_class.from_workspace_state then return view_class:from_workspace_state(t.state) end
    return view_class()
  end
end


-- in the bottom panel (core.panel), only views that can be restored (with what
-- they need for it): a tool view of no state would come back empty; a panel leaf
-- with none isn't saved
local function save_node(node)
  local res = {}
  res.type = node.type
  if node.type == "leaf" then
    res.views = {}
    res.is_panel = node.is_panel
    for _, view in ipairs(node.views) do
      local t = not view:is_transient()
        and (not node.is_panel or view.get_workspace_state)
        and save_view(view)
      if t then
        table.insert(res.views, t)
        if node.active_view == view then
          res.active_view = #res.views
        end
      end
    end
    if node.is_panel and #res.views == 0 then return end
  else
    res.divider = node.divider
    res.a = save_node(node.a)
    res.b = save_node(node.b)
    if not (res.a and res.b) then return res.a or res.b end
  end
  return res
end


-- a saved node that's (all) the panel's
local function is_panel(t)
  if t.type == "leaf" then return t.is_panel end
  return is_panel(t.a) and is_panel(t.b)
end


local function load_node(node, t, skip_panel)
  if t.type == "leaf" then
    if t.is_panel then panel.init_leaf(node) end
    local res
    local active_view
    for i, v in ipairs(t.views) do
      local view = load_view(v)
      if view then
        if v.active then res = view end
        node:add_view(view)
        if t.active_view == i then
          active_view = view
        end
        if not view:is(DocView) then
          view.scroll = v.scroll	
        end
      end
    end
    if active_view then
      node:set_active_view(active_view)
    end
    return res
  elseif skip_panel and (is_panel(t.a) or is_panel(t.b)) then
    return load_node(node, is_panel(t.a) and t.b or t.a)
  else
    node:split(t.type == "hsplit" and "right" or "down")
    node.divider = t.divider
    local res1 = load_node(node.a, t.a, skip_panel)
    local res2 = load_node(node.b, t.b, skip_panel)
    return res1 or res2
  end
end


local function save_directories()
  local project_dir = core.project_dir
  local dir_list = {}
  for i = 2, #core.project_directories do
    dir_list[#dir_list + 1] = common.relative_path(project_dir, core.project_directories[i].name)
  end
  return dir_list
end


local function save_workspace()
  -- the bottom panel too if it's hidden (restored hidden anyway)
  local hidden = panel.has_hidden()
  if hidden then panel.toggle({ focus = false }) end
  local root = core.root_view:get_unlocked_root()
  local workspace_filename = get_workspace_filename(core.project_dir)
  local fp = io.open(workspace_filename, "w")
  if fp then
    local node_text = common.serialize(save_node(root))
    local dir_text = common.serialize(save_directories())
    fp:write(string.format("return { path = %q, documents = %s, directories = %s }\n", core.project_dir, node_text, dir_text))
    fp:close()
  end
  if hidden then panel.hide() end
end


local function load_workspace()
  local workspace = consume_workspace_file(core.project_dir)
  if workspace then
    -- the bottom panel restored hidden; one there already (entering another
    -- project) is kept, rather than this one's
    local keep_panel = panel.is_shown() or panel.has_hidden()
    panel.hide()
    local root = core.root_view:get_unlocked_root()
    local active_view = load_node(root, workspace.documents, keep_panel)
    if active_view then
      core.set_active_view(active_view)
    end
    panel.hide()
    for i, dir_name in ipairs(workspace.directories) do
      core.add_project_directory(system.absolute_path(dir_name))
    end
  end
end


local run = core.run

function core.run(...)
  if #core.docs == 0 then
    core.try(load_workspace)

    local on_quit_project = core.on_quit_project
    function core.on_quit_project()
      core.try(save_workspace)
      on_quit_project()
    end

    local on_enter_project = core.on_enter_project
    function core.on_enter_project(new_dir)
      on_enter_project(new_dir)
      core.try(load_workspace)
    end
  end

  core.run = run
  return core.run(...)
end
