# Copyright 2026 mcopt-shade contributors. Apache-2.0.
# The step runner run.sh sources (README, "Running the suite"). Each line of run.sh that runs a program is
#   step [options] [NAME=value ...] command [arguments ...]
# and runs as the same line without `step` would: the assignments apply to that command alone. Options:
#   --alone          measures time: no other step of this run beside it
#   --long           started before the others when steps run side by side (the output order stays the same)
#   --quick "A=1 B=2"  extra assignments in the quick tier, after the line's own (so they win)
#   --full           not run in the quick tier
#   --quick-only     run in the quick tier only (in place of --full lines that it stands for)
#   --same-switches  gives the same result whatever GI_TRY is: run in the first pass of GI_PASSES only (README)
#   --sync           runs at once and returns its exit status, for control flow; never counts as a failed step
# GI_JOBS=1 without GI_KEEP_GOING runs each step at once in the foreground and stops at the first failure, exactly as
# run.sh did before. Otherwise each step's output also goes to $OUT/steps/<n>.log and is printed whole, in step order:
# with GI_JOBS above 1 the steps are gathered first, then run up to GI_JOBS at a time; with GI_KEEP_GOING=1 every step
# runs and a list of the failed ones ends the output (exit 1). Without it the first failed step, in step order, ends
# the run as before. GI_PASSES="0 105" runs the suite once for each GI_TRY value listed (0: test switches off), all
# passes' steps side by side; without it the suite runs once with GI_TRY as it is.
# Needs from run.sh: OUT, HERE, ROOT, QUICK and build().

STEPS=0
STEPS_LOGS="$OUT/steps"
STEPS_FAILED=""
STEPS_BUILT=""
STEPS_PASS=0 STEPS_PASS_ENV="" STEPS_PASS_LABEL=""
steps_now() { perl -MTime::HiRes=time -e 'printf "%.1f", time'; }
steps_cores=$(sysctl -n hw.perflevel0.physicalcpu 2> /dev/null || sysctl -n hw.ncpu 2> /dev/null || echo 4)
GI_JOBS="${GI_JOBS:-$((steps_cores / 2 > 6 ? 6 : steps_cores / 2 > 1 ? steps_cores / 2 : 1))}"
case "$GI_JOBS" in '' | *[!0-9]* | 0) echo "GI_JOBS must be a positive number" >&2; exit 2 ;; esac
if [ "$GI_JOBS" = 1 ] && [ -z "${GI_KEEP_GOING:-}" ]; then STEPS_MODE=exact
elif [ "$GI_JOBS" = 1 ]; then STEPS_MODE=keep
else STEPS_MODE=parallel; fi
if [ "$STEPS_MODE" != exact ]; then
    [ -d "$STEPS_LOGS" ] && python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$STEPS_LOGS"
    mkdir -p "$STEPS_LOGS"
    STEPS_START=$(steps_now)
    exec 3>&1 # step output always reaches the real output, whatever a caller redirects
fi

# NAME=value ... command arguments: the assignments for this command alone (called in a subshell)
steps_exec() {
    while :; do
        case "$1" in [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac
    done
    "$@"
}
steps_label() {
    printf '%s%s\n' "$STEPS_PASS_LABEL" "$*" | sed -e "s|$OUT/||g" -e "s|$ROOT/metal/src/main/resources/mcopt/shade|<shaders>|g" -e "s|$HERE/||g"
}

step() {
    alone='' long='' sync='' extra=''
    while :; do
        case "$1" in
            --alone) alone=1; shift ;;
            --long) long=1; shift ;;
            --sync) sync=1; shift ;;
            --quick) [ -n "$QUICK" ] && extra="$2"; shift 2 ;;
            --full) [ -n "$QUICK" ] && return 0; shift ;;
            --quick-only) [ -z "$QUICK" ] && return 0; shift ;;
            --same-switches) [ "$STEPS_PASS" -gt 1 ] && return 0; shift ;;
            *) break ;;
        esac
    done
    if [ -n "$extra" ]; then # the quick tier's assignments go after the line's own, before the command
        n=0
        for word in "$@"; do case "$word" in [A-Za-z_]*=*) n=$((n + 1)) ;; *) break ;; esac; done
        steps_args="" k=0
        [ "$n" = 0 ] && steps_args="$extra"
        for word in "$@"; do
            k=$((k + 1))
            steps_args="$steps_args \"\${$k}\""
            [ "$k" = "$n" ] && steps_args="$steps_args $extra"
        done
        eval "set -- $steps_args"
    fi
    if [ "$STEPS_MODE" = exact ]; then
        ( steps_exec "$@" )
        return
    fi
    STEPS=$((STEPS + 1))
    i=$STEPS
    steps_label "$@" > "$STEPS_LOGS/$i.label"
    if [ -n "$sync" ]; then
        s=$(steps_now)
        if ( steps_exec "$@" ) > "$STEPS_LOGS/$i.log" 2>&1 < /dev/null; then rc=0; else rc=$?; fi
        echo "0 $s $(steps_now) sync" > "$STEPS_LOGS/$i.rc"
        [ "$STEPS_MODE" = keep ] && cat "$STEPS_LOGS/$i.log"
        return $rc
    fi
    if [ "$STEPS_MODE" = keep ]; then
        echo "== [$i] $(cat "$STEPS_LOGS/$i.label")"
        s=$(steps_now)
        { if ( steps_exec "$@" ) 2>&1 < /dev/null; then rc=0; else rc=$?; fi; echo "$rc" > "$STEPS_LOGS/$i.status"; } | tee "$STEPS_LOGS/$i.log"
        rc=$(cat "$STEPS_LOGS/$i.status")
        echo "$rc $s $(steps_now)" > "$STEPS_LOGS/$i.rc"
        [ "$rc" = 0 ] || STEPS_FAILED="$STEPS_FAILED $i"
        return 0
    fi
    { # gathered: written as a script that steps_done starts later
        printf '%s\n' "$STEPS_PASS_ENV"
        printf 'steps_exec'
        for word in "$@"; do printf " '%s'" "$(printf '%s' "$word" | sed "s/'/'\\\\''/g")"; done
        printf '\n'
    } > "$STEPS_LOGS/$i.cmd"
    if [ -n "$alone" ]; then echo "$i" >> "$STEPS_LOGS/alone"
    elif [ -n "$long" ]; then echo "$i" >> "$STEPS_LOGS/long"
    else echo "$i" >> "$STEPS_LOGS/rest"; fi
}

# A line of text in step order (a plain echo would come before the gathered steps' output).
say() {
    if [ "$STEPS_MODE" = parallel ]; then
        STEPS=$((STEPS + 1))
        printf '%s\n' "$*" > "$STEPS_LOGS/$STEPS.log"
        echo "0 0 0 say" > "$STEPS_LOGS/$STEPS.rc"
    else
        printf '%s\n' "$*"
    fi
}

# The next pass of GI_PASSES (a GI_TRY value, 0 for none), or - for one pass with GI_TRY as it is.
steps_pass() {
    STEPS_PASS=$((STEPS_PASS + 1))
    case "$1" in
        -) return 0 ;;
        0) unset GI_TRY; STEPS_PASS_ENV="unset GI_TRY"; STEPS_PASS_LABEL="GI_TRY off: " ;;
        *[!0-9]*) echo "GI_PASSES lists GI_TRY values, such as \"0 105\"" >&2; exit 2 ;;
        *) export GI_TRY="$1"; STEPS_PASS_ENV="export GI_TRY=$1"; STEPS_PASS_LABEL="GI_TRY=$1: " ;;
    esac
    say "== pass $STEPS_PASS, ${STEPS_PASS_LABEL%: }"
}
steps_first_pass() { [ "$STEPS_PASS" -le 1 ]; }

# Side by side, run.sh builds its programs at once before the first step (exits 1 if one fails to build).
steps_build_all() {
    [ "$STEPS_MODE" = parallel ] || return 0
    pids=""
    for program in "$@"; do
        ( build "$program" > "$STEPS_LOGS/build-$program.log" 2>&1 && touch "$STEPS_LOGS/built-$program" ) &
        pids="$pids $!"
    done
    for pid in $pids; do wait "$pid" || true; done
    for program in "$@"; do
        cat "$STEPS_LOGS/build-$program.log"
        if [ ! -f "$STEPS_LOGS/built-$program" ]; then
            echo "FAIL build $program"
            exit 1
        fi
        STEPS_BUILT="$STEPS_BUILT $program"
    done
}
# Whether this run built the program already; if not, notes that the caller builds it now.
steps_built() {
    case " $STEPS_BUILT " in *" $1 "*) return 0 ;; esac
    STEPS_BUILT="$STEPS_BUILT $1"
    return 1
}

steps_running="" # "index:pid" of each started step not yet reaped
steps_printed=0
steps_stop=""    # without GI_KEEP_GOING, the lowest failed step known so far
steps_kill_tree() { # a process this run started and every process below it
    for child in $(pgrep -P "$1" 2> /dev/null); do steps_kill_tree "$child"; done
    kill -TERM "$1" 2> /dev/null || true
}
steps_kill() {   # every running step above $1, or all of them
    for entry in $steps_running; do
        [ -n "${1:-}" ] && [ "${entry%%:*}" -le "$1" ] && continue
        steps_kill_tree "${entry#*:}"
    done
}
steps_start() {
    (
        set +e
        s=$(steps_now)
        (. "$STEPS_LOGS/$1.cmd") > "$STEPS_LOGS/$1.log" 2>&1 < /dev/null
        rc=$?
        echo "$rc $s $(steps_now)" > "$STEPS_LOGS/$1.tmp"
        mv "$STEPS_LOGS/$1.tmp" "$STEPS_LOGS/$1.rc"
    ) &
    steps_running="$steps_running $1:$!"
}
steps_reap() {
    still=""
    for entry in $steps_running; do
        i=${entry%%:*}
        if [ -f "$STEPS_LOGS/$i.rc" ]; then
            wait "${entry#*:}" 2> /dev/null || true
            read rc rest < "$STEPS_LOGS/$i.rc"
            if [ "$rc" != 0 ] && [ -z "${GI_KEEP_GOING:-}" ] && { [ -z "$steps_stop" ] || [ "$i" -lt "$steps_stop" ]; }; then
                steps_stop=$i
            fi
        else
            still="$still $entry"
        fi
    done
    steps_running=$still
    if [ -n "$steps_stop" ]; then steps_kill "$steps_stop"; fi
    steps_print
}
steps_print() {
    while [ "$steps_printed" -lt "$STEPS" ] && [ -f "$STEPS_LOGS/$((steps_printed + 1)).rc" ]; do
        i=$((steps_printed + 1))
        read rc s e kind < "$STEPS_LOGS/$i.rc"
        if [ -z "$kind" ]; then
            printf '== [%d] %s (%s s)\n' "$i" "$(cat "$STEPS_LOGS/$i.label")" "$(perl -e "printf '%.1f', $e - $s")" >&3
        fi
        cat "$STEPS_LOGS/$i.log" >&3
        steps_printed=$i
        if [ "$rc" != 0 ]; then
            STEPS_FAILED="$STEPS_FAILED $i"
            if [ -z "${GI_KEEP_GOING:-}" ]; then
                steps_kill
                for entry in $steps_running; do wait "${entry#*:}" 2> /dev/null || true; done
                exit 1
            fi
        fi
    done
}
steps_count() { echo $#; }
steps_wait_below() { # until fewer than $1 steps run
    while [ "$(steps_count $steps_running)" -ge "$1" ]; do
        sleep 0.2
        steps_reap
    done
}
steps_launch() { # the listed steps, $1 at a time (own variable names: the functions it calls set i)
    steps_width=$1
    shift
    for steps_next in "$@"; do
        [ -n "$steps_stop" ] && [ "$steps_next" -gt "$steps_stop" ] && continue
        steps_wait_below "$steps_width"
        [ -n "$steps_stop" ] && [ "$steps_next" -gt "$steps_stop" ] && continue
        steps_start "$steps_next"
    done
}

# The end of run.sh: runs what was gathered, prints what is left and lists the failed steps.
steps_done() {
    if [ "$STEPS_MODE" = parallel ]; then
        trap 'steps_kill; exit 130' INT TERM
        steps_launch 1 $(cat "$STEPS_LOGS/alone" 2> /dev/null || true)
        steps_wait_below 1
        steps_launch "$GI_JOBS" $(cat "$STEPS_LOGS/long" "$STEPS_LOGS/rest" 2> /dev/null || true)
        steps_wait_below 1
        steps_print
        trap - INT TERM
    fi
    [ "$STEPS_MODE" = exact ] && return 0
    count=0
    for i in $STEPS_FAILED; do count=$((count + 1)); done
    printf '== %d steps in %s s with GI_JOBS=%s, %d failed\n' "$STEPS" "$(perl -e "printf '%.0f', $(steps_now) - $STEPS_START")" "$GI_JOBS" "$count"
    [ "$count" = 0 ] && return 0
    echo "FAILED STEPS:"
    for i in $STEPS_FAILED; do
        read rc rest < "$STEPS_LOGS/$i.rc"
        echo "  [$i] exit $rc: $(cat "$STEPS_LOGS/$i.label")"
        grep '^FAIL' "$STEPS_LOGS/$i.log" | sed 's/^/      /' || true
    done
    exit 1
}
