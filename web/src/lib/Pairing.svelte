<script lang="ts">
  import { onMount, type Snippet } from 'svelte';
  import {
    flushWorkspace,
    forgetWorkspace,
    openWorkspace,
  } from './workspace/cache';
  import {
    browserGrantName,
    carriedInvitation,
    carryInvitation,
    computerID,
    invitationInAddress,
    pastedInvitation,
    pasteReady,
    takeInvitation,
    type InvitationTarget,
  } from './pairing/invitation';
  import {
    forgetPairing,
    pairingKey as storageKey,
    pendingPairingKey as pendingKey,
    prepareSigner,
    readSigner,
    retainSigners,
  } from './pairing/pairing-key';
  import {
    connectSigner,
    grantDenied,
    invalidCredential,
    IrohTransport,
    loadIroh,
    protocolMismatch,
    type LinkState,
  } from './pairing/iroh-transport';
  import { readApiDigest } from './api';
  import { apiDigest } from './api-digest.gen';
  import { FRAME_MS } from './transcript/moods';
  import { reloadForProtocol } from './pairing/startup';
  import Button from './ui/parts/Button.svelte';
  import Input from './ui/parts/Input.svelte';
  import { apiHome, installApiTransport, pairHome } from './api/transport';
  import {
    pairKey,
    readDismissed,
    saveDismissed,
    versionNotice,
    type DaemonDigest,
  } from './pairing/versions';

  let { client }: { client: Snippet } = $props();
  const desktop = location.protocol === 'albedo:';
  const clientName = desktop ? 'this app' : 'this browser';
  let choosing = $state(
    desktop && new URLSearchParams(location.search).has('connect'),
  );

  // What this screen shows. The invitation a reload carries lives in
  // invitation.ts and changes with it, except that a refused invitation stays
  // on screen but is not carried.
  let invitation = $state(carriedInvitation());
  type InvitationReview =
    | {
        step:
          'inspecting' | 'inspection-failed' | 'invalid' | 'denied' | 'used';
      }
    | { step: 'review'; target: InvitationTarget };
  let review = $state<InvitationReview>({ step: 'inspecting' });
  const target = $derived(review.step === 'review' ? review.target : undefined);
  let queuedInvitation: string | null = null;
  let saved = $state<string | null>(null);
  let prepared:
    | { fingerprint: string; signer: string; target?: InvitationTarget }
    | undefined;
  let linkState = $state<LinkState>('connecting');
  // The daemon's API digest, read once per connection (versions.ts).
  let daemonDigest = $state<DaemonDigest>();
  let dismissedVersions = $state(readDismissed());
  let versionRead:
    { timer: ReturnType<typeof setTimeout>; stop(): void } | undefined;
  let hasConnected = $state(false);
  let accepting = $state(false);
  let completion = $state<InvitationTarget>();
  let problem = $state('');
  // Site storage holds this browser's pairing. Without it nothing here works,
  // so its screen comes before any other, an invitation's included.
  let storageBlocked = $state(false);
  let transport = $state.raw<IrohTransport>();
  let waiting = $state(false);
  let lifetime: AbortController | undefined;
  let heading: HTMLHeadingElement | undefined = $state();
  let pasted = $state('');
  let pasteProblem = $state('');
  // 'same' when an invitation is for the computer already paired, or that
  // other computer's ID.
  let replaces = $state<string>();

  let step = $derived.by<keyof typeof screens>(() => {
    if (storageBlocked) return 'storage';
    if (accepting) return 'pairing';
    if (invitation !== null) return review.step;
    if (linkState === 'revoked' || linkState === 'invalid-pairing')
      return linkState;
    if (hasConnected && !completion) return 'workspace';
    if (waiting) return 'waiting';
    if (linkState === 'connected' && completion) return 'success';
    if (saved && !problem && !choosing) return 'connecting';
    return 'setup';
  });
  // Each screen is a face, a short lead, and what to do next, as on an empty
  // board. Faces come from the pools in moods.ts; a waiting screen animates.
  const waving = ['(・ω・)ﾉ', '(・ω・)ﾉ ･', '(・ω・)ﾉ ･･', '(・ω・)ﾉ ･･･'];
  const screens = {
    setup: {
      lead: desktop ? 'connect to albedo' : 'pair this browser',
      face: ['(・ω・)ﾉ'],
    },
    storage: { lead: 'site storage blocked', face: ['(・_・;)'] },
    inspecting: {
      lead: 'opening invitation',
      face: ['(・ω・ )?', '( ・ω・)?'],
    },
    review: { lead: '', face: ['(・ω・ )?'] },
    pairing: { lead: 'pairing', face: waving },
    success: { lead: 'paired', face: ['(˶ᵔ ᵕ ᵔ˶)'] },
    connecting: { lead: 'reconnecting', face: waving },
    waiting: {
      lead: 'albedo is open in another tab',
      face: ['( ˘ω˘ )～', '( ˘ω˘ )～～', '( ˘ω˘ )～～～'],
    },
    revoked: { lead: 'pairing removed', face: ['(・_・;)'] },
    'invalid-pairing': { lead: 'pairing unavailable', face: ['(｡•︿•｡)'] },
    invalid: { lead: 'incomplete link', face: ['(・_・ )?'] },
    denied: { lead: 'invitation expired', face: ['(｡•︿•｡)'] },
    used: { lead: 'invitation already used', face: ['(・_・;)'] },
    'inspection-failed': {
      lead: 'couldn’t open invitation',
      face: ['(｡•︿•｡)'],
    },
    workspace: { lead: '', face: [] },
  };
  const offline = $derived(step === 'connecting' && linkState === 'offline');
  const notice = $derived(
    versionNotice(linkState, apiDigest, daemonDigest, dismissedVersions),
  );
  const otherVersion = $derived(step === 'connecting' && notice === 'protocol');
  const lead = $derived.by(() => {
    if (step === 'review') return `pair with ${computer(target)}?`;
    if (offline) return `can’t reach ${computer(completion)}`;
    if (otherVersion) return 'different albedo versions';
    if (step === 'connecting' && completion) return 'connecting';
    return screens[step].lead;
  });
  const faceFrames = $derived(
    offline ? ['(・ω・;)ゞ'] : otherVersion ? ['(・_・;)'] : screens[step].face,
  );
  let tick = $state(0);
  $effect(() => {
    if (
      faceFrames.length < 2 ||
      matchMedia('(prefers-reduced-motion: reduce)').matches
    )
      return;
    const timer = setInterval(() => tick++, FRAME_MS);
    return () => clearInterval(timer);
  });
  let copiedCommand = $state(false);

  const unsupported =
    'this browser can’t pair with albedo. open the link in an up-to-date browser over https.';

  // The invitation's name is the computer's short host name. It is shown as
  // a label only; the computer ID is what the browser authenticates.
  function computer(daemon?: InvitationTarget) {
    return daemon?.name ?? 'your computer';
  }

  $effect(() => heading?.focus({ preventScroll: true }));

  let workspaceShown = false;
  $effect(() => {
    if (step === 'workspace') workspaceShown = true;
  });

  async function fingerprint(value: string) {
    const digest = await crypto.subtle.digest(
      'SHA-256',
      new TextEncoder().encode(value),
    );
    return Array.from(new Uint8Array(digest)).join('.');
  }

  // Two seconds after a connection, so the read never competes with the
  // workspace's first requests. A reconnect reads again: the computer may
  // have been updated while the tab stayed open.
  const versionReadDelay = 2_000;

  function readVersion(state: LinkState) {
    versionRead?.stop();
    versionRead = undefined;
    if (state !== 'connected') {
      daemonDigest = undefined;
      return;
    }
    const controller = new AbortController();
    const read = {
      timer: setTimeout(() => {
        void readApiDigest(controller.signal).then(
          (digest) => {
            if (versionRead === read) daemonDigest = digest;
          },
          // No answer says nothing about versions; the next connection asks
          // again.
          () => {},
        );
      }, versionReadDelay),
      stop() {
        clearTimeout(read.timer);
        controller.abort();
      },
    };
    versionRead = read;
  }

  function dismissVersions() {
    if (daemonDigest === undefined) return;
    dismissedVersions = pairKey(apiDigest, daemonDigest);
    saveDismissed(dismissedVersions);
  }

  function disconnect() {
    readVersion('offline');
    transport?.close();
    transport = undefined;
    lifetime?.abort();
    lifetime = undefined;
    waiting = false;
  }

  async function holdConnection(signer: string, signal: AbortSignal) {
    const name = `albedo.iroh.connection:${signer}`;
    signal.throwIfAborted();
    await navigator.locks.request(name, { signal }, () => {
      signal.throwIfAborted();
      waiting = false;
      startTransport(signer);
      return new Promise<void>((release) =>
        signal.addEventListener('abort', () => release(), { once: true }),
      );
    });
  }

  function connect(signer: string) {
    choosing = false;
    disconnect();
    linkState = 'connecting';
    if (!navigator.locks) {
      problem = unsupported;
      return;
    }
    const controller = new AbortController();
    lifetime = controller;
    const showWaiting = setTimeout(() => {
      if (!controller.signal.aborted && !transport) waiting = true;
    }, 150);
    void holdConnection(signer, controller.signal)
      .catch(() => {
        if (controller.signal.aborted) return;
        waiting = false;
        problem =
          'couldn’t open this browser’s saved pairing. reload the page to try again.';
      })
      .finally(() => clearTimeout(showWaiting));
  }

  function startTransport(signer: string) {
    const next = new IrohTransport(signer, (update) => {
      linkState = update;
      readVersion(update);
      if (update === 'connected') {
        openWorkspace(signer, storageKey);
        hasConnected = true;
      }
      if (update === 'revoked' || update === 'invalid-pairing') {
        forgetWorkspace();
        disconnect();
      }
      if (update === 'revoked') {
        // The computer no longer accepts this key, so nothing is left to
        // disconnect. Forget it and keep this screen up to explain. A key this
        // build cannot read may still be valid, so that case keeps it.
        void forgetPairing(signer, false)
          .catch(() => {})
          .then(() => (saved = localStorage.getItem(storageKey)));
      }
    });
    transport = next;
    installApiTransport(next);
    next.retry();
    if (!completion) void restorePeers(next).catch(() => {});
  }

  // A saved route can reach a computer while the original one is offline.
  // Open the workspace only when one of them accepts this tab's signer.
  async function restorePeers(primary: IrohTransport) {
    const { directory } = await readSigner(primary.signerId);
    if (!directory || transport !== primary || hasConnected) return;
    for (const { id, endpoint, relay } of directory.peers) {
      if (!endpoint || !relay) continue;
      pairHome(id, endpoint, relay);
      const stop = apiHome(id).onApiReconnect(() => {
        stop();
        if (transport === primary) hasConnected = true;
      });
    }
  }

  async function finishPairing(
    signer: string,
    pairedTarget?: InvitationTarget,
  ) {
    forgetWorkspace();
    localStorage.setItem(storageKey, signer);
    localStorage.removeItem(pendingKey);
    prepared = undefined;
    saved = signer;
    invitation = null;
    carryInvitation(null);
    hasConnected = false;
    completion = pairedTarget;
    connect(signer);
    await retainSigners(signer).catch(() => {});
  }

  async function recover(pending: NonNullable<typeof prepared>) {
    accepting = true;
    try {
      await navigator.locks.request(storageKey, async () => {
        if (localStorage.getItem(storageKey) !== saved)
          throw new Error('Pairing changed in another tab');
        if (readPending()?.signer !== pending.signer)
          throw new Error('The pending pairing changed in another tab');
        try {
          const peer = await connectSigner(pending.signer);
          peer.close();
          await finishPairing(pending.signer, pending.target);
        } catch (error) {
          if (grantDenied(error) || invalidCredential(error)) {
            localStorage.removeItem(pendingKey);
            prepared = undefined;
            await retainSigners(saved).catch(() => {});
          }
          throw error;
        }
      });
    } catch {
      problem =
        'couldn’t finish pairing. open the invitation link again, or create a new invitation.';
    } finally {
      finishAttempt();
    }
  }

  function readPending(): typeof prepared {
    const value = localStorage.getItem(pendingKey);
    return value === null ? undefined : JSON.parse(value);
  }

  // Reads what this browser saved and opens the invitation or the saved
  // pairing. An invitation stays in memory if storage is blocked, so trying
  // again after allowing storage still opens it.
  function start() {
    try {
      saved = localStorage.getItem(storageKey);
      prepared = readPending();
      if (prepared?.signer === saved) {
        if (invitation === null) completion = prepared.target;
        prepared = undefined;
        localStorage.removeItem(pendingKey);
      }
      if (invitation !== null) void inspect(invitation);
      else {
        if (prepared) void recover(prepared);
        else if (saved && !choosing) connect(saved);
      }
      storageBlocked = false;
    } catch {
      storageBlocked = true;
    }
  }

  onMount(() => {
    if (choosing) history.replaceState(history.state, '', '/');
    start();

    function changed(event: StorageEvent) {
      if (event.key !== storageKey && event.key !== null) return;
      // A reload would drop an invitation this tab is showing: its link was
      // removed from the address bar at startup.
      if (invitation !== null || accepting)
        saved = localStorage.getItem(storageKey);
      else location.reload();
    }
    function shown(event: PageTransitionEvent) {
      if (!event.persisted) return;
      // The workspace gave up the connection when the page was hidden, and
      // another tab may have changed its boards since. Load them afresh
      // before this tab can save over them.
      if (workspaceShown) {
        location.reload();
        return;
      }
      if (localStorage.getItem(storageKey) !== saved) {
        // As in `changed`: keep an invitation this tab is showing.
        if (invitation === null && !accepting) {
          location.reload();
          return;
        }
        saved = localStorage.getItem(storageKey);
      }
      reviewHash();
      if (
        saved &&
        invitation === null &&
        linkState !== 'revoked' &&
        linkState !== 'invalid-pairing'
      )
        connect(saved);
    }
    window.addEventListener('hashchange', reviewHash);
    window.addEventListener('storage', changed);
    window.addEventListener('pagehide', flushWorkspace);
    window.addEventListener('pagehide', disconnect);
    window.addEventListener('pageshow', shown);
    return () => {
      window.removeEventListener('hashchange', reviewHash);
      window.removeEventListener('storage', changed);
      window.removeEventListener('pagehide', flushWorkspace);
      window.removeEventListener('pagehide', disconnect);
      window.removeEventListener('pageshow', shown);
      disconnect();
    };
  });

  function reviewHash() {
    // The workspace owns document-lifetime subscriptions and daemon state.
    // Open an invitation in a fresh document once it has been mounted.
    if (hasConnected && !completion && invitationInAddress()) {
      location.reload();
      return;
    }
    const code = takeInvitation();
    if (code === null) return;
    if (storageBlocked) {
      // Hold the latest invitation for `start`, which opens it once storage
      // works. Nothing reads it before then.
      invitation = code;
      carryInvitation(code);
      return;
    }
    if (accepting) {
      queuedInvitation = code;
      carryInvitation(code);
      return;
    }
    void inspect(code);
  }

  async function inspect(code: string) {
    invitation = code;
    carryInvitation(code);
    problem = pasteProblem = '';
    replaces = undefined;
    review = { step: 'inspecting' };
    if (code === '') {
      review = { step: 'invalid' };
      carryInvitation(null);
      return;
    }
    try {
      const module = await loadIroh();
      if (invitation !== code) return;
      const data: {
        endpoint_id: string;
        name?: string;
        expires_at?: number;
      } = JSON.parse(module.inspect_invitation(code));
      review = {
        step: 'review',
        target: {
          endpointID: data.endpoint_id,
          name: data.name,
          expiresAt: data.expires_at,
        },
      };
      void currentComputer().then((current) => {
        if (invitation !== code || !current) return;
        replaces = current === data.endpoint_id ? 'same' : current;
      });
    } catch (error) {
      if (invitation !== code) return;
      if (error instanceof Error && error.name === 'IrohInvitationInvalid') {
        review = { step: 'invalid' };
        carryInvitation(null);
      } else review = { step: 'inspection-failed' };
    }
  }

  function openPasted() {
    const code = pastedInvitation(pasted);
    if (code === null) {
      pasteProblem =
        'that isn’t an invitation link. copy the whole link and paste it again.';
      return;
    }
    pasted = pasteProblem = '';
    if (hasConnected) {
      // The workspace was mounted in this document. Open the invitation in a
      // fresh one, as an opened link does.
      location.hash = 'pair=' + code;
      location.reload();
      return;
    }
    void inspect(code);
  }

  // The computer this browser is paired with now, to say what accepting an
  // invitation replaces. A link can carry any name, so only the ID tells two
  // computers apart.
  async function currentComputer(): Promise<string | undefined> {
    if (!saved) return undefined;
    try {
      return JSON.parse((await readSigner(saved)).host).endpoint_id;
    } catch {
      return undefined;
    }
  }

  function finishAttempt() {
    accepting = false;
    const code = queuedInvitation;
    queuedInvitation = null;
    if (code !== null) void inspect(code);
  }

  async function redeem(
    code: string,
    pairedTarget: InvitationTarget,
  ): Promise<string> {
    if (localStorage.getItem(storageKey) !== saved)
      throw new Error('Pairing changed in another tab');
    const module = await loadIroh();
    const invitationFingerprint = await fingerprint(code);
    prepared = readPending();
    let signer =
      prepared?.fingerprint === invitationFingerprint
        ? prepared.signer
        : undefined;
    if (!signer) {
      await retainSigners(saved);
      signer = await prepareSigner(module.invitation_host(code));
    }
    prepared = {
      fingerprint: invitationFingerprint,
      signer,
      target: pairedTarget,
    };
    localStorage.setItem(pendingKey, JSON.stringify(prepared));
    try {
      const key = await readSigner(signer);
      await module.pair(
        code,
        key.host,
        signer,
        key.sign,
        desktop ? 'Albedo Desktop' : browserGrantName(navigator.userAgent),
      );
      return signer;
    } catch (error) {
      // The daemon can commit the grant before the redemption response is lost.
      // Neither a bad link nor a computer of another build can have done so.
      if (
        (error instanceof Error && error.name === 'IrohInvitationInvalid') ||
        protocolMismatch(error)
      )
        throw error;
      try {
        const peer = await connectSigner(signer);
        peer.close();
        return signer;
      } catch (recoveryError) {
        if (
          grantDenied(recoveryError) &&
          error instanceof Error &&
          ['IrohInvitationDenied', 'IrohInvitationUsed'].includes(error.name)
        ) {
          prepared = undefined;
          localStorage.removeItem(pendingKey);
          await retainSigners(saved).catch(() => {});
        }
        throw error;
      }
    }
  }

  async function pair() {
    if (invitation === null || !target || accepting) return;
    accepting = true;
    problem = '';
    const code = invitation;
    const pairedTarget = $state.snapshot(target);
    try {
      if (!navigator.locks || !window.indexedDB || !crypto.subtle) {
        problem = unsupported;
        return;
      }
      await navigator.locks.request(storageKey, async () => {
        const signer = await redeem(code, pairedTarget);
        await finishPairing(signer, pairedTarget);
      });
    } catch (error) {
      // The reload keeps the invitation and the key prepared for it.
      if (protocolMismatch(error) && reloadForProtocol()) return;
      if (protocolMismatch(error)) {
        problem = `this page and albedo on ${computer(pairedTarget)} are different versions. reload this page. if this stays, update albedo on that computer.`;
        return;
      }
      const name = error instanceof Error ? error.name : '';
      // These end the invitation: a reload must not open it again.
      if (
        [
          'IrohInvitationDenied',
          'IrohInvitationUsed',
          'IrohInvitationInvalid',
        ].includes(name) ||
        invalidCredential(error)
      )
        carryInvitation(null);
      if (name === 'IrohInvitationDenied') {
        review = { step: 'denied' };
      } else if (name === 'IrohInvitationUsed') {
        // Another app paired with this invitation first.
        localStorage.removeItem(pendingKey);
        prepared = undefined;
        review = { step: 'used' };
      } else if (invalidCredential(error)) {
        // The key prepared for this invitation is gone, so trying again with
        // it cannot work.
        localStorage.removeItem(pendingKey);
        prepared = undefined;
        problem =
          'this browser lost the key that proves who it is. create a new invitation to pair again.';
      } else if (name === 'IrohInvitationInvalid') {
        review = { step: 'invalid' };
      } else if (name === 'NotSupportedError') {
        problem =
          'this browser can’t create the key albedo needs. update it or use another browser.';
      } else if (
        error instanceof DOMException &&
        ['QuotaExceededError', 'SecurityError'].includes(error.name)
      ) {
        problem = 'allow site storage in this browser, then try again.';
      } else {
        problem = `couldn’t reach ${computer(pairedTarget)}. check that albedo is running there and that this device is online, then try again.`;
      }
    } finally {
      finishAttempt();
    }
  }

  function resume() {
    invitation = null;
    carryInvitation(null);
    problem = '';
    const pending = prepared;
    prepared = undefined;
    if (pending && navigator.locks) {
      void navigator.locks
        .request(storageKey, async () => {
          if (readPending()?.signer !== pending.signer) return;
          localStorage.removeItem(pendingKey);
          await retainSigners(localStorage.getItem(storageKey));
        })
        .catch(() => {});
    }
    if (saved) connect(saved);
  }

  function expiryTime(seconds: number) {
    return new Date(seconds * 1000).toLocaleTimeString(undefined, {
      hour: 'numeric',
      minute: '2-digit',
      timeZoneName: 'short',
    });
  }
</script>

{#snippet identity(daemon: InvitationTarget, verified: boolean)}
  <dl class="identity">
    <dt>computer ID{verified ? ' · verified' : ''}</dt>
    <dd><code>{computerID(daemon.endpointID)}</code></dd>
  </dl>
{/snippet}

{#snippet disconnectControl()}
  <details class="forget">
    <summary>forget this pairing</summary>
    <p>
      {clientName} forgets its pairing and stops connecting. it stays on your computer’s
      list until you remove it there.
    </p>
    <Button
      variant="danger"
      onclick={() =>
        void forgetPairing(saved).catch(
          () => (problem = 'couldn’t forget this browser’s pairing.'),
        )}
    >
      forget pairing
    </Button>
  </details>
{/snippet}

{#snippet pasteLink()}
  <form
    class="paste"
    onsubmit={(event) => {
      event.preventDefault();
      openPasted();
    }}
  >
    <label class="visually-hidden" for="pasted-invitation">
      invitation link
    </label>
    <Input
      id="pasted-invitation"
      bind:value={pasted}
      oninput={() => (pasteProblem = '')}
      placeholder="paste an invitation link"
      autocomplete="off"
      autocapitalize="off"
      spellcheck="false"
    />
    <Button type="submit" disabled={!pasteReady(pasted)}>continue</Button>
  </form>
  {#if pasteProblem}<p class="problem" role="alert">{pasteProblem}</p>{/if}
{/snippet}

{#snippet steps()}
  <ol class="steps">
    <li>
      <span class="count" aria-hidden="true">1</span>
      <div>
        <p class="what">
          {desktop
            ? 'run this on the other computer'
            : 'create an invitation on your computer'}
        </p>
        <div class="command">
          <code>albedo pair</code>
          <Button
            icon={copiedCommand ? 'check' : 'copy'}
            onclick={() =>
              void navigator.clipboard
                ?.writeText('albedo pair')
                .then(() => (copiedCommand = true))
                .catch(() => {})}
          >
            {copiedCommand ? 'copied' : 'copy'}
          </Button>
        </div>
        <p class="hint">
          or open <strong>settings → pairing</strong> in albedo there
        </p>
      </div>
    </li>
    <li>
      <span class="count" aria-hidden="true">2</span>
      <div>
        <p class="what">
          {desktop ? 'paste the link here' : 'open it in this browser'}
        </p>
        {@render pasteLink()}
        {#if !desktop}
          <p class="hint">
            on a phone, scan the QR code <code>albedo pair</code> prints
          </p>
        {/if}
      </div>
    </li>
  </ol>
{/snippet}

{#if step === 'workspace'}
  {@render client()}
  {#if linkState !== 'connected'}
    <p class="banner" role="status" data-link={waiting ? 'waiting' : linkState}>
      {waiting
        ? 'waiting for the other albedo tab to close…'
        : linkState === 'connecting'
          ? 'reconnecting to your computer…'
          : linkState === 'other-version'
            ? 'this page and your computer run different albedo versions. retrying…'
            : 'can’t reach your computer. retrying…'}
    </p>
  {:else if notice === 'api'}
    <!-- data-notice names the notice for tests, which must not match on wording. -->
    <aside class="banner notice" data-notice="versions" aria-label="versions">
      <p>
        this page and albedo on your computer are different versions. some
        things may not work.
      </p>
      <p class="hint">
        reload this page. if this stays, update albedo on your computer.
      </p>
      <div class="notice-actions">
        <Button variant="ghost" size="sm" onclick={dismissVersions}>
          dismiss
        </Button>
        <Button size="sm" onclick={() => location.reload()}>reload</Button>
      </div>
    </aside>
  {/if}
{:else}
  <!-- data-screen and data-link name the screen and the connection for tests, which must not match on wording. -->
  <main
    class="gate"
    data-screen={step}
    data-link={linkState}
    aria-labelledby="pairing-heading"
  >
    <div class="stage">
      <p class="face kaomoji" aria-hidden="true">
        {#each faceFrames as frame, index (frame + index)}<span
            class="frame"
            class:now={index === tick % faceFrames.length}
          >
            {frame}
          </span>{/each}
      </p>
      {#key step}
        <h1 id="pairing-heading" tabindex="-1" bind:this={heading}>{lead}</h1>
      {/key}

      {#if step === 'review' && target}
        <p class="line">
          this invitation lets {clientName} use albedo on {computer(target)} and every
          computer in its mesh, including computers added later.
        </p>
        <section class="sheet">
          {@render identity(target, false)}
          <p class="hint">
            check it matches the ID shown where you made the invitation. if you
            didn’t just make one, cancel.
          </p>
          <h2>{clientName} will be able to</h2>
          <ul class="allows">
            <li>read your sessions and files</li>
            <li>run commands as you</li>
            <li>change settings, accounts, and paired apps</li>
            <li>
              stay paired until you remove it in <strong>
                settings → pairing
              </strong>
              or with <code>albedo pair revoke</code>
            </li>
          </ul>
          {#if saved}
            <p class="note">
              {#if replaces === 'same'}
                {clientName} is already paired with this computer. pairing again replaces
                that pairing.
              {:else if replaces}
                {clientName} is paired with a different computer,
                <code>{computerID(replaces)}</code>. pairing here replaces that
                pairing.
              {:else}
                {clientName} is already paired. pairing again replaces that pairing
                here.
              {/if}
            </p>
          {/if}
          {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
        </section>
        <div class="actions">
          <Button variant="ghost" size="lg" onclick={resume}>cancel</Button>
          <Button variant="primary" size="lg" onclick={pair}>
            {problem ? 'try again' : `pair ${clientName}`}
          </Button>
        </div>
        {#if target.expiresAt}
          <p class="fine">
            expires at <time
              datetime={new Date(target.expiresAt * 1000).toISOString()}
            >
              {expiryTime(target.expiresAt)}
            </time>
          </p>
        {/if}
      {:else if step === 'storage'}
        <p class="line" role="alert">
          albedo keeps {clientName}’s pairing in site storage. allow site
          storage for this site in your browser settings, then try again.
        </p>
        <div class="actions">
          <Button variant="primary" size="lg" onclick={start}>try again</Button>
        </div>
      {:else if step === 'inspecting'}
        <p class="line" role="status">reading the invitation…</p>
      {:else if step === 'inspection-failed'}
        <p class="line" role="alert">
          {clientName} couldn’t read the invitation. try again, or reload the page.
        </p>
        <div class="actions">
          <Button variant="ghost" size="lg" onclick={resume}>cancel</Button>
          <Button
            variant="primary"
            size="lg"
            onclick={() => invitation !== null && inspect(invitation)}
          >
            try again
          </Button>
        </div>
      {:else if step === 'pairing'}
        <p class="line" role="status">
          asking {computer(target)} to add {clientName}…
        </p>
      {:else if step === 'success' && completion}
        <p class="line">
          {clientName} can use albedo on {computer(completion)} and reconnects on
          its own next time.
        </p>
        <section class="sheet">
          {@render identity(completion, true)}
        </section>
        <div class="actions">
          <Button
            variant="primary"
            size="lg"
            onclick={() => (completion = undefined)}
          >
            open albedo
          </Button>
        </div>
        <p class="fine">
          remove it any time in <strong>settings → pairing</strong> on that computer
        </p>
      {:else if step === 'invalid' || step === 'denied' || step === 'used'}
        <p class="line">
          {#if step === 'invalid'}
            part of the link is missing. copy the whole link and try again.
          {:else if step === 'used'}
            another app paired with this invitation first. if that wasn’t you,
            open <strong>settings → pairing</strong> on your computer and remove anything
            you don’t recognise.
          {:else}
            it ran out, or a newer one replaced it. invitations last five
            minutes.
          {/if}
        </p>
        <section class="sheet">{@render steps()}</section>
        <div class="actions">
          <Button variant="ghost" size="lg" onclick={resume}>
            {saved ? 'keep current pairing' : 'back'}
          </Button>
        </div>
      {:else if step === 'revoked'}
        <p class="line">
          {clientName} was removed from your computer’s paired apps. pair again to
          keep using albedo here.
        </p>
        <section class="sheet">{@render steps()}</section>
      {:else if step === 'invalid-pairing'}
        <p class="line">
          the pairing saved in {clientName} is missing or damaged. pair again to keep
          using albedo here.
        </p>
        <section class="sheet">{@render steps()}</section>
      {:else if step === 'waiting'}
        <p class="line" role="status">
          albedo runs in one tab per browser. close the other tab and this one
          connects on its own.
        </p>
      {:else if step === 'connecting'}
        <p class="line" role="status">
          {#if offline}
            check that albedo is running there and that this device is online.
            {clientName} keeps trying.
          {:else if otherVersion}
            this page and albedo on {computer(completion)} are different versions,
            so they can’t connect. reload this page. if this stays, update albedo
            on that computer. {clientName} keeps trying.
          {:else if completion}
            opening albedo on {computer(completion)}…
          {:else}
            connecting to your computer…
          {/if}
        </p>
        {#if otherVersion && transport}
          <div class="actions">
            <Button size="lg" onclick={() => transport?.retry()}>
              try now
            </Button>
            <Button
              variant="primary"
              size="lg"
              onclick={() => location.reload()}
            >
              reload
            </Button>
          </div>
        {:else if offline && transport}
          <div class="actions">
            <Button
              variant="primary"
              size="lg"
              onclick={() => transport?.retry()}
            >
              try now
            </Button>
          </div>
          <p class="fine">
            if the relay changed on that computer, create a new invitation there
            and open it here
          </p>
        {/if}
      {:else}
        <p class="line">
          {#if desktop}
            pair with another computer over iroh.
          {:else}
            albedo runs on your own computer. pair this browser to use it from
            here.
          {/if}
        </p>
        {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
        <section class="sheet">{@render steps()}</section>
        {#if saved}
          <div class="actions">
            <Button variant="primary" size="lg" onclick={resume}>
              reconnect
            </Button>
          </div>
        {/if}
        {#if desktop}
          <section class="sheet">
            <label class="what" for="gateway-url">
              or open a running local gateway
            </label>
            <form
              class="paste"
              data-local-gateway
              onsubmit={(event) => event.preventDefault()}
            >
              <Input
                id="gateway-url"
                name="address"
                type="url"
                value="http://127.0.0.1:4317/"
                required
                autocomplete="off"
                spellcheck="false"
              />
              <Button type="submit">open</Button>
            </form>
          </section>
        {:else}
          <p class="fine">
            anyone using a paired browser can run commands on your computer.
            pair only browsers you trust.
          </p>
        {/if}
      {/if}
      {#if saved && !accepting && invitation === null}
        {@render disconnectControl()}
        {#if problem && step !== 'setup'}<p class="problem" role="alert">
            {problem}
          </p>{/if}
      {/if}
    </div>
  </main>
{/if}

<style>
  .gate {
    height: 100dvh;
    display: flex;
    flex-direction: column;
    overflow: auto;
    padding: max(24px, env(safe-area-inset-top))
      max(16px, env(safe-area-inset-right))
      max(24px, env(safe-area-inset-bottom))
      max(16px, env(safe-area-inset-left));
    color: var(--muted);
    font-size: calc(var(--type-lg) * var(--ui-scale));
    line-height: 1.5;
    /* The board's dots, so the gate reads as albedo before anything opens. */
    background-image: radial-gradient(var(--dots) 1px, transparent 1.5px);
    background-size: 22px 22px;
  }
  .stage {
    width: min(100%, 440px);
    margin: auto;
    display: grid;
    justify-items: center;
    gap: 8px;
    text-align: center;
    /* A clear patch, so the dots do not run through the words. */
    padding-block: 28px;
    background: radial-gradient(
      ellipse closest-side,
      var(--ground) 82%,
      transparent
    );
  }
  .face {
    display: inline-grid;
    margin: 0 0 2px;
    color: var(--agent);
    font-size: calc(var(--type-3xl) * var(--ui-scale));
    font-weight: var(--weight-medium);
    line-height: 1.3;
  }
  /* Every frame shares one cell, so the face holds its place as it moves. */
  .frame {
    grid-area: 1 / 1;
    text-align: start;
    visibility: hidden;
  }
  .frame.now {
    visibility: visible;
  }
  h1 {
    margin: 0;
    color: var(--text);
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
    line-height: 1.25;
    overflow-wrap: anywhere;
  }
  h1:focus {
    outline: none;
  }
  p {
    margin: 0;
  }
  .line {
    max-width: 36ch;
    text-wrap: balance;
  }
  /* As the design system's card: lifted, never outlined. */
  .sheet {
    width: 100%;
    margin-top: var(--space-5);
    padding: var(--space-6);
    display: grid;
    gap: var(--space-5);
    text-align: start;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  h2 {
    margin: 4px 0 -4px;
    color: var(--text);
    font-size: inherit;
    font-weight: var(--weight-strong);
  }
  .steps {
    display: grid;
    gap: 18px;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .steps li {
    display: grid;
    grid-template-columns: auto minmax(0, 1fr);
    gap: 12px;
  }
  .steps li > div {
    display: grid;
    gap: 8px;
  }
  .count {
    display: grid;
    place-items: center;
    width: 22px;
    height: 22px;
    color: var(--accent-text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
    background: var(--accent-soft);
    border-radius: 50%;
  }
  .what {
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  .hint,
  .fine {
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .fine {
    max-width: 38ch;
    margin-top: var(--space-5);
    color: var(--muted);
    text-wrap: balance;
  }
  .command,
  .paste {
    display: flex;
    gap: var(--space-3);
    min-width: 0;
  }
  /* The command to run reads as a read-only field. */
  .command code {
    flex: 1 1 0;
    min-width: 0;
    min-height: var(--h-md);
    padding: 0 10px;
    display: flex;
    align-items: center;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-md);
    box-shadow: inset 0 0 0 1px var(--line);
  }
  .paste > :global(.input) {
    flex: 1 1 0;
    /* Below 16px, iOS zooms the page when the field takes focus. */
    font-size: max(16px, 1em);
  }
  code {
    color: var(--text);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  strong {
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  .identity {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    justify-content: space-between;
    gap: 4px 16px;
    margin: 0;
  }
  dd {
    margin: 0;
  }
  dd code {
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-medium);
    letter-spacing: 0.04em;
  }
  .allows {
    display: grid;
    gap: 6px;
    margin: 0;
    padding-inline-start: 1.1em;
  }
  .allows li::marker {
    color: var(--faint);
  }
  .note {
    padding: var(--space-4) var(--space-5);
    color: var(--text);
    background: var(--field);
    border-radius: var(--r-md);
  }
  .problem {
    color: var(--danger);
  }
  .stage > .problem {
    max-width: 40ch;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: var(--space-4);
    margin-top: var(--space-5);
  }
  .forget {
    margin-top: var(--space-6);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .forget summary {
    padding-block: 10px;
    color: var(--muted);
    border-radius: var(--r-sm);
    cursor: pointer;
    list-style: none;
  }
  .forget summary:focus-visible {
    outline: var(--ring);
  }
  .forget summary::-webkit-details-marker {
    display: none;
  }
  .forget summary:hover {
    color: var(--text);
  }
  .forget p {
    max-width: 38ch;
    margin: var(--space-4) auto 10px;
  }
  .visually-hidden {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  .banner {
    position: fixed;
    z-index: 200;
    right: max(12px, env(safe-area-inset-right));
    bottom: max(12px, env(safe-area-inset-bottom));
    padding: var(--space-4) var(--space-5);
    border-radius: var(--r-lg);
    background: var(--raised);
    color: var(--text);
    pointer-events: none;
    box-shadow: var(--float);
  }
  /* Under the header: the board keeps its zoom controls, and the phone
     layout its search, along the bottom. */
  .banner.notice {
    top: calc(64px + env(safe-area-inset-top));
    bottom: auto;
    width: min(360px, calc(100vw - 24px));
    margin: 0;
    display: grid;
    gap: var(--space-3);
    padding: var(--space-5);
    pointer-events: auto;
  }
  .notice p {
    margin: 0;
  }
  .notice .hint {
    color: var(--muted);
  }
  .notice-actions {
    display: flex;
    justify-content: flex-end;
    gap: var(--space-4);
  }
  @media (max-width: 420px) {
    .paste {
      flex-wrap: wrap;
    }
    .paste > :global(.input) {
      flex-basis: 100%;
    }
    .paste > :global(.btn) {
      flex: 1;
    }
  }
</style>
