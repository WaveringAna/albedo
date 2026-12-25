<script lang="ts">
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';
  import Textarea from '../ui/parts/Textarea.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import {
    agentEditing,
    agentSignIn,
    knownAgents,
    type AgentDraft,
  } from './providers';

  // The fields of a setup an external agent runs: how to start the agent and
  // what it falls back to. The parent owns saving; this only edits `draft`.
  // `compact` is the connect flow: the command stays up front unless the
  // option already names one, and the rest waits behind a disclosure.
  let {
    draft = $bindable(),
    fallbacks,
    compact = false,
    presetCommand = '',
    editing = false,
  }: {
    draft: AgentDraft;
    /** The setups that can send the session's own requests, such as titles. */
    fallbacks: string[];
    compact?: boolean;
    /** The command the chosen option already names, such as `agy acp`. */
    presetCommand?: string;
    /** The setup is saved already, so saving asks the agent nothing. */
    editing?: boolean;
  } = $props();
</script>

{#snippet command()}
  <div class="short">
    <Field label="command" help="the program and its arguments" required>
      {#snippet control({ id, describedby })}
        <Input
          {id}
          aria-describedby={describedby}
          mono
          bind:value={draft.command}
          spellcheck="false"
          placeholder={presetCommand ||
            (compact ? 'e.g. opencode acp' : 'agy acp')}
          required
        />
      {/snippet}
    </Field>
  </div>
{/snippet}

{#snippet rest()}
  <div class="short">
    <Field label="agent">
      {#snippet control({ id })}
        <Select {id} bind:value={draft.flavor}>
          {#each knownAgents as known (known.id)}<option
              value={known.agent!.flavor}
            >
              {known.label === known.name
                ? known.label
                : `${known.label} (${known.name})`}
            </option>{/each}
          <option value="">Another ACP agent</option>
        </Select>
      {/snippet}
    </Field>
  </div>
  <Field label="environment" help="optional, one per line">
    {#snippet control({ id, describedby })}
      <Textarea
        {id}
        aria-describedby={describedby}
        mono
        bind:value={draft.environment}
        rows={2}
        spellcheck="false"
        placeholder={'KEY=value\nKEY=$VAR'}
      />
    {/snippet}
  </Field>
  <p class="hint">
    <code>KEY=$VAR</code> reads VAR from the daemon's environment. Write a secret
    that way: a plain value is saved in config.json.
  </p>
  <div class="short">
    <Field label="fallback" help="writes titles and answers side questions">
      {#snippet control({ id, describedby })}
        <Select {id} aria-describedby={describedby} bind:value={draft.fallback}>
          <option value="">none</option>
          {#if draft.fallback && !fallbacks.includes(draft.fallback)}<option
              value={draft.fallback}
            >
              {draft.fallback} (not a usable setup)
            </option>{/if}
          {#each fallbacks as name (name)}<option value={name}>
              {name}
            </option>{/each}
        </Select>
      {/snippet}
    </Field>
  </div>
{/snippet}

<div class="agent">
  {#if compact}
    {#if presetCommand}
      <p class="lead">
        Runs turns through <code>{draft.command.trim() || presetCommand}</code>.
        Next it is asked which models it has.
      </p>
    {:else}
      {@render command()}
      <p class="hint">
        The agent signs in by itself. Next it is asked which models it has.
      </p>
    {/if}
    <details class="tune">
      <summary>
        <Icon name="chevron-right" size={14} class="chev" />
        {presetCommand
          ? 'command, environment and fallback'
          : 'environment and fallback'}
      </summary>
      <div class="tune-body">
        {#if presetCommand}{@render command()}{/if}
        {@render rest()}
      </div>
    </details>
  {:else}
    {@render command()}
    {@render rest()}
    <p class="hint">{editing ? agentEditing : agentSignIn}</p>
  {/if}
</div>

<style>
  .agent,
  .tune-body {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: var(--space-6);
    max-width: 520px;
  }
  .short {
    max-width: 320px;
  }
  p {
    margin: 0;
  }
  .lead {
    color: var(--muted);
    line-height: 1.5;
  }
  .hint {
    margin-top: calc(-1 * var(--space-3));
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.45;
  }
  code {
    padding: 0.1em 0.35em;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-xs);
  }
  /* A collapsible: a quiet line that says what is folded. */
  .tune summary {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: fit-content;
    margin: 0 -6px;
    padding: 4px 6px;
    color: var(--muted);
    list-style: none;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  .tune summary::-webkit-details-marker {
    display: none;
  }
  .tune summary:hover {
    color: var(--text);
    background: var(--hover);
  }
  .tune summary :global(.chev) {
    transition: transform var(--dur-base) var(--ease-out);
  }
  .tune[open] > summary :global(.chev) {
    transform: rotate(90deg);
  }
  .tune-body {
    padding-top: var(--space-5);
  }
  @media (prefers-reduced-motion: reduce) {
    .tune summary :global(.chev) {
      transition: none;
    }
  }
</style>
