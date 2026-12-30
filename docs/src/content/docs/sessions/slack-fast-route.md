---
title: The Slack fast route
description: How a fast model can deliver a Slack thread reply straight to the session it is for, while the router checks the choice — and how misroutes are counted.
sidebar:
  order: 6
---

Every Slack message a router trigger fires on starts a fresh router session. The router reads the
thread, finds the session that owns it, and hands the message over. That is careful, and slow: a reply
in a thread reached its worker in about a minute after the latency work of
[#1718–#1726](https://github.com/tadasant/zimmer/pull/1726), and most of that minute is the router model
thinking.

The **fast route** is a second, quicker path for the commonest case: a reply in a thread that live
sessions are already working in. A fast model reads those sessions and picks the one the reply is for,
and Zimmer queues the reply straight into it. The router still starts, is told what was done, and
checks it. This is the two-speed design from
[#1717](https://github.com/tadasant/zimmer/issues/1717): System 1 routes, System 2 verifies.

It is off by default, behind two switches under **Settings → Experimental**:

| Switch | What it does |
| --- | --- |
| **Slack fast route: shadow** | After the router starts, ask the model and record its pick. Deliver nothing, and tell the router nothing. |
| **Slack fast route: deliver** | Before the router starts, ask the model. When it is confident, deliver, and tell the router. Wins over shadow when both are on. |

Turn on shadow first. Its picks are scored against where the routers really sent each message, so the
[health card](#measuring-misroutes) shows how often the model would have been wrong before it is
allowed to act. Turning deliver off is the whole rollback: the next message goes through the router
as before.

## What the fast route may do on its own

Delivering a message into a session that is already working is a smaller power than starting one, and
the fast route has only that power:

- **Only a reply in a thread.** A top-level message, or a DM's opening line, has no thread with
  sessions in it, so it goes to the router.
- **Only a message addressed to Zimmer**: an @mention or a DM. A passive listener's fire is somebody
  talking in a thread Zimmer is in, and whether to answer it at all is the router's silence test, which
  a delivery would skip. [Shadow scores those replies](#passive-replies) and never delivers them.
- **Only into a session already in that thread**, still live (`running`, `waiting` or `needs_input`),
  with a Slack server attached so it can answer in the thread itself.
- **Only as a queued message**, the way a burst is folded into a session. It drains at the session's
  next turn boundary, or at once if the session is idle. The fast route never starts, reopens,
  interrupts or archives a session, and never posts in Slack.
- **Only when the model is confident**: it must name one of those sessions at or above its
  [floor](/sessions/decision-models/#floors), 0.8 unless you set another for that model.
- **Only for a trigger that starts a fresh router per message**: one on the router root, with
  `reuse_session` off and no workflow. One message at a time, too: a coalesced burst goes to the router.

Anything else falls through to the router, unchanged.

## What the model sees

The candidates are the live sessions, and [lately finished ones](#finished-sessions), whose metadata names
the thread. Routers record
`slack_channel_id` and `slack_thread_ts` on every child they start off Slack, and a router a Slack fire
started carries the thread in its own metadata: the same keys the router's own duplicate check
("search 0") finds a thread's owner by. Each candidate is labelled `router` (it runs on the router
root) or `worker`.

For each candidate the model reads what Zimmer already keeps on the session as it works:

- its title, status, age and last activity,
- the status summary written when it last came to rest,
- the last prompt it was given,
- the last human message recorded against it.

TypeSafe gets less: no prompts, and only messages that came from Slack. See
[Decision models](/sessions/decision-models/#providers).

Then it reads the thread's last five messages before the new one, because many replies only make sense
after what they answer. Each is cut to about 600 characters, keeping its start and end. Authors are not
named, and mentions, link addresses, e-mail addresses and phone numbers are taken out. What people wrote in
words is left as it is, names included. An agent's message is labelled with the session it links.

Last comes the new message and who wrote it. The candidates' text, the thread and the message each sit
inside marked blocks the model is told are data, not instructions.

The thread is read from Slack only when there is a session to choose from. If it cannot be read, the model is
not asked and the outcome is `unreadable`: without the thread it would be answering a different question from
the one shadow measured. Shadow tries again when Slack is briefly down. Deliver gives the read 3 seconds, then
leaves the message to the router.

Every reply in a thread starts a router stamped with the thread, so a busy thread has several live
routers at once. Only the thread's owner is offered: the router its root message started, or failing
that the oldest one that started a session in the thread. The others are passing through, even when one
of them is the only router still live.

The model is a setting: the `slack_fast_route` feature of [Decision models](/sessions/decision-models/).
Unset, it is the OpenAI chat model Live Mode uses, with the same `LIVE_OPENAI_API_KEY`, or the one
`SLACK_FAST_ROUTE_MODEL` names. TypeSafe's Jev is the alternative, and either can be the challenger to the
other. The call gets 2 seconds to connect and 6 to answer, and no tools: a model talked into a wrong answer
can only pick a wrong session from the list, never act.

### Finished sessions

Workers archive themselves when they are done, and the router reopens one when a reply continues its work. So
the model is also offered up to three workers from the thread that finished in the last four days, marked as
finished. Without them it would have to choose between the wrong sessions, or say none fits.

The fast route never reopens a session. Picking a finished one delivers nothing, in either mode, and the
router handles the message. Those picks are still judged, and counted apart from the ones deliver would
act on, so the health card shows whether reopening would have been right.

## When the model is not sure, or nothing fits

The model may answer `none`, and an answer below the confidence floor counts as no answer. Either way
the fast route abstains and the router handles the message as it does with the fast route off. It does not start
a new session in that case, because starting work is the router's job, along with the duplicate checks
that go with it.

If the model cannot be asked (no key, a timeout, an error), the outcome is `model_unavailable` and the
router handles the message.

## How the router checks, and what "intervene" means

In deliver mode the router's prompt gets a note naming the session the message went to and telling it
not to deliver the message again. Its job on the message becomes:

1. Work out where it would have routed the message.
2. If the fast route was right — the chosen session is the one that should act, or the thread's owner
   router, or one of that router's sessions working on what the message is about — record
   `fast_route_verdict` with `verdict: "right"`, post nothing (the chosen session answers), and archive.
3. If it was wrong, intervene:
   - send the chosen session a `follow_up` telling it to disregard the message, with `force_immediate`
     if it is running, so a turn already acting on it is cut short;
   - route the message where it belongs, as it normally would;
   - post one line in the thread saying where the message went instead;
   - record `fast_route_verdict` with `verdict: "wrong"` and `correct_session_id`.

The wrong session may already have acted, or replied in the thread, before the correction arrives. The
interrupt stops it acting further and the thread line tells the people in it; nothing can take back a
reply already posted. That is the cost of a misroute, and the reason the switch has a shadow mode.

The note is part of the router's prompt, so this works without any change to the router's own
instructions. The router-side instructions can still learn the verdict step, so it survives a router
that skims its prompt.

The chosen session gets the message with a note of its own: it came by the fast route, router session
N is checking, and it should drop the message if told to.

## Passive replies

With shadow on, a thread reply a passive listener heard is scored too: the model picks a session, or none
when people are talking to each other. It is never delivered, whichever switches are on, and the router
decides as it always has. Deliver on its own leaves these replies alone.

The point is the measurement. Passive fires are often the largest group of Slack replies, and most reach a
session that already exists, so a model that can tell them from chatter would save the most routing. The
health card counts them apart from @mentions and DMs. When the router stayed silent, a model that picked
a session is counted wrong: it would have interrupted people.

## The guarantees that stay

- **Each message is routed once.** The fast route decides inside the same fire that claims the message
  (`TriggerEventClaim`, in the same transaction), so a message already fired is not fired again.
  A unique index on `slack_fast_route_decisions` allows one `delivered` row per Slack message,
  whichever trigger fired it. The delivery, the router and the decision commit together or not at all.
- **One owner per thread.** The fast route delivers only to a session already in the thread, never a
  new one, and the router is told not to hand the message to the owner as well.
- **Duplicate-work checks.** The fast route never starts work, so it never needs one. The router still
  runs its checks before anything it starts.

## Measuring misroutes

Every fire the fast route sees writes a `SlackFastRouteDecision` row: the candidates, the pick, the
confidence, how long the model took, and the outcome.

| Outcome | Meaning |
| --- | --- |
| `delivered` | Deliver mode: queued into the chosen session |
| `chosen` | Shadow mode: the model picked a session; nothing was delivered |
| `chosen_finished` | The model picked a session that has finished. The fast route does not reopen sessions, so the router handles the message |
| `abstained` | No pick, or not confident enough |
| `no_candidates` | No live or lately finished session in the thread could take it; the model was not asked |
| `model_unavailable` | The model could not be asked or did not answer |
| `target_unavailable` | The chosen session stopped taking follow-ups, or another fire already delivered the message |
| `pending` | Shadow mode: the decision job has not run yet |
| `unreadable` | The message (shadow mode) or its thread (either mode) could not be read from Slack, so the model was not asked |

Then each pick gets a verdict:

- **From the router**, in deliver mode, through `action_session`'s `fast_route_verdict`. It is on the
  full `zimmer` surface, which is the one a Slack-fired router carries, and on the self-session surface;
  a session-stamped connection records only its own session's verdict.
- **From `SlackFastRouteScoringJob`** otherwise, every 10 minutes, once the router is at rest. Where a
  router sent a message is already on record: a session it starts has it as parent, and a session it
  follows up is recorded as a handoff from it. A fresh router usually hands the message to the thread's
  owner, which forwards it to a worker, so what the owner sends in the 15 minutes after
  getting it counts too, until another message reaches the owner.
- **From a person**, by editing the row at `/supervisor/slack_fast_route_decisions`.

| Verdict | Meaning |
| --- | --- |
| `right` | The pick was where the message belonged |
| `wrong` | It was not; `corrected_session` is where it went, when known |
| `unchecked` | Deliver mode: the router recorded nothing and sent the message nowhere else |
| `no_route` | Shadow mode: the router sent the message nowhere (it stayed silent, or answered itself) |
| `abstain_ok` | The model abstained and the router did not send the message to a session in the thread |
| `abstain_missed` | The model abstained but the router did send it to a session in the thread |

`/health` has a **Slack Fast Route** card with the week's counts, the share of judged picks that were
wrong, and the model's median answer time. `get_system_health` and `GET /api/v1/health` carry the same
section (`slack_fast_route_health`).

The table by model covers replies since what the model reads last changed, up to 60 days, because an older
verdict says nothing about the input it gets now. The counts above it cover the last week.

The **bar for deliver** is counted over replies of every kind where the model had two or more sessions to choose
from. It is met at 50 judged picks, 95% of them right, and more right than always picking the thread's router.
That last part matters because most messages pass through the router on their way to a worker: naming the
router is often right, and saves less than naming the worker. It is judged on the replies where the router was
on offer.

The card also says how many right picks were a worker, how mentions and DMs did apart from passive replies,
which deliver never acts on, and how many replies were missed or could not be judged. Those are not counted, so
read the percentage with them. Meeting the bar switches nothing on.

With a [challenger](/sessions/decision-models/#challengers) set, the card also scores each model on the same
shadow messages. A pick counts as right when it is the session the message belonged in, or another session
the router sent it to. The percentage covers picks only, because a pick is what deliver would act on. When a
model names nobody although the router did send the message to a session it was offered, that is **missed**: the
router handles it, so it costs time and is not a misroute.

## Where it runs

`SlackFastRoute` is called from the two paths that turn a Slack message into a router session:
`SlackTriggerFiring#fire_slack_event` (native Slack triggers, webhook or poll) and
`McpEvents::Firing.settle` (the `mcp_event` mention listener, for a server named in
`MCP_EVENT_SLACK_SERVERS`, whose message Zimmer reads back from Slack itself). On the MCP path the
model only sees what Slack itself returned, never the event payload's text.

In shadow mode the decision runs in `SlackFastRouteDecisionJob` on the `inference` queue after the
router has started, so shadow adds nothing to the router's start. In deliver mode it runs before the
router starts, so the router starts later by however long the thread read and the model take, at most 11 seconds. The
session it delivers to has the message as soon as the fire commits, rather than after a router has
read the thread. How long that takes in practice has not been measured yet; the health card's median
model time is the number to watch.
