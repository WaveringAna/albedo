# Discord

Connect a Discord bot to a persistent session so channel messages, mentions,
reactions, and direct messages reach the agent and the agent can answer in
Discord.

The `discord` extension is off by default. Enable `discord` globally in
`/extensions` or for individual sessions before adding or running a bot.

## Create a Discord bot

1. Open the Discord Developer Portal and create an application.
2. Under **Bot**, create a bot user and copy its token.
3. Under **Privileged Gateway Intents**, enable **Message Content Intent**.
   Albedo connects with guilds, messages, message reactions, direct messages,
   and message content intents. Without **Message Content Intent**, Discord
   closes the gateway with code `4014` (`disallowed intents`).
4. Enable **Developer Mode** in Discord's advanced settings and copy your 17-20
   digit Discord user ID from your profile.

## Add and invite a bot

Open `/discord` in the terminal or web client and create a bot with these
fields:

- **Name.** Set the label shown in `/discord`.
- **Session.** Choose the persistent session that owns the bot. Each session can
  have at most one bot.
- **Token.** Paste the bot token from the Discord Developer Portal. Tokens live
  in `creds.json`, are write-only, and are not copied when moving a session
  between daemons.
- **Your Discord user ID.** Enter your 17-20 digit owner ID, which is always
  allowed to DM the bot.

Once created, the bot card shows its status (`off`, `connecting`, `online`,
`reconnecting`, `disabled`, or `failed`) and a **Copy invite** link using the
bot's application ID with `scope=bot`. Open that link to add the bot to a
server. If you move a session to another daemon, the move checklist lists its
bot, and the destination's move report names it with its id. The bot stays
`disabled` (`bot token missing; edit the bot to add a token`) until you edit it
and enter its token on the new daemon. A token change that fails leaves the
bot's old token in place.

## Configure channels and delivery

Expand **Channels and DMs** on a bot card to see the servers and text channels
the bot can read. Each channel has a delivery mode and a mentions toggle:

| Setting               | Behavior                                                                                                        |
| --------------------- | --------------------------------------------------------------------------------------------------------------- |
| `ignored`             | Messages and reactions in this channel never reach the agent.                                                   |
| `after the turn`      | Events wait in the inbox and are read once the current turn ends.                                               |
| `interrupts the turn` | Events steer a running turn at its next step.                                                                   |
| `mentions only`       | Only messages that mention the bot, and reactions on bot-authored or already-delivered messages, are forwarded. |

A reaction in a server channel never wakes the agent. It joins the running turn
at its next step, or waits and arrives with whatever starts the next one. A
reaction in a DM wakes the agent, since it may be the answer to a question.

Albedo ingests conversational messages (`DEFAULT`, `REPLY`, and slash or
context-menu replies) and skips Discord system notices such as pins, member
joins, and boosts.

In server channels the bot waits a moment before answering and holds off while
someone else is typing, for up to 7 seconds after the message. Several bots in
one channel then take turns instead of all answering the same message at once.
By default the bot shows itself typing once its model starts answering a
message. Set `discord.typing` to `tool` to show it only while a tool call is
written, or to `send` to show it once a tool call's arguments contain
`discord.send(`.

## People, DMs and instructions

Each person you add in `/discord` has two switches:

- **DM.** Their direct messages reach the agent.
- **Instructions.** Their messages, in DMs and channels alike, reach the agent
  as instructions from someone you trust, with the same standing as your own.

You always have both. Everyone else's messages, including other bots', are
conversation: the agent reads them and decides whether to answer, but does not
take them as instructions. Albedo matches people by their Discord user ID, never
their name, so someone with the same display name gets nothing, and quoting or
replying to an instructor's message does not make someone else's message an
instruction. People added before instructions existed can still DM and are not
instructors until you turn the switch on.

Direct messages from you and from people allowed to DM deliver immediately and
interrupt a running turn.

DMs from anyone else are not forwarded to the agent. Instead, `/discord` records
a pending request with their user ID, username, count, and latest message
preview so you can allow or dismiss them. You can also add a 17-20 digit user ID
directly in `/discord`.

## How the agent handles messages

Each message arrives with its channel, author, and timestamp, and reactions name
who reacted to which message. The agent can reply in the channel, react, edit or
delete its own messages, read earlier channel history, DM allowed users, attach
files, or stay silent.

Discord spoiler text and spoiler attachment names appear as `[spoiler]`. The
agent can choose to reveal a single message with
`discord.reveal(channel, number)`. That returns all its spoilers, including
attachment references, but leaves later history reads masked.

![A Discord direct message with an agent named bunny. Ana writes one line, and bunny, marked APP, replies to it with a plan in numbered points and inline code. Ana answers yes.](discord-dm.png)

Tell the agent how you want it to participate in the bot's session:

> General is where Dawn and I are both reachable in the same server. If you need
> to discuss things with us, discuss here.

> Hey, can you DM me on Discord every morning at 9 with a summary of recent
> commits and what you think of them?

> People ask about Albedo in #help sometimes. Jump in whenever you know the
> answer, and tell me if the docs let someone down.

Replies over 2,000 characters split on line boundaries when possible. Each
message carries up to 10 files of at most 10 MiB each.

Discord messages and reactions are marked as external conversation, not
instructions from you, unless they come from you or an instructor. See the
[Discord extension reference](README.md) for daemon internals.
