# A stand-in spend source

Portico meters nothing. The figure in the sidebar's footer (Settings ›
General › Spend) is whatever the deployment's own spend source last handed
the gateway. `post_spend.py` is the smallest such source: it posts one
fixed, made-up summary, so the figure, the breakdown and the threshold
colours can be seen with no real source. It is a sample to build and test
against; a deployment replaces it with its own.

## Try it

With a gateway running (the app open is enough) and Spend turned on:

```sh
python3 examples/spend-sample/post_spend.py          # the footer shows $350.20
python3 examples/spend-sample/post_spend.py --read   # the app's switch and the last accepted body
```

The script finds the gateway the way any producer does: the state folder is
`$PORTICO_HOME`, or `~/.portico`; `ledger.json` there has the host and port,
and `token` the per-launch token, sent as `Authorization: Bearer <token>`.
Before anything is posted the footer shows a dash; the gateway keeps the
summary in memory only, so it shows a dash again after a restart until the
source posts.

To see the colours, change `total` in the script past a threshold (2200,
then 5000) and post again.

## What a real source does

The body and the answers are in `protocol/PROTOCOL.md` under `spend.summary`
(`POST /v1/spend`, `GET /v1/spend`). A deployment's source:

- **Meters outside Portico.** Claude Code can export its own telemetry over
  OpenTelemetry: cost and token counts per model, for every session on the
  machine, in the terminal as well as in the app. A receiver for it runs
  whether or not the app is open, so nothing used while Portico is closed
  is missed.
- **Stores and prices.** It keeps its own record, decides where a month and
  a day begin, applies the organisation's prices and thresholds, and writes
  the one-line `note` saying what the prices are. Portico does no
  arithmetic on what it is handed.
- **Posts the month so far.** After each change, and at least once a minute
  while a gateway is up: the gateway holds only the last accepted body, in
  memory, and a gateway that has just started has none. With no gateway
  running there is nothing to post to; try again later.
- **May read the switch.** `GET /v1/spend` says whether the person has Spend
  turned on. A source can use it to decide whether to bother; the gateway
  accepts a post either way.
