local curl = require 'plenary.curl'
local logger = require 'smm.utils.logger'

local M = {}

local BASE_URL = 'https://lrclib.net/api'
local USER_AGENT = 'smm.nvim (https://github.com/conraddbowyer/smm.nvim)'
local DURATION_TOLERANCE_S = 3

---@alias SMM_LrclibResult { synced: string|nil, plain: string|nil, instrumental: boolean }

---@param query table
---@return string
local function encode_query(query)
  local parts = {}
  for k, v in pairs(query) do
    local value = tostring(v):gsub('[^%w%-._~]', function(char)
      return string.format('%%%02X', char:byte())
    end)
    table.insert(parts, k .. '=' .. value)
  end
  return table.concat(parts, '&')
end

---@param path string
---@param query table
---@param callback fun(body: any, status: integer)
local function get(path, query, callback)
  local ok, err = pcall(curl.get, BASE_URL .. path .. '?' .. encode_query(query), {
    headers = {
      ['User-Agent'] = USER_AGENT,
      ['Accept'] = 'application/json',
    },
    timeout = 10000,
    callback = function(response)
      local body = nil
      if response.body and response.body ~= '' then
        local decoded_ok, decoded = pcall(vim.json.decode, response.body, { luanil = { object = true, array = true } })
        if decoded_ok then
          body = decoded
        end
      end
      callback(body, response.status or 0)
    end,
    on_error = function(error_info)
      logger.debug('lrclib request failed: %s', vim.inspect(error_info))
      callback(nil, 0)
    end,
  })
  if not ok then
    logger.debug('lrclib request could not be sent: %s', tostring(err))
    callback(nil, 0)
  end
end

---@param record table|nil
---@return SMM_LrclibResult|nil
local function to_result(record)
  if type(record) ~= 'table' then
    return nil
  end
  local synced = type(record.syncedLyrics) == 'string' and record.syncedLyrics ~= '' and record.syncedLyrics or nil
  local plain = type(record.plainLyrics) == 'string' and record.plainLyrics ~= '' and record.plainLyrics or nil
  return {
    synced = synced,
    plain = plain,
    instrumental = record.instrumental == true,
  }
end

---Removes decorations Spotify adds to titles that lrclib rarely has
---(e.g. "Song - 2011 Remaster", "Song (feat. Someone)").
---@param name string
---@return string
local function clean_track_name(name)
  local cleaned = name:gsub('%s+%-%s+.*$', '')
  cleaned = cleaned:gsub('%s*%([^%)]*[Ff]eat[^%)]*%)', '')
  cleaned = cleaned:gsub('%s*%[[^%]]*[Ff]eat[^%]]*%]', '')
  cleaned = cleaned:gsub('%s*%([^%)]*[Rr]emaster[^%)]*%)', '')
  cleaned = vim.trim(cleaned)
  return cleaned ~= '' and cleaned or name
end

---Picks the best search result: synced lyrics with a matching duration first.
---@param records table[]
---@param duration_s integer
---@return table|nil
local function pick_best(records, duration_s)
  local best, best_score = nil, math.huge
  for _, record in ipairs(records) do
    if type(record) == 'table' then
      local diff = math.abs((tonumber(record.duration) or 0) - duration_s)
      local score = diff
      if diff > DURATION_TOLERANCE_S then
        score = score + 1000
      end
      if type(record.syncedLyrics) ~= 'string' or record.syncedLyrics == '' then
        score = score + 10000
      end
      if score < best_score then
        best, best_score = record, score
      end
    end
  end
  if best and math.abs((tonumber(best.duration) or 0) - duration_s) > DURATION_TOLERANCE_S * 5 then
    return nil
  end
  return best
end

---Fetches lyrics for a track from lrclib.net.
---Tries an exact signature match first, then falls back to a fuzzy search.
---The callback runs outside the main loop; schedule before touching the UI.
---@param track SMM_Track
---@param callback fun(result: SMM_LrclibResult|nil)
function M.fetch(track, callback)
  local artist = track:get_primary_artist()
  local album = track.album and track.album.name or ''
  local duration_s = math.floor((track.duration_ms or 0) / 1000 + 0.5)

  ---@param fallback SMM_LrclibResult|nil
  local function search(fallback)
    get('/search', { track_name = clean_track_name(track.name), artist_name = artist }, function(body, status)
      local found = nil
      if status == 200 and type(body) == 'table' then
        found = to_result(pick_best(body, duration_s))
      end
      if found and (found.synced or not fallback) then
        callback(found)
      else
        callback(fallback or found)
      end
    end)
  end

  get('/get', {
    track_name = track.name,
    artist_name = artist,
    album_name = album,
    duration = duration_s,
  }, function(body, status)
    local result = status == 200 and to_result(body) or nil
    if result and (result.synced or result.instrumental) then
      callback(result)
      return
    end
    -- No exact match, or a match without synced lyrics: try the search endpoint
    search(result)
  end)
end

M._clean_track_name = clean_track_name
M._pick_best = pick_best

return M
