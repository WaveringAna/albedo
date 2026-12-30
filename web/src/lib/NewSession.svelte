<script lang="ts">
  import { onDestroy, tick, untrack } from 'svelte';
  import {
    ApiError,
    browse,
    createSession,
    eachCatalogue,
    knownHosts,
    personaWithEtag,
    personas,
    promptsForPersona,
    profiles,
    recentWorkspaces,
    sendMessage,
    uuidv7,
    type Directory,
    type Model,
    type Persona,
    type PersonaDetail,
    type Profile,
    type LoginTerms,
    type RecentWorkspace,
    type Session,
  } from './api';
  import { boards } from './board/boards.svelte';
  import TermsDialog from './TermsDialog.svelte';
  import { termsFor } from './runtime/terms.svelte';
  import { sessionKey, sessionTarget } from './api/transport';
  import { effortTone } from './transcript/context';
  import EffortBar from './EffortBar.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import Loading from './ui/parts/Loading.svelte';
  import InputGroup from './ui/parts/InputGroup.svelte';
  import Select from './ui/parts/Select.svelte';
  import Textarea from './ui/parts/Textarea.svelte';
  import Dialog from './ui/parts/Dialog.svelte';
  import {
    bareHost,
    folderRequest,
    hostRows,
    parseQuery,
    splitHost,
    upQuery,
  } from './chat/folderQuery';
  import { homePath, rank } from './ui/format';
  import {
    effortChoices,
    effectiveEffort,
    choiceForLevel,
    modelName,
    modelNameIndex,
    hostPrefix,
    proxyProfiles,
    startingEffort,
  } from './ui/modelEffort';
  import {
    isPersonaSelectionBlocked,
    resolvedPersonaEffort,
    resolvedPersonaModel,
    syncResolvedPersonaRow,
  } from './sessions/newSessionPersona';
  import { dismissal, fitted, keepFocus } from './ui/popover';
  import { sessions } from './sessions/sessions.svelte';

  // Starting a session as three cards, one question each: where, which
  // model, what to do. The trail along the top says what was picked and
  // leads back to each card; Esc steps back. A dialog on the canvas, the
  // whole screen on a phone.
  let {
    machine,
    onmachine,
    onclose,
  }: {
    machine: string;
    onmachine: (id: string) => void;
    onclose: () => void;
  } = $props();
  const terms = termsFor(untrack(() => machine));

  // `inside` is a listed folder you can open; the listed folder itself has it false.
  type FolderRow = {
    key: string;
    name: string;
    note: string;
    location: string | null;
    complete: string;
    inside?: boolean;
  };
  type ModelRow = {
    key: string;
    profile: string;
    model: string;
    label: string;
    efforts: string[] | null;
    defaultEffort: string | null;
    defaultEffortSource: string | null;
    cyberAccess: null | 'daybreak_blue';
    blueReason: string | null;
  };

  const QUESTIONS = ['where to?', 'which model?', 'what should we do?'];
  const USED = 3;

  let dialog = $state<HTMLDialogElement>();
  let step = $state(0);
  // The trail wraps on a narrow dialog; the steps below give up that height.
  let headHeight = $state(24);
  let stepAtKey = 0;

  let recent = $state.raw<RecentWorkspace[]>([]);
  let hosts = $state.raw<string[]>([]);
  let hostStates = $state.raw<Record<string, string>>({});
  let listings = $state.raw<Record<string, Directory | Error | null>>({});
  let query = $state('');
  let hi = $state(0);
  let folder = $state<string | null>(null);
  let hostOpen = $state(false);
  let hostQuery = $state('');
  let hostHi = $state(0);
  let hostWrap = $state<HTMLElement>();

  $effect(() =>
    hostOpen
      ? dismissal(
          (target) => !!hostWrap?.contains(target),
          () => (hostOpen = false),
        )
      : undefined,
  );

  let all = $state.raw<Profile[]>([]);
  let fallback = $state<string | null>(null);
  type Catalogue = {
    items: Model[];
    byId: Map<string, Model>;
    names: ReturnType<typeof modelNameIndex>;
  };
  let catalog = $state.raw<Record<string, Catalogue>>({});
  let profilesLoading = $state(true);
  /** Profiles whose models are still on their way. */
  let awaited = $state.raw<string[]>([]);
  let catalogProblem = $state('');
  let filter = $state('');
  let highlighted = $state<string | null>(null);
  let picked = $state<ModelRow | null>(null);
  let effort = $state<string | null>('inherit');
  let personaRows = $state<Persona[]>([]);
  let personaId = $state('');
  let selectedPersonaDetail = $state<PersonaDetail | null>(null);
  let personaResolving = $state(false);
  let personaLoading = $state(false);
  let personaProblem = $state('');
  let personaDiscovery = 0;

  let text = $state('');
  let starting = $state(false);
  let choiceLocked = $state(false);
  let problem = $state('');
  let startDetail = $state('');
  let made: Session | null = null;
  const sendId = uuidv7();
  const futureSessionId = sessionKey(
    untrack(() => machine),
    uuidv7(),
  );

  onDestroy(keepFocus());

  $effect(() => {
    knownHosts(machine).then(
      (found) => {
        hosts = found.map((host) => host.target);
        hostStates = Object.fromEntries(
          found.map((host) => [bareKey(host.target), host.state]),
        );
      },
      () => {},
    );
    profiles(machine)
      .then((found) => {
        all = found.profiles;
        const proxies = proxyProfiles(all);
        fallback = found.fallback ?? found.profiles[0]?.id ?? null;
        awaited = found.profiles.map((p) => p.id);
        eachCatalogue(
          found.profiles,
          { sessionId: futureSessionId, initial: true },
          (profile, { items, error }) => {
            awaited = awaited.filter((id) => id !== profile);
            catalog = {
              ...catalog,
              [profile]: {
                items,
                byId: new Map(items.map((m) => [m.id, m])),
                names: modelNameIndex(items, proxies.has(profile)),
              },
            };
            if (error)
              catalogProblem = `couldn't verify model access for ${profile}: ${error.message}`;
          },
        );
      })
      .catch(
        (error) =>
          (problem = `couldn't load provider setups: ${String((error as Error).message ?? error)}`),
      )
      .finally(() => (profilesLoading = false));
  });

  $effect(() => {
    const request = new AbortController();
    recent = [];
    recentWorkspaces(sessions.defaults.worktree, request.signal, machine).then(
      (found) => {
        if (!request.signal.aborted) recent = found;
      },
      () => {},
    );
    return () => request.abort();
  });

  // where

  const parsed = $derived(parseQuery(query));
  const listed = $derived(
    parsed.kind === 'listing' ? folderRequest(parsed.dir) : null,
  );
  const listing = $derived(listed ? listings[listed] : undefined);

  $effect(() => {
    const location = listed;
    if (!location || location in listings) return;
    listings = { ...listings, [location]: null };
    browse(location, machine).then(
      (found) => (listings = { ...listings, [location]: found }),
      (error) =>
        (listings = {
          ...listings,
          [location]: error instanceof Error ? error : new Error(String(error)),
        }),
    );
  });

  /** A location as it reads in the field: a local one under ~, a remote one led by its host. */
  function typedOf(location: string): string {
    const [host, path] = splitHost(location);
    return host ? `${host}:${homePath(path)}` : homePath(location);
  }

  function nameOf(location: string): string {
    const [, path] = splitHost(location);
    return path.replace(/\/+$/, '').split('/').pop() || path;
  }

  const bareKey = (host: string) => bareHost(host).toLowerCase();

  function uniqueByBare(list: string[]): string[] {
    const seen = new Set<string>();
    return list.filter((h) => {
      const key = bareKey(h);
      if (seen.has(key)) return false;
      seen.add(key);
      return true;
    });
  }

  function isOfflineHost(host: string): boolean {
    const state = hostStates[bareKey(host)];
    return (
      state === 'unreachable' ||
      state === 'unsupported' ||
      state === 'needs_auth'
    );
  }

  function offlineLast(list: string[]): string[] {
    return [
      ...list.filter((h) => !isOfflineHost(h)),
      ...list.filter(isOfflineHost),
    ];
  }

  // Remote hosts sessions worked on lead, followed by the daemon's ssh config and known_hosts; offline hosts sort last.
  const recentHosts = $derived(
    offlineLast(
      uniqueByBare(
        recent.flatMap((entry) => splitHost(entry.location)[0] ?? []),
      ),
    ),
  );
  const known = $derived(offlineLast(uniqueByBare([...recentHosts, ...hosts])));
  const recentBare = $derived(new Set(recentHosts.map(bareKey)));
  const activeHost = $derived(splitHost(query)[0]);
  const chipHosts = $derived.by(() => {
    const base = known.slice(0, 2);
    if (activeHost && !base.some((h) => bareKey(h) === bareKey(activeHost))) {
      return [activeHost, ...base.slice(0, 1)];
    }
    return base;
  });
  const menuHosts = $derived.by(() => {
    const q = hostQuery.trim();
    const matched = rank(known, q, bareHost);
    if (q && !q.includes('/') && !/\s/.test(q)) {
      const clean = q.replace(/:.*$/, '');
      const key = clean.toLowerCase();
      if (
        clean &&
        !known.some((h) => h.toLowerCase() === key || bareKey(h) === key)
      ) {
        return [...matched, `+${clean}`];
      }
    }
    return matched;
  });

  function pickHost(target: string | null) {
    hostOpen = false;
    hostQuery = '';
    hostHi = 0;
    if (!target) {
      setQuery('');
      return;
    }
    const clean = target.startsWith('+') ? target.slice(1) : target;
    setQuery(`${clean}:`);
  }

  function hostMenuKey(event: KeyboardEvent) {
    const move = moveOf(event);
    if (move) {
      event.preventDefault();
      event.stopPropagation();
      if (menuHosts.length)
        hostHi = (hostHi + move + menuHosts.length) % menuHosts.length;
    } else if (event.key === 'Enter' && !event.isComposing) {
      event.preventDefault();
      event.stopPropagation();
      if (menuHosts[hostHi]) pickHost(menuHosts[hostHi]);
    } else if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      hostOpen = false;
    }
  }

  const folderRows = $derived.by((): FolderRow[] => {
    if (parsed.kind === 'listing') {
      if (!listing || listing instanceof Error) return [];
      const hidden = parsed.segment.startsWith('.');
      const items = listing.items.filter((item) => hidden || !item.hidden);
      const here = parsed.segment
        ? []
        : [
            {
              key: `here:${listing.directory}`,
              name: nameOf(listing.directory),
              note: 'current',
              location: listing.directory,
              complete: parsed.dir,
              inside: false,
            },
          ];
      const children = rank(items, parsed.segment, (item) => item.name).map(
        (item) => ({
          key: item.location,
          name: item.name,
          note: item.vcs ?? '',
          location: item.location,
          complete: parsed.dir + item.name,
          inside: true,
        }),
      );
      return [...here, ...children];
    }
    const folders =
      parsed.kind === 'recent'
        ? rank(recent, parsed.segment, (entry) => nameOf(entry.location))
        : [];
    return [
      ...folders.map((entry) => {
        const [host, path] = splitHost(entry.location);
        return {
          key: entry.location,
          name: nameOf(entry.location),
          note: host
            ? `on ${bareHost(host)}`
            : homePath(path.replace(/\/[^/]*\/?$/, '')) || '/',
          location: entry.location,
          complete: typedOf(entry.location),
        };
      }),
      ...hostRows(parsed, known).map((host) => ({
        key: `host:${host}`,
        name: bareHost(host),
        note: host.includes('@') ? host.slice(0, host.lastIndexOf('@')) : '',
        location: null,
        complete: `${host}:`,
      })),
    ];
  });

  const ghost = $derived.by(() => {
    const row = folderRows[hi];
    if (
      !query ||
      !row ||
      !row.complete.toLowerCase().startsWith(query.toLowerCase())
    )
      return '';
    return row.complete.slice(query.length);
  });

  function setQuery(next: string) {
    query = next;
    hi = 0;
    revealHighlight();
  }

  function choose(row: FolderRow | undefined) {
    if (!row || choiceLocked) return;
    if (!row.location) return setQuery(row.complete);
    folder = row.location;
    const generation = ++personaDiscovery;
    personaLoading = true;
    personaProblem = '';
    personaRows = [];
    personaId = '';
    selectedPersonaDetail = null;
    personaResolving = false;
    effort = 'inherit';
    personas(row.location, machine)
      .then(
        (found) => {
          if (generation === personaDiscovery) personaRows = found;
        },
        (error) => {
          if (
            generation === personaDiscovery &&
            !(error instanceof ApiError && error.status === 404)
          )
            personaProblem = `Could not load personas: ${String((error as Error).message ?? error)}`;
        },
      )
      .finally(() => {
        if (generation === personaDiscovery) personaLoading = false;
      });
    step = 1;
    highlighted = picked?.key ?? null;
    filter = '';
    revealHighlight();
  }

  const moveOf = (event: KeyboardEvent): number | undefined =>
    ({ ArrowDown: 1, ArrowUp: -1 })[event.key] ??
    (event.ctrlKey ? { n: 1, p: -1 }[event.key] : undefined);
  const caretAtEnd = (field: HTMLInputElement) =>
    field.selectionStart === field.value.length &&
    field.selectionEnd === field.value.length;

  function whereKey(event: KeyboardEvent) {
    const move = moveOf(event);
    if (move) {
      event.preventDefault();
      if (folderRows.length) {
        hi = (hi + move + folderRows.length) % folderRows.length;
        revealHighlight();
      }
    } else if (event.key === 'Enter' && !event.isComposing) {
      event.preventDefault();
      choose(folderRows[hi]);
    } else if (event.key === 'Tab' && !event.shiftKey) {
      const row = folderRows[hi];
      if (!row || row.inside === false) return;
      event.preventDefault();
      setQuery(row.location ? `${row.complete}/` : row.complete);
    } else if (
      event.key === 'Backspace' &&
      query.endsWith('/') &&
      query.length > 2 &&
      caretAtEnd(event.currentTarget as HTMLInputElement)
    ) {
      event.preventDefault();
      setQuery(upQuery(query));
    }
  }

  // which model

  const profileOf = (id: string) => all.find((p) => p.id === id);

  function rowOf(profile: string, model: string, blue = false): ModelRow {
    const entry = catalog[profile]?.byId.get(model);
    return {
      key: `${profile}/${model}${blue ? ':daybreak_blue' : ''}`,
      profile,
      model,
      label: modelName(entry ?? { id: model }, catalog[profile]?.names),
      efforts: entry ? entry.efforts : null,
      defaultEffort: entry?.default_effort ?? null,
      defaultEffortSource: entry?.default_effort_source ?? null,
      cyberAccess: blue ? 'daybreak_blue' : null,
      blueReason:
        !blue && entry?.cyber_access?.status === 'unknown'
          ? (entry.cyber_access.detail ?? 'Catalog metadata is unavailable')
          : null,
    };
  }

  function rowsOf(profile: string, model: string): ModelRow[] {
    const entry = catalog[profile]?.byId.get(model);
    return [
      rowOf(profile, model),
      ...(entry?.cyber_access?.status === 'supported'
        ? [rowOf(profile, model, true)]
        : []),
    ];
  }

  const personaModel = $derived(resolvedPersonaModel(selectedPersonaDetail));
  const personaBlocked = $derived(
    isPersonaSelectionBlocked({
      loading: personaLoading,
      resolving: personaResolving,
      personaId,
      detail: selectedPersonaDetail,
    }),
  );

  // Keep the imported default available when its known profile omits it.
  const everyModel = $derived.by(() => {
    const rows = all.flatMap((p) =>
      catalog[p.id]?.items.length
        ? catalog[p.id].items.flatMap((m) => rowsOf(p.id, m.id))
        : p.model
          ? [rowOf(p.id, p.model)]
          : [],
    );
    if (personaModel) {
      const profile = all.find((p) => personaModel.startsWith(`${p.id}/`));
      if (profile) {
        const model = personaModel.slice(profile.id.length + 1);
        if (
          !rows.some((row) => row.profile === profile.id && row.model === model)
        )
          rows.unshift(rowOf(profile.id, model));
      }
    }
    return rows;
  });

  function choosePersona(id: string) {
    const generation = ++personaDiscovery;
    personaId = id;
    personaProblem = '';
    personaResolving = false;
    selectedPersonaDetail = null;
    picked = null;
    highlighted = null;
    effort = 'inherit';
    if (!id || !folder) return;
    personaResolving = true;
    personaWithEtag(folder, id, machine)
      .then(({ value }) => {
        if (generation !== personaDiscovery || personaId !== id) return;
        selectedPersonaDetail = value;
        effort = resolvedPersonaEffort(value);
        picked = null;
        highlighted = null;
        personaRows = syncResolvedPersonaRow(personaRows, value);
        revealHighlight();
      })
      .catch((error) => {
        if (generation === personaDiscovery)
          personaProblem = `Could not load prompt values: ${String((error as Error).message ?? error)}`;
      })
      .finally(() => {
        if (generation === personaDiscovery) personaResolving = false;
      });
  }

  const preset = $derived(fallback ? profileOf(fallback) : undefined);

  // The models of the latest sessions, then the default /model set.
  const lead = $derived.by(() => {
    const keys = new Set<string>();
    const rows: ModelRow[] = [];
    const add = (
      profile: string | null | undefined,
      model: string | null | undefined,
    ) => {
      const key = `${profile}/${model}`;
      if (!profile || !model || keys.has(key) || !profileOf(profile)) return;
      keys.add(key);
      rows.push(...rowsOf(profile, model));
    };
    for (const session of sessions.all
      .filter((item) => sessionTarget(item.id).machine === machine)
      .sort((a, b) =>
        (b.activity_at ?? '').localeCompare(a.activity_at ?? ''),
      )) {
      if (rows.length >= USED) break;
      add(session.provider_profile, session.model);
    }
    add(preset?.id, preset?.model);
    return rows;
  });
  const defaultKey = $derived(
    (personaModel
      ? everyModel.find((row) => `${row.profile}/${row.model}` === personaModel)
          ?.key
      : null) ?? (preset?.model ? `${preset.id}/${preset.model}` : null),
  );

  const modelRows = $derived(
    filter.trim()
      ? rank(everyModel, filter, (row) => [
          row.label.slice(
            hostPrefix(row.model, catalog[row.profile]?.names.proxy ?? false)
              .length,
          ),
          row.model,
          row.cyberAccess
            ? 'Daybreak Blue'
            : row.blueReason
              ? 'Daybreak Blue unverified'
              : 'Standard',
          row.profile,
        ])
      : [
          ...lead,
          ...everyModel.filter(
            (row) => !lead.some((first) => first.key === row.key),
          ),
        ],
  );
  const mhi = $derived(
    Math.max(
      0,
      modelRows.findIndex(
        (row) =>
          row.key === (highlighted ?? (filter.trim() ? null : defaultKey)),
      ),
    ),
  );
  const current = $derived(modelRows[mhi]);
  // A model can be picked before its catalogue lands with its reasoning levels.
  const chosen = $derived(
    everyModel.find((row) => row.key === picked?.key) ?? picked,
  );
  const lockedModel = $derived(
    chosen ?? everyModel.find((row) => row.key === defaultKey) ?? modelRows[0],
  );

  const shownEffort = $derived(lockedModel ? effort : null);

  function lockModel(row: ModelRow | undefined) {
    if (!row || choiceLocked || personaBlocked) return;
    picked = row;
    highlighted = row.key;
    if (row.efforts)
      effort = startingEffort(
        effort,
        row.efforts,
        row.defaultEffort,
        row.defaultEffortSource,
        profileOf(row.profile)?.effort,
      );
    step = 2;
  }

  function pickEffort(next: string) {
    if (!lockedModel || choiceLocked || personaBlocked) return;
    picked = lockedModel;
    effort = next;
  }

  function modelKey(event: KeyboardEvent) {
    if (personaBlocked || choiceLocked) return;
    const move = moveOf(event);
    const profileEffort = lockedModel
      ? profileOf(lockedModel.profile)?.effort
      : null;
    const modelDefault = lockedModel?.defaultEffort;
    const efforts = effortChoices(
      lockedModel?.efforts ?? [],
      shownEffort,
      modelDefault,
      profileEffort,
    );
    if (move) {
      event.preventDefault();
      if (modelRows.length) {
        highlighted =
          modelRows[(mhi + move + modelRows.length) % modelRows.length].key;
        revealHighlight();
      }
    } else if (
      (event.key === 'ArrowLeft' || event.key === 'ArrowRight') &&
      !filter &&
      efforts.length
    ) {
      event.preventDefault();
      const at = efforts.indexOf(
        effectiveEffort(shownEffort, modelDefault, profileEffort) ?? 'inherit',
      );
      const next =
        (at < 0 ? efforts.length - 1 : at) +
        (event.key === 'ArrowRight' ? 1 : -1);
      effort = choiceForLevel(
        efforts[Math.max(0, Math.min(efforts.length - 1, next))],
        shownEffort,
        modelDefault,
        profileEffort,
      );
    } else if (event.key === 'Enter' && !event.isComposing) {
      event.preventDefault();
      lockModel(current);
    }
  }

  // the trail and the face

  const pickedEffort = $derived(picked ? effort : null);

  const FACES: Record<string, string> = {
    none: '(－ω－) zz',
    low: '(－ω－) zz',
    medium: '(・ω・)',
    high: '(•̀ω•́ )✧',
    xhigh: '(ﾉﾟДﾟ)ﾉ !!',
  };
  const face = $derived.by(() => {
    if (step === 2) return text.trim() ? 'φ(・ω・ )' : '(｀・ω・´)ゞ';
    if (step === 1) return FACES[effortTone(shownEffort) ?? ''] ?? '(・ω・)?';
    if (query && !folderRows.length && listing !== null) return '(・_・;)';
    if (parsed.kind === 'listing')
      return splitHost(parsed.dir)[0] ? '( ・ω・)ノ~' : '( •̀ω•́ )ゞ';
    return query ? '(・ω・ )?' : '( ˘ω˘ )';
  });

  function goto(card: number) {
    if (choiceLocked) return;
    step = card;
    setQuery('');
    filter = '';
    highlighted = picked?.key ?? null;
    revealHighlight();
  }

  function back() {
    if (starting) return;
    if (choiceLocked) return onclose();
    if (hostOpen) {
      hostOpen = false;
      return;
    }
    if (step > 0) step--;
    else if (query) setQuery('');
    else onclose();
  }

  // A first message on a profile whose sign-in breaks its provider's terms
  // waits behind the warning; edit goes back to the message.
  let warning = $state<LoginTerms | null>(null);
  void terms.refresh();

  function startWarned() {
    const seen = warning;
    warning = null;
    if (seen) void terms.dismiss(seen.id);
    void start(true);
  }

  async function start(warned = false) {
    if (!folder || !picked || starting || personaLoading || personaResolving)
      return;
    if (personaId && !selectedPersonaDetail) return;
    const owed = text.trim() && !warned ? terms.owed(picked.profile) : null;
    if (owed) {
      warning = owed;
      return;
    }
    starting = true;
    choiceLocked = true;
    startDetail = '';
    problem = '';
    try {
      made ??= await createSession(
        folder,
        {
          provider_profile: picked.profile,
          model: picked.model,
          effort: pickedEffort,
          cyber_access: picked.cyberAccess,
        },
        futureSessionId,
        selectedPersonaDetail
          ? promptsForPersona(selectedPersonaDetail)
          : undefined,
        selectedPersonaDetail?.name ?? null,
      );
      if (text.trim()) await sendMessage(made.id, sendId, text);
      if (machine) {
        sessions.adopt(made);
        void sessions.mesh.peers.get(machine)?.refresh();
      } else await sessions.refresh();
      onclose();
      boards.openSession(made);
    } catch (error) {
      problem =
        "couldn't finish starting the session. try again, or close to choose another model or setup.";
      startDetail = String((error as Error).message ?? error);
      starting = false;
    }
  }

  function messageKey(event: KeyboardEvent) {
    if (
      event.key !== 'Enter' ||
      event.shiftKey ||
      event.isComposing ||
      stepAtKey !== 2 ||
      step !== 2
    )
      return;
    if (event.target instanceof HTMLButtonElement) return;
    event.preventDefault();
    start();
  }

  // The list scrolls under a fade while more rows wait below it; the
  // highlighted row is kept in view as the keys move it.
  let list = $state<HTMLElement>();
  let more = $state(false);
  const fade = () =>
    list && (more = list.scrollTop + list.clientHeight < list.scrollHeight - 1);

  function revealHighlight() {
    void tick().then(() => {
      list?.querySelector('.hi')?.scrollIntoView({ block: 'nearest' });
      fade();
    });
  }

  $effect(() => {
    void [folderRows, modelRows, step];
    fade();
  });

  function focusOnMount(field: HTMLInputElement | HTMLTextAreaElement) {
    field.focus();
    field.setSelectionRange(field.value.length, field.value.length);
  }

  const startName = $derived(
    recent[0] ? nameOf(recent[0].location) : 'a folder',
  );
  const folderHost = $derived(folder ? splitHost(folder)[0] : null);
</script>

<Dialog
  bind:element={dialog}
  width="460px"
  fullscreen
  focus=".ask :is(input, textarea)"
  {onclose}
  oncancel={back}
  onclick={(event) => event.target === dialog && onclose()}
  onkeydowncapture={() => (stepAtKey = step)}
  onkeydown={messageKey}
  aria-label="new session"
>
  {#snippet header()}
    <div class="head" bind:clientHeight={headHeight}>
      <div class="trail">
        {#if machine || sessions.mesh.peers.size}
          <span class="bit machine">
            <span class="fixed">on</span>
            {#if step === 0 && !choiceLocked}
              <Select
                size="sm"
                aria-label="session machine"
                value={machine}
                onchange={(event) => onmachine(event.currentTarget.value)}
              >
                <option value="">{sessions.mesh.local || 'local'}</option>
                {#if machine && !sessions.mesh.peers.has(machine)}
                  <option value={machine} disabled>
                    {sessions.mesh.label(machine)}
                  </option>
                {/if}
                {#each sessions.mesh.peers as [id, peer] (id)}
                  <option value={id} disabled={peer.offline}>
                    {sessions.mesh.label(id)}
                  </option>
                {/each}
              </Select>
            {:else}
              <span class="now">{sessions.mesh.label(machine)}</span>
            {/if}
          </span>
        {/if}
        <span class="bit where">
          {#if folder}
            <span class="fixed">in</span>
            <button
              type="button"
              class="pick"
              disabled={choiceLocked}
              onclick={() => goto(0)}
            >
              <span class="u">
                {nameOf(folder)}{folderHost
                  ? ` on ${bareHost(folderHost)}`
                  : ''}
              </span>
            </button>
          {:else}
            <span class="now">in …</span>
          {/if}
        </span>
        {#if step >= 1 || picked}
          <span class="bit using">
            {#if chosen}
              <span class="fixed">using</span>
              {@const pickedName = `${chosen.label}${chosen.cyberAccess ? ' · Daybreak Blue' : ''}`}
              <button
                type="button"
                class="pick"
                title={pickedName}
                disabled={choiceLocked}
                onclick={() => goto(1)}
              >
                <span class="u">{pickedName}</span>
              </button>
              <span class="level" inert={choiceLocked}>
                <EffortBar
                  efforts={chosen.efforts ?? []}
                  value={pickedEffort}
                  defaultEffort={chosen.defaultEffort}
                  defaultEffortSource={chosen.defaultEffortSource}
                  profileEffort={profileOf(chosen.profile)?.effort}
                  profileName={chosen.profile}
                  onpick={pickEffort}
                />
              </span>
              {#if step >= 2}<span class="comma">,</span>{/if}
            {:else}
              <span class="now">using …</span>
            {/if}
          </span>
        {/if}
        {#if step >= 2}
          <span class="bit fixed end">
            <button type="button" class="start" onclick={() => start()}>
              <span class="u">start!</span><kbd>↵</kbd>
            </button>
          </span>
        {/if}
      </div>
      <span class="face" aria-hidden="true">{face}</span>
    </div>
  {/snippet}
  <div class="sheet" style:--head="{headHeight}px">
    {#snippet question(card: number)}
      <span class="q">{QUESTIONS[card]}</span>
    {/snippet}

    {#if step === 0}
      <label class="ask">
        {@render question(0)}
        <span class="field">
          <span class="ghost" aria-hidden="true">{query}<i>{ghost}</i></span>
          <input
            value={query}
            oninput={(event) => setQuery(event.currentTarget.value)}
            onkeydown={whereKey}
            placeholder="{startName}, or a path"
            spellcheck="false"
            autocomplete="off"
            {@attach focusOnMount}
          />
          {#if parsed.kind !== 'listing'}
            <button
              type="button"
              class="aside"
              onpointerdown={(event) => event.preventDefault()}
              onclick={() => setQuery('~/')}
            >
              <Icon name="folder" size={14} />browse
            </button>
          {:else if listing && !(listing instanceof Error) && listing.parent}
            <button
              type="button"
              class="aside"
              onpointerdown={(event) => event.preventDefault()}
              onclick={() => setQuery(`${typedOf(listing.parent!)}/`)}
              aria-label="up a folder"
              title="up a folder (⌫)"
            >
              <Icon name="arrow-up" size={14} />up
            </button>
          {/if}
        </span>
      </label>
      <div class="hosts">
        <button
          type="button"
          class="chip"
          aria-pressed={!activeHost && !hostOpen}
          onclick={() => pickHost(null)}
        >
          local
        </button>
        {#each chipHosts as host (host)}
          <button
            type="button"
            class="chip"
            aria-pressed={activeHost !== null &&
              bareKey(activeHost) === bareKey(host) &&
              !hostOpen}
            onclick={() => pickHost(host)}
          >
            <span class="dot" class:recent={recentBare.has(bareKey(host))}
            ></span>
            <span>{bareHost(host)}</span>
          </button>
        {/each}
        <span class="host-more" bind:this={hostWrap}>
          <button
            type="button"
            class="chip more"
            aria-label="more hosts"
            aria-expanded={hostOpen}
            onclick={() => {
              hostOpen = !hostOpen;
              hostQuery = '';
              hostHi = 0;
            }}
          >
            <Icon name="ellipsis" size={14} />
          </button>
          {#if hostOpen}
            <div
              class="host-menu nowheel holds-wheel"
              role="dialog"
              aria-label="choose a host"
              {@attach fitted(false)}
            >
              <InputGroup size="sm" class="host-search">
                <Icon name="search" size={14} />
                <input
                  bind:value={hostQuery}
                  oninput={() => (hostHi = 0)}
                  onkeydown={hostMenuKey}
                  placeholder="host or user@host"
                  aria-label="find a host"
                  aria-describedby="host-format"
                  spellcheck="false"
                  autocomplete="off"
                  {@attach focusOnMount}
                />
              </InputGroup>
              <div class="host-list">
                {#each menuHosts as item, i (item)}
                  {@const adding = item.startsWith('+')}
                  <button
                    type="button"
                    class="host-row"
                    class:hi={i === hostHi}
                    onpointermove={() => (hostHi = i)}
                    onclick={() => pickHost(item)}
                  >
                    {#if adding}
                      <span class="plus">+</span>
                      <span class="name">{item.slice(1)}</span>
                    {:else}
                      <span
                        class="dot"
                        class:recent={recentBare.has(bareKey(item))}
                      ></span>
                      <span class="name">{bareHost(item)}</span>
                    {/if}
                  </button>
                {/each}
                <p id="host-format" class="host-empty">
                  use a host name or user@host
                </p>
              </div>
            </div>
          {/if}
        </span>
      </div>
      <div class="rows" class:more bind:this={list} onscroll={fade}>
        {#each folderRows as row, i (row.key)}
          <div
            class="row"
            class:hi={i === hi}
            role="presentation"
            onpointermove={() => (hi = i)}
          >
            <button
              type="button"
              class="pickrow"
              onpointerdown={(event) => event.preventDefault()}
              onclick={() => choose(row)}
            >
              <span class="name">{row.name}</span>
              {#if row.inside === false}
                <span class="here">{row.note}</span>
              {:else}
                <span class="note">{row.note}</span>
              {/if}
            </button>
            {#if row.inside}
              <button
                type="button"
                class="into"
                onpointerdown={(event) => event.preventDefault()}
                onclick={() => setQuery(`${row.complete}/`)}
                aria-label="open {row.name}"
                title="open (tab)"
              >
                <Icon name="chevron-right" size={14} />
              </button>
            {:else if row.inside === false}
              <span class="into"></span>
            {/if}
          </div>
        {:else}
          <p class="empty" class:problem={listing instanceof Error}>
            {listing instanceof Error
              ? listing.message
              : listing === null
                ? 'looking…'
                : query
                  ? 'no matching folders'
                  : 'no folders to show. type a path.'}
          </p>
        {/each}
      </div>
    {:else if step === 1}
      {#if personaLoading}
        <p class="persona-choice" role="status">loading personas…</p>
      {:else if personaResolving}
        <p class="persona-choice" role="status">loading prompt definition…</p>
      {:else if personaRows.length}
        <label class="persona-choice">
          <span>persona</span>
          <Select
            size="sm"
            value={personaId}
            onchange={(event) => choosePersona(event.currentTarget.value)}
            aria-label="Choose a persona"
            disabled={choiceLocked}
          >
            <option value="">No persona</option>
            {#each personaRows as persona (`${persona.workspace}/${persona.id}`)}
              <option value={persona.id}>
                {persona.name} · {persona.workspace || 'global'}{persona.model
                  ? ` · ${persona.model}`
                  : ''}
              </option>
            {/each}
          </Select>
        </label>
      {/if}
      <label class="ask">
        {@render question(1)}
        <span class="field">
          <input
            bind:value={filter}
            oninput={() => (highlighted = null)}
            onkeydown={modelKey}
            placeholder="{preset?.model ?? 'a model'}, or another"
            spellcheck="false"
            autocomplete="off"
            {@attach focusOnMount}
          />
        </span>
      </label>
      <div class="rows" class:more bind:this={list} onscroll={fade}>
        {#if profilesLoading}
          <Loading fill>loading models…</Loading>
        {:else if !all.length}
          {#if !problem}<p class="empty">
              {machine
                ? `no providers on ${sessions.mesh.label(machine)} yet. connect one there.`
                : 'no providers yet. connect one in settings.'}
            </p>{/if}
        {:else}
          {#each modelRows as row, i (row.key)}
            <button
              type="button"
              class="row"
              class:hi={i === mhi}
              class:selected={picked?.key === row.key}
              disabled={personaBlocked || choiceLocked}
              class:reason={!!row.blueReason}
              title={[
                row.model,
                row.cyberAccess
                  ? 'Daybreak Blue for this account; never silently downgrades.'
                  : row.blueReason,
              ]
                .filter(Boolean)
                .join(' · ')}
              onpointermove={() => (highlighted = row.key)}
              onclick={() => lockModel(row)}
            >
              <span class="name">
                {row.label}{row.cyberAccess ? ' · Daybreak Blue' : ''}
              </span>
              <span class="note">{row.profile}</span>
              {#if row.blueReason}<span class="availability">
                  couldn't verify Daybreak Blue access. you can still choose
                  Standard. {row.blueReason}
                </span>{/if}
            </button>
          {:else}
            {#if !awaited.length}<p class="empty">no models match</p>{/if}
          {/each}
          {#if awaited.length}
            <Loading>loading models from {awaited.join(', ')}…</Loading>
          {/if}
        {/if}
      </div>
      <div
        class="effort"
        class:bare={!lockedModel}
        inert={personaBlocked || choiceLocked}
      >
        {#if lockedModel}
          <EffortBar
            efforts={lockedModel.efforts ?? []}
            value={shownEffort}
            defaultEffort={lockedModel.defaultEffort}
            defaultEffortSource={lockedModel.defaultEffortSource}
            profileEffort={profileOf(lockedModel.profile)?.effort}
            profileName={lockedModel.profile}
            onpick={pickEffort}
          />
        {:else if !problem && !catalogProblem}
          <span class="none">Choose a model</span>
        {/if}
      </div>
    {:else}
      <label class="ask grow">
        {@render question(2)}
        <Textarea
          class="first-message"
          bind:value={text}
          placeholder="write a first message or leave this empty"
          {@attach focusOnMount}
        />
      </label>
    {/if}
    {#if step === 1 && catalogProblem}<p class="problem" role="alert">
        {catalogProblem}
      </p>{/if}
    {#if problem}<p class="problem" role="alert">
        {problem}{#if startDetail}<br />{startDetail}{/if}
      </p>{/if}
    {#if personaProblem}<p class="problem" role="alert">
        {personaProblem}
      </p>{/if}

    {#if starting}
      <div class="done">
        <b aria-hidden="true">ヽ(・∀・)ノ</b>
        <span>starting in {nameOf(folder ?? '')}…</span>
      </div>
    {/if}
  </div>
</Dialog>

{#if warning}
  <TermsDialog
    terms={warning}
    title="first message"
    back="edit"
    proceed="send"
    once
    onback={() => (warning = null)}
    onproceed={startWarned}
  />
{/if}

<style>
  /* The Dialog part draws the shell. The steps keep one height, so the box does not jump between
     them: 480 in all, less the header (24 above the trail, and the trail) and the body's padding. */
  .sheet {
    position: relative;
    display: flex;
    flex-direction: column;
    height: min(calc(424px - var(--head)), calc(100dvh - 104px - var(--head)));
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  /* One line of 24 on a wide dialog; on a narrow one the trail wraps and the face keeps the end of
     its first line. */
  .head {
    display: flex;
    align-items: flex-start;
    gap: var(--space-5);
    min-width: 0;
    min-height: var(--h-sm);
    padding-block: 2px;
  }
  .face {
    flex: none;
    margin-left: auto;
    padding: 0 2px 0 12px;
    color: var(--accent);
    font: var(--weight-medium) calc(var(--type-lg) * var(--ui-scale)) / 20px
      var(--face);
    white-space: nowrap;
  }

  .trail {
    display: flex;
    flex: 1;
    flex-wrap: wrap;
    align-items: baseline;
    column-gap: 0.28em;
    min-width: 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    line-height: 20px;
    white-space: nowrap;
  }
  .bit {
    display: flex;
    align-items: baseline;
    gap: 0.28em;
    min-width: 0;
    overflow: hidden;
    animation: arrive 0.3s ease;
  }
  .machine {
    max-width: 100%;
    padding: var(--space-1);
  }
  .machine .now {
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .fixed {
    flex: none;
  }
  @keyframes arrive {
    from {
      opacity: 0;
    }
  }
  .now {
    color: var(--accent);
  }
  .trail button {
    min-width: 0;
    margin: 0;
    padding: 0 1px;
    color: var(--text);
    font: inherit;
    background: none;
    border: 0;
    cursor: pointer;
  }
  /* The reasoning word reads as one of the trail's words. */
  .using :global(.word) {
    height: auto;
    min-height: 0;
    padding: 0 var(--space-2);
    color: var(--text);
  }
  .pick {
    display: inline-flex;
    align-items: baseline;
    overflow: hidden;
  }
  .where {
    flex-shrink: 0;
    max-width: 40%;
  }
  /* The model's name gives way first, as a whole word with its full name in the title; the level
     word never clips. */
  .using {
    max-width: 100%;
  }
  .level {
    flex: none;
  }
  /* Against the level word's ink: back over the bit's gap and the word's own inset. */
  .comma {
    flex: none;
    margin-inline-start: calc(-0.28em - var(--space-2));
  }
  .u {
    min-width: 0;
    overflow: hidden;
    padding-bottom: 1px;
    text-overflow: ellipsis;
    background: linear-gradient(
        color-mix(in oklab, currentColor 28%, transparent),
        color-mix(in oklab, currentColor 28%, transparent)
      )
      0 100% / 100% 1.5px no-repeat;
  }
  .trail button:hover .u {
    background-image: linear-gradient(
      color-mix(in oklab, currentColor 60%, transparent),
      color-mix(in oklab, currentColor 60%, transparent)
    );
  }
  /* Quiet until hovered, so it hangs by its padding: on a line of its own its ink starts with the
     trail's, and after 'High,' the gap is the trail's .28em. */
  .trail .start {
    display: inline-flex;
    margin-inline-start: -4px;
    padding: 1px 4px;
    color: var(--accent);
    font-weight: var(--weight-strong);
    border-radius: var(--r-sm);
    transition: background-color var(--dur-quick) ease;
  }
  .trail .start:hover {
    background: var(--accent-soft);
  }
  .trail button:focus-visible {
    outline: var(--ring);
    outline-offset: 1px;
  }
  kbd {
    align-self: center;
    margin-left: var(--space-3);
  }

  /* The question as a heading, and the field under it holding what you type. */
  .ask {
    display: flex;
    flex: none;
    flex-direction: column;
    margin-bottom: 8px;
  }
  .ask.grow {
    flex: 1;
    min-height: 0;
  }
  .q {
    margin: 2px 0 10px;
    color: var(--text);
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }

  .persona-choice {
    display: flex;
    align-items: center;
    gap: 8px;
    margin: -4px 0 8px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .persona-choice :global(.select) {
    width: auto;
    max-width: 100%;
  }
  /* The artifact's input at the large height: what you type here is the question's answer. */
  .field {
    position: relative;
    display: block;
    height: var(--h-lg);
    background: var(--raised);
    border-radius: var(--r-md);
    box-shadow: inset 0 0 0 1px var(--edge);
    transition: box-shadow var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .field:hover:not(:focus-within) {
      box-shadow: inset 0 0 0 1px var(--muted);
    }
  }
  .field:focus-within {
    box-shadow: none;
    outline: var(--ring);
    outline-offset: 1px;
  }
  .field input,
  .ghost {
    position: absolute;
    inset: 0;
    padding: 0 10px;
    font: calc(var(--type-xl) * var(--ui-scale)) var(--sans);
  }
  .field input {
    width: 100%;
    padding-right: 104px;
    color: inherit;
    background: none;
    border: 0;
    outline: none;
  }
  .ghost {
    display: flex;
    align-items: center;
    overflow: hidden;
    color: transparent;
    white-space: pre;
    pointer-events: none;
  }
  .ghost i {
    color: var(--faint);
    font-style: normal;
  }
  .ask :global(.first-message) {
    flex: 1;
    max-height: none;
    resize: none;
  }
  .field input::placeholder {
    color: var(--muted);
  }

  .hosts {
    position: relative;
    display: flex;
    flex: none;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-2);
    margin: var(--space-3) 0;
  }
  /* Hosts are the artifact's ghost toggles at sm: quiet, the pressed ground when chosen. */
  .chip {
    display: inline-flex;
    align-items: center;
    gap: var(--space-3);
    min-width: var(--h-sm);
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--muted);
    font: var(--weight-medium) calc(var(--type-sm) * var(--ui-scale))
      var(--sans);
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .chip.more {
    padding: 0;
  }
  @media (hover: hover) {
    .chip:hover {
      color: var(--text);
      background: var(--hover);
    }
  }
  .chip:is([aria-pressed='true'], [aria-expanded='true']) {
    color: var(--text);
    background: var(--pressed);
  }
  .chip:focus-visible,
  .into:focus-visible,
  .aside:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .chip .dot,
  .host-row .dot {
    width: 6px;
    height: 6px;
    flex: none;
    background: var(--faint);
    border-radius: 50%;
    opacity: 0.55;
  }
  .chip .dot.recent,
  .host-row .dot.recent {
    background: var(--accent);
    opacity: 1;
  }
  .host-more {
    position: relative;
    display: inline-flex;
  }
  .host-menu {
    position: absolute;
    top: calc(100% + 5px);
    left: 0;
    z-index: 20;
    display: flex;
    flex-direction: column;
    width: min(220px, calc(100vw - 32px));
    max-height: 220px;
    padding: var(--space-2);
    overflow: hidden;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  .host-menu :global(.host-search) {
    flex: none;
    margin-bottom: var(--space-2);
  }
  .host-row .plus {
    flex: none;
    color: var(--accent);
    font: var(--weight-strong) calc(var(--type-sm) * var(--ui-scale))
      var(--sans);
  }
  .host-list {
    display: flex;
    flex: 1;
    flex-direction: column;
    gap: 1px;
    min-height: 0;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .host-row {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: 100%;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: calc(var(--type-md) * var(--ui-scale)) var(--sans);
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  .host-row:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .host-row.hi {
    background: var(--hover);
  }
  .host-empty {
    margin: 0;
    padding: 6px var(--space-4);
    color: var(--muted);
    font: calc(var(--type-md) * var(--ui-scale)) var(--sans);
  }

  .rows {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    scroll-padding-bottom: 28px;
  }

  .rows.more {
    mask-image: linear-gradient(to bottom, #000 calc(100% - 28px), transparent);
  }
  .row {
    display: flex;
    align-items: center;
    height: var(--h-md);
    border-radius: var(--r-md);
  }
  .row.reason {
    height: auto;
    min-height: var(--h-md);
    flex-wrap: wrap;
    padding-block: 6px;
  }
  .availability {
    flex-basis: 100%;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    line-height: 1.4;
    white-space: normal;
  }

  .pickrow,
  button.row {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    min-width: 0;
    padding: 0 var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  .pickrow:focus-visible,
  button.row:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }

  button.row {
    width: 100%;
  }

  .pickrow {
    flex: 1;
    height: 100%;
  }

  .into,
  .aside {
    flex: none;
    color: var(--muted);
    font: inherit;
    background: none;
    border: 0;
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }

  .into {
    display: grid;
    place-items: center;
    width: var(--h-sm);
    height: var(--h-sm);
    margin-right: var(--space-2);
    padding: 0;
    border-radius: var(--r-sm);
    visibility: hidden;
  }

  .row.hi .into {
    visibility: visible;
  }

  .into:hover {
    color: var(--text);
    background: var(--hover);
  }

  /* The artifact's small default button, at the end of the field. */
  .aside {
    position: absolute;
    top: 50%;
    right: var(--space-3);
    display: flex;
    align-items: center;
    gap: var(--space-2);
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
    background: var(--raised);
    border-radius: var(--r-sm);
    box-shadow: var(--rise);
    translate: 0 -50%;
  }
  @media (hover: hover) {
    .aside:hover {
      background: color-mix(in oklab, var(--raised), var(--text) 4%);
    }
  }
  .aside :global(.icon) {
    color: var(--muted);
  }
  .row.hi {
    background: var(--hover);
  }
  button.row {
    position: relative;
  }
  button.row.selected {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .name {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .note {
    flex: none;
    max-width: 50%;
    margin-left: auto;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  /* The artifact's badge. */
  .here {
    display: inline-flex;
    flex: none;
    align-items: center;
    height: var(--h-xs);
    padding: 0 7px;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    background: var(--field);
    border-radius: var(--r-full);
  }
  .empty {
    margin: 0;
    padding: 6px var(--space-4);
    color: var(--muted);
  }
  .problem {
    margin: 0;
    color: var(--danger);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .sheet > .problem {
    position: absolute;
    right: var(--space-5);
    bottom: var(--space-4);
    left: var(--space-5);
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }

  .effort {
    display: flex;
    flex: none;
    margin-top: var(--space-3);
    padding: var(--space-1);
    background: var(--field);
    border-radius: var(--r-md);
  }
  .effort.bare {
    background: none;
  }
  .none {
    flex: 1;
    padding: var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    text-align: center;
  }

  .done {
    position: absolute;
    inset: 0;
    display: grid;
    place-items: center;
    align-content: center;
    gap: 6px;
    color: var(--muted);
    background: var(--raised);
    animation: arrive 0.3s ease;
  }
  .done b {
    color: var(--accent);
    font: var(--weight-medium) calc(var(--type-3xl) * var(--ui-scale))
      var(--face);
  }

  /* The phone's dialog is the whole screen. */
  @media (max-width: 760px) {
    .sheet {
      height: calc(100dvh - 56px - var(--head));
    }
  }
</style>
