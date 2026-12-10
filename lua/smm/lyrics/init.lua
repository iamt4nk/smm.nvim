local logger = require 'smm.utils.logger'
local parser = require 'smm.lyrics.parser'
local render = require 'smm.lyrics.render'

---@alias SMM_LyricsConfig { enabled: boolean, offset_ms: integer, word_highlight: boolean }

---@alias SMM_LyricsStatus 'loading' | 'synced' | 'plain' | 'instrumental' | 'none'

---@class SMM_LyricsEntry
---@field status SMM_LyricsStatus
---@field lines SMM_LyricLine[]|nil

---@class SMM_LyricsBlock
---@field lines string[] Lines to display under the playback info
---@field highlights SMM_LyricHighlight[]
---@field key string Changes whenever the rendered output changes
---@field next_change_ms integer|nil Milliseconds until the highlighted word/line changes

local M = {}

local CACHE_SIZE = 20
local DEFAULT_DEVICE = 'default'

---@type SMM_LyricsConfig
local config = { enabled = true, offset_ms = 250, word_highlight = true }

---@type table<string, SMM_LyricsEntry>
local cache = {}
---@type string[]
local cache_order = {}

---@type fun()|nil
local on_loaded = nil

---@type { key: string, lines: string[], highlights: SMM_LyricHighlight[] }|nil
local last_render = nil

-- Offsets calibrated with `:Spotify lyrics offset`, per Spotify device id.
-- Output latency differs a lot between devices (e.g. Bluetooth headphones vs speakers).
---@type table<string, integer>|nil
local saved_offsets = nil

---@return string
local function offsets_path()
  return vim.fn.stdpath 'state' .. '/spotify/lyrics_offsets.json'
end

---@return table<string, integer>
local function load_offsets()
  if saved_offsets then
    return saved_offsets
  end
  saved_offsets = {}
  local file = io.open(offsets_path(), 'r')
  if file then
    local data = file:read '*a'
    file:close()
    local ok, decoded = pcall(vim.json.decode, data)
    if ok and type(decoded) == 'table' then
      for device, value in pairs(decoded) do
        if type(value) == 'number' then
          saved_offsets[device] = math.floor(value)
        end
      end
    end
  end
  return saved_offsets
end

local function save_offsets()
  local path = offsets_path()
  vim.fn.mkdir(vim.fn.fnamemodify(path, ':h'), 'p')
  local file = io.open(path, 'w')
  if not file then
    logger.warn('Unable to save lyrics offset to %s', path)
    return
  end
  file:write(vim.json.encode(next(saved_offsets) and saved_offsets or vim.empty_dict()))
  file:close()
end

---@param id string
---@param entry SMM_LyricsEntry
local function cache_put(id, entry)
  if not cache[id] then
    table.insert(cache_order, id)
    if #cache_order > CACHE_SIZE then
      cache[table.remove(cache_order, 1)] = nil
    end
  end
  cache[id] = entry
end

---@param result SMM_LrclibResult|nil
---@return SMM_LyricsEntry
local function to_entry(result)
  if not result then
    return { status = 'none' }
  end
  if result.synced then
    local ok, lines = pcall(parser.parse_lrc, result.synced)
    if ok and #lines > 0 then
      return { status = 'synced', lines = lines }
    end
    logger.debug('Unable to parse synced lyrics: %s', tostring(lines))
  end
  if result.instrumental then
    return { status = 'instrumental' }
  end
  if result.plain then
    return { status = 'plain' }
  end
  return { status = 'none' }
end

---@param track SMM_Track
---@return SMM_LyricsEntry
local function load(track)
  local id = track.id or (track:get_primary_artist() .. ':' .. (track.name or ''))
  local entry = cache[id]
  if entry then
    return entry
  end

  entry = { status = 'loading' }
  cache_put(id, entry)

  logger.debug('Fetching lyrics for %s - %s', track:get_primary_artist(), track.name)
  require('smm.lyrics.lrclib').fetch(track, function(result)
    vim.schedule(function()
      local loaded = to_entry(result)
      entry.status = loaded.status
      entry.lines = loaded.lines
      logger.debug('Lyrics for %s: %s', track.name, entry.status)
      if on_loaded then
        on_loaded()
      end
    end)
  end)

  return entry
end

---@param user_config SMM_LyricsConfig|nil
function M.setup(user_config)
  config = vim.tbl_deep_extend('force', config, user_config or {})
end

---Registers a callback fired (on the main loop) whenever a lyrics fetch completes.
---@param callback fun()|nil
function M.on_loaded(callback)
  on_loaded = callback
end

---Effective lyric offset for a device: its calibrated value, else the configured `offset_ms`.
---@param device_id string|nil
---@return integer
function M.get_offset(device_id)
  local offsets = load_offsets()
  return offsets[device_id or DEFAULT_DEVICE] or config.offset_ms or 0
end

---Saves a calibrated offset for a device.
---@param device_id string|nil
---@param offset_ms integer
function M.set_offset(device_id, offset_ms)
  load_offsets()[device_id or DEFAULT_DEVICE] = math.floor(offset_ms)
  save_offsets()
end

---Forgets the calibrated offset for a device, falling back to the configured `offset_ms`.
---@param device_id string|nil
function M.reset_offset(device_id)
  load_offsets()[device_id or DEFAULT_DEVICE] = nil
  save_offsets()
end

---@return boolean
function M.is_enabled()
  return config.enabled
end

---@return boolean enabled the new state
function M.toggle()
  config.enabled = not config.enabled
  last_render = nil
  return config.enabled
end

---Builds the lyric lines for the track at the given playback position.
---Starts fetching the lyrics the first time a track is seen.
---@param track SMM_Track
---@param position_ms integer
---@param width integer Available display width
---@param device_id string|nil Device playing, used to pick the calibrated offset
---@return SMM_LyricsBlock
function M.build(track, position_ms, width, device_id)
  local entry = load(track)
  local pos = position_ms + M.get_offset(device_id)

  local key, next_change_ms
  local line_idx, word_idx = 0, 0
  if entry.status == 'synced' then
    line_idx = parser.find_line(entry.lines, pos)
    local line = entry.lines[line_idx]
    word_idx = line and parser.find_word(line, pos) or 0
    local next_event = parser.next_event(entry.lines, line_idx, pos)
    next_change_ms = next_event and (next_event - pos) or nil
  end
  key = table.concat({ tostring(track.id), entry.status, line_idx, word_idx, width }, ':')

  if last_render and last_render.key == key then
    return { lines = last_render.lines, highlights = last_render.highlights, key = key, next_change_ms = next_change_ms }
  end

  local lines, highlights
  if entry.status == 'synced' then
    lines, highlights = render.synced_block(entry.lines, line_idx, word_idx, width, config.word_highlight)
  elseif entry.status == 'loading' then
    lines, highlights = render.status_block('♪ Loading lyrics...', width)
  elseif entry.status == 'instrumental' then
    lines, highlights = render.status_block('♪ Instrumental ♪', width)
  elseif entry.status == 'plain' then
    lines, highlights = render.status_block('Synced lyrics unavailable', width)
  else
    lines, highlights = render.status_block('No lyrics found', width)
  end

  last_render = { key = key, lines = lines, highlights = highlights }
  return { lines = lines, highlights = highlights, key = key, next_change_ms = next_change_ms }
end

---Clears the render cache (fetched lyrics are kept).
function M.reset()
  last_render = nil
end

return M
