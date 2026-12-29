<script lang="ts">
  import { onDestroy, onMount, untrack, type Snippet } from 'svelte';
  import { MediaQuery } from 'svelte/reactivity';
  import {
    mayBeCommand,
    parse,
    suggest,
    type Command,
  } from '../runtime/commands';
  import { skillMentionAt } from './skill-mentions';
  import {
    ACCEPTED,
    attachmentSize,
    chooseAttachment,
    clipKind,
    collectAttachments,
    filenameParts,
    formatSize,
    marker,
    MAX_BYTES,
    readFile,
    readImage,
    referenced,
    REMOTE_FILES_NOTICE,
    resolve,
    splitForNote,
    unmark,
    type Attached,
    type AttachedFile,
  } from './attachments';
  import type { Draft } from './drafts';
  import Fold from '../Fold.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { dismissal, fitted } from '../ui/popover';

  // Enter sends, Shift-Enter starts a new line. A draft survives until it is
  // sent, in `draft`, which outlives this composer. Images and files come by
  // paste, a drop anywhere on the chat, or the picker. Each image sits inline
  // in the sentence as a 36×28 tile that serializes back to `[Image #n]`;
  // files are cards above the field and never appear in the prose.
  let {
    draft,
    onsend,
    onshell,
    onpopout,
    onstop,
    busy,
    compact = false,
    commands = [],
    oncommand,
    oncommands,
    placeholder = 'message albedo…',
    attached = 0,
    tools,
    glance,
    rests = false,
    locked = '',
    remote = false,
    onsaveedit,
    editPending = null,
    onedit,
    oncanceledit,
  }: {
    /** What was typed and not sent, kept by the chat so another board does not lose it. */
    draft: Draft;
    onsend: (text: string, images: Attached[], files: AttachedFile[]) => void;
    /** Runs a human-entered ! command; false keeps the draft on admission failure. */
    onshell?: (command: string) => Promise<boolean>;
    onpopout?: (text: string) => void;
    onstop?: () => Promise<void>;
    busy: boolean;
    /** Phone composer: mobile font sizing, and a resting row of its own. */
    compact?: boolean;
    /** The session's slash commands; a line starting with one runs it instead of sending. */
    commands?: Command[];
    oncommand?: (command: Command, rest: string) => void;
    /** Refresh on autocomplete or focus. Submission waits for a successful read. */
    oncommands?: (refresh?: boolean) => boolean | Promise<boolean>;
    placeholder?: string;
    /** How many notes go with the next message besides the draft; with any, an empty draft can be sent. */
    attached?: number;
    tools?: Snippet;
    glance?: Snippet;
    rests?: boolean;
    /** Why nothing can be sent, shown in the field in place of the placeholder; the field takes no input while set. */
    locked?: string;
    /** Generic file paths are usable only by a local kernel; images still work remotely. */
    remote?: boolean;
    /** Editing a waiting message: Send saves it, and an empty field cancels it. */
    onsaveedit?: (
      text: string,
      images: Attached[],
      files: AttachedFile[],
    ) => void;
    editPending?: 'holding' | 'saving' | 'releasing' | null;
    /** Up arrow in an empty field: edit the newest waiting message. */
    onedit?: () => void;
    /** Escape while editing: the message goes back as it was. */
    oncanceledit?: () => void;
  } = $props();
  const editing = $derived(!!onsaveedit);
  const readOnly = $derived(!!locked || (editing && editPending !== null));
  let stopping = $state(false);
  let sendButton = $state<HTMLButtonElement>();
  let toolsWidth = $state(0);
  const narrow = new MediaQuery('(max-width: 760px)');
  let composing = $state(false);
  let pointerInside = false;

  async function stop() {
    const stopTurn = onstop;
    const destination = draft;
    if (!stopTurn || stopping || editPending || (editing && reading)) return;
    stopping = true;
    try {
      await stopTurn();
    } catch (error) {
      destination.notice = `couldn't stop: ${(error as Error).message ?? error}`;
    } finally {
      if (mounted) stopping = false;
    }
  }
  const initialDraft = untrack(() => draft);
  let text = $state(initialDraft.text);
  let editor = $state<HTMLDivElement>();
  let picker = $state<HTMLInputElement>();
  let dragging = $state(false);
  let notice = $state(initialDraft.notice);
  let reading = $state(initialDraft.reading);
  let mounted = true;
  let checking = $state<symbol>();
  onDestroy(() => {
    mounted = false;
    clearTimeout(hoverTimer);
  });
  let hovered = $state<{ n: number; left: number; bottom: number } | null>(
    null,
  );
  let hoverTimer: ReturnType<typeof setTimeout> | undefined;
  const images = $derived(draft.images);
  const files = $derived(draft.files);
  // Reads, restores and notices may finish after another composer replaced
  // this one; the draft tells whichever is mounted. The first call runs inside
  // this effect, so it is untracked to subscribe once per draft, not per keystroke.
  $effect(() => {
    const source = draft;
    return untrack(() =>
      source.subscribe(() => {
        if (!mounted) return;
        checking = undefined;
        if (text !== source.text) {
          text = source.text;
          renderToDom(text, false);
        }
        notice = source.notice;
        reading = source.reading;
      }),
    );
  });

  const marked = $derived(referenced(text, images));
  const markedFiles = $derived([...files.keys()]);
  const attachmentCount = $derived(marked.length + markedFiles.length);
  const attachmentBytes = $derived(
    marked.reduce((sum, n) => sum + attachmentSize(images.get(n)!), 0) +
      markedFiles.reduce((sum, n) => sum + files.get(n)!.size, 0),
  );
  // The draft judges its whole selection, restored cancellations included.
  // Reading `text` here re-runs it after edits that drop an image tile.
  const problem = $derived.by(() => {
    void text;
    return draft.problem;
  });
  /** Why Send is held: bytes stay in the draft until the user removes or splits them. */
  const held = $derived(
    problem ?? (remote && markedFiles.length ? REMOTE_FILES_NOTICE : null),
  );
  const feedback = $derived(
    reading
      ? 'picking up your files…'
      : checking
        ? 'loading commands…'
        : [...new Set([held, notice].filter(Boolean))].join(' · '),
  );
  // While the name is being typed, the commands it could be.
  let caret = $state(initialDraft.text.length);
  let selecting = $state(false);
  let dismissed = $state('');
  const mention = $derived(
    !text.startsWith('/') ? skillMentionAt(text, caret) : null,
  );
  const completionKey = $derived(`${caret}:${text}`);
  const completing = $derived(
    !!oncommand &&
      !editing &&
      !editPending &&
      !selecting &&
      completionKey !== dismissed &&
      (!!mention || /^\/\S*$/.test(text)),
  );
  const menu = $derived(
    completing
      ? (mention
          ? commands.filter(
              (command) =>
                command.delivery === 'input' &&
                command.skill_name?.startsWith(mention.prefix),
            )
          : suggest(commands, text)
        ).slice(0, 8)
      : [],
  );
  $effect(() => {
    if (readOnly) checking = undefined;
    else if (completing) oncommands?.(true);
  });
  let highlighted = $state(0);
  $effect(() => {
    menu;
    highlighted = 0;
  });

  const ready = $derived(
    !locked &&
      !editPending &&
      (text.trim().length > 0 ||
        attachmentCount > 0 ||
        attached > 0 ||
        editing),
  );
  const notes = $derived(`${attached} ${attached === 1 ? 'note' : 'notes'}`);
  // One filled button at a time: send when there is something to send, else stop while a turn runs.
  const sendable = $derived(ready && reading === 0 && !held);
  const stopFilled = $derived(!sendable);

  const MARKER_SPLIT = /(\[(?:Image|Audio|Video) #\d+\])/g;
  const MARKER_EXACT = /^\[(?:Image|Audio|Video) #(\d+)\]$/;

  function makeTile(n: number, image: Attached): HTMLSpanElement {
    const tile = document.createElement('span');
    tile.className = 'inline-tile';
    tile.contentEditable = 'false';
    tile.dataset.image = String(n);
    const kind = clipKind(image.mime_type);
    let face: HTMLElement;
    if (kind) {
      face = document.createElement('span');
      face.className = 'tile-clip';
      face.textContent = kind;
      face.title = `${marker(n, image.mime_type)}: ${image.mime_type}`;
    } else {
      const img = document.createElement('img');
      img.src = image.preview;
      img.alt = marker(n);
      face = img;
    }
    const num = document.createElement('span');
    num.className = 'tile-num';
    num.textContent = `#${n}`;
    tile.append(face, num);
    // Touch sends enter and leave before click. Let click alone toggle the preview.
    tile.addEventListener('pointerenter', (event) => {
      if (event.pointerType !== 'touch') showHover(n, tile);
    });
    tile.addEventListener('pointerleave', scheduleHideHover);
    tile.addEventListener('click', (event) => {
      event.stopPropagation();
      if (hovered?.n === n) hovered = null;
      else showHover(n, tile);
    });
    return tile;
  }

  function showHover(n: number, tile: HTMLElement) {
    clearTimeout(hoverTimer);
    if (!editor) return;
    const composer = editor.closest<HTMLElement>('.composer');
    const host = composer?.getBoundingClientRect();
    const rect = tile.getBoundingClientRect();
    if (!composer || !host) return;
    const scale = composer.offsetWidth ? host.width / composer.offsetWidth : 1;
    const center = (rect.left - host.left + rect.width / 2) / scale;
    const clamped = Math.max(82, Math.min(composer.offsetWidth - 82, center));
    const bottom = (host.bottom - rect.top) / scale + 8;
    hovered = { n, left: clamped, bottom };
  }

  function scheduleHideHover(event: PointerEvent) {
    if (event.pointerType === 'touch') return;
    clearTimeout(hoverTimer);
    hoverTimer = setTimeout(() => (hovered = null), 140);
  }

  /** Serializes the contenteditable DOM back into plain text + `[Image #n]` markers. */
  function serialize(root: Node): string {
    let out = '';
    const children = root.childNodes;
    for (let i = 0; i < children.length; i++) {
      const node = children[i];
      if (node.nodeType === Node.TEXT_NODE) {
        out += (node.textContent ?? '').replace(/ /g, ' ');
      } else if (node instanceof HTMLElement) {
        const imgN = node.dataset.image;
        if (imgN) {
          out += marker(Number(imgN), images.get(Number(imgN))?.mime_type);
        } else if (node.tagName === 'BR') {
          // A trailing <br> added by the browser at the end of a block is not an extra newline.
          if (i < children.length - 1 || root !== editor) out += '\n';
        } else if (node.tagName === 'DIV' || node.tagName === 'P') {
          if (out.length > 0 && !out.endsWith('\n')) out += '\n';
          out += serialize(node);
        } else {
          out += serialize(node);
        }
      }
    }
    return out;
  }

  /** Renders `value` (including `[Image #n]` tiles) into the contenteditable element. */
  function renderToDom(value: string, focusEnd = false) {
    if (!editor) return;
    editor.replaceChildren();
    if (value) {
      for (const part of value.split(MARKER_SPLIT)) {
        if (!part) continue;
        const match = MARKER_EXACT.exec(part);
        const n = match ? Number(match[1]) : 0;
        const image = n ? images.get(n) : undefined;
        if (n && image) editor.append(makeTile(n, image));
        else editor.append(document.createTextNode(part));
      }
    }
    if (focusEnd) placeCaretAtEnd();
  }

  function placeCaretAtEnd() {
    if (!editor) return;
    editor.focus();
    const sel = document.getSelection();
    if (!sel) return;
    const range = document.createRange();
    range.selectNodeContents(editor);
    range.collapse(false);
    sel.removeAllRanges();
    sel.addRange(range);
  }

  function onInput() {
    if (!editor) return;
    const next = serialize(editor);
    // When everything is deleted, the browser leaves a lone <br> that pushes
    // ::after onto a second line; clearing it keeps the empty beam 1 line tall.
    if (!next && editor.childNodes.length) editor.replaceChildren();
    text = next;
    draft.text = next;
    updateCaret();
    if (hovered && !images.has(hovered.n)) hovered = null;
  }

  onMount(() => {
    renderToDom(text, false);
    const source = draft;
    const show = (next: string) => setText(next, false, source);
    source.show = show;
    const focus = () => editor?.focus();
    source.focus = focus;
    const focused = () => document.activeElement === editor;
    source.focused = focused;
    if (source.consumeFocusRequest()) {
      focus();
    }
    document.addEventListener('selectionchange', updateCaret);
    return () => {
      document.removeEventListener('selectionchange', updateCaret);
      clearTimeout(hoverTimer);
      if (source.show === show) source.show = null;
      if (source.focus === focus) source.focus = null;
      if (source.focused === focused) source.focused = null;
    };
  });

  function setText(next: string, focusEnd = false, destination: Draft = draft) {
    if (mounted) {
      text = next;
      renderToDom(next, focusEnd);
      if (focusEnd) caret = next.length;
    }
    destination.text = next;
  }

  function updateCaret() {
    const selection = document.getSelection();
    if (
      !editor ||
      !selection?.rangeCount ||
      !editor.contains(selection.anchorNode)
    )
      return;
    selecting = !selection.isCollapsed;
    const range = selection.getRangeAt(0).cloneRange();
    range.selectNodeContents(editor);
    range.setEnd(selection.anchorNode!, selection.anchorOffset);
    caret = Math.min(text.length, serialize(range.cloneContents()).length);
  }

  function placeCaret(offset: number) {
    if (!editor) return;
    editor.focus();
    const selection = document.getSelection();
    if (!selection) return;
    const range = document.createRange();
    let remaining = offset;
    for (const node of editor.childNodes) {
      const image =
        node instanceof HTMLElement ? Number(node.dataset.image) : 0;
      const length = image
        ? marker(image, images.get(image)?.mime_type).length
        : (node.textContent?.length ?? 0);
      if (remaining <= length) {
        if (node instanceof Text) range.setStart(node, remaining);
        else if (!remaining) range.setStartBefore(node);
        else range.setStartAfter(node);
        range.collapse(true);
        selection.removeAllRanges();
        selection.addRange(range);
        caret = offset;
        return;
      }
      remaining -= length;
    }
    placeCaretAtEnd();
    caret = text.length;
  }

  function commandLabel(command: Command): string {
    return mention && command.delivery === 'input'
      ? `$${command.skill_name}`
      : command.slash_name;
  }

  function complete(command: Command) {
    if (mention && command.delivery === 'input' && command.skill_name) {
      const replacement = `$${command.skill_name}${mention.end === text.length ? ' ' : ''}`;
      const offset = mention.start + replacement.length;
      setText(
        text.slice(0, mention.start) + replacement + text.slice(mention.end),
      );
      placeCaret(offset);
      return;
    }
    const next =
      command.slash_name +
      (command.arguments.length ||
      commands.some(
        (other) =>
          other.slash_name === command.slash_name && other.arguments.length,
      )
        ? ' '
        : '');
    setText(next, true);
  }

  async function send(enter = false) {
    if (readOnly || checking) return;
    const destination = draft;
    let parsed = oncommand ? parse(commands, text) : null;
    // A paste can skip autocomplete. Never classify an unresolved slash as
    // prose, or complete it from the client-only menu, during a slow read.
    if (
      !parsed &&
      !editing &&
      oncommands &&
      ((enter && completing && (mention || text === '/')) ||
        (!attachmentCount && mayBeCommand(text)))
    ) {
      const result = oncommands();
      if (result !== true) {
        const attempt = Symbol();
        checking = attempt;
        const loaded = await result;
        if (!mounted || checking !== attempt) return;
        checking = undefined;
        if (!loaded || readOnly) return;
        parsed = parse(commands, text);
      }
    }
    const choice = enter && menu[highlighted];
    if (choice) {
      const typed = mention ? text.slice(mention.start, mention.end) : text;
      if (commandLabel(choice) !== typed) return complete(choice);
    }

    // Checked again here, not only on the button: Enter and programmatic
    // submits reach this handler, and nothing below may clear an unsendable draft.
    if (!ready || destination.reading || destination.problem) return;
    if (remote && destination.files.size) return;
    if (onsaveedit) {
      const message = resolve(text, images);
      onsaveedit(message.text, message.images, [...files.values()]);
      return;
    }
    const submitted = text;
    const runShell = onshell;
    const shell =
      runShell && !marked.length && !markedFiles.length && text.startsWith('!')
        ? text.slice(1).trim()
        : null;
    if (shell !== null && runShell) {
      if (!shell) {
        destination.notice = 'type a command after !';
        return;
      }
      destination.notice = '';
      runShell(shell)
        .then((accepted) => {
          // A read, restore or edit made during admission belongs to the next send.
          if (accepted && destination.text === submitted)
            setText('', true, destination);
        })
        .catch((error) => {
          destination.notice = String((error as Error).message ?? error);
        });
      return;
    }
    if (parsed?.command.id === 'web:btw' && attachmentCount) {
      destination.notice =
        'side questions use this conversation. remove attached images and files first.';
      return;
    }
    const typed = !attachmentCount ? parsed : null;
    if (typed) {
      oncommand!(typed.command, typed.rest);
      setText('', false, destination);
      destination.notice = '';
      hovered = null;
      return;
    }
    // Prose goes out as typed; files travel beside it, never as labels in it.
    const message = resolve(text, images);
    onsend(message.text, message.images, [...files.values()]);
    images.clear();
    files.clear();
    destination.next = 0;
    destination.notice = '';
    hovered = null;
    setText('', true, destination);
  }

  function attach(chosen: Iterable<File>) {
    const destination = draft;
    const isRemote = remote;
    if (readOnly && !locked) return Promise.resolve();
    const blocked = locked;
    if (blocked) {
      destination.notice = blocked;
      return Promise.resolve();
    }
    const batch = [...chosen]; // DataTransfer's files become protected after this event.
    if (mounted) editor?.focus();
    return destination.readAttachments(async () => {
      const problems: string[] = [];
      destination.notice = '';
      for (const file of batch) {
        const decision = chooseAttachment(
          file,
          collectAttachments(destination.text, images, files),
          isRemote,
        );
        if ('problem' in decision) {
          problems.push(decision.problem);
          continue;
        }
        try {
          const n = ++destination.next;
          if (decision.kind === 'image') {
            const image = await readImage(file);
            images.set(n, image);
            insertTile(n, image, destination);
          } else {
            files.set(n, await readFile(file));
          }
        } catch {
          problems.push(`couldn't read "${file.name}". try choosing it again.`);
        }
      }
      destination.notice = [...new Set(problems)].join(' · ');
    });
  }

  function appendAttachment(piece: string, destination: Draft) {
    const current = destination.text;
    setText(
      current + (current && !/\s$/.test(current) ? ' ' : '') + piece + ' ',
      false,
      destination,
    );
  }

  /** Inserts an inline tile at the caret (or at the end of the field), spaced from neighbours. */
  function insertTile(n: number, image: Attached, destination: Draft) {
    if (!mounted || !editor || document.activeElement !== editor) {
      appendAttachment(marker(n, image.mime_type), destination);
      return;
    }
    const sel = document.getSelection();
    const tile = makeTile(n, image);
    const after = document.createTextNode(' ');
    if (sel && sel.rangeCount > 0 && editor.contains(sel.anchorNode)) {
      const range = sel.getRangeAt(0);
      range.deleteContents();
      const before =
        range.startContainer.nodeType === Node.TEXT_NODE
          ? (range.startContainer.textContent ?? '').slice(0, range.startOffset)
          : '';
      if (before && !/\s$/.test(before)) {
        const lead = document.createTextNode(' ');
        range.insertNode(lead);
        range.setStartAfter(lead);
        range.collapse(true);
      }
      range.insertNode(tile);
      range.setStartAfter(tile);
      range.collapse(true);
      range.insertNode(after);
      range.setStartAfter(after);
      range.collapse(true);
      sel.removeAllRanges();
      sel.addRange(range);
    } else {
      if (
        editor.childNodes.length &&
        !(editor.lastChild?.textContent ?? '').endsWith(' ')
      ) {
        editor.append(document.createTextNode(' '));
      }
      editor.append(tile, after);
      placeCaretAtEnd();
    }
    text = serialize(editor);
    destination.text = text;
  }

  /** Inserts plain text at the current caret inside the contenteditable field. */
  function insertPlainText(plain: string) {
    if (!editor) return;
    editor.focus();
    const sel = document.getSelection();
    if (!sel) return;
    const node = document.createTextNode(plain);
    if (!sel.rangeCount || !editor.contains(sel.anchorNode))
      editor.append(node);
    else {
      const range = sel.getRangeAt(0);
      range.deleteContents();
      range.insertNode(node);
    }
    // A newline last in the field draws no line until something follows it; a trailing <br> (which serialize skips) does.
    let after = node.nextSibling;
    while (after instanceof Text && !after.length) after = after.nextSibling;
    if (plain.endsWith('\n') && !after)
      editor.append(document.createElement('br'));
    const range = document.createRange();
    range.setStart(node, node.length);
    range.collapse(true);
    sel.removeAllRanges();
    sel.addRange(range);
    text = serialize(editor);
    draft.text = text;
  }

  function remove(n: number) {
    if (readOnly) return;
    hovered = null;
    images.delete(n);
    setText(unmark(text, n), true);
  }

  function keydown(event: KeyboardEvent) {
    if (readOnly) return;
    if (event.key === 'Escape' && checking) {
      event.preventDefault();
      checking = undefined;
      return;
    }
    if (menu.length) {
      if (
        (event.key === 'ArrowDown' || event.key === 'ArrowUp') &&
        !event.altKey
      ) {
        event.preventDefault();
        highlighted =
          (highlighted + (event.key === 'ArrowDown' ? 1 : menu.length - 1)) %
          menu.length;
        return;
      }
      if (event.key === 'Tab') {
        event.preventDefault();
        complete(menu[highlighted]);
        return;
      }
      if (event.key === 'Escape') {
        event.preventDefault();
        if (mention) dismissed = completionKey;
        else setText('', false);
        return;
      }
    }
    if (event.key === 'Escape' && editing && oncanceledit) {
      event.preventDefault();
      oncanceledit();
      return;
    }
    if (
      event.key === 'ArrowUp' &&
      !event.altKey &&
      !event.ctrlKey &&
      !event.metaKey &&
      !text &&
      !editing &&
      !editPending &&
      onedit
    ) {
      event.preventDefault();
      onedit();
      return;
    }
    // Escape in an empty field stops the turn, as in the terminal; otherwise it leaves the field so canvas shortcuts work.
    if (event.key === 'Escape') {
      event.preventDefault();
      if (busy && !text) stop();
      else editor?.blur();
      return;
    }
    if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
      event.preventDefault();
      void send(true);
      return;
    }
    if (event.key === 'Enter' && event.shiftKey && !event.isComposing) {
      event.preventDefault();
      insertPlainText('\n');
    }
  }

  function paste(event: ClipboardEvent) {
    if (readOnly) {
      event.preventDefault();
      return;
    }
    const pasted = [...(event.clipboardData?.files ?? [])];
    if (pasted.length) {
      event.preventDefault();
      attach(pasted);
      return;
    }
    const plain = event.clipboardData?.getData('text/plain');
    if (plain !== undefined) {
      event.preventDefault();
      insertPlainText(plain);
    }
  }

  function removeFile(n: number) {
    if (readOnly) return;
    files.delete(n);
    editor?.focus();
  }

  /** The whole chat routes files to its editor; main.ts owns the page-level guard. */
  function fileDrops(form: HTMLFormElement) {
    const target = form.closest<HTMLElement>('.chat') ?? form;
    const listeners = new AbortController();
    const options = { signal: listeners.signal };
    let depth = 0;
    const hover = (active: boolean) => {
      dragging = active && !readOnly;
      target.classList.toggle('file-dragging', dragging);
    };
    const reset = () => {
      depth = 0;
      hover(false);
    };
    const isFiles = (event: DragEvent) =>
      event.dataTransfer?.types.includes('Files');
    target.addEventListener(
      'dragenter',
      (event) => {
        if (!isFiles(event)) return;
        event.preventDefault();
        depth++;
        hover(true);
      },
      options,
    );
    target.addEventListener(
      'dragover',
      (event) => {
        if (!isFiles(event)) return;
        event.preventDefault();
        event.dataTransfer!.dropEffect = 'copy';
        hover(true);
      },
      options,
    );
    target.addEventListener(
      'dragleave',
      (event) => {
        if (isFiles(event) && --depth <= 0) reset();
      },
      options,
    );
    target.addEventListener(
      'drop',
      (event) => {
        reset();
        if (!isFiles(event)) return;
        event.preventDefault();
        event.stopPropagation();
        attach(event.dataTransfer!.files);
      },
      options,
    );
    window.addEventListener('drop', reset, options);
    window.addEventListener('dragend', reset, options);
    window.addEventListener('blur', reset, options);
    return {
      destroy() {
        listeners.abort();
        reset();
      },
    };
  }

  // Keep DOM in sync if draft.text is reset externally.
  $effect(() => {
    if (editor && text !== serialize(editor)) {
      renderToDom(text, false);
    }
  });
  const expanded = $derived(
    !(rests || (compact && narrow.current)) ||
      composing ||
      !!text ||
      attachmentCount > 0 ||
      attached > 0 ||
      reading > 0 ||
      editing ||
      !!editPending ||
      dragging ||
      !!feedback,
  );

  function pressTool(event: MouseEvent) {
    // A tap synthesizes mousedown after pointerup. Safari can blur the editor
    // without focusing the tapped button, so give that button focus ourselves.
    if (pointerInside || !composing || !(event.target instanceof Element))
      return;
    const button = event.target.closest<HTMLButtonElement>(
      'button[aria-haspopup]',
    );
    if (!button) return;
    event.preventDefault();
    button.focus({ preventScroll: true });
  }

  function leaveComposer(event: FocusEvent) {
    if (pointerInside) return;
    const form = event.currentTarget as HTMLFormElement;
    // During an internal focus move, activeElement may still be the page body.
    if (
      event.relatedTarget instanceof Node &&
      form.contains(event.relatedTarget)
    )
      return;
    queueMicrotask(() => {
      if (mounted && !form.contains(document.activeElement)) composing = false;
    });
  }
</script>

<svelte:window
  onpointerup={() => (pointerInside = false)}
  onpointercancel={() => (pointerInside = false)}
/>

<form
  onpointerdowncapture={() => (pointerInside = true)}
  onmousedowncapture={pressTool}
  class="composer"
  class:locked={!!locked}
  class:compact
  class:stacked={!!tools}
  class:resting={!expanded}
  onfocusout={leaveComposer}
  class:dragging
  onsubmit={(event) => {
    event.preventDefault();
    // A session tool's button inside the form (agents, jobs, the agent's browser) must not send or stop.
    if (event.submitter && event.submitter !== sendButton) return;
    void send();
  }}
  use:fileDrops
>
  {#if menu.length}
    <ul
      class="commands nowheel holds-wheel"
      class:single={menu.length === 1}
      role="listbox"
      aria-label="commands"
      {@attach fitted(true)}
    >
      {#each menu as command, index (command.slash_name)}
        <li role="option" aria-selected={index === highlighted}>
          <button
            type="button"
            tabindex="-1"
            onpointerdown={(event) => event.preventDefault()}
            onclick={() => complete(command)}
            onpointerenter={() => (highlighted = index)}
          >
            <span class="slash">{commandLabel(command)}</span>
            {#if command.description}
              <span class="what">{command.description}</span>
            {/if}
          </button>
        </li>
      {/each}
    </ul>
  {/if}

  {#if hovered && images.has(hovered.n)}
    {@const shown = images.get(hovered.n)!}
    <div
      class="tile-loupe"
      {@attach (node) =>
        dismissal(
          (target) =>
            node.contains(target) ||
            !!(editor?.contains(target) && target.closest('.inline-tile')),
          () => (hovered = null),
        )}
      role="group"
      aria-label="attached image {hovered.n}"
      style:left="{hovered.left}px"
      style:bottom="{hovered.bottom}px"
      onpointerenter={() => clearTimeout(hoverTimer)}
      onpointerleave={scheduleHideHover}
    >
      {#if clipKind(shown.mime_type) === 'video'}
        <!-- svelte-ignore a11y_media_has_caption (an attachment, not authored media) -->
        <video src={shown.preview} controls preload="metadata"></video>
      {:else if clipKind(shown.mime_type)}
        <audio src={shown.preview} controls preload="metadata"></audio>
      {:else}
        <img src={shown.preview} alt={marker(hovered.n)} />
      {/if}
      <span class="loupe-num">#{hovered.n}</span>
      <button
        type="button"
        class="loupe-drop"
        aria-label="remove image {hovered.n}"
        title="remove"
        onclick={() => remove(hovered!.n)}
      >
        <Icon name="x" size={12} />
      </button>
    </div>
  {/if}

  {#if attachmentCount}
    <div class="attachment-summary" aria-live="polite">
      <span>
        {attachmentCount}
        {attachmentCount === 1 ? 'attachment' : 'attachments'}
      </span>
      <span class:over={attachmentBytes > MAX_BYTES}>
        {formatSize(attachmentBytes)} / {formatSize(MAX_BYTES)}
      </span>
    </div>
  {/if}
  {#if markedFiles.length}
    <ul class="files" aria-label="attached files">
      {#each markedFiles as n, index (n)}
        {@const file = files.get(n)!}
        {@const name = filenameParts(file.name)}
        <li class="file-card">
          <span class="file-number" aria-hidden="true">#{index + 1}</span>
          <span class="file-info">
            <span class="file-name" title={file.name}>
              <span>{name.stem}</span><span>{name.extension}</span>
            </span>
            <span class="file-size">{formatSize(file.size)}</span>
          </span>
          <button
            type="button"
            class="file-remove"
            disabled={readOnly}
            aria-label="remove {file.name}"
            title="remove file"
            onclick={() => removeFile(n)}
          >
            <Icon name="x" size={14} />
          </button>
        </li>
      {/each}
    </ul>
  {/if}
  {#if editing || editPending}
    <div class="editing" role="status">
      <span>
        {editPending === 'holding'
          ? 'holding a waiting message…'
          : editPending === 'saving'
            ? 'saving the edit…'
            : editPending === 'releasing'
              ? 'finishing the edit…'
              : text.trim() || attachmentCount
                ? 'enter saves this edit'
                : 'enter removes this message from the queue'}
      </span>
      {#if editing}
        <button
          type="button"
          disabled={!!editPending || reading > 0}
          onclick={() => oncanceledit?.()}
        >
          cancel edit
        </button>
      {/if}
    </div>
  {/if}
  {#if feedback}<span class="hint" class:reading={reading > 0} role="status">
      {feedback}
    </span>{/if}

  <div
    bind:this={editor}
    class="editor"
    class:empty={!text && !marked.length}
    class:with-popout={!!onpopout}
    class:with-stop={busy && !!onstop}
    class:with-notes={attached > 0}
    contenteditable={readOnly ? 'false' : 'true'}
    role="textbox"
    aria-multiline="true"
    aria-label="message"
    aria-disabled={readOnly}
    data-placeholder={locked || placeholder}
    spellcheck="true"
    tabindex="0"
    oninput={onInput}
    onfocus={() => {
      composing = true;
      if (completing) oncommands?.(true);
    }}
    onkeydown={keydown}
    onpaste={paste}
  ></div>

  <input
    bind:this={picker}
    type="file"
    accept={remote ? ACCEPTED : undefined}
    multiple
    hidden
    onchange={(event) => {
      const input = event.currentTarget;
      attach(input.files ?? []).then(() => (input.value = ''));
    }}
  />

  <div class="actions">
    {#if glance}<span class="glance">{@render glance()}</span>{/if}
    {#if tools}<span class="tools" bind:clientWidth={toolsWidth}>
        <Fold room={toolsWidth} up label="Chat tools">{@render tools()}</Fold>
      </span>{/if}
    <button
      type="button"
      class="tool"
      disabled={readOnly}
      aria-label={remote ? 'attach images' : 'attach files'}
      title={remote
        ? 'attach images (or paste, or drop)'
        : 'attach files (or paste, or drop into this chat)'}
      onclick={() => picker?.click()}
    >
      <Icon name="paperclip" size={14} />
    </button>
    {#if onpopout}
      <button
        type="button"
        class="tool popout"
        aria-label="pop out into a note"
        disabled={!!locked || reading > 0}
        title={attachmentCount
          ? 'move text into a note; attachments stay in this chat'
          : 'pop out into a note on the canvas'}
        onclick={() => {
          const destination = draft;
          collectAttachments(destination.text, images, files);
          const moved = splitForNote(destination.text, images);
          onpopout(moved.note);
          setText(moved.text, false, destination);
        }}
      >
        <Icon name="external-link" size={14} />
      </button>
    {/if}
    {#if busy && onstop}
      <button
        type="button"
        class="stop"
        class:filled={stopFilled}
        disabled={stopping || !!editPending || (editing && reading > 0)}
        aria-label="stop this turn"
        title="stop this turn (Esc)"
        onclick={stop}
      >
        <Icon name="square" size={stopFilled ? 16 : 14} />
      </button>
    {/if}
    <button
      bind:this={sendButton}
      type="submit"
      class="send"
      class:notes={attached > 0}
      class:filled={sendable}
      disabled={!sendable}
      aria-label={editing
        ? 'Save edit'
        : attached
          ? `Send with ${notes}`
          : 'Send'}
      title={editing
        ? 'Save edit (Enter)'
        : attached
          ? `send with ${notes} (Enter)`
          : 'Send (Enter)'}
    >
      {#if attached}<Icon name="message-square" size={14} /><span>
          {attached}
        </span>{/if}
      <Icon name="arrow-up" size={sendable ? 16 : 14} />
    </button>
  </div>
</form>

<style>
  /* Toolbar text: the chips' size, weight and ink. */
  .attachment-summary {
    display: flex;
    justify-content: space-between;
    gap: var(--space-4);
    margin: 0 0 var(--space-3);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-regular);
    font-variant-numeric: tabular-nums;
  }
  .attachment-summary .over {
    color: var(--danger);
  }
  .files {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(min(100%, 190px), 1fr));
    gap: var(--space-3);
    max-height: 170px;
    /* Room for the cards' shadow inside the scroller, taken back from the margin. */
    margin: calc(-1 * var(--space-1)) calc(-1 * var(--space-1)) var(--space-3);
    padding: var(--space-1);
    overflow-y: auto;
    list-style: none;
  }
  .file-card {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
    height: 44px;
    padding: 4px var(--space-2) 4px 4px;
    background: var(--raised);
    border-radius: var(--r-md);
    box-shadow: var(--rise);
  }
  .file-number {
    display: grid;
    flex: none;
    place-items: center;
    width: 36px;
    height: 36px;
    color: var(--accent);
    font: calc(var(--type-xs) * var(--ui-scale)) var(--mono);
    background: var(--field);
    border-radius: var(--r-sm);
  }
  .file-info {
    display: grid;
    flex: 1;
    min-width: 0;
    line-height: 1.3;
  }
  .file-name {
    display: flex;
    min-width: 0;
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .file-name > :first-child {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .file-name > :last-child {
    flex: none;
  }
  .file-size {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .file-remove {
    display: grid;
    flex: none;
    place-items: center;
    width: var(--h-sm);
    height: var(--h-sm);
    padding: 0;
    color: var(--muted);
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .file-remove:hover:not(:disabled) {
    color: var(--text);
    background: var(--hover);
  }
  .file-remove:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  .commands {
    position: absolute;
    right: 0;
    bottom: calc(100% + 8px);
    left: 0;
    z-index: 10;
    display: grid;
    gap: 1px;
    margin: 0;
    padding: var(--space-2);
    list-style: none;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  .commands li {
    min-width: 0;
  }
  .commands button {
    display: flex;
    overflow: hidden;
    align-items: baseline;
    gap: var(--space-5);
    width: 100%;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  [aria-selected='true'] button {
    background: var(--hover);
  }
  .slash {
    flex: none;
    font-family: var(--mono);
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .what {
    min-width: 0;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .commands.single button {
    flex-direction: column;
    align-items: stretch;
    gap: 3px;
  }
  .commands.single .what {
    overflow: visible;
    line-height: 1.4;
    white-space: normal;
    overflow-wrap: anywhere;
    text-overflow: clip;
  }
  .composer {
    position: relative;
    display: block;
    padding: 10px 14px;
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    background: var(--raised);
    border-radius: var(--r-xl);
    box-shadow:
      inset 0 0 0 1px var(--edge),
      0 1px 2px color-mix(in oklab, var(--shade) 5%, transparent);
    transition: box-shadow var(--dur-quick) ease;
  }
  /* only the text field lights the composer. a focused button draws its own ring. */
  .composer:has(.editor:focus) {
    box-shadow:
      inset 0 0 0 1px var(--focus),
      0 0 0 3px color-mix(in oklab, var(--focus) 18%, transparent);
  }
  .composer.dragging {
    box-shadow:
      inset 0 0 0 1px var(--accent),
      0 0 0 3px color-mix(in oklab, var(--accent) 18%, transparent);
  }

  /* 100%-width text container: upper lines span the full width of the beam,
     and the trailing inline ::after spacer reserves space ONLY at the end of
     the last line for the bottom-right buttons. */
  .editor {
    display: block;
    width: 100%;
    min-height: 24px;
    max-height: 240px;
    margin: 0;
    padding: 1px 0;
    overflow-y: auto;
    color: var(--text);
    font: inherit;
    line-height: 24px;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    outline: 0;
  }
  .compact .editor {
    /* Below 16px, iOS zooms the page when the field takes focus. */
    font-size: max(16px, calc(var(--type-xl) * var(--canvas-scale)));
  }
  .locked .editor {
    cursor: default;
  }
  .locked .tool:disabled {
    opacity: 0.4;
    cursor: default;
  }
  .editor.empty::before {
    content: attr(data-placeholder);
    color: var(--muted);
    pointer-events: none;
  }
  /* Reserves space ONLY at the end of the last line for the bottom-right buttons. */
  .editor::after {
    content: '';
    display: inline-block;
    width: 64px;
    height: 24px;
    vertical-align: bottom;
  }
  .editor.with-popout::after {
    width: 92px;
  }
  .editor.with-stop::after {
    width: 94px;
  }
  .editor.with-popout.with-stop::after {
    width: 122px;
  }
  .editor.with-notes::after {
    width: 118px;
  }

  /* Inline 36×28 image tiles on tight line-height (-3px vertical margin). */
  .editor :global(.inline-tile) {
    position: relative;
    display: inline-block;
    width: 36px;
    height: 28px;
    margin: -3px 5px -3px 2px;
    vertical-align: middle;
    border-radius: 6.5px;
    box-shadow:
      0 1px 3px rgb(0 0 0 / 0.34),
      inset 0 0 0 1px rgb(255 255 255 / 0.16);
    cursor: pointer;
    user-select: none;
    transition:
      transform 120ms ease,
      box-shadow 120ms ease;
  }
  .editor :global(.inline-tile:hover) {
    transform: translateY(-1px);
    box-shadow:
      0 2px 6px rgb(0 0 0 / 0.45),
      0 0 0 1.5px var(--accent);
  }
  .editor :global(.inline-tile > img) {
    display: block;
    width: 100%;
    height: 100%;
    object-fit: cover;
    border-radius: inherit;
  }
  .editor :global(.tile-clip) {
    display: grid;
    place-items: center;
    width: 100%;
    height: 100%;
    color: var(--muted);
    font-family: var(--mono);
    font-size: var(--type-2xs);
    background: var(--surface);
    border-radius: inherit;
  }
  .editor :global(.tile-num) {
    position: absolute;
    right: -3px;
    bottom: -2px;
    min-width: 14px;
    height: 13px;
    padding: 0 3px;
    color: var(--text);
    font-family: var(--mono);
    font-size: var(--type-2xs);
    font-weight: var(--weight-strong);
    line-height: 13px;
    text-align: center;
    background: var(--surface);
    border-radius: 4.5px;
    box-shadow:
      0 1px 3px rgb(0 0 0 / 0.5),
      0 0 0 1px color-mix(in oklab, var(--text) 14%, transparent);
    pointer-events: none;
  }

  /* Tight photo frame hover loupe (H1) with corner #n and top-right remove × */
  .tile-loupe {
    position: absolute;
    z-index: 25;
    padding: 3px;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
    transform: translateX(-50%);
  }
  .tile-loupe img,
  .tile-loupe video {
    display: block;
    width: 148px;
    height: 98px;
    object-fit: cover;
    border-radius: 9px;
  }
  .tile-loupe audio {
    display: block;
    width: 240px;
  }
  .loupe-num {
    position: absolute;
    bottom: 7px;
    left: 8px;
    padding: 0 5px;
    color: #fff;
    font-family: var(--mono);
    font-size: var(--type-2xs);
    font-weight: var(--weight-strong);
    line-height: 16px;
    background: rgb(0 0 0 / 0.6);
    border-radius: var(--r-xs);
    backdrop-filter: blur(4px);
    pointer-events: none;
  }
  .loupe-drop {
    position: absolute;
    top: -6px;
    right: -6px;
    display: grid;
    place-items: center;
    width: 20px;
    height: 20px;
    padding: 0;
    color: var(--surface);
    background: var(--text);
    border: 0;
    border-radius: 50%;
    box-shadow: 0 2px 6px rgb(0 0 0 / 0.4);
    cursor: pointer;
  }
  .loupe-drop:hover {
    background: var(--danger);
  }

  /* Bottom-right action cluster */
  .actions {
    position: absolute;
    right: 14px;
    bottom: 8px;
    /* the filled button is 30px. this keeps the quiet icons centred with it on the text line. */
    height: 30px;
    display: flex;
    align-items: center;
    gap: var(--space-2);
  }
  /* A quiet icon button: the artifact's ghost button at the composer's sm height. */
  .tool {
    display: grid;
    flex: none;
    place-items: center;
    width: var(--h-sm);
    height: var(--h-sm);
    padding: 0;
    color: var(--muted);
    font: inherit;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .tool:hover:not(:disabled) {
      color: var(--text);
      background: var(--hover);
    }
  }
  /* Stop and send are quiet icon buttons, like the tools beside them, until one is the thing to
     do now: then it is the round filled button (send in accent, stop in ink). Only one is filled. */
  .stop,
  .send {
    display: inline-flex;
    flex: none;
    align-items: center;
    justify-content: center;
    gap: var(--space-2);
    min-width: var(--h-sm);
    height: var(--h-sm);
    margin-inline: var(--ms, 0px) var(--me, 0px);
    padding: 0;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      transform var(--dur-quick) var(--ease-out),
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .stop.filled,
  .send.filled {
    /* Ink to ink, a filled circle sits as far from its neighbours as the quiet icons do from each other. */
    --ms: var(--space-3);
    min-width: 30px;
    height: 30px;
    border-radius: var(--r-full);
  }
  .stop.filled {
    color: var(--surface);
    background: var(--text);
  }
  .send.filled {
    color: var(--on-accent);
    background: var(--accent);
    box-shadow: 0 1px 2px color-mix(in oklab, var(--accent) 30%, transparent);
  }
  .stop.filled + .send {
    --ms: var(--space-2);
  }
  /* A quiet send at the end hangs into the padding until its arrow's ink (8px wide) lines up with
     the text's inset. */
  .send:not(.filled) {
    --ms: calc(-1 * var(--space-1));
    --me: calc((8px - var(--h-sm)) / 2);
  }
  @media (hover: hover) {
    .stop:not(.filled):hover:not(:disabled),
    .send:not(.filled):hover:not(:disabled) {
      color: var(--text);
      background: var(--hover);
    }
    .send.filled:hover:not(:disabled) {
      background: color-mix(in oklab, var(--accent), var(--on-accent) 10%);
    }
    .stop.filled:hover:not(:disabled) {
      background: color-mix(in oklab, var(--text), var(--surface) 12%);
    }
  }
  /* A coarse pointer takes the toolbar's next step up, like the buttons beside it. */
  @media (pointer: coarse) {
    .stop.filled,
    .send.filled {
      min-width: var(--h-sm);
      height: var(--h-sm);
    }
  }
  .send.notes {
    padding: 0 10px;
  }
  .stop:active:not(:disabled),
  .send:active:not(:disabled) {
    transform: var(--press);
  }
  .tool:disabled,
  .stop:disabled,
  .send:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  .tool:focus-visible,
  .stop:focus-visible,
  .send:focus-visible,
  .file-remove:focus-visible,
  .editing button:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }

  /* With tools: the field takes the whole width and the buttons sit in a row
     under it, the chips at the start and the picture and Send at the end. */
  /* The bottom padding keeps an image tile's lower edge and number inside the scroller. */
  .stacked .editor {
    padding: 2px 0 5px;
  }
  .stacked .editor::after {
    display: none;
  }
  /* The first quiet chip hangs into the padding so its ink lines up with the text. */
  /* As tall as a filled button, so the composer keeps its height when send fills or empties. */
  .stacked .actions {
    min-height: 30px;
    position: static;
    margin-top: var(--space-1);
    margin-inline-start: calc(-1 * var(--space-4));
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .tools {
    --fold-gap: 0px;
    display: flex;
    flex: 1;
    align-items: center;
    min-width: 0;
    opacity: 1;
    transition: opacity 260ms ease;
  }
  /* The chips' ink sits 8px inside them and a tool button's about 6px, so the tools stand 2px
     apart on each side: every ink gap in the row is then 16px. */
  .tools :global(.btn) {
    margin-inline: var(--space-1);
  }
  @media (max-width: 760px) {
    .tools {
      --fold-button: 44px;
    }
  }
  /* the glance hangs into the padding. keep its focus ring inside its own corners. */
  .composer :global(.context-chip:focus-visible) {
    outline-offset: -2px;
  }
  .composer:hover .tools,
  .composer:focus-within .tools,
  .tools:has(:global([aria-haspopup][aria-expanded='true'])) {
    opacity: 1;
    transition-duration: 120ms;
  }
  .composer.resting {
    display: grid;
    grid-template-columns: auto minmax(0, 1fr) auto auto auto;
    grid-template-areas: 'glance editor tool stop send';
    grid-auto-rows: minmax(30px, auto);
    align-items: center;
    /* Spaced by margins, not column gaps, so an empty glance or stop track adds no space. */
    column-gap: 0;
    /* a 30px row and 8px of air match the expanded composer's height */
    padding: 8px 14px;
  }
  /* The phone rests in the same row as a window, without a glance. */
  .composer.compact.resting {
    grid-template-columns: minmax(0, 1fr) auto auto auto;
    grid-template-areas: 'editor tool stop send';
  }
  .resting .editor {
    grid-area: editor;
    min-width: 0;
    min-height: 24px;
    max-height: 24px;
    padding: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .resting .actions {
    display: contents;
  }
  .resting .tools,
  .resting .popout {
    display: none;
  }
  .resting .tool {
    grid-area: tool;
  }
  .resting .tool,
  .resting .stop,
  .resting .send {
    margin-inline-start: calc(var(--space-2) + var(--ms, 0px));
  }
  .resting .stop {
    grid-area: stop;
  }
  .resting .send {
    grid-area: send;
  }
  .glance {
    display: inline-flex;
    flex: none;
  }
  .resting .glance {
    grid-area: glance;
    /* hang into the padding like the stacked row's chips. focusing the composer leaves the chip where it is. */
    margin-inline-start: calc(-1 * var(--space-4));
    margin-inline-end: var(--space-4);
    /* the chip's 12px text sits 2px above the placeholder's baseline. lowering the glance aligns
       them without moving the placeholder when the composer rests. */
    position: relative;
    top: 2px;
  }
  /* the glance and model chip need the same 16px ink gap as the rest of the row */
  .stacked:not(.resting) .glance {
    margin-inline-end: calc(-1 * var(--space-2));
  }
  .hint {
    display: block;
    margin: 2px 0 7px;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  .hint.reading {
    color: var(--muted);
  }
  .editing {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    margin: 2px 0 6px;
    color: var(--accent);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .editing button {
    height: var(--h-sm);
    margin-inline-end: calc(-1 * var(--space-4));
    padding: 0 var(--space-4);
    color: var(--muted);
    font: inherit;
    font-weight: var(--weight-medium);
    background: transparent;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  @media (hover: hover) {
    .editing button:hover:not(:disabled) {
      color: var(--text);
      background: var(--hover);
    }
  }
  .editing button:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
</style>
