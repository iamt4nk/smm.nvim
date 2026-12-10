local config = require 'smm.playback.config'
local spotify = require 'smm.spotify'
local manager = require 'smm.playback.manager'
local logger = require 'smm.utils.logger'
local utils = require 'smm.playback.utils'
local lyrics = require 'smm.lyrics'
local Window = require('smm.models.ui.interface').Window

local M = {}

---@type SMM_UI_Window
M.playback_window = nil

local ns_id = vim.api.nvim_create_namespace 'smm_track_link'

-- Line positions in the padded buffer (0-indexed):
-- 0=top_pad, 1=artist, 2=album, 3=track
local ARTIST_LINE = 1
local ALBUM_LINE = 2
local TRACK_LINE = 3
local LEFT_PAD = 2

local last_track_id = nil
local last_title = nil
local cached_links = nil

local lyrics_ns = vim.api.nvim_create_namespace 'smm_lyrics'
-- Buffer row (0-indexed) of the first lyric line, and how many lyric lines are shown
local lyrics_row = nil
local lyrics_count = 0
local lyrics_key = nil
---@type uv_timer_t|nil
local lyrics_timer = nil
-- Fire slightly after the boundary so the clock is guaranteed to be past it
local LYRICS_TIMER_SLACK_MS = 2

-- Reads buffer line to compute extmark positions, sets the extmark, and returns
-- the { line_nr, col_start, col_end, url } entry for later re-application.
local function set_link(buf, line_nr, url)
  local line = vim.api.nvim_buf_get_lines(buf, line_nr, line_nr + 1, false)[1] or ''
  local name_start = select(2, line:find(': ', 1, true)) or LEFT_PAD
  local end_col = #line:match('^(.-)%s*$')
  vim.api.nvim_buf_set_extmark(buf, ns_id, line_nr, name_start, {
    end_row = line_nr,
    end_col = end_col,
    hl_group = 'SMMTrackLink',
    url = url,
  })
  return { line_nr, name_start, end_col, url }
end

-- Re-applies cached link positions without reading from the buffer.
-- Called every tick after nvim_buf_set_lines destroys extmarks.
local function apply_cached_links(buf)
  vim.api.nvim_buf_clear_namespace(buf, ns_id, 0, -1)
  if not cached_links then return end
  for _, link in ipairs(cached_links) do
    vim.api.nvim_buf_set_extmark(buf, ns_id, link[1], link[2], {
      end_row = link[1],
      end_col = link[3],
      hl_group = 'SMMTrackLink',
      url = link[4],
    })
  end
end

---@param buf integer
---@param playback_info SMM_PlaybackInfo|nil
local function setup_track_link(buf, playback_info)
  cached_links = nil
  vim.api.nvim_buf_clear_namespace(buf, ns_id, 0, -1)

  if not playback_info or not playback_info.track then
    return
  end

  local track = playback_info.track
  cached_links = {}

  local artist_url = track.artists[1] and track.artists[1]:get_spotify_url() or ''
  if artist_url ~= '' then
    table.insert(cached_links, set_link(buf, ARTIST_LINE, artist_url))
  end

  local album_url = track.album and track.album:get_spotify_url() or ''
  if album_url ~= '' then
    table.insert(cached_links, set_link(buf, ALBUM_LINE, album_url))
  end

  local track_url = track:get_spotify_url()
  if track_url ~= '' then
    table.insert(cached_links, set_link(buf, TRACK_LINE, track_url))
  end
end

---@param playback_info SMM_PlaybackInfo|nil
---@return SMM_LyricsBlock|nil
local function build_lyrics(playback_info)
  if not lyrics.is_enabled() or not playback_info or playback_info.is_advertisement or not playback_info.track then
    return nil
  end
  local position = manager.get_position() or playback_info.progress_ms or 0
  return lyrics.build(playback_info.track, position, config.get().playback_width - (LEFT_PAD * 2), playback_info.device_id)
end

---@param buf integer
---@param block SMM_LyricsBlock
local function apply_lyrics_highlights(buf, block)
  vim.api.nvim_buf_clear_namespace(buf, lyrics_ns, 0, -1)
  if not lyrics_row then
    return
  end
  for _, hl in ipairs(block.highlights) do
    vim.api.nvim_buf_set_extmark(buf, lyrics_ns, lyrics_row + hl[1], LEFT_PAD + hl[2], {
      end_row = lyrics_row + hl[1],
      end_col = LEFT_PAD + hl[3],
      hl_group = hl[4],
      priority = hl[5],
    })
  end
end

local function stop_lyrics_timer()
  if lyrics_timer then
    lyrics_timer:stop()
  end
end

local refresh_lyrics

---Arms a one-shot timer for the exact moment the highlighted word or line changes,
---so lyrics update on time regardless of `timer_update_interval`.
---@param block SMM_LyricsBlock|nil
---@param playback_info SMM_PlaybackInfo|nil
local function schedule_lyrics_refresh(block, playback_info)
  if not block or not block.next_change_ms or not playback_info or not playback_info.playing then
    stop_lyrics_timer()
    return
  end
  if not lyrics_timer then
    lyrics_timer = vim.uv.new_timer()
  end
  lyrics_timer:stop()
  lyrics_timer:start(math.max(0, block.next_change_ms) + LYRICS_TIMER_SLACK_MS, 0, vim.schedule_wrap(function()
    refresh_lyrics()
  end))
end

---Re-renders only the lyric lines, leaving the rest of the window untouched.
refresh_lyrics = function()
  if not M.playback_window or not M.playback_window.is_showing or not lyrics_row then
    return
  end
  local buf = M.playback_window.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  local playback_info = manager.get_playback_info()
  local block = build_lyrics(playback_info)
  if not block or #block.lines ~= lyrics_count then
    -- Layout changed (e.g. lyrics finished loading): redraw everything
    M.update_playback_window(playback_info)
    return
  end

  if block.key ~= lyrics_key then
    lyrics_key = block.key
    local padded = {}
    for i, line in ipairs(block.lines) do
      padded[i] = string.rep(' ', LEFT_PAD) .. line .. string.rep(' ', LEFT_PAD)
    end
    vim.api.nvim_buf_set_lines(buf, lyrics_row, lyrics_row + lyrics_count, false, padded)
    apply_lyrics_highlights(buf, block)
  end
  schedule_lyrics_refresh(block, playback_info)
end

---@param playback_info SMM_PlaybackInfo|nil
function M.update_playback_window(playback_info)
  if M.playback_window then
    local lines = utils.format_playback_lines(playback_info)

    local block = build_lyrics(playback_info)
    if block then
      table.insert(lines, '')
      -- Content line k sits on buffer row k because of the one-line top padding
      lyrics_row = #lines + 1
      lyrics_count = #block.lines
      lyrics_key = block.key
      vim.list_extend(lines, block.lines)
    else
      lyrics_row = nil
      lyrics_count = 0
      lyrics_key = nil
    end

    M.playback_window:update_window(lines)

    if block then
      apply_lyrics_highlights(M.playback_window.buf, block)
    else
      vim.api.nvim_buf_clear_namespace(M.playback_window.buf, lyrics_ns, 0, -1)
    end
    schedule_lyrics_refresh(block, playback_info)
    if config.get().song_links then
      local current_track_id = playback_info and playback_info.track and playback_info.track.id
      if current_track_id ~= last_track_id then
        last_track_id = current_track_id
        setup_track_link(M.playback_window.buf, playback_info)
      else
        apply_cached_links(M.playback_window.buf)
      end
    end

    if playback_info then
      local title = ' Spotify '
      if playback_info.shuffle_state == true then
        title = title .. '- S '
      end

      if playback_info.repeat_state == 'context' then
        title = title .. '- R '
      elseif playback_info.repeat_state == 'track' then
        title = title .. '- RT '
      end

      if title ~= last_title then
        last_title = title
        M.playback_window:__set_opts {
          title = M.playback_window:__create_title(title),
        }
      end
    end
  end
end

---Module setup function
---@param user_config table|nil
function M.setup(user_config)
  config.setup(user_config or {})
  lyrics.setup(config.get().lyrics)
  lyrics.on_loaded(function()
    if M.playback_window and M.playback_window.is_showing then
      M.update_playback_window(manager.get_playback_info())
    end
  end)
end

---Close the lyrics timer and forget lyric layout state
local function reset_lyrics_state()
  if lyrics_timer then
    lyrics_timer:stop()
    lyrics_timer:close()
    lyrics_timer = nil
  end
  lyrics_row = nil
  lyrics_count = 0
  lyrics_key = nil
  lyrics.reset()
end

---Show or calibrate the lyrics timing offset for the current device.
---`+N`/`-N` adjust it by N ms, `N` sets it, `reset` returns to the configured `offset_ms`.
---Positive values show lyrics earlier.
---@param arg string|nil
function M.lyrics_offset(arg)
  local playback_info = manager.get_playback_info()
  local device_id = playback_info and playback_info.device_id or nil

  if arg == 'reset' then
    lyrics.reset_offset(device_id)
  elseif arg then
    local sign, amount = arg:match '^([+-]?)(%d+)$'
    if not amount then
      logger.error 'Usage: `:Spotify lyrics offset [+N|-N|N|reset]` (milliseconds, positive shows lyrics earlier)'
      return
    end
    local value = tonumber(amount)
    if sign == '+' then
      value = lyrics.get_offset(device_id) + value
    elseif sign == '-' then
      value = lyrics.get_offset(device_id) - value
    end
    lyrics.set_offset(device_id, value)
  end

  logger.info('Lyrics offset: %d ms%s', lyrics.get_offset(device_id), device_id and '' or ' (no active device)')
  if arg and M.playback_window and M.playback_window.is_showing then
    M.update_playback_window(playback_info)
  end
end

---Toggle the lyrics section of the playback window
function M.toggle_lyrics()
  local enabled = lyrics.toggle()
  logger.debug('Lyrics %s', enabled and 'enabled' or 'disabled')
  if M.playback_window and M.playback_window.is_showing then
    M.update_playback_window(manager.get_playback_info())
  end
end

---Toggle the playback window on/off
function M.toggle_window()
  if M.playback_window and M.playback_window.is_showing then
    logger.debug 'Hiding playback window'
    reset_lyrics_state()
    M.playback_window:close()
    last_track_id = nil
    last_title = nil
    cached_links = nil

    if manager.is_session_active() then
      logger.debug 'Stopping session playback'
      manager.stop_session()
    end
    return
  end

  -- Authenticate with Spotify before starting
  if not spotify.authenticate() then
    return
  end

  logger.debug 'Showing playback window'

  local lines = { 'Loading Playback Information...' }
  local width = config.get().playback_width
  local height = #lines + 2
  local position = config.get().playback_pos
  local title = ' Spotify '

  M.playback_window = Window:new(title, lines, width, height, position)
  vim.api.nvim_set_hl(0, 'SMMTrackLink', { fg = '#1ED760', underdotted = true })
  vim.api.nvim_set_hl(0, 'SMMLyricsCurrent', { bold = true, default = true })
  vim.api.nvim_set_hl(0, 'SMMLyricsWord', { fg = '#1ED760', bold = true, default = true })
  vim.api.nvim_set_hl(0, 'SMMLyricsDim', { link = 'Comment', default = true })

  logger.debug 'Starting playback session'
  manager.start_session()
end

---Pause current playback
function M.pause()
  if not manager.is_session_active() then
    logger.error 'Playback session is not active. Unable to pause'
    return
  end

  manager.pause()
end

---Resume current playback at last position
function M.resume()
  if not manager.is_session_active() then
    logger.error 'Playback session is not active. Unable to resume'
    return
  end

  local playback_info = manager.get_playback_info()
  if playback_info and playback_info.playing then
    logger.info 'Track is already playing'
    return
  end

  --- Resume at current position (manager handles logic)
  manager.play()
end

---Play specific context
---@param context_uri string Spotify URI (track, album, playlist, artist)
---@param offset integer|nil Track offset for albums/playlists (default: 0)
---@param position_ms integer|nil Position to start playing from (default: 0)
function M.play(context_uri, offset, position_ms)
  if not manager.is_session_active() then
    logger.error 'Playback session not active. Unable to play'
    return
  end

  if context_uri:match '^spotify:artist' then
    offset = nil
  end

  manager.play(context_uri, offset, position_ms or 0)
end

---Force sync with Spotify servers
function M.sync()
  if not manager.is_session_active() then
    logger.error 'Playback session not active. Unable to sync'
    return
  end

  manager.sync()
end

---Skip to the next song
function M.next()
  if not manager.is_session_active() then
    logger.error 'Playback session not active. Unable to skip'
    return
  end

  manager.next()
end

---Skip to the previous song
function M.previous()
  if not manager.is_session_active() then
    logger.error 'Playback session not active. Unable to skip'
    return
  end

  manager.previous()
end

---Transfer playback to another device
function M.transfer_playback()
  if not manager.is_session_active() then
    logger.error 'Playback session not active. Unable to transfer session'
  end

  manager.transfer_playback()
end

---Get current playback information (read-only)
---@return SMM_PlaybackInfo|nil
function M.get_playback_info()
  return manager.get_playback_info()
end

---Check if playback session is active
---@return boolean
function M.is_active()
  return manager.is_session_active()
end

---Change shuffle state
function M.change_shuffle_state()
  if not manager.is_session_active() then
    logger.error 'Playback session is not active. Unable to change shuffle state'
    return
  end

  manager.change_shuffle_state()
end

---Change repeat state
---@param state 'off' | 'track' | 'context'
function M.change_repeat_state(state)
  if not manager.is_session_active() then
    logger.error 'Playback session is not active. Unable to change repeat state'
    return
  end

  manager.change_repeat_state(state)
end

---Search for and play media
function M.media_search(search_type, query)
  if not manager.is_session_active() then
    logger.error 'Playback session is not active. Please start a session before controlling from SMM.nvim'
    return
  end

  manager.search_media(query, search_type)
end

---like the current song
function M.like_current_song()
  if not manager.is_session_active() then
    logger.error 'Unable to like current song. There is no session active'
    return
  end

  manager.add_song_to_liked_songs()
end

---unlike the current song
function M.unlike_current_song()
  if not manager.is_session_active() then
    logger.error 'Unable to like current song. There is no session active'
    return
  end

  manager.remove_song_from_liked_songs()
end

return M
