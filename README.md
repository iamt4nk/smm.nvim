# Spotify Music Manager - Neovim

> [!CAUTION]  
> Currently the Spotify API does not allow free users to make any changes to playback. If you are a free user. Then please note you will still be able to view playback. But you will be unable to make any playback changes directly via the app. Unfortunately, there is nothing I can do about that.

SMM.nvim is a simple, minimal implementation for Spotify that allows users (currently) to view and control their current Spotify playback. This plugin does NOT stream any music itself, but rather it controls the current spotify player (regardless of device).

Spotify Apps that use the [Spotify Web API](https://developer.spotify.com/documentation/web-api) do not allow you to specify a webhook. This pretty much means that the only thing we can do on the plugin is send requests every so often to sync with the servers.

![SMM Demo](./assets/smm_new_demo.gif)

### Installation:

Very first step is creating a developer app with Spotify.
1. Follow the steps in the [Spotify Documentation](https://developer.spotify.com/documentation/web-api) to create your own App.  
1. Don't forget to add your account to the list of users in the "User Management" tab.  

After this is created, then you can continue with installing the plugin on Neovim.

#### Configuration
The following are the default configurations. The only required ones are the `spotify.auth` configurations:  

- LazyVim:  
```lua
{
   'iamt4nk/smm.nvim',
   dependencies = {
     'nvim-lua/plenary.nvim',
     'nvim-telescope/telescope.nvim',
   },
   config = {
      premium = true,
      icons = true,                       -- Whether to use nerdfonts
      
      -- debug = true,                    -- These can be used in case there are any issues and you need to debug.
      -- file = '/tmp/smm_debug.log'

      playback = {
         timer_update_interval = 250,     -- How often the timer itself is  updated in ms
         timer_sync_interval = 5000,      -- How often sync requests are sent to the server in ms
         playback_pos = 'BottomRight',    -- Options { 'TopLeft', 'TopRight', 'BottomLeft', 'BottomRight' }
         playback_width = 40,             -- Width of the playback window
         progress_bar_width = 35,         -- Width of the progress bar
         song_links = true,               -- Show clickable links for track, album, and artist
         lyrics = {
            enabled = true,               -- Show synced lyrics (from lrclib.net) under the playback info
            offset_ms = 250,              -- Shift lyric timing; positive values show lyrics earlier
            word_highlight = true,        -- Highlight the word currently being sung
         },
      },

      spotify = {
         api_retry_max = 3,               -- The number of times to retry before failing out.
         api_retry_backoff = 2000,
         auth = {                         -- These are the only absolutely required configurations.
            client_id = '<your client id>',
            callback_url = 'http://127.0.0.1:54322/callback', -- Must match the redirect URI registered with Spotify
            callback_port = 54322,                           -- Must match the port in callback_url
         },
      },
   },
},
```
(Feel free to add a PR with instructions to install for your package manager.)

### Execution
To run this plugin for the first time run the command:
```
:Spotify
```

This will initiate an OAuth procedure, which, once completed will store a refresh token in your `$HOME/.local/state/nvim/spotify` directory, as well as store an api access token in memory.

Afterwards, it will also bring up the playback window with which you can view playback. You can run the same command again to git rid of the playback window.

#### Commands
There are a few other commands you can currently run if you are a Spotify Premium User:
- `:Spotify auth`: Re-authorizes with the Spotify app in case there are issues
- `:Spotify pause`: Pauses current song  
- `:Spotify resume`: Resumes current song  
- `:Spotify play (artist|album|song|playlist) <query>`: Searches for the query and then starts playback from the selection.
- `:Spotify play liked`: Play songs from the list of the users liked songs.
- `:Spotify like_song`: Add the current song to list of liked songs.
- `:Spotify unlike_song`: Remove the current song from the list of liked songs.
- `:Spotify select device`: Changes the device spotify is currently playing on.
- `:Spotify next`: Skip to the next song (if available)
- `:Spotify prev`: Go to the previous song (if available)
- `:Spotify shuffle`: Toggle the shuffle state. (This adds a "S" to the playback window title)
- `:Spotify repeat [track|off]`: Changes the repeat state. No argument after repeat will repeat the entire context (album, artist, playlist, etc.)
- `:Spotify lyrics`: Toggle the lyrics section of the playback window (also available to free accounts).
- `:Spotify lyrics offset [+N|-N|N|reset]`: Show or calibrate the lyrics timing for the current device, in ms (positive shows lyrics earlier).

#### Lyrics
Synced lyrics are fetched from [LRCLIB](https://lrclib.net) and shown under the playback info as three lines: the previous line, the current line and the next line. The word currently being sung is highlighted.

LRCLIB lyrics are usually timed per line, so word timings are estimated: each song's singing pace is measured from how closely its lines follow each other, and each line's words are spread over that pace (weighted by word length). Lyrics with word-level timestamps (enhanced LRC) use the exact timings.

The highlight is driven by a one-shot timer set for the exact moment the next word starts, so it does not depend on `timer_update_interval`.

The position Spotify reports trails the audio a little, and every device adds its own output latency (Bluetooth headphones add a lot), so lyrics are shown `offset_ms` (default 250 ms) early. To calibrate, play a song and nudge it until the lines change on the beat:
```
:Spotify lyrics offset +100
:Spotify lyrics offset -50
```
The calibrated value is saved per Spotify device (in `stdpath('state')/spotify/lyrics_offsets.json`) and takes precedence over `offset_ms`; `:Spotify lyrics offset reset` goes back to the configured value.

The highlight groups can be overridden:
- `SMMLyricsWord`: the current word (default: Spotify green, bold)
- `SMMLyricsCurrent`: the rest of the current line (default: bold)
- `SMMLyricsDim`: the previous/next lines and status messages (default: links to `Comment`)


> [!NOTE]
> The Spotify API will allow you to select a specific device as long as the Spotify app is open on that device. If it is not then you will not be able to select anything.
