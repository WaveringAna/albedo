import type { components } from '../api.gen';
import {
  apiClient,
  ApiError,
  compactSession,
  saveDefaultModel,
  sendCommand,
  sendRaw,
  unwrap,
} from '../api';
import { sessionTarget } from '../api/transport';
import { rank } from '../ui/format';

// Slash commands as the session's catalogue offers them (GET
// /sessions/{id}/catalog): skills and commands that become inputs, and
// commands that are daemon operations the client calls itself, binding
// their path, query, headers and body from the session record, the typed
// arguments, or literals (cli/internal/daemon/action_bindings.go does the
// same for the terminal).

type Binding = components['schemas']['Binding'];
export type Command =
  components['schemas']['HTTPCommand'] | components['schemas']['InputCommand'];

/** What a command answered, for the chat to show; inputs answer in the transcript instead. */
export interface Outcome {
  command: string;
  ok: boolean;
  result: unknown;
}

/**
 * /cd, which the client runs itself as the terminal does: a folder here
 * moves the session at once, one on another host asks first whether the
 * whole agent should move to that host's daemon (chat/move/cd.svelte.ts).
 */
export const cdCommand: Command = {
  id: 'web:cd',
  command_id: 'web:cd',
  slash_name: '/cd',
  description: 'move this session to another folder or ssh host',
  arguments: [
    {
      name: 'folder',
      label: 'folder',
      type: 'text',
      required: false,
      default: null,
      choices: [],
      minimum: null,
      maximum: null,
      description: 'a path, or host:/path',
    },
  ],
  caller_permissions: ['human'],
  delivery: 'input',
};

/**
 * /btw, which the client runs itself: it asks the daemon's side-question
 * resource and shows the answer above the composer. It is never an input,
 * so the question never enters the transcript.
 */
export const btwCommand: Command = {
  id: 'web:btw',
  command_id: 'web:btw',
  slash_name: '/btw',
  description: 'ask a side question about this conversation',
  arguments: [
    {
      name: 'question',
      label: 'question',
      type: 'text',
      required: false,
      default: null,
      choices: [],
      minimum: null,
      maximum: null,
      description: 'what to ask',
    },
  ],
  caller_permissions: ['human'],
  delivery: 'input',
};

/** /stats, which the client runs itself: it opens the stats window, or the sheet on a phone. */
export const statsCommand: Command = {
  id: 'web:stats',
  command_id: 'web:stats',
  slash_name: '/stats',
  description: 'what albedo and you did together, this year or all time',
  arguments: [],
  caller_permissions: ['human'],
  delivery: 'input',
};

/** /wrapped, which the client runs itself: it replays a year's wrapped, this one by default. */
export const wrappedCommand: Command = {
  id: 'web:wrapped',
  command_id: 'web:wrapped',
  slash_name: '/wrapped',
  description: 'replay the year as a story',
  arguments: [
    {
      name: 'year',
      label: 'year',
      type: 'integer',
      required: false,
      default: null,
      choices: [],
      minimum: 2000,
      maximum: null,
      description: 'which year; this one by default',
    },
  ],
  caller_permissions: ['human'],
  delivery: 'input',
};

/** Autocomplete and submission share one read per chat. A failed read can be retried. */
export function commandLoader(
  sessionId: string,
  signal: AbortSignal,
  receive: (commands: Command[]) => void,
  fail: (error: unknown) => void,
) {
  let pending: Promise<boolean> | undefined;
  let loaded = false;
  return (refresh = false) => {
    if (signal.aborted) return false;
    if (pending) return pending;
    if (loaded && !refresh) return true;
    loaded = false;
    pending = catalogue(sessionId, signal)
      .then((commands) => {
        if (signal.aborted) return false;
        receive(commands);
        loaded = true;
        return true;
      })
      .catch((error) => {
        if (!signal.aborted) fail(error);
        return false;
      })
      .finally(() => (pending = undefined));
    return pending;
  };
}

/** Human commands from the loaded composition, or native declarations before its first load. */
export async function catalogue(
  sessionId: string,
  signal?: AbortSignal,
): Promise<Command[]> {
  const commands: Command[] = [];
  let next: string | null = null;
  let revision: string | null | undefined;
  for (;;) {
    const page: components['schemas']['Catalog'] = unwrap(
      await apiClient.GET('/sessions/{session_id}/catalog', {
        params: {
          path: { session_id: sessionId },
          query: {
            kind: 'commands',
            limit: 200,
            ...(next ? { next } : {}),
          },
        },
        signal,
      }),
    );
    const loaded = page.loaded;
    if (revision === undefined) {
      revision = loaded.revision;
    } else if (loaded.revision !== revision) {
      throw new ApiError(
        409,
        'catalog_changed',
        'the command catalogue changed; try again',
      );
    }
    if (revision === null) commands.push(...(page.native_commands ?? []));
    commands.push(...loaded.commands);
    if (!loaded.next) break;
    next = loaded.next;
  }
  return commands
    .filter((command) => command.caller_permissions.includes('human'))
    .map((command) => ({
      ...command,
      arguments: command.arguments.filter((field) => field.type !== 'hidden'),
    }));
}

const commandLine = /^(\/[\w:.-]+)(?:\s+([\s\S]*))?$/;

/** A path like /tmp/file can go straight to the transcript. */
export function mayBeCommand(line: string): boolean {
  return commandLine.test(line.trim());
}

/**
 * The command a typed line means, and the text after its name. One name may
 * be both a read and a change (`/model` shows the model, `/model x` sets it):
 * with nothing after the name the read wins, otherwise the change.
 */
export function parse(
  commands: Command[],
  line: string,
): { command: Command; rest: string } | null {
  const match = commandLine.exec(line.trim());
  if (!match) return null;
  const candidates = commands.filter(
    (command) => command.slash_name === match[1],
  );
  const rest = match[2]?.trim() ?? '';
  const order: Command['delivery'][] = rest
    ? ['mutation', 'input', 'read']
    : ['read', 'input', 'mutation'];
  for (const delivery of order) {
    const command = candidates.find(
      (candidate) => candidate.delivery === delivery,
    );
    // Trailing prose is not an invocation of a command that takes no arguments.
    if (command) {
      if (rest && command.arguments.length === 0) continue;
      return { command, rest };
    }
  }
  return null;
}

/** One entry per name for the menu, filtered by what has been typed of it. */
export function suggest(commands: Command[], typed: string): Command[] {
  const seen = new Set<string>();
  const unique = commands.filter(
    (command) => !seen.has(command.slash_name) && seen.add(command.slash_name),
  );
  return rank(unique, typed.slice(1), (command) => [
    command.slash_name.slice(1),
    command.description,
  ]);
}

/**
 * The text typed after a command's name as its arguments, the way the
 * terminal reads it (cli/internal/daemon/commands.go): words fill them in
 * order and the last takes the rest of the line, or a JSON object names them.
 */
export function form(command: Command, text: string): Record<string, unknown> {
  let rest = text.trim();
  if (command.arguments.length > 1 && rest.startsWith('{'))
    return JSON.parse(rest);
  const fields: Record<string, unknown> = {};
  command.arguments.forEach((argument, index) => {
    let word = rest;
    if (index < command.arguments.length - 1) {
      const end = rest.search(/\s/);
      [word, rest] =
        end < 0 ? [rest, ''] : [rest.slice(0, end), rest.slice(end).trim()];
    } else rest = '';
    if (!word && !argument.required) return;
    fields[argument.name] =
      argument.type === 'integer'
        ? Number(word)
        : argument.type === 'boolean'
          ? word === 'true'
          : argument.type === 'choice'
            ? chosen(argument, word)
            : word;
  });
  if (rest) throw new Error(`${command.slash_name} takes no arguments`);
  return fields;
}

/** A choice typed by its label or its value, as the value it sends (`default` may send null). */
function chosen(argument: Command['arguments'][number], word: string): unknown {
  if (!argument.choices.length) return word;
  const choice = argument.choices.find(
    (choice) =>
      choice.label === word ||
      choice.value === word ||
      JSON.stringify(choice.value) === word,
  );
  if (!choice)
    throw new Error(
      `choose one of ${argument.choices.map((choice) => choice.label).join(', ')}`,
    );
  return choice.value;
}

function at(root: unknown, pointer = ''): unknown {
  let value = root;
  for (const token of pointer.split('/').slice(1)) {
    const key = token.replaceAll('~1', '/').replaceAll('~0', '~');
    value =
      value && typeof value === 'object'
        ? (value as Record<string, unknown>)[key]
        : undefined;
  }
  return value;
}

function resolve(
  binding: Binding,
  session: unknown,
  fields: Record<string, unknown>,
): unknown {
  if (binding.source === 'literal') return binding.value;
  return at(
    binding.source === 'session'
      ? session
      : binding.source === 'form'
        ? fields
        : undefined,
    binding.pointer,
  );
}

/** Runs a command: an input goes to the session; an operation is called and its answer returned. */
export async function invoke(
  sessionId: string,
  command: Command,
  text: string,
  inputId: string,
): Promise<Outcome | null> {
  const fields = form(command, text);
  if (command.delivery === 'input') {
    await sendCommand(sessionId, inputId, command.command_id, fields);
    return null;
  }
  const operation = command.operation;
  if (operation.operation_id === 'putCompaction') {
    if (
      command.delivery !== 'mutation' ||
      operation.method !== 'PUT' ||
      operation.path_template !==
        '/sessions/{session_id}/compactions/{action_id}'
    )
      throw new Error('invalid compaction operation declaration');
    const result = await compactSession(
      sessionId,
      fields.strategy as string | undefined,
    );
    if (result.state === 'failed') {
      const selection = result.selection_applied
        ? ' Strategy selection was saved.'
        : '';
      throw new Error(
        `${result.failure?.detail ?? 'Compaction failed.'}${selection}`,
      );
    }
    return { command: command.slash_name, ok: true, result };
  }
  const session = unwrap(
    await apiClient.GET('/sessions/{session_id}', {
      params: { path: { session_id: sessionId } },
    }),
  );
  let path = operation.path_template;
  for (const [name, binding] of Object.entries(operation.path))
    path = path.replace(
      `{${name}}`,
      encodeURIComponent(String(resolve(binding, session, fields))),
    );
  const query: Record<string, string> = {};
  for (const [name, binding] of Object.entries(operation.query)) {
    const value = resolve(binding, session, fields);
    if (value !== undefined) query[name] = String(value);
  }
  const headers: Record<string, string> = {};
  for (const [name, binding] of Object.entries(operation.headers)) {
    const value = resolve(binding, session, fields);
    if (value !== undefined) headers[name] = String(value);
  }
  let body: Record<string, unknown> | undefined;
  for (const [pointer, binding] of Object.entries(operation.body)) {
    const value = resolve(binding, session, fields);
    if (value === undefined) continue;
    body ??= {};
    let target = body;
    const tokens = pointer.split('/').slice(1);
    for (const token of tokens.slice(0, -1))
      target = (target[token] ??= {}) as Record<string, unknown>;
    target[tokens.at(-1)!] = value;
  }
  if (operation.method !== 'GET') body ??= {};
  const { machine } = sessionTarget(sessionId);
  const result = await sendRaw(operation.method, path, {
    machine,
    query,
    headers,
    body,
  });
  if (command.slash_name === '/model' && command.delivery === 'mutation')
    await saveDefaultModel(
      (fields.provider_profile as string | undefined) ??
        session.provider_profile,
      fields.model as string,
      machine,
    );
  return { command: command.slash_name, ok: true, result };
}
