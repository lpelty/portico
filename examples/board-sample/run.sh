#!/bin/sh
# A stand-in scheduled job (v0.38): one run on Portico's Board, start to end.
#
# It puts three made-up jobs under "Scheduled", starts a run of the first,
# says twice what it is doing, asks the person one question and waits for
# the answer, then ends done. Ended any other way it reports itself failed
# first. A deployment's own scheduler does the same five things around its
# real work; README.md beside this file says what each is for.
#
#   PORTICO_GATEWAY_CLI   the command to call (default: this checkout's bin/portico-gateway)
#   BOARD_SAMPLE_RUN      the run's id (default: sample-<this script's pid>)
#   BOARD_SAMPLE_PAUSE    seconds of pretend work between steps (default 3)
set -u

here=$(cd "$(dirname "$0")" && pwd)
run=${BOARD_SAMPLE_RUN:-sample-$$}
pause=${BOARD_SAMPLE_PAUSE:-3}

board() {
  if [ -n "${PORTICO_GATEWAY_CLI:-}" ]; then
    $PORTICO_GATEWAY_CLI board "$@"
  else
    "$here/../../bin/portico-gateway" board "$@"
  fi
}

# However this script ends, the Board hears how: "done" below, or "failed" here.
ended=""
finish() {
  [ -n "$ended" ] || board run end "$run" failed --reason "cut short before it finished"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

# 1. The schedule: what waits to run. Sent whole each time; it replaces the list shown.
board schedule - <<JOBS
{"jobs": [
  {"id": "sample-inbox", "name": "Inbox triage", "owner": "Mail agent", "when": "Weekdays 7:00 AM"},
  {"id": "sample-metrics", "name": "Weekly metrics", "owner": "Metrics agent", "when": "Mondays 9:00 AM"},
  {"id": "sample-tidy", "name": "Tidy the downloads folder", "owner": "Main", "when": "Every night"}
]}
JOBS

# 2. The run begins. The process named is the one that lives for the whole run: this script.
board run start "$run" --name "Inbox triage" --owner "Mail agent" --job sample-inbox --pid $$ \
  --line "Reading 40 messages"
sleep "$pause"

# 3. What it is doing now.
board run line "$run" "Sorting them into folders"
sleep "$pause"

# 4. A question for the person. This waits; the answer is printed.
answer=$(board run ask "$run" --title "Two messages look urgent. Draft replies?" \
  --detail "One is from the landlord, one from the school. Drafts wait for you; nothing is sent." \
  --option "Draft both" --option "Leave them")
status=$?
case $status in
  0) echo "the person answered: $answer" ;;
  3) ended=stopped; exit 0 ;;                  # the person pressed Stop: the Board already says so
  6) echo "no gateway to ask, or one that never heard this run begin; going on without an answer" ;;
  *) exit 1 ;;                                 # timed out, or the question is gone: finish reports failed
esac
board run line "$run" "Finishing up"
sleep "$pause"

# 5. How it ends, said just before it exits. The card moves when this process is gone.
board run end "$run" done
ended=done
