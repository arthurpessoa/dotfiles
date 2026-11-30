local M = {}

function M.apply(config, plugins, platform)
  plugins.kanagawa.apply_to_config(config)

  -- Renderer. WebGpu is already the default on this build, but it is named here
  -- so the power preference below is obviously attached to something.
  --
  -- webgpu_power_preference defaults to "LowPower", which on a machine with both
  -- a discrete and an integrated adapter means WezTerm picks the integrated one
  -- and leaves the discrete card idle. That default is right for a laptop on
  -- battery and wrong for a desktop, so it is a per-machine answer: local.lua
  -- overrides it back to "LowPower" where that is the better trade.
  config.front_end = "WebGpu"
  config.webgpu_power_preference = "HighPerformance"

  -- The cap on frames WezTerm will draw, not a target it tries to reach; it
  -- only spends this when something is actually changing. Raising it past the
  -- default 60 buys lower latency between a keystroke and its glyph.
  config.max_fps = 120

  config.font = require("wezterm").font("JetBrainsMono Nerd Font")
  config.font_size = 12.5

  -- Opaque. Anything below 1.0 makes every frame an alpha blend of the whole
  -- window against whatever is behind it, which is a cost paid continuously for
  -- a 3% effect nobody was looking at.
  config.window_background_opacity = 1.0
  config.window_padding = { left = 8, right = 8, top = 8, bottom = 8 }
  config.window_decorations = "RESIZE"

  if platform.backdrop then
    config[platform.backdrop.key] = platform.backdrop.value
  end

  config.inactive_pane_hsb = { saturation = 0.85, brightness = 0.75 }
  config.default_cursor_style = "BlinkingBar"

  -- An eased blink is not a cursor effect, it is a whole-window repaint at
  -- animation_fps for as long as the window is open: WezTerm has to redraw to
  -- show each intermediate opacity, and it does not know that only one cell
  -- changed. "Constant" makes the blink a two-state toggle on cursor_blink_rate,
  -- which needs a frame at the switch and nothing in between, so animation_fps
  -- can drop to 1 and the idle repaint loop stops entirely.
  config.cursor_blink_ease_in = "Constant"
  config.cursor_blink_ease_out = "Constant"
  config.cursor_blink_rate = 600
  config.animation_fps = 1

  -- Per pane, and a workspace of agent panes is a lot of panes: at 100000 this
  -- was most of the ~1GB the GUI process was holding. It is also what agent-deck
  -- reads from on every poll. 10000 is still a long session's worth of output,
  -- and anything genuinely worth keeping gets piped to a file rather than
  -- scrolled to. It went 20000 -> 10000 for the same reason it left 100000:
  -- the cost is paid once per pane, and agent workspaces hold many of them.
  config.scrollback_lines = 10000
  config.audible_bell = "Disabled"
  config.default_prog = platform.default_prog

  config.window_frame = {
    font = require("wezterm").font("JetBrainsMono Nerd Font", { weight = "Bold" }),
    font_size = 11.5,
  }

  -- Placement is WezTerm's, not tabline's, and tabline sets use_fancy_tab_bar
  -- itself, so this must run after tabline.apply_to_config.
  config.enable_tab_bar = true
  config.use_fancy_tab_bar = false
  config.hide_tab_bar_if_only_one_tab = false
  config.tab_bar_at_bottom = true

  -- Everything the bar does runs on this clock, on the GUI thread, so the tick
  -- rate is an input-latency setting as much as a refresh rate. 120ms was
  -- chosen to match the spinner's eight frames a second; at 250 the spinner
  -- takes every other frame, which still reads as motion, and the window keeps
  -- twice as much of the thread for drawing and keystrokes.
  --
  -- 500 now, for the same reason again. The spinner is the only thing on this
  -- clock that wanted it fast, and it takes every fourth frame here, which still
  -- reads as rotation. Everything else the tick drives has since been moved onto
  -- its own slower clock -- process resolution caches for 3s, agent-deck polls
  -- at 5s, the load sample at 30s -- so most ticks now do nothing but read
  -- already-computed values, and halving how often they run halves what is left.
  config.status_update_interval = 500
end

return M
