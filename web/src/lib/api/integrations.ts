import type { components } from '../api.gen';
import { apiClient, unwrap } from './client';

// Webhooks (the TUI's /webhooks), served while the webhooks extension is on;
// a 404 from the list means it is off.
export type Hook = components['schemas']['Hook'];
export type HookChange = components['schemas']['HookChange'];
export type HookCreate = components['schemas']['HookCreate'];
export type HookPatch = components['schemas']['HookPatch'];
export type Delivery = components['schemas']['Delivery'];

export async function listHooks(signal?: AbortSignal): Promise<Hook[]> {
  const hooks: Hook[] = [];
  let next: string | null = null;
  do {
    const page: components['schemas']['HookPage'] = unwrap(
      await apiClient.GET('/extensions/webhooks/hooks', {
        params: { query: { limit: 200, ...(next ? { next } : {}) } },
        signal,
      }),
    );
    hooks.push(...page.items);
    next = page.next ?? null;
  } while (next);
  return hooks;
}

export async function createHook(hook: HookCreate): Promise<HookChange> {
  return unwrap(
    await apiClient.POST('/extensions/webhooks/hooks', { body: hook }),
  );
}

export async function editHook(
  id: string,
  etag: string,
  patch: HookPatch,
): Promise<HookChange> {
  return unwrap(
    await apiClient.PATCH('/extensions/webhooks/hooks/{hook_id}', {
      params: {
        path: { hook_id: id },
        query: { view: 'configuration' },
        header: { 'If-Match': etag },
      },
      body: patch,
    }),
  );
}

export async function rotateHookSecret(
  id: string,
  etag: string,
  secret?: string,
): Promise<HookChange> {
  return unwrap(
    await apiClient.POST('/extensions/webhooks/hooks/{hook_id}/secret', {
      params: {
        path: { hook_id: id },
        header: { 'If-Match': etag },
      },
      body: secret ? { secret } : {},
    }),
  );
}

export async function deleteHook(id: string, etag: string): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE('/extensions/webhooks/hooks/{hook_id}', {
      params: {
        path: { hook_id: id },
        query: { view: 'configuration' },
        header: { 'If-Match': etag },
      },
    }),
  );
}

export async function hookDeliveries(
  id: string,
  signal?: AbortSignal,
): Promise<Delivery[]> {
  return unwrap(
    await apiClient.GET('/extensions/webhooks/hooks/{hook_id}/deliveries', {
      params: { path: { hook_id: id }, query: { limit: 20 } },
      signal,
    }),
  ).items;
}

/** Whether a session's agent may manage hooks itself, with the validator a change needs. */
export async function hookPermission(
  session: string,
  signal?: AbortSignal,
): Promise<{ agent_manage: boolean; etag: string }> {
  const result = await apiClient.GET(
    '/extensions/webhooks/permissions/{session_id}',
    {
      params: { path: { session_id: session } },
      signal,
    },
  );
  const value = unwrap(result);
  return {
    agent_manage: value.agent_manage,
    etag: result.response.headers.get('etag') ?? '',
  };
}

export async function setHookPermission(
  session: string,
  etag: string,
  agentManage: boolean,
): Promise<void> {
  unwrap(
    await apiClient.PATCH('/extensions/webhooks/permissions/{session_id}', {
      params: {
        path: { session_id: session },
        header: { 'If-Match': etag },
      },
      body: { agent_manage: agentManage },
    }),
  );
}

// Discord bots (the TUI's /discord), one per session, served while the
// discord extension is on; a 404 from the list means it is off. Tokens go in
// and never come back.
export type DiscordBot = components['schemas']['DiscordBot'];
export type DiscordGuild = components['schemas']['DiscordGuild'];
export type DiscordChannel = components['schemas']['DiscordChannel'];
export type DiscordDelivery = components['schemas']['DiscordDelivery'];
export type DiscordDMs = components['schemas']['DiscordDMs'];

export async function listDiscordBots(
  signal?: AbortSignal,
): Promise<DiscordBot[]> {
  return unwrap(await apiClient.GET('/extensions/discord/bots', { signal }))
    .items;
}

export async function createDiscordBot(
  bot: components['schemas']['DiscordBotCreate'],
): Promise<DiscordBot> {
  return unwrap(
    await apiClient.POST('/extensions/discord/bots', { body: bot }),
  );
}

export async function editDiscordBot(
  id: string,
  etag: string,
  patch: components['schemas']['DiscordBotPatch'],
): Promise<DiscordBot> {
  return unwrap(
    await apiClient.PATCH('/extensions/discord/bots/{bot_id}', {
      params: { path: { bot_id: id }, header: { 'If-Match': etag } },
      body: patch,
    }),
  );
}

export async function deleteDiscordBot(
  id: string,
  etag: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE('/extensions/discord/bots/{bot_id}', {
      params: { path: { bot_id: id }, header: { 'If-Match': etag } },
    }),
  );
}

export async function discordGuilds(
  id: string,
  signal?: AbortSignal,
): Promise<DiscordGuild[]> {
  return unwrap(
    await apiClient.GET('/extensions/discord/bots/{bot_id}/guilds', {
      params: { path: { bot_id: id } },
      signal,
    }),
  ).guilds;
}

export async function setDiscordChannel(
  id: string,
  guild: DiscordGuild,
  channel: DiscordChannel,
  delivery: DiscordDelivery,
  mentionsOnly: boolean,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT(
      '/extensions/discord/bots/{bot_id}/channels/{channel_id}',
      {
        params: { path: { bot_id: id, channel_id: channel.id } },
        body: {
          delivery,
          mentions_only: mentionsOnly,
          guild_id: guild.id,
          guild_name: guild.name,
          channel_name: channel.name,
        },
      },
    ),
  );
}

export async function discordDMs(
  id: string,
  signal?: AbortSignal,
): Promise<DiscordDMs> {
  return unwrap(
    await apiClient.GET('/extensions/discord/bots/{bot_id}/dms', {
      params: { path: { bot_id: id } },
      signal,
    }),
  );
}

// Adds someone or changes their switches; an omitted switch keeps its value,
// and someone new may DM without giving instructions.
export async function setDiscordPerson(
  id: string,
  user: string,
  name: string | null,
  access: { dm?: boolean; instructions?: boolean },
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/extensions/discord/bots/{bot_id}/dms/{user_id}', {
      params: { path: { bot_id: id, user_id: user } },
      body: { name, ...access },
    }),
  );
}

export async function removeDiscordUser(
  id: string,
  user: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE('/extensions/discord/bots/{bot_id}/dms/{user_id}', {
      params: { path: { bot_id: id, user_id: user } },
    }),
  );
}

export async function dismissDiscordRequest(
  id: string,
  user: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE(
      '/extensions/discord/bots/{bot_id}/requests/{user_id}',
      {
        params: { path: { bot_id: id, user_id: user } },
      },
    ),
  );
}
