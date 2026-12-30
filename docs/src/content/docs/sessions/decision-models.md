---
title: Decision models
description: The models behind Zimmer's typed decisions, how to choose one per feature, and how to compare Jev with OpenAI on real traffic.
sidebar:
  order: 7
---

Some of Zimmer's features need a quick judgement rather than a conversation: which of these sessions is
this message for? A **decision model** answers a typed question like that from a fixed menu, in well under
the time an agent takes to start.

You choose the model per feature under **Settings → Decision models**. Two features use this today:

| Feature | What it asks | Default |
| --- | --- | --- |
| `slack_fast_route` | Which live session in a Slack thread is this reply for? See [The Slack fast route](/sessions/slack-fast-route/). | OpenAI, on Live Mode's text model |
| `mcp_server_prediction` | Which MCP servers will a newly started session need? See [below](#mcp-server-prediction). | OpenAI, on Live Mode's text model |

## Providers

| Provider | Key | What its confidence means |
| --- | --- | --- |
| `openai` | `LIVE_OPENAI_API_KEY`, shared with Live Mode | The model's own estimate, written into its answer. Not calibrated. |
| `typesafe` | `TYPESAFE_API_KEY` | The probability Jev gives the option it chose. |

[Jev](https://docs.typesafe.ai/models.md) is TypeSafe AI's decision model. It returns an option and a
probability for each one, and no text. Pin a version such as `jev-1.16.0` for a comparison: `jev-latest`
moves to each new release, which would mix versions in one set of numbers.

Both keys resolve through the [secrets chain](/operate/secrets-parameter-store/). A provider whose key is
not set cannot be selected. `TYPESAFE_BASE_URL` points the adapter somewhere else, for a local stand-in.

Choosing `typesafe`, as a feature's model or as its challenger, sends that feature's input to TypeSafe.
For the Slack fast route that is the new message, up to five messages of the thread before it, shortened, and
the title, status summary and last Slack message of each candidate session. The thread can include agents'
posts and messages from people other than the one who replied. Authors are not named, and mentions, link
addresses, e-mail addresses and phone numbers are taken out, but anything written in words stays.

The fast route never sends TypeSafe a session's prompt, because a prompt can carry a trigger's instructions, or a message
typed somewhere other than Slack. When TypeSafe is either of its two models, both get this narrower
input, so the comparison stays fair. OpenAI on its own also sees each candidate's last prompt.

[MCP server prediction](#mcp-server-prediction) is different: the prompt is what it asks about, so whichever
provider you choose gets the new session's title, its agent root's name and up to 12,000 characters of its
prompt, plus the name and description of each server it could attach.

## Challengers

A feature can also have a **challenger**: a second model asked the same question about the same input,
after the first has answered. Nothing acts on its answer. `DecisionModelChallengerJob` runs on the
`inference` queue, so it adds no time to the path a person is waiting on.

Both models are then judged against the same outcome. For the fast route that is where the router
really sent the message, and the **Slack Fast Route** card on `/health` shows, for each model and kind of reply, how often it
would have been right, its errors and its median answer time. `get_system_health` prints the same rows.
When a model fails, both also show its last error, and each failure is logged as a `[DecisionModels]` warning.

Right and wrong count only shadow decisions, and only messages both models answered, so neither is scored
on an easier set. A model that had no challenger in the
window is scored on every answer that can be judged, so its numbers are not directly comparable with a pair's. In deliver mode the router already knows the first model's pick, which would favour it.

## Floors

A feature acts only on an answer at or above its **floor**. Floors are kept per model, because OpenAI's
0.8 and Jev's 0.8 are different claims. Choosing a new model starts it at the feature's default floor.

A feature with no model of its own follows its default, even with a challenger or floor set. Choosing the
default model by name goes back to following it.

## What a model can and cannot do

- **It can only pick from the menu.** Zimmer builds the options for each call and checks the answer
  against them. Anything else counts as no answer.
- **It returns no text**, so nothing a model writes can reach a prompt, a session or Slack.
- **It never fails a feature.** With no key, a timeout or an error, the feature does what it would do
  without a model. For the fast route, the router handles the message.

## MCP server prediction

A router chooses a session's MCP servers when it starts it. With **Settings → Experimental → MCP server prediction** on, Zimmer also asks a model, for every
server it could attach, whether the new session will need it.

**It only measures.** The prediction attaches nothing and no session sees it. It runs after the session has
started, behind Zimmer's other model calls, so it adds no wait, and only for sessions an agent starts with the `start_session` MCP tool.

It can run on either provider, or on one with the other as challenger. Each of them gets the new session's
title and prompt.

The card on `/health` compares each prediction with the servers the session was **given at the start**, plugin
servers included, over the last 30 days:

- **Named, of those given:** servers the session started with, and how many the model had named.
- **Beyond root defaults:** the same, for servers the agent root does not attach by default. These are the
  ones a router had to think of.
- **Extra per session:** servers the model named that the session was not given. A model that names everything
  would find every given server, so read this with the first column.
- **Exactly right:** sessions where the model named every server given and no other.

A session counts only once the model has answered for it, and with a challenger only when both have. Servers
the model was not asked about (Zimmer's own, and any that could not be attached at the time) or gave no usable
answer on are left out. A session whose agent root is no longer in the catalog is left out of **Beyond root
defaults** only.

Below the table are the servers it most often missed or named as extras. `get_system_health` prints the same numbers.

A server added later is recorded on the prediction's row but does not change the score. It is usually added
because of a later message, which the model never saw.

A prediction row is at `/supervisor/mcp_server_predictions`. It records server names, not the prompt.

## The ledger

Every call writes a `decision_model_calls` row: the feature, the model named in the setting and the version
that answered, whether it was the `primary` or a `challenger`, the option ids it was offered, the answer, the latency and the
input tokens. Browse them at `/supervisor/decision_model_calls`.

The row holds no message text or session titles. The exception is a feature with a challenger: the
primary's row also holds the input until the challenger has answered, then drops it. If the challenger never runs, the input is dropped after a day.

## Changing it without the page

- **MCP:** `action_app_settings` with `set_decision_model`; `get_app_settings` lists the current choices.
- **REST:** `PATCH /api/v1/app_settings` with a `decision_model` object. See [the REST API](/extend/rest-api/).

Each change records who made it.
