local M = {}

---@class SMM_LyricWord
---@field start_ms integer|nil When the word starts being sung (nil until timed)
---@field s integer Byte offset where the word starts in the line text (0-indexed)
---@field e integer Byte offset where the word ends in the line text (exclusive)

---@class SMM_LyricLine
---@field time_ms integer When the line starts
---@field text string The line text with all timing tags removed
---@field words SMM_LyricWord[]

-- Word timings are estimated from the song's own pace: the time between consecutive lines
-- divided by their length. Lines followed by a pause skew that upwards, so a low percentile
-- is used, which tracks the lines that are sung back to back.
local PACE_PERCENTILE = 0.3
local DEFAULT_MS_PER_CHAR = 70
local MIN_MS_PER_CHAR = 35
local MAX_MS_PER_CHAR = 140
local MIN_PACE_CHARS = 8
-- Never stretch a line over more than this share of the gap to the next line
local MAX_GAP_SHARE = 0.9
local MIN_LINE_MS = 300

---@param min string
---@param sec string
---@param frac string|nil
---@return integer
local function to_ms(min, sec, frac)
  local ms = (tonumber(min) * 60 + tonumber(sec)) * 1000
  if frac and frac ~= '' then
    -- '.5' -> 500, '.50' -> 500, '.500' -> 500
    ms = ms + math.floor(tonumber(frac) * 10 ^ (3 - #frac) + 0.5)
  end
  return math.floor(ms)
end

---Splits text into words, recording byte ranges.
---@param text string
---@return SMM_LyricWord[]
local function split_words(text)
  local words = {}
  for s, e in text:gmatch '()%S+()' do
    table.insert(words, { s = s - 1, e = e - 1 })
  end
  return words
end

---Parses the body of a line that may contain enhanced LRC word tags (`<mm:ss.xx>`).
---@param body string
---@return string text, SMM_LyricWord[] words, boolean has_word_timing
local function parse_body(body)
  if not body:find '<%d+:%d+[%.:]?%d*>' then
    local text = vim.trim(body)
    return text, split_words(text), false
  end

  local parts = {}
  local text_len = 0
  local pending_time = nil
  local timed = {} -- byte offset in output text -> ms
  local pos = 1
  while pos <= #body do
    local ts, te, mm, ss, frac = body:find('^<(%d+):(%d+)[%.:]?(%d*)>', pos)
    if ts then
      pending_time = to_ms(mm, ss, frac)
      pos = te + 1
    else
      local next_tag = body:find('<%d+:%d+[%.:]?%d*>', pos) or (#body + 1)
      local chunk = body:sub(pos, next_tag - 1)
      -- Tags are usually surrounded by spaces; avoid doubling them up
      if text_len == 0 or parts[#parts]:match '%s$' then
        chunk = chunk:gsub('^%s+', '')
      end
      if pending_time then
        local lead = #(chunk:match '^%s*')
        if lead < #chunk then
          timed[text_len + lead] = pending_time
          pending_time = nil
        end
      end
      if #chunk > 0 then
        table.insert(parts, chunk)
        text_len = text_len + #chunk
      end
      pos = next_tag
    end
  end

  local text = table.concat(parts):gsub('%s+$', '')
  local words = split_words(text)
  for _, word in ipairs(words) do
    if timed[word.s] then
      word.start_ms = timed[word.s]
    end
  end
  return text, words, true
end

---Fills in start times for words that do not have one by spreading them across
---the time the line is sung, weighted by word length.
---@param line SMM_LyricLine
---@return integer
local function line_chars(line)
  local chars = 0
  for _, w in ipairs(line.words) do
    chars = chars + (w.e - w.s) + 1
  end
  return chars
end

---Estimates how many milliseconds a character takes to sing in this song.
---@param lines SMM_LyricLine[]
---@return number
function M.estimate_pace(lines)
  local samples = {}
  for idx = 1, #lines - 1 do
    local chars = line_chars(lines[idx])
    local gap = lines[idx + 1].time_ms - lines[idx].time_ms
    if chars >= MIN_PACE_CHARS and gap > 0 then
      table.insert(samples, gap / chars)
    end
  end
  if #samples < 3 then
    return DEFAULT_MS_PER_CHAR
  end
  table.sort(samples)
  local pace = samples[math.max(1, math.ceil(#samples * PACE_PERCENTILE))]
  return math.min(MAX_MS_PER_CHAR, math.max(MIN_MS_PER_CHAR, pace))
end

---@param line SMM_LyricLine
---@param end_ms integer
---@param ms_per_char number
local function interpolate_words(line, end_ms, ms_per_char)
  local words = line.words
  if #words == 0 then
    return
  end

  if not words[1].start_ms then
    words[1].start_ms = line.time_ms
  end

  local i = 1
  while i <= #words do
    if words[i].start_ms then
      i = i + 1
    else
      -- Find the run of untimed words [i, j) and the anchors around it
      local j = i
      while j <= #words and not words[j].start_ms do
        j = j + 1
      end

      local from_word = words[i - 1]
      local from_ms = from_word.start_ms
      local to_ms_ = words[j] and words[j].start_ms or nil

      local chars = 0
      for k = i - 1, j - 1 do
        chars = chars + (words[k].e - words[k].s) + 1
      end

      if not to_ms_ then
        local estimate = math.max(MIN_LINE_MS, chars * ms_per_char)
        local limit = line.time_ms + math.floor((end_ms - line.time_ms) * MAX_GAP_SHARE)
        to_ms_ = math.min(limit, from_ms + estimate)
      end
      if to_ms_ < from_ms then
        to_ms_ = from_ms
      end

      local span = to_ms_ - from_ms
      local acc = 0
      for k = i - 1, j - 2 do
        acc = acc + (words[k].e - words[k].s) + 1
        words[k + 1].start_ms = from_ms + math.floor(span * acc / chars)
      end
      i = j
    end
  end
end

---Parses an LRC document into a list of time-sorted lines.
---Supports standard `[mm:ss.xx]` line tags (including several per line),
---enhanced `<mm:ss.xx>` word tags and the `[offset:+/-ms]` header.
---Word timings missing from the source are estimated.
---@param lrc string
---@return SMM_LyricLine[]
function M.parse_lrc(lrc)
  ---@type SMM_LyricLine[]
  local lines = {}
  local offset = 0

  for raw in (lrc .. '\n'):gmatch '(.-)\r?\n' do
    local off = raw:match '^%s*%[offset:%s*([+-]?%d+)%s*%]'
    if off then
      offset = tonumber(off) or 0
    end

    local times = {}
    local rest = raw
    while true do
      local mm, ss, frac, after = rest:match '^%s*%[(%d+):(%d+)[%.:]?(%d*)%](.*)$'
      if not mm then
        break
      end
      table.insert(times, to_ms(mm, ss, frac))
      rest = after
    end

    if #times > 0 then
      local text, words, _ = parse_body(rest)
      for _, t in ipairs(times) do
        local line_words = {}
        for idx, w in ipairs(words) do
          -- Word tags are absolute; shift them for repeated lines using the first timestamp as reference
          local start = w.start_ms and (w.start_ms + (t - times[1])) or nil
          line_words[idx] = { s = w.s, e = w.e, start_ms = start }
        end
        table.insert(lines, { time_ms = t, text = text, words = line_words })
      end
    end
  end

  table.sort(lines, function(a, b)
    return a.time_ms < b.time_ms
  end)

  -- A positive LRC offset means lyrics should appear sooner
  for _, line in ipairs(lines) do
    line.time_ms = line.time_ms - offset
    for _, w in ipairs(line.words) do
      if w.start_ms then
        w.start_ms = w.start_ms - offset
      end
    end
  end

  local ms_per_char = M.estimate_pace(lines)
  for idx, line in ipairs(lines) do
    local next_line = lines[idx + 1]
    local end_ms = next_line and next_line.time_ms or (line.time_ms + 10000)
    interpolate_words(line, end_ms, ms_per_char)
  end

  return lines
end

---Finds the index of the line active at `pos_ms` (0 if before the first line).
---@param lines SMM_LyricLine[]
---@param pos_ms integer
---@return integer
function M.find_line(lines, pos_ms)
  local lo, hi = 1, #lines
  local found = 0
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if lines[mid].time_ms <= pos_ms then
      found = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return found
end

---Finds the index of the word active at `pos_ms` in a line (0 if none yet).
---@param line SMM_LyricLine
---@param pos_ms integer
---@return integer
function M.find_word(line, pos_ms)
  local found = 0
  for idx, w in ipairs(line.words) do
    if w.start_ms <= pos_ms then
      found = idx
    else
      break
    end
  end
  return found
end

---Returns the time of the next lyric event (word or line change) after `pos_ms`.
---@param lines SMM_LyricLine[]
---@param line_idx integer
---@param pos_ms integer
---@return integer|nil
function M.next_event(lines, line_idx, pos_ms)
  local line = lines[line_idx]
  if line then
    for _, w in ipairs(line.words) do
      if w.start_ms > pos_ms then
        return w.start_ms
      end
    end
  end
  local next_line = lines[line_idx + 1]
  return next_line and next_line.time_ms or nil
end

return M
