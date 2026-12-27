import type { components } from '../api.gen';
import { apiClient, atHome, readETag, unwrap, uuidv7 } from './client';

/** An MCP server and its OAuth sign-in, as the mcp settings group reports them; tokens never reach the page. */
export type McpServer = components['schemas']['MCPDefinition'] & {
  name: string;
};
export type Login = components['schemas']['Login'];

// Provider accounts (the TUI's /login): sign-ins, saved API keys, renames and
// removals. Secrets go in and never come back; GET /auth is redacted.
export type Auth = components['schemas']['Auth'];
export type Account = components['schemas']['Account'];
export type LoginProvider = components['schemas']['LoginProvider'];
export type LoginTerms = components['schemas']['LoginTerms'];

export async function readAuth(
  signal?: AbortSignal,
  machine = '',
): Promise<Auth> {
  return unwrap(await apiClient.GET('/auth', { signal, ...atHome(machine) }));
}

/** Starts a provider sign-in at a fresh id; browser and manual flows send no values. */
export async function startLogin(
  provider: string,
  flow: 'browser' | 'manual' | 'device' | 'form',
  values: Record<string, unknown> = {},
): Promise<Login> {
  return unwrap(
    await apiClient.PUT('/auth/logins/{login_id}', {
      params: { path: { login_id: uuidv7() } },
      body: {
        provider,
        flow,
        values: values as components['schemas']['LoginRequest']['values'],
      },
    }),
  );
}

export type EditorServer = components['schemas']['ACPMCPServerState'];

/**
 * Starts the sign-in of an ACP session's editor MCP server by its name, at a
 * fresh id, in the browser flow, the only one it offers; the login names the
 * server by its origin, never its URL.
 */
export async function startEditorServerSignIn(
  sessionId: string,
  server: string,
): Promise<Login> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/acp-mcp-sign-ins/{login_id}', {
      params: { path: { session_id: sessionId, login_id: uuidv7() } },
      body: { server },
    }),
  );
}

/**
 * Signs out the sign-in an ACP session's editor MCP server uses: its
 * workspace's, so sessions of that workspace sharing the URL lose it too.
 */
export async function signOutEditorServer(
  sessionId: string,
  server: string,
): Promise<void> {
  unwrap(
    await apiClient.DELETE(
      '/sessions/{session_id}/acp-mcp-servers/{name}/sign-in',
      { params: { path: { session_id: sessionId, name: server } } },
    ),
  );
}

/** Hands the daemon a pasted callback URL or code for a manual sign-in. */
export async function answerLogin(
  id: string,
  response: string,
): Promise<Login> {
  const etag = await readETag(
    apiClient.GET('/auth/logins/{login_id}', {
      params: { path: { login_id: id } },
      parseAs: 'stream',
    }),
  );
  return unwrap(
    await apiClient.PATCH('/auth/logins/{login_id}', {
      params: {
        path: { login_id: id },
        header: { 'If-Match': etag ?? '*' },
      },
      body: { response },
    }),
  );
}

export async function saveKeyAccount(
  provider: string,
  endpoint: string,
  apiKey: string,
  label: string,
): Promise<Account> {
  return unwrap(
    await apiClient.PUT('/auth/keys/{account_id}', {
      params: { path: { account_id: uuidv7() } },
      body: {
        provider,
        endpoint,
        api_key: apiKey,
        ...(label ? { label } : {}),
      },
    }),
  );
}

export async function renameAccount(
  id: string,
  label: string,
): Promise<Account> {
  return unwrap(
    await apiClient.PATCH('/auth/accounts/{account_id}', {
      params: { path: { account_id: id } },
      body: { label },
    }),
  );
}

/** Forgets the limit recorded against an account, for one the provider lifted early. */
export async function clearAccountLimit(id: string): Promise<Account> {
  return unwrap(
    await apiClient.DELETE('/auth/accounts/{account_id}/limit', {
      params: { path: { account_id: id } },
    }),
  );
}

export async function removeAccount(id: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/auth/accounts/{account_id}', {
      params: { path: { account_id: id } },
    }),
  );
}

export async function readLogin(
  id: string,
  signal?: AbortSignal,
): Promise<Login> {
  return unwrap(
    await apiClient.GET('/auth/logins/{login_id}', {
      params: { path: { login_id: id } },
      signal,
    }),
  );
}

export type AgentEnquiry = components['schemas']['AgentEnquiry'];
type AgentEnquiryRequest = components['schemas']['AgentEnquiryRequest'];

/**
 * Has the daemon ask the agent a setup named `profile` would run with
 * `agent` saved, without saving it. The agent may open its sign-in in a
 * browser on the daemon's machine.
 */
export async function beginAgentEnquiry(
  profile: string,
  extension: string,
  agent: NonNullable<AgentEnquiryRequest['agent']>,
): Promise<AgentEnquiry> {
  return unwrap(
    await apiClient.PUT('/agent-enquiries/{profile}', {
      params: { path: { profile } },
      body: { extension, agent },
    }),
  );
}

export async function readAgentEnquiry(profile: string): Promise<AgentEnquiry> {
  return unwrap(
    await apiClient.GET('/agent-enquiries/{profile}', {
      params: { path: { profile } },
    }),
  );
}

/** Gives a running enquiry up, which ends a sign-in its agent waits for. */
export async function cancelAgentEnquiry(profile: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/agent-enquiries/{profile}', {
      params: { path: { profile } },
    }),
  );
}

export async function cancelLogin(id: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/auth/logins/{login_id}', {
      params: { path: { login_id: id } },
    }),
  );
}
