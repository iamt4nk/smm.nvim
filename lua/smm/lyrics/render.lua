local M = {}

local ELLIPSIS = '…'
local NOTE = '♪'

---@alias SMM_LyricHighlight { [1]: integer, [2]: integer, [3]: integer, [4]: string, [5]: integer }
---  line index in the block (0-indexed), start byte, end byte (exclusive), highlight group, priority

---@param text string
---@return { b: integer, len: integer, w: integer }[]
local function split_chars(text)
  local chars = {}
  local b = 0
  for ch in text:gmatch '[%z\1-\127\194-\244][\128-\191]*' do
    table.insert(chars, { b = b, len = #ch, w = vim.fn.strdisplaywidth(ch) })
    b = b + #ch
  end
  return chars
end

---Fits `text` into `width` display cells. When `focus_s`/`focus_e` (byte range) is given,
---the visible slice is centred on it so the current word never scrolls out of view.
---@param text string
---@param width integer
---@param focus_s integer|nil
---@param focus_e integer|nil
---@return string fitted, fun(s: integer, e: integer): integer|nil, integer|nil remap byte ranges into the fitted text
function M.fit(text, width, focus_s, focus_e)
  local identity = function(s, e)
    return s, e
  end
  if width <= 0 then
    return '', function()
      return nil, nil
    end
  end
  if vim.fn.strdisplaywidth(text) <= width then
    return text, identity
  end

  local chars = split_chars(text)
  local n = #chars
  local budget = math.max(1, width - 2) -- room for an ellipsis on each side

  local first, last
  if focus_s then
    local fa, fb = n, 1
    for i, c in ipairs(chars) do
      if c.b + c.len > focus_s and c.b < focus_e then
        fa = math.min(fa, i)
        fb = math.max(fb, i)
      end
    end
    if fa > fb then
      fa, fb = 1, 1
    end

    first, last = fa, fa
    local used = chars[fa].w
    while last < fb and used + chars[last + 1].w <= budget do
      last = last + 1
      used = used + chars[last].w
    end

    -- Grow around the focus, keeping it about a third of the way in so more upcoming words show
    local left_w, right_w = 0, 0
    local function grow_left()
      if first > 1 and used + chars[first - 1].w <= budget then
        first = first - 1
        used = used + chars[first].w
        left_w = left_w + chars[first].w
        return true
      end
      return false
    end
    local function grow_right()
      if last < n and used + chars[last + 1].w <= budget then
        last = last + 1
        used = used + chars[last].w
        right_w = right_w + chars[last].w
        return true
      end
      return false
    end
    while true do
      local grew
      if left_w * 2 <= right_w then
        grew = grow_left() or grow_right()
      else
        grew = grow_right() or grow_left()
      end
      if not grew then
        break
      end
    end
  else
    first, last = 1, 0
    local used = 0
    while last < n and used + chars[last + 1].w <= width - 1 do
      last = last + 1
      used = used + chars[last].w
    end
  end

  local lead = first > 1 and ELLIPSIS or ''
  local trail = last < n and ELLIPSIS or ''
  local start_b = chars[first].b
  local end_b = last >= 1 and (chars[last].b + chars[last].len) or 0
  local fitted = lead .. text:sub(start_b + 1, end_b) .. trail

  local remap = function(s, e)
    local ns = math.max(s, start_b) - start_b + #lead
    local ne = math.min(e, end_b) - start_b + #lead
    if ne <= ns then
      return nil, nil
    end
    return ns, ne
  end

  return fitted, remap
end

---@param line SMM_LyricLine|nil
---@return string
local function display_text(line)
  if not line then
    return ''
  end
  return line.text ~= '' and line.text or NOTE
end

---Builds the three lyric lines (previous, current, next) and their highlights.
---@param lines SMM_LyricLine[]
---@param line_idx integer index of the current line (0 = before the first line)
---@param word_idx integer index of the current word in the current line (0 = none)
---@param width integer
---@param word_highlight boolean
---@return string[] block_lines, SMM_LyricHighlight[] highlights
function M.synced_block(lines, line_idx, word_idx, width, word_highlight)
  local highlights = {}

  local prev_line = lines[line_idx - 1]
  local cur_line = lines[line_idx]
  local next_line = lines[line_idx + 1]

  local prev_text = M.fit(display_text(prev_line), width)
  local next_text = M.fit(display_text(next_line), width)

  local cur_text
  if not cur_line or cur_line.text == '' then
    cur_text = NOTE
    table.insert(highlights, { 1, 0, #cur_text, 'SMMLyricsWord', 200 })
  else
    local words = cur_line.words
    local focus = words[word_idx] or words[1]
    local remap
    cur_text, remap = M.fit(cur_line.text, width, focus and focus.s, focus and focus.e)

    local ls, le = remap(0, #cur_line.text)
    if ls then
      table.insert(highlights, { 1, ls, le, 'SMMLyricsCurrent', 150 })
    end

    if word_highlight and word_idx > 0 then
      local ws, we = remap(words[word_idx].s, words[word_idx].e)
      if ws then
        table.insert(highlights, { 1, ws, we, 'SMMLyricsWord', 200 })
      end
    end
  end

  if #prev_text > 0 then
    table.insert(highlights, { 0, 0, #prev_text, 'SMMLyricsDim', 150 })
  end
  if #next_text > 0 then
    table.insert(highlights, { 2, 0, #next_text, 'SMMLyricsDim', 150 })
  end

  return { prev_text, cur_text, next_text }, highlights
end

---Builds a single dimmed status line (loading, not found, ...).
---@param message string
---@param width integer
---@return string[] block_lines, SMM_LyricHighlight[] highlights
function M.status_block(message, width)
  local text = M.fit(message, width)
  return { text }, { { 0, 0, #text, 'SMMLyricsDim', 150 } }
end

return M
