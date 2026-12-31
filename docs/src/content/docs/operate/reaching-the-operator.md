---
title: Reaching the operator
description: The push notification switch, and the Slack DMs that take its place when push is off.
---

When a session needs a person, Zimmer can alert them in one of two ways: push notifications (web
push and the [iOS app](/extend/ios-app/#push-notifications)), or a Slack DM to the operator. One
switch picks between them. The [homepage queue](/sessions/lifecycle/), the `/notifications` page and
its badge work the same either way.

## The switch

Settings → Notifications → **Push delivery** turns push on or off for the whole deployment. It
is also `set_push_notifications` in the `action_app_settings` MCP tool, and
`push_notifications_enabled` in `PATCH /api/v1/app_settings`.

`AppSetting.push_notifications_enabled?` answers in this order:

1. What was saved on the Settings page.
2. `ZIMMER_PUSH_NOTIFICATIONS_ENABLED` in the environment (`false`, `0`, `off` or `no` is off).
3. On.

So an install that sets nothing has push. `config/deploy.production.yml` in this repository sets the
variable to `false`. If you deploy from that file, remove the line to keep push on by default.

`WebPushService` and `ApnsService` both check the switch, so nothing is pushed while it is off.
Subscriptions, registered phones and keys are kept, and work again when it is turned back on.

## What happens while push is off

| What happened | Who tells the operator |
| --- | --- |
| A session failed | Zimmer, by DM |
| An MCP tool is [waiting for approval](/sessions/elicitation/#telling-you-a-prompt-is-waiting) | Zimmer, by DM |
| A turn died before its agent ran, or Zimmer gave up resuming an interrupted one | Zimmer, by DM, whatever the session's bell says |
| An account outage or a provider quota wall parked sessions | Zimmer, by one DM [per outage](/auth/harness/#one-message-per-outage), however many sessions park |
| Zimmer stopped re-checking a provider quota wall after seven days | Zimmer, by DM, for each session it gave up on |
| The [decision digest](/operate/work-backlog/#the-decision-digest) is due | Zimmer, by DM |
| An agent stopped because it needs the operator | The agent, with `send_operator_dm` |
| A session finished | Nobody |

An ordinary `needs_input` gets no automatic DM. The agent knows what it needs and says so once, and a
second message from Zimmer about the same stop would only repeat it. The cost is that an agent that
forgets to send its DM leaves the session waiting on the homepage with nobody alerted.

The system prompt gains a **Reaching the Operator** section while push is off, telling sessions when
to DM and when not to. A session that was already running keeps the prompt it started with until its
next turn. `send_push_notification` leaves the tool list. A client that still calls it gets an error
naming `send_operator_dm`, and `POST /api/v1/notifications/push` answers 409.

Zimmer shortens long text in its own DMs, such as an MCP server's approval request or a failure's
error. It shortens the words and keeps each link whole, moving links from the part it cut to the end
(`LinkSafeTruncation`). It leaves a link out only when they add more than about 1,800 characters. An
address written without `https://` is not recognized as a link and can still be shortened.

## `send_operator_dm`

Every session has this MCP tool, on the injected `zimmer-self-session` server and on the full one. It
takes a `message`, and a `session_id` that defaults to the caller. It has no recipient argument.
Zimmer adds the session's title and link.

Agents are asked to keep it short: at most 60 words for one decision and 120 in total for several, not
counting URLs. Zimmer does not count the words. The only length limit it enforces is 3,000 characters.

It waits for Slack and says what happened:

- **Sent**: Slack accepted it. That does not mean it was read.
- **Already sent**: the same words for the same session went out within the last hour. Nothing was
  sent again.
- **An error**: the session had already sent five in the last hour, or the DM was not sent, or Slack never confirmed it. The error says which, and why.

## Answering a DM in Slack

A reply in the thread of a `send_operator_dm` DM is an answer to the session that sent it. Zimmer
(`OperatorDmReplyDelivery`) puts it on that session's
[human-message record](/sessions/hierarchy-and-human-messages/) as a `here` entry, queues it as the
session's next message, and adds a ✅ to the reply. No router starts for it.

The entry carries the operator's name, the channel, the time they wrote it, a link to the reply, its
`ts`, the thread's `ts`, and the text of the DM it answers. Its entry point is `slack.operator_dm_reply`.

Zimmer reads that text from Slack when the reply arrives, so the entry also says whether the DM had
been edited by then (`OperatorDmEditCheck`). `get_session_provenance`, the session page and the message
the session receives all say one of three things:

- **It had not been edited.** The message matches a digest Zimmer took of it when Slack accepted the
  post, text and blocks included, and Slack has not marked it as edited.
- **It had been edited.** Slack marks it as edited, or it does not match the digest.
- **Zimmer could not tell.** Slack did not return the DM, it was deleted, or Zimmer has no digest of it,
  as for every DM sent and reply recorded before this check existed.

The reply is delivered in all three cases. The check runs when Zimmer handles the reply, so an edit
made just after the operator wrote it also reads as edited. An edit that was undone before the reply is
seen only if Slack marked it. These DMs go out without link previews, because Slack adds previews
after the post and they would look like edits.

Zimmer takes the author and the words from Slack, read back with its own token, and never from the
event that announced the reply or from an agent. The author must be the operator. All of these are
routed like any other DM instead, and are never delivered as an answer:

- a reply from anybody else, or posted by a bot or an app;
- an edited reply, because its text may not be what was first sent;
- a reply with no text, such as a lone file;
- a reply Slack would not return within about eight seconds;
- a reply to a session that has archived or failed;
- a reply to a DM Zimmer sent on its own account, such as "this session failed";
- **a new top-level DM**, even with one question open. Zimmer cannot tell an answer typed there from a
  new request, so it does not guess. Reply in the thread.

One Slack message is delivered once, however many triggers hear it (`operator_dm_replies`).

To ask for another session, call `send_operator_dm` with that session's `session_id`: the reply goes to
that session. A question an agent posts with a Slack MCP server is not known to Zimmer, so a reply to
it goes to the router.

This needs an enabled trigger that hears the operator's DMs: a `dm_message` or `bot_mention` Slack
condition, or an `mcp_event` condition on a server named in `MCP_EVENT_SLACK_SERVERS`. Without one, the
DM does not ask for a reply, and the tool tells the session that none will arrive.

## Who gets the DM

The operator is the user `ZIMMER_ADMIN_USER` names
([who is the admin](/sessions/hierarchy-and-human-messages/#who-is-the-admin)), at the first Slack
user ID on that row. Set it at `/supervisor/users`. Zimmer sends with `SLACK_BOT_TOKEN`, and the bot
needs the `im:write` and `chat:write` scopes.

Settings → Notifications says whether a DM can be sent, and how the last one went. Every attempt is a
row at `/supervisor/operator_dms`, with a digest of the message but not its text.

A DM that does not go out logs an ERROR, which pages. That happens at most once every six hours
while DMs keep failing, with a WARN for each one in between.

## Retries

`OperatorDmDelivery` claims a key in `operator_dms` just before it posts, so two attempts at one DM
cannot both send. A failure before the post, or a rate limit, is safe to try again, and
`SendPushNotificationJob` tries five times. If Slack does not answer the post itself, the DM is
recorded as `unconfirmed` and not sent again, because it may have arrived. A job a deploy
interrupts runs again under the same rules.
