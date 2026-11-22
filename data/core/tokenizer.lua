local core = require "core"
local syntax = require "core.syntax"
local config = require "core.config"

local tokenizer = {}
local bad_patterns = {}
-- Whether the line being tokenized is all ASCII or not valid UTF-8, and the
-- string functions for it: then the byte ones. In ASCII they give the same
-- results without converting between character and byte positions; in text
-- that isn't UTF-8 the utf8 ones fail (utf8.len returns nil), so there patterns
-- match bytes, also those that need utf8.find in ASCII. Set by
-- tokenizer.tokenize, which doesn't yield.
local bytewise, invalid_utf8
local find, sub, len, byte = string.ufind, string.usub, string.ulen, string.ubyte

-- A pattern's type is a table, one per capture, also when a pair's end, the
-- text between its delimiters or a subsyntax's end is pushed with it: those
-- take the first
local function push_token(t, type, text)
  if _G.type(type) == "table" then type = type[1] end
  type = type or "normal"
  local prev_type = t[#t-1]
  local prev_text = t[#t]
  if prev_type and (prev_type == type or (find(prev_text, "^%s*$") and type ~= "incomplete")) then
    t[#t-1] = type
    t[#t] = prev_text .. text
  else
    table.insert(t, type)
    table.insert(t, text)
  end
end


-- s, e: the match; find_results: everything find returned, if it had captures
local function push_tokens(t, syn, pattern, full_text, s, e, find_results)
  if find_results and #find_results > 2 then
    -- We do some manipulation with find_results so that it's arranged
    -- like this:
    -- { start, end, i_1, i_2, i_3, …, i_last }
    -- Each position spans characters from i_n to ((i_n+1) - 1), to form
    -- consecutive spans of text.
    --
    -- If i_1 is not equal to start, start is automatically inserted at
    -- that index.
    if find_results[3] ~= find_results[1] then
      table.insert(find_results, 3, find_results[1])
    end
    -- Copy the ending index to the end of the table, so that an ending index
    -- always follows a starting index after position 3 in the table.
    table.insert(find_results, find_results[2] + 1)
    -- Then, we just iterate over our modified table.
    for i = 3, #find_results - 1 do
      local start = find_results[i]
      local fin = find_results[i + 1] - 1
      local type = pattern.type[i - 2]
        -- ↑ (i - 2) to convert from [3; n] to [1; n]
      local text = sub(full_text, start, fin)
      push_token(t, syn.symbols[text] or type, text)
    end
  else
    local text = sub(full_text, s, e)
    push_token(t, syn.symbols[text] or pattern.type, text)
  end
end

-- State is a string of bytes, where the count of bytes represents the depth
-- of the subsyntax we are currently in. Each individual byte represents the
-- index of the pattern for the current subsyntax in relation to its parent
-- syntax. Using a string of bytes allows us to have as many subsyntaxes as
-- bytes can be stored on a string while keeping some level of performance in
-- comparison to a Lua table. The only limitation is that a syntax would not
-- be able to contain more than 255 patterns.
--
-- Lets say a state contains 2 bytes byte #1 with value `3` and byte #2 with
-- a value of `5`. This would mean that on the parent syntax at index `3` a
-- pattern subsyntax that matched current text was found, then inside that
-- subsyntax another subsyntax pattern at index `5` that matched current text
-- was also found.

-- Calling `push_subsyntax` appends the current subsyntax pattern index to the
-- state and increases the stack depth. Calling `pop_subsyntax` clears the
-- last appended subsyntax and decreases the stack.

local function retrieve_syntax_state(incoming_syntax, state)
  local current_syntax, subsyntax_info, current_pattern_idx, current_level =
    incoming_syntax, nil, state:byte(1) or 0, 1
  if
    current_pattern_idx > 0
    and
    current_syntax.patterns[current_pattern_idx]
  then
    -- If the state is not empty we iterate over each byte, and find which
    -- syntax we're using. Rather than walking the bytes, and calling into
    -- `syntax` each time, we could probably cache this in a single table.
    for i = 1, #state do
      local target = state:byte(i)
      if target ~= 0 then
        if current_syntax.patterns[target].syntax then
          subsyntax_info = current_syntax.patterns[target]
          current_syntax = type(subsyntax_info.syntax) == "table" and
            subsyntax_info.syntax or syntax.get(subsyntax_info.syntax)
          current_pattern_idx = 0
          current_level = i+1
        else
          current_pattern_idx = target
          break
        end
      else
        break
      end
    end
  end
  return current_syntax, subsyntax_info, current_pattern_idx, current_level
end

---Return the list of syntaxes used in the specified state.
---@param base_syntax table @The initial base syntax (the syntax of the file)
---@param state string @The state of the tokenizer to extract from
---@return table @Array of syntaxes starting from the innermost one
function tokenizer.extract_subsyntaxes(base_syntax, state)
  local current_syntax
  local t = {}
  repeat
    current_syntax = retrieve_syntax_state(base_syntax, state)
    table.insert(t, current_syntax)
    state = string.sub(state, 2)
  until #state == 0
  return t
end

local function report_bad_pattern(log_fn, syntax, pattern_idx, msg, ...)
  if not bad_patterns[syntax] then
    bad_patterns[syntax] = { }
  end
  if bad_patterns[syntax][pattern_idx] then return end
  bad_patterns[syntax][pattern_idx] = true
  log_fn("Malformed pattern #%d <%s> in %s language plugin.\n" .. msg,
            pattern_idx,
            syntax.patterns[pattern_idx].pattern or syntax.patterns[pattern_idx].regex,
            syntax.name or "unnamed", ...)
end

-- What find_text needs of the open (1) or close (2) part of pattern p, worked
-- out on its first use rather than on each try (again if p.pattern or p.regex
-- is replaced)
local function get_matcher(p, p_idx)
  local target = p.pattern or p.regex
  local m = p._matchers and p._matchers[p_idx]
  if m and m.target == target then return m end

  local code = type(target) == "table" and target[p_idx] or target
  if p.whole_line == nil then p.whole_line = { } end
  if p.whole_line[p_idx] == nil then
    -- Match patterns that start with '^'
    p.whole_line[p_idx] = code:umatch("^%^") and true or false
    if p.whole_line[p_idx] then
      -- Remove '^' from the beginning of the pattern
      if type(target) == "table" then
        target[p_idx] = code:usub(2)
        code = target[p_idx]
      else
        p.pattern = p.pattern and code:usub(2)
        p.regex = p.regex and code:usub(2)
        code = p.pattern or p.regex
      end
    end
  end

  target = p.pattern or p.regex
  m = { target = target, whole_line = p.whole_line[p_idx] }
  if p.pattern then
    m.pattern, m.anchored = code, "^" .. code
    -- whether string.find matches it as utf8.find does in ASCII text: not with
    -- bytes above 127 (to utf8.find a UTF-8 character is one item, which a
    -- quantifier repeats) or utf8.find's own classes (%t, %z)
    m.byte_safe = not code:find("[\128-\255]") and not code:find("%%[tTzZ]")
  elseif type(p.regex) ~= "table" then
    p._regex = p._regex or regex.compile(p.regex)
    m.regex = p._regex
  else
    -- a string would be compiled by each regex.find
    m.regex = regex.compile(code) or code
  end
  if type(target) == "table" and target[3] then
    m.escape = target[3]:ubyte()
  end
  p._matchers = p._matchers or {}
  p._matchers[p_idx] = m
  return m
end

-- Returns the start and end of the match, and when the pattern has captures,
-- a table of everything find returned (only then, to not make garbage for each
-- pattern tried at each position)
local function find_text(text, p, offset, at_start, close)
  if p.disabled then return end
  local m = get_matcher(p, close and 2 or 1)
  local anchor = at_start or m.whole_line

  local s, e, res = 1, offset - 1
  repeat
    local next = e + 1
    -- If the pattern contained '^', allow matching only the whole line
    if m.whole_line and next > 1 then
      return
    end
    local capture
    if m.pattern then
      local pattern = anchor and m.anchored or m.pattern
      local find = (m.byte_safe or invalid_utf8) and find or string.ufind
      s, e, capture = find(text, pattern, next)
      res = capture ~= nil and { find(text, pattern, next) } or nil
    else
      local flags = anchor and regex.ANCHORED or 0
      local offset = bytewise and next or text:ucharpos(next)
      s, e, capture = regex.find(m.regex, text, offset, flags)
      res = capture ~= nil and { regex.find(m.regex, text, offset, flags) } or nil
      if s and not bytewise then -- set correct utf8 len for regex result
        local char_pos_1 = s > next and string.ulen(text:sub(1, s)) or next
        local char_pos_2 = string.ulen(text:sub(1, e))
        if res then
          for i=3,#res do
            res[i] = string.ulen(text:sub(1, res[i] - 1)) + 1
          end
          res[1], res[2] = char_pos_1, char_pos_2
        end
        s, e = char_pos_1, char_pos_2
      end
    end
    if s and m.escape then
      -- Check to see if the escaped character is there,
      -- and if it is not itself escaped.
      local count = 0
      for i = s - 1, 1, -1 do
        if byte(text, i) ~= m.escape then break end
        count = count + 1
      end
      if count % 2 == 0 then
        -- The match is not escaped, so confirm it
        break
      elseif not close then
        -- The *open* match is escaped, so avoid it
        return
      end
    end
  until not s or not close or not m.escape
  return s, e, res
end

---@param incoming_syntax table
---@param text string
---@param state string
function tokenizer.tokenize(incoming_syntax, text, state, resume)
  local res
  local i = 1

  state = state or string.char(0)

  if #incoming_syntax.patterns == 0 then
    return { "normal", text }, state
  end

  invalid_utf8 = text:find("[\128-\255]") and not string.ulen(text)
  bytewise = invalid_utf8 or not text:find("[\128-\255]")
  if bytewise then
    find, sub, len, byte = string.find, string.sub, string.len, string.byte
  else
    find, sub, len, byte = string.ufind, string.usub, string.ulen, string.ubyte
  end

  if resume then
    res = resume.res
    -- Remove "incomplete" tokens
    while res[#res-1] == "incomplete" do
      table.remove(res, #res)
      table.remove(res, #res)
    end
    i = resume.i
    state = resume.state
  end

  res = res or {}

  -- incoming_syntax    : the parent syntax of the file.
  -- state              : a string of bytes representing syntax state (see above)

  -- current_syntax     : the syntax we're currently in.
  -- subsyntax_info     : info about the delimiters of this subsyntax.
  -- current_pattern_idx: the index of the pattern we're on for this syntax.
  -- current_level      : how many subsyntaxes deep we are.
  local current_syntax, subsyntax_info, current_pattern_idx, current_level =
    retrieve_syntax_state(incoming_syntax, state)

  -- Should be used to set the state variable. Don't modify it directly.
  local function set_subsyntax_pattern_idx(pattern_idx)
    current_pattern_idx = pattern_idx
    local state_len = #state
    if current_level > state_len then
      state = state .. string.char(pattern_idx)
    elseif state_len == 1 then
      state = string.char(pattern_idx)
    else
      state = ("%s%s%s"):format(
        state:sub(1,current_level-1),
        string.char(pattern_idx),
        state:sub(current_level+1)
      )
    end
  end


  local function push_subsyntax(entering_syntax, pattern_idx)
    set_subsyntax_pattern_idx(pattern_idx)
    current_level = current_level + 1
    subsyntax_info = entering_syntax
    current_syntax = type(entering_syntax.syntax) == "table" and
      entering_syntax.syntax or syntax.get(entering_syntax.syntax)
    current_pattern_idx = 0
  end

  local function pop_subsyntax()
    current_level = current_level - 1
    state = string.sub(state, 1, current_level)
    set_subsyntax_pattern_idx(0)
    current_syntax, subsyntax_info, current_pattern_idx, current_level =
      retrieve_syntax_state(incoming_syntax, state)
  end

  local text_len = len(text)
  local start_time = system.get_time()
  local starting_i = i
  while i <= text_len do
    -- Every 200 chars, check if we're out of time
    if i - starting_i > 200 then
      starting_i = i
      if system.get_time() - start_time > 0.5 / config.fps then
        -- We're out of time
        push_token(res, "incomplete", sub(text, i))
        return res, string.char(0), {
          res = res,
          i = i,
          state = state
        }
      end
    end
    -- continue trying to match the end pattern of a pair if we have a state set
    if current_pattern_idx > 0 then
      local p = current_syntax.patterns[current_pattern_idx]
      local s, e, find_results = find_text(text, p, i, false, true)

      local cont = true
      -- If we're in subsyntax mode, always check to see if we end our syntax
      -- first, before the found delimeter, as ending the subsyntax takes
      -- precedence over ending the delimiter in the subsyntax.
      if subsyntax_info then
        local ss, se = find_text(text, subsyntax_info, i, false, true)
        -- If we find that we end the subsyntax before the
        -- delimiter, push the token, and signal we shouldn't
        -- treat the bit after as a token to be normally parsed
        -- (as it's the syntax delimiter).
        if ss and (s == nil or ss < s) then
          push_token(res, p.type, sub(text, i, ss - 1))
          i = ss
          cont = false
        end
      end
      -- If we don't have any concerns about syntax delimiters,
      -- continue on as normal.
      if cont then
        if s then
          -- Push remaining token before the end delimiter
          if s > i then
            push_token(res, p.type, sub(text, i, s - 1))
          end
          -- Push the end delimiter
          push_tokens(res, current_syntax, p, text, s, e, find_results)
          set_subsyntax_pattern_idx(0)
          i = e + 1
        else
          push_token(res, p.type, sub(text, i))
          break
        end
      end
    end
    -- General end of syntax check. Applies in the case where
    -- we're ending early in the middle of a delimiter, or
    -- just normally, upon finding a token.
    while subsyntax_info do
      local s, e = find_text(text, subsyntax_info, i, true, true)
      if s then
        push_token(res, subsyntax_info.type, sub(text, i, e))
        -- On finding unescaped delimiter, pop it.
        pop_subsyntax()
        i = e + 1
      else
        break
      end
    end

    -- find matching pattern
    local matched = false
    for n, p in ipairs(current_syntax.patterns) do
      local s, e, find_results = find_text(text, p, i, true, false)
      if s then
        -- Check for patterns successfully matching nothing
        if s > e then
          report_bad_pattern(core.warn, current_syntax, n,
              "Pattern successfully matched, but nothing was captured.")
          goto continue
        end

        -- Check for patterns with mismatching number of `types`
        local type_is_table = type(p.type) == "table"
        local n_types = type_is_table and #p.type or 1
        local n_results = find_results and #find_results or 2
        if n_results == 2 and type_is_table then
          report_bad_pattern(core.warn, current_syntax, n,
            "Token type is a table, but a string was expected.")
          p.type = p.type[1]
        elseif n_results - 1 > n_types then
          report_bad_pattern(core.error, current_syntax, n,
            "Not enough token types: got %d needed %d.", n_types, n_results - 1)
        elseif n_results - 1 < n_types then
          report_bad_pattern(core.warn, current_syntax, n,
            "Too many token types: got %d needed %d.", n_types, n_results - 1)
        end

        -- matched pattern; make and add tokens
        push_tokens(res, current_syntax, p, text, s, e, find_results)
        -- update state if this was a start|end pattern pair
        if type(p.pattern or p.regex) == "table" then
          -- If we have a subsyntax, push that onto the subsyntax stack.
          if p.syntax then
            push_subsyntax(p, n)
          else
            set_subsyntax_pattern_idx(n)
          end
        end
        -- move cursor past this token
        i = e + 1
        matched = true
        break
        ::continue::
      end
    end

    -- consume character if we didn't match
    if not matched then
      push_token(res, "normal", sub(text, i, i))
      i = i + 1
    end
  end

  return res, state
end


local function iter(t, i)
  i = i + 2
  local type, text = t[i], t[i+1]
  if type then
    return i, type, text
  end
end

function tokenizer.each_token(t)
  return iter, t, -1
end


return tokenizer
