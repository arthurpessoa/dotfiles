# shellcheck shell=bash
#
# Tells WezTerm which directory this shell is in, so a new pane or tab opens
# there (see wezterm/modules/keys.lua). It is the only way WezTerm can know it
# inside WSL: Linux processes are invisible to Windows, so without this a new
# pane only learns the Windows directory wsl.exe was started from.
#
# Source it from ~/.bashrc or ~/.zshrc:
#
#   source ~/.dotfiles/shell/wezterm.sh
#
# (from WSL, with the repository cloned on Windows, that is
#  /mnt/c/Users/<you>/.dotfiles/shell/wezterm.sh)
#
# The directory goes out as an OSC 7 sequence before each prompt. Only the
# three characters a URL path cannot carry as-is are escaped: % (it would read
# as an escape), # and ? (they would end the path). WezTerm's URL parser
# encodes spaces and non-ASCII on its own.

__wezterm_osc7() {
  local dir="$PWD"
  dir="${dir//\%/%25}"
  dir="${dir//\#/%23}"
  dir="${dir//\?/%3F}"
  printf '\033]7;file://%s%s\033\\' "${HOSTNAME:-${HOST:-}}" "$dir"
}

if [ -n "${ZSH_VERSION:-}" ]; then
  autoload -Uz add-zsh-hook
  add-zsh-hook precmd __wezterm_osc7
elif [ -n "${BASH_VERSION:-}" ]; then
  case ";${PROMPT_COMMAND:-};" in
    *";__wezterm_osc7;"*) ;;
    *) PROMPT_COMMAND="__wezterm_osc7${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
  esac
fi
