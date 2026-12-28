// The Discord bot edit form: a draft based on one configuration revision of
// the bot, which a save sends as its ETag. A field counts as edited when it
// differs from the bot the draft is based on, and a save sends only edited
// fields. When a configuration write lands elsewhere, the draft moves onto
// it: fields left as they were take the new values. A write that also changed
// an edited field leaves the draft on the older ETag, so the daemon refuses
// the save (412) and nothing typed overwrites the change unseen. After that
// refusal the form that saved moves onto the bot, keeps what was typed, and
// names the fields that collided.

import type { components } from '../api.gen';

type Schemas = components['schemas'];
export type DiscordEditBot = Pick<
  Schemas['DiscordBot'],
  'id' | 'name' | 'owner_id' | 'etag'
>;

type StoredField = 'name' | 'owner';
export type DiscordEditField = StoredField | 'token';

export interface DiscordEdit {
  id: string;
  /** This form instance, so a refusal moves only the form that saved. */
  form: number;
  name: string;
  owner: string;
  token: string;
  base: { name: string; owner: string };
  etag: string;
  /** Edited fields another client also changed, kept as typed. */
  conflicts: DiscordEditField[];
  /** Move onto the bot on the next load, after this form's save was refused. */
  rebase: boolean;
}

export type DiscordEditPatch = Pick<
  Schemas['DiscordBotPatch'],
  'name' | 'owner_id' | 'token'
>;

const fields: StoredField[] = ['name', 'owner'];
let forms = 0;

const stored = (bot: DiscordEditBot) => ({
  name: bot.name,
  owner: bot.owner_id,
});

export function openEdit(bot: DiscordEditBot): DiscordEdit {
  return {
    id: bot.id,
    form: ++forms,
    name: bot.name,
    owner: bot.owner_id,
    token: '',
    base: stored(bot),
    etag: bot.etag,
    conflicts: [],
    rebase: false,
  };
}

/** Whether a stored field was typed away from the bot the draft is on. */
export function edited(edit: DiscordEdit, field: StoredField): boolean {
  return edit[field].trim() !== edit.base[field];
}

function collisions(
  edit: DiscordEdit,
  bot: DiscordEditBot,
): DiscordEditField[] {
  const now = stored(bot);
  const clashes: DiscordEditField[] = fields.filter(
    (field) =>
      edited(edit, field) &&
      now[field] !== edit.base[field] &&
      now[field] !== edit[field].trim(),
  );
  if (bot.etag !== edit.etag && edit.token.trim()) clashes.push('token');
  return clashes;
}

/** The form after the list reloads; null when the bot is gone. */
export function followEdit(
  edit: DiscordEdit,
  bots: DiscordEditBot[],
): DiscordEdit | null {
  const bot = bots.find((item) => item.id === edit.id);
  if (!bot) return null;
  const clashes = collisions(edit, bot);
  if (bot.etag === edit.etag || (!edit.rebase && clashes.length)) {
    return { ...edit, rebase: false };
  }
  const now = stored(bot);
  return {
    ...edit,
    name: edited(edit, 'name') ? edit.name : now.name,
    owner: edited(edit, 'owner') ? edit.owner : now.owner,
    base: now,
    etag: bot.etag,
    conflicts: clashes,
    rebase: false,
  };
}

/** The open form after the daemon refused the save of form `form`: marked
 * to move onto the bot when the list reloads if it is that form, and as it
 * was otherwise, since a form opened since then saw no refusal. */
export function refuse(
  edit: DiscordEdit | null,
  form: number,
): DiscordEdit | null {
  return edit && edit.form === form ? { ...edit, rebase: true } : edit;
}

/** The PATCH a save sends: its ETag and only the edited fields; null when
 * nothing is edited. */
export function submission(
  edit: DiscordEdit,
): { etag: string; patch: DiscordEditPatch } | null {
  const patch: DiscordEditPatch = {};
  if (edited(edit, 'name')) patch.name = edit.name.trim();
  if (edited(edit, 'owner')) patch.owner_id = edit.owner.trim();
  if (edit.token.trim()) patch.token = edit.token.trim();
  return Object.keys(patch).length ? { etag: edit.etag, patch } : null;
}

/** Orders list reads against each other and against a saved bot shown at
 * once: a read started before the newest one shown is dropped. */
export function sequence() {
  let started = 0;
  let shown = 0;
  return {
    /** A read begins; its number. */
    start: () => ++started,
    /** Whether the read numbered `read` is newer than what is shown, which
     * it then becomes. */
    take(read: number) {
      if (read < shown) return false;
      shown = read;
      return true;
    },
    /** A saved bot is shown: every read started before now is older. */
    applied() {
      shown = ++started;
    },
  };
}
