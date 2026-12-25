#compdef delctl deltactl
# Zsh completion for delctl.

_delctl() {
  local -a commands
  commands=(
    'outputs:Connected outputs and their geometry'
    'workspaces:Every workspace that exists'
    'windows:Every window delta knows about'
    'layers:Inferred bar/exclusion margins per output'
    'focused:The focused window, if any'
    "version:delta's version"
    'stats:Manage/render timings and counters'
    'watch:Follow state changes until interrupted'
    'notice:Show a short message on the focused window'
    'action:Run a keybinding action'
  )

  _arguments -C \
    '--json[Print delta'"'"'s reply verbatim]' \
    '(-h --help)'{-h,--help}'[Print usage]' \
    '--reset[Zero the stats counters after printing]' \
    '1: :->command'

  case "$state" in
  command)
    _describe -t commands 'delctl command' commands
    ;;
  esac
}
