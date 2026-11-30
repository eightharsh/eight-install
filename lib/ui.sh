# shellcheck shell=bash
# The screens: palette, logo, layout, gum widgets and the progress checklist.

# Text colors by the console's palette index, which ui_palette sets to
# eight's: 0 canvas, 1 error, 2 success, 3 warning, 6 focus, 7 text, 8 muted.
c_text=$'\e[37m' c_muted=$'\e[90m' c_focus=$'\e[36m' c_ok=$'\e[32m'
c_warn=$'\e[33m' c_error=$'\e[31m' bold=$'\e[1m' reset=$'\e[0m'

# eight's colors for the Linux console; terminals over SSH keep their own.
ui_palette() {
    [[ ${TERM:-} == linux ]] || return 0
    local i colors=(101316 f5978c 9dcda7 ebc46f 91c9df b8b0d2 8ab3b2 ebe9e0
        686f75 f5978c 9dcda7 ebc46f 91c9df b8b0d2 8ab3b2 ffffff)
    for i in "${!colors[@]}"; do printf '\e]P%X%s' "$i" "${colors[i]}" >/dev/tty; done
}

# The terminal's size, and the layout that follows from it. Called again
# when the terminal is resized.
ui_measure() {
    local size
    size=$(stty size </dev/tty 2>/dev/null || true)
    rows=${size%% *} cols=${size##* }
    # Serial consoles can report no size at all.
    [[ $rows =~ ^[0-9]+$ && $cols =~ ^[0-9]+$ ]] || { rows=25 cols=80; }
    ((cols >= 40)) || cols=80
    ((rows >= 15)) || rows=25
    if ((rows >= 40 && cols >= 60)); then big_logo=1; else big_logo=0; fi
    logo_w=$(logo | awk '{ if (length > w) w = length } END { print w }')
    logo_h=$(logo | wc -l)
    # Everything lines up with the logo's left edge.
    pad=$(((cols - logo_w) / 2))
    ((pad < 2)) && pad=2
    # Room above the logo on tall screens, as on a boot splash.
    top=$((rows >= 40 ? rows / 8 : 1))
    local padding="0 0 0 $pad"
    export GUM_INPUT_PADDING=$padding GUM_CHOOSE_PADDING=$padding GUM_FILTER_PADDING=$padding
    export GUM_CONFIRM_PADDING=$padding
}

# gum, from the ISO's repositories, and its colors by palette index.
ui_setup() {
    ui_palette
    printf '\e[2J\e[H\n  %s\n' "${c_focus}eight-install${reset} ${c_muted}preparing the installer${reset}" >/dev/tty
    if ! command -v gum >/dev/null; then
        run pacman -Sy --noconfirm --needed gum || fail 'Could not install gum on the ISO; check the network.'
    fi
    export GUM_INPUT_PROMPT_FOREGROUND=6 GUM_INPUT_CURSOR_FOREGROUND=7
    export GUM_INPUT_PLACEHOLDER_FOREGROUND=8 GUM_INPUT_HEADER_FOREGROUND=7
    export GUM_CHOOSE_CURSOR_FOREGROUND=6 GUM_CHOOSE_HEADER_FOREGROUND=7
    export GUM_CHOOSE_ITEM_FOREGROUND=7 GUM_CHOOSE_SELECTED_FOREGROUND=6
    export GUM_FILTER_PROMPT_FOREGROUND=6 GUM_FILTER_INDICATOR_FOREGROUND=6
    export GUM_FILTER_MATCH_FOREGROUND=6 GUM_FILTER_HEADER_FOREGROUND=7
    export GUM_FILTER_TEXT_FOREGROUND=7 GUM_FILTER_PLACEHOLDER_FOREGROUND=8
    export GUM_CONFIRM_PROMPT_FOREGROUND=7 GUM_CONFIRM_SELECTED_FOREGROUND=0
    export GUM_CONFIRM_SELECTED_BACKGROUND=6 GUM_CONFIRM_UNSELECTED_FOREGROUND=7
    export GUM_CONFIRM_UNSELECTED_BACKGROUND=0
    ui_measure
    trap 'ui_measure; if ((in_progress)); then progress_draw; fi' WINCH
}

# The "eight" logo by eightharsh: lowercase pixel letters. The big one is the
# small one at twice the size; small consoles get the small one.
logo_big() {
    cat <<'EOF'
            ██              ██
                            ██          ██
  ████    ████      ██████  ██████    ██████
██    ██    ██    ██    ██  ██    ██    ██
████████    ██    ██    ██  ██    ██    ██
██          ██    ██    ██  ██    ██    ██
  ██████  ██████    ██████  ██    ██    ████
                        ██
                  ████████

EOF
}
logo_small() {
    cat <<'EOF'
      ▀       █     ▄
▄▀▀▄ ▀█  ▄▀▀█ █▀▀▄ ▀█▀
█▀▀▀  █  █  █ █  █  █
 ▀▀▀ ▀▀▀  ▀▀█ ▀  ▀  ▀▀
         ▀▀▀▀
EOF
}
logo() { if ((${big_logo:-1})); then logo_big; else logo_small; fi; }

# A line indented to the logo's left edge.
say() { printf '%*s%s\n' "$pad" '' "$1" >/dev/tty; }
blank() { printf '\n' >/dev/tty; }

# A fresh screen: the logo, the byline, and where in the install this is.
# Every screen has the same top + logo + 6 lines above its body.
screen() {
    local title=$1 step=${2-} line
    printf '\e[2J\e[H' >/dev/tty
    printf '\n%.0s' $(seq "$top") >/dev/tty
    while IFS= read -r line; do say "$c_focus$line$reset"; done < <(logo)
    blank
    printf '%*s%s\n' $((pad + (logo_w - 13) / 2)) '' "${c_muted}by eightharsh${reset}" >/dev/tty
    blank
    if [[ -n $step ]]; then
        say "${c_muted}step $step of $total_steps${reset}  ${bold}$title${reset}"
    else
        say "${bold}$title${reset}"
    fi
    blank
    body_row=$((top + logo_h + 6))
    if [[ -n ${notice:-} ]]; then
        say "$c_warn■$reset $notice"
        blank
        notice=
    fi
}

text_width() { local w=$((cols - pad - 2)); ((w > 72)) && w=72; printf '%d' "$w"; }

# Indented, wrapped explanation under a step's title.
explain() {
    fold -s -w "$(text_width)" <<<"$1" | while IFS= read -r line; do say "$c_muted$line$reset"; done
    blank
}

# gum widgets read the terminal, so `curl ... | bash` works as well.
ask() {  # ask PLACEHOLDER [VALUE]
    gum input --prompt '> ' --placeholder "$1" --value "${2-}" --width $((cols - pad - 4)) </dev/tty
}
ask_secret() {
    gum input --password --prompt '> ' --placeholder "$1" --width $((cols - pad - 4)) </dev/tty
}
choose() {  # choose ITEM...
    gum choose --cursor '► ' --header '' --height 12 "$@" </dev/tty
}
filter() {  # filter VALUE, items on stdin
    gum filter --value "$1" --prompt '> ' --indicator '►' --header '' --height 12 --width $((cols - pad - 4))
}
yes_no() {  # yes_no QUESTION DEFAULT(true|false)
    gum confirm --default="$2" --affirmative Yes --negative No "$1" </dev/tty
}
stopped() { fail 'Stopped; nothing was changed.'; }

# Ask for a secret twice, at least min_secret long and, when given, not
# equal to another one; mismatches start the step's screen again. The result
# is left in $secret for the caller to move and forget.
new_secret() {  # new_secret TITLE STEP TEXT [DIFFERENT_FROM]
    local first again
    while :; do
        screen "$1" "$2"
        explain "$3"
        first=$(ask_secret "$min_secret characters or more") || stopped
        if ((${#first} < min_secret)); then notice='Too short; use 8 characters or more.'; continue; fi
        if [[ -n ${4-} && $first == "$4" ]]; then notice='It must differ from the user password.'; continue; fi
        say "${c_muted}again, to be sure${reset}"
        again=$(ask_secret 'the same again') || stopped
        if [[ $again == "$first" ]]; then
            secret=$first
            forget first again
            return
        fi
        notice='The two entries differ.'
    done
}

# A sharp-cornered box of lines. Widths are measured without color codes,
# which sed strips.
# shellcheck disable=SC2001
box() {  # box BORDER_COLOR LINE...
    local color=$1 width=0 line plain
    shift
    for line in "$@"; do
        plain=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$line")
        ((${#plain} > width)) && width=${#plain}
    done
    say "$color┌$(printf '─%.0s' $(seq $((width + 4))))┐$reset"
    for line in "$@"; do
        plain=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$line")
        say "$color│$reset  $line$(printf '%*s' $((width - ${#plain})) '')  $color│$reset"
    done
    say "$color└$(printf '─%.0s' $(seq $((width + 4))))┘$reset"
}

# A summary line: the label grey, the value in the text color.
row() { printf '%s%-10s%s %s' "$c_muted" "$1" "$reset" "$2"; }

# ---------------------------------------------------------------- progress

# The install as a checklist: pending steps dim, the running one pulsing with
# the log's last line under the list, finished ones marked. Each step runs in
# this shell, so the variables it sets stay set; its output goes to the log.
# step_state holds pending, running, done or failed for each step.
in_progress=0
spinner_pid=
current_step=
progress_start() {
    local i
    step_state=()
    for i in "${!steps[@]}"; do step_state[i]=pending; done
    in_progress=1
    progress_draw
}
progress_draw() {
    local i mark color
    printf '\e[?25l' >/dev/tty
    screen 'Installing'
    for i in "${!steps[@]}"; do
        case ${step_state[i]} in
            done) mark="$c_ok■$reset" color=$c_text ;;
            failed) mark="$c_error■$reset" color=$c_text ;;
            running) mark="$c_focus█$reset" color="$bold" ;;
            *) mark="$c_muted·$reset" color=$c_muted ;;
        esac
        say "$mark  $color${steps[i]}$reset"
    done
    blank
}
progress_mark() {  # progress_mark INDEX STATE
    local color=$c_ok
    step_state[$1]=$2
    [[ $2 == failed ]] && color=$c_error
    printf '\e[%d;1H\e[2K%*s%s■%s  %s' "$((body_row + $1))" "$pad" '' "$color" "$reset" "${steps[$1]}" >/dev/tty
    printf '\e[%d;1H\e[2K' "$((body_row + ${#steps[@]} + 1))" >/dev/tty
}
task() {  # task INDEX FUNCTION
    local index=$1 title=${steps[$1]}
    current_step=$index
    step_state[index]=running
    (
        # Killed at any moment when the step ends, maybe mid-pipeline: that
        # is not an installer error, so none of its error handling applies.
        trap - ERR
        set +eE
        frames=(░ ▒ ▓ █ ▓ ▒) i=0 width=$((cols - pad - 4 < 76 ? cols - pad - 4 : 76))
        while :; do
            line=$(tail -n 1 "$log" 2>/dev/null | tr -d '\r' | cut -c1-"$width")
            printf '\e7\e[%d;%dH%s%s%s  %s%s%s\e[%d;1H\e[2K%*s%s%s\e8' \
                "$((body_row + index))" "$((pad + 1))" "$c_focus" "${frames[i % 6]}" "$reset" "$bold" "$title" "$reset" \
                "$((body_row + ${#steps[@]} + 1))" "$pad" '' "$c_muted$line" "$reset" >/dev/tty
            i=$((i + 1))
            sleep 0.12
        done
    ) &
    spinner_pid=$!
    "$2" >>"$log" 2>&1
    kill "$spinner_pid" 2>/dev/null
    wait "$spinner_pid" 2>/dev/null || true
    spinner_pid=
    step_state[index]='done'
    # A step can reset the console (its colours or its size): paint it again.
    ui_palette
    ui_measure
    progress_draw
    current_step=
}

# Always: stop the spinner and give the terminal back. After a failure or
# Ctrl+C: mark the step, show the log's end, and undo what this run mounted
# or opened.
on_exit() {  # on_exit [STATUS], called from an EXIT trap
    local status=${1:-$?}
    if [[ -n $spinner_pid ]]; then kill "$spinner_pid" 2>/dev/null || true; fi
    if ((status != 0)); then
        if [[ -n $current_step ]]; then
            progress_mark "$current_step" failed
            printf '\e[%d;1H\e[J\n' "$((body_row + ${#steps[@]} + 1))" >/dev/tty
            say "${c_error}This step failed.${reset} The end of $log:"
            blank
            tail -n 12 "$log" | cut -c1-$((cols - pad - 2)) | while IFS= read -r line; do say "$c_muted$line$reset"; done
            blank
        fi
        cleanup_resources
        if ((${disk_touched:-0})); then
            say "${c_warn}■${reset} $disk was partly written and needs a new install; nothing else was changed."
        fi
    fi
    printf '\e[0m\e[?25h' >/dev/tty 2>/dev/null || true
}
