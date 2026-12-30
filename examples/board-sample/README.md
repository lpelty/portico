# A stand-in scheduled job

Portico schedules nothing and runs nothing. The Board's "Scheduled" list and
its cards for work outside a conversation (v0.38) show what the deployment's
own scheduler tells the gateway. `run.sh` is the smallest such job: it puts
three made-up jobs on the schedule, then is one run of the first, from start
to end, with one question for the person on the way. It is a sample to build
and test against; a deployment's scheduler does the same around its real
work.

## Try it

With the app open and the Board on:

```sh
examples/board-sample/run.sh
```

- "Scheduled" lists Weekly metrics and Tidy the downloads folder. Inbox
  triage is not there: it is running, so it is a card.
- The card says "Reading 40 messages", then "Sorting them into folders".
- Then it needs you: "Two messages look urgent. Draft replies?" Answer in a
  thread or in Main. The script prints what you answered and goes on.
- The card finishes as done, and Inbox triage is back under "Scheduled".

Run it again and press Stop on the card instead of answering: the card ends
as stopped. Run it once more and press Ctrl-C in the terminal: the card ends
as failed, "cut short before it finished".

With Portico closed the script still runs to its end and exits 0. Each call
says on one line that no gateway is running, and the question goes
unanswered. Opened while the script is running, Portico never heard the
run's start: the script goes on the same way, and that run has no card.

## The five calls

| Call | When | What the Board does |
|---|---|---|
| `board schedule FILE` | whenever the schedule changes | replaces the "Scheduled" list |
| `board run start RUN --pid … --name … --owner … [--job …]` | the run begins | a card, working; its job leaves the list |
| `board run line RUN "…"` | as often as is useful | the card's line |
| `board run ask RUN --title … [--detail …] [--option …]` | the run needs the person | the card needs you; the call waits and prints the answer |
| `board run end RUN done` or `failed --reason "…"` | just before the process exits | names the end; the card moves when the process is gone |

All of them are `portico-gateway board …`; `CONFIGURATION.md` ("Work outside
a conversation") has the exit codes and the rules, and `protocol/PROTOCOL.md`
the HTTP routes underneath, for a scheduler that would sooner post JSON.

## What a real job does differently

- **One id for each run.** The sample uses `sample-<pid>`. A scheduler has
  its own run ids; any text of letters, digits, `.`, `_` and `-` will do.
- **Names its own process.** A run is on the Board for as long as the
  process it named lives, and Stop signals that process. `--pid` is
  required: `run.sh` gives itself (`$$`, inside the script file). A job that
  is one long-lived program gives that program's pid. The process given is
  the one Stop ends. The gateway refuses a terminal's own shell (a login
  shell, or the process that leads a terminal's session) but cannot
  recognise every shell, so never give one somebody types into.
- **Reports the end from an exit trap.** A run that ends without a word is
  shown as failed, "ended without saying why". The trap in `run.sh` says why
  instead.
- **Handles Stop.** Stop sends SIGTERM, to the whole process group when the
  run's process leads one, and SIGKILL ten seconds later. `ask` exits 3 when
  the person pressed Stop while it waited. There is nothing to report then:
  the Board already shows the run as stopped.
- **Sends the schedule again** when a job's next time moves, with `next_run`
  (an ISO 8601 UTC time) so the list can say when ("Today 2:30 PM"), or
  `when` for the schedule in words.
