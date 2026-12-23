import { icon as i, live } from './kit.js';
import { $, $$, toast, openDialog, closeDialog, rove } from './components.js';
import DialogDemo from './live/DialogDemo.svelte';
import DialogDemoSource from './live/DialogDemo.svelte?raw';
import AlertDialogDemo from './live/AlertDialogDemo.svelte';
import ToastDemo from './live/ToastDemo.svelte';
import ToastDemoSource from './live/ToastDemo.svelte?raw';
import AlertDialogDemoSource from './live/AlertDialogDemo.svelte?raw';
import RailScene from './live/RailScene.svelte';
import RailSceneSource from './live/RailScene.svelte?raw';
import SidebarDemo from './live/SidebarDemo.svelte';
import SidebarDemoSource from './live/SidebarDemo.svelte?raw';
import PaletteScene from './live/PaletteScene.svelte';
import PaletteSceneSource from './live/PaletteScene.svelte?raw';

const O = 'overlays',
  N = 'navigation';
const sessionMenu = (
  id,
) => `<div class="pane" role="menu" id="${id}" aria-label="session">
  <div class="item" role="menuitem">${i('pin')}<span class="body"><span class="title">pin</span></span><kbd>P</kbd></div>
  <div class="item" role="menuitem">${i('pencil')}<span class="body"><span class="title">rename</span></span><kbd>R</kbd></div>
  <div class="item" role="menuitem">${i('git-fork')}<span class="body"><span class="title">fork from here</span></span></div>
  <div class="item" role="menuitem">${i('external-link')}<span class="body"><span class="title">open in a window</span></span></div>
  <hr>
  <div class="item" role="menuitemcheckbox" aria-checked="true"><span class="check-mark">${i('check')}</span><span class="body"><span class="title">collapse traces</span></span></div>
  <div class="item" role="menuitemcheckbox" aria-checked="false"><span class="check-mark">${i('check')}</span><span class="body"><span class="title">follow the end</span></span></div>
  <hr>
  <div class="item" role="menuitem" data-tone="danger">${i('archive')}<span class="body"><span class="title">archive</span></span></div>
</div>`;

export default [
  {
    group: O,
    id: 'dialog',
    title: 'dialog',
    lede: 'a task that needs the whole of your attention for a moment, over a dimmed board.',
    demo: live('demo'),
    do: [
      'ask for one small thing and give it straight back',
      'put the main action last, on the right',
    ],
    dont: [
      'open one from another',
      'use it for something that could be done in place',
    ],
    keys: [
      ['Esc', 'closes and returns focus to what opened it'],
      ['Tab', 'cycles through the dialog; the page behind is inert'],
      ['Enter', 'in the form, saves'],
    ],
    a11y: [
      'the native <code>&lt;dialog&gt;</code> with <code>showModal()</code>: the page behind is inert',
      'named by its heading, described by its first line',
      'opened from the keyboard, it appears without animating',
    ],
    tokens: ['--raised', '--overlay', '--scrim', '--r-xl', '--dur-slow'],
    live: { demo: DialogDemo },
    code: [['DialogDemo.svelte', DialogDemoSource]],
  },

  {
    group: O,
    id: 'alert-dialog',
    title: 'alert dialog',
    lede: 'stops you before something that cannot be undone, and says exactly what will be lost.',
    demo: live('demo'),
    do: [
      'name the thing and the count in the title and the button',
      'focus the safe choice first',
    ],
    dont: [
      'ask “are you sure?”',
      'confirm what can be undone; offer undo instead',
    ],
    keys: [
      ['Esc', 'keeps everything and closes'],
      ['Tab', 'between the two answers'],
    ],
    a11y: [
      '<code>role="alertdialog"</code>; a press outside does not dismiss it',
      'the safe button takes the focus first, named by the dialog <code>focus</code> selector',
    ],
    tokens: ['--danger', '--overlay'],
    live: { demo: AlertDialogDemo },
    code: [['AlertDialogDemo.svelte', AlertDialogDemoSource]],
  },

  {
    group: O,
    id: 'sheet',
    title: 'sheet',
    lede: "a side panel for a longer task beside what you were doing: a session's details, settings on a phone.",
    demo: `
<button class="btn" data-open-dialog="sheet1">${i('panel-right')}session details</button>
<dialog class="sheet" id="sheet1" aria-labelledby="sheet1-t">
  <header><h2 id="sheet1-t">design system</h2><button class="btn" data-variant="ghost" data-icon data-close aria-label="close">${i('x')}</button></header>
  <div class="body">
    <dl style="display:grid; grid-template-columns:auto 1fr; gap:8px 16px; margin:0"><dt style="color:var(--muted)">workspace</dt><dd style="margin:0">~/Developer/albedo</dd><dt style="color:var(--muted)">model</dt><dd style="margin:0">opus 5 · high</dd><dt style="color:var(--muted)">started</dt><dd style="margin:0">today, 7:06 am</dd><dt style="color:var(--muted)">context</dt><dd style="margin:0">62% of 200k</dd></dl>
    <div class="field" data-inline><label class="label" for="sh-p">pinned</label><input type="checkbox" role="switch" class="switch" id="sh-p" checked></div>
    <button class="btn" data-variant="danger" style="justify-self:start">${i('archive')}archive session</button>
  </div>
</dialog>`,
    do: ['keep the board visible beside it'],
    dont: ['stack a sheet on a sheet'],
    keys: [['Esc', 'closes']],
    a11y: [
      'a modal <code>&lt;dialog&gt;</code> placed at the edge; it enters and leaves along the same path',
    ],
    tokens: ['--raised', '--overlay', '--ease-drawer'],
  },
  {
    group: O,
    id: 'drawer',
    title: 'drawer',
    lede: 'a sheet from the bottom for phones. drag it down, or flick it, to put it away.',
    demo: `
<button class="btn" data-open-dialog="drawer1">${i('cpu')}pick a model</button>
<dialog class="drawer" id="drawer1" aria-labelledby="drawer1-t">
  <button class="grip" aria-label="close"></button>
  <h2 id="drawer1-t">model</h2>
  <div class="body" role="listbox" aria-label="models">
    <div class="item" data-size="lg" role="option" aria-selected="true" tabindex="0"><span class="body"><span class="title">opus 5</span><span class="desc">deepest; slower and dearer</span></span><span class="check-mark">${i('check')}</span></div>
    <div class="item" data-size="lg" role="option" aria-selected="false" tabindex="-1"><span class="body"><span class="title">sonnet 5</span><span class="desc">the everyday one</span></span><span class="check-mark">${i('check')}</span></div>
    <div class="item" data-size="lg" role="option" aria-selected="false" tabindex="-1"><span class="body"><span class="title">gpt-5.6-luna</span><span class="desc">for subagents</span></span><span class="check-mark">${i('check')}</span></div>
  </div>
</dialog>`,
    after(el) {
      const d = $('#drawer1', el),
        lb = $('[role="listbox"]', d);
      rove(lb, '[role="option"]');
      lb.addEventListener('click', (e) => {
        const o = e.target.closest('[role="option"]');
        if (!o) return;
        $$('[role="option"]', lb).forEach((x) =>
          x.setAttribute('aria-selected', x === o),
        );
        closeDialog(d);
      });
    },
    do: [
      'give its rows 44px',
      'let a quick flick dismiss it, not only a long drag',
    ],
    dont: ['use it at desktop widths; use a popover or sheet'],
    keys: [
      ['Esc', 'closes'],
      ['Enter', 'on the grip, closes'],
    ],
    a11y: ['the grip is a button, so dismissing never needs a gesture'],
    tokens: ['--ease-drawer', '--edge'],
  },
  {
    group: O,
    id: 'popover',
    title: 'popover',
    lede: 'a small pane of controls that opens from a button and leaves the page usable: reasoning effort, filters.',
    demo: `
<button class="model-chip" data-popover aria-controls="pop-effort">${i('thought-bubble')}opus 5 · high${i('chevron-down')}</button>
<div class="pane" id="pop-effort" aria-label="model and effort" data-pad style="width:280px">
  <div style="display:grid; gap:14px">
    <div class="field"><span class="label" id="pe-l">reasoning</span><div class="segmented" role="radiogroup" aria-labelledby="pe-l" data-toggle-group><button role="radio" aria-checked="false">low</button><button role="radio" aria-checked="false">medium</button><button role="radio" aria-checked="true">high</button><button role="radio" aria-checked="false">max</button></div></div>
    <div class="field" data-inline><label class="label" for="pe-f">fast mode</label><input type="checkbox" role="switch" class="switch" id="pe-f"></div>
    <p class="help">applies from the next turn</p>
  </div>
</div>`,
    do: ['hold controls for the thing it opened from'],
    dont: ['hold a form that needs saving; use a dialog'],
    keys: [
      ['Enter or Space', 'opens it and moves focus in'],
      ['Esc', 'closes and returns focus'],
      ['Tab', 'past its end, closes it'],
    ],
    a11y: [
      'a non-modal dialog in the top layer, so no container clips it',
      'the button carries <code>aria-expanded</code> and <code>aria-controls</code>',
    ],
    tokens: ['--raised', '--float', '--origin'],
  },
  {
    group: O,
    id: 'hover-card',
    title: 'hover card',
    lede: 'a preview of what a link leads to, for people with a pointer. the link works without it.',
    demo: `
<p style="max-width:44ch; margin:0">the fix landed after <a href="#/conversation/message" data-hovercard="hc1" style="color:var(--accent-text)">mcp editor parity</a> merged.</p>
<div class="pane hover-card" id="hc1" role="tooltip">
  <div style="display:flex; gap:10px; align-items:center"><span class="avatar" data-kind="face">・ω・</span><div><b>mcp editor parity</b><div style="color:var(--muted); font-size:12px">~/Developer/albedo · 2h ago</div></div></div>
  <p style="margin:0; color:var(--muted)">editor servers get events, channels and sign-in like configured ones.</p>
  <div class="demo-row"><span class="badge" data-tone="success">${i('check')}merged</span><span class="badge">14 turns</span></div>
</div>`,
    do: ['preview, never act; anything you can press belongs in a popover'],
    dont: ['hide the only way to see something behind a hover'],
    keys: [
      ['Tab', 'to the link shows it at once'],
      ['Esc', 'hides it'],
    ],
    a11y: [
      'the card describes the link (<code>aria-describedby</code>); it opens after 450ms and waits for you to move onto it',
    ],
    tokens: ['--raised', '--float'],
  },
  {
    group: O,
    id: 'tooltip',
    title: 'tooltip',
    lede: 'the name of a control that only shows an icon, and its key. after a pause the first time, at once for the next.',
    demo: `
<div class="btn-group" role="toolbar" aria-label="window">
  <button class="btn" data-icon aria-label="open a terminal" data-tip="open a terminal" data-tip-key="⌘ T">${i('terminal')}</button>
  <button class="btn" data-icon aria-label="fork" data-tip="fork" data-tip-key="⌘ ⇧ F">${i('git-fork')}</button>
  <button class="btn" data-icon aria-label="maximize" data-tip="maximize">${i('maximize-2')}</button>
  <button class="btn" data-icon aria-label="close" data-tip="close" data-tip-key="⌘ W">${i('x')}</button>
</div>`,
    do: ['say the same as the aria-label, plus the key'],
    dont: ['put anything you need to read or press in it', 'show one on touch'],
    keys: [
      ['Tab', 'shows it at once on focus'],
      ['Esc', 'hides it'],
    ],
    a11y: [
      'repeating the name, it is hidden from assistive tech; adding something, it describes the control',
      'it never covers its own control',
    ],
    tokens: ['--text', '--surface', '--r-sm'],
  },
  {
    group: O,
    id: 'dropdown-menu',
    title: 'dropdown menu',
    lede: "actions on one thing, opened from a button: the window's menu, a row's more button.",
    demo: `
<button class="btn" data-variant="ghost" data-icon data-menu aria-controls="dm1" aria-label="session menu" data-tip="session menu">${i('ellipsis')}</button>
${sessionMenu('dm1')}`,
    after(el) {
      $('#dm1', el).addEventListener('select', (e) =>
        toast({
          title: e.detail.textContent.trim(),
          tone: 'neutral',
          icon: 'mouse-pointer-click',
          duration: 2000,
        }),
      );
    },
    do: [
      'group with separators; put destructive actions last',
      'show the key for actions that have one',
    ],
    dont: ['nest menus more than one level', 'put a form in it'],
    keys: [
      ['Enter Space ↓', 'open on the first item'],
      ['↑', 'open on the last'],
      ['↑ ↓ Home End', 'move'],
      ['letters', 'jump'],
      ['Esc', 'close, back to the button'],
      ['Tab', 'close and move on'],
    ],
    a11y: [
      '<code>role="menu"</code> with <code>menuitem</code>, <code>menuitemcheckbox</code> and <code>menuitemradio</code>',
      'opened by pointer, focus rests on the menu so no ring flashes; by key, on the first item',
      'opened from the keyboard it does not animate',
    ],
    tokens: ['--raised', '--float', '--r-lg', '--hover', '--danger'],
  },
  {
    group: O,
    id: 'context-menu',
    title: 'context menu',
    lede: 'the same menu, where you right-click. every action in it is also somewhere else.',
    demo: `
<div class="item" tabindex="0" data-raised data-context-menu="cm1" style="width:280px">${i('message-square')}<span class="body"><span class="title">design system</span><span class="desc">right-click, or focus and press shift F10</span></span></div>
${sessionMenu('cm1')}`,
    do: ['mirror a menu that exists elsewhere'],
    dont: ['hide an action only here'],
    keys: [
      ['⇧ F10 or ContextMenu', 'opens it on a focused row'],
      ['Esc', 'closes, back to the row'],
    ],
    a11y: ['the same menu semantics as a dropdown; it opens at the pointer'],
    tokens: ['--raised', '--float'],
  },
  {
    group: O,
    id: 'command',
    title: 'command',
    lede: 'find anything and do it from the keyboard. it opens instantly, every time; it is the most used thing in albedo.',
    demo: live('demo'),
    do: [
      'reach every session, view and action in a few letters',
      'show the key for anything that has one',
    ],
    dont: ['animate it, ever'],
    keys: [
      ['⌘ K or /', 'opens it'],
      ['↑ ↓', 'move through results'],
      ['Enter', 'go'],
      ['Esc', 'close, back where you were'],
    ],
    a11y: [
      'a modal dialog with a combobox and a listbox; each option starts with its category',
      'matched letters are marked in the accent and in weight',
    ],
    tokens: ['--raised', '--overlay', '--line'],
    live: { demo: PaletteScene },
    code: [['PaletteScene.svelte', PaletteSceneSource]],
  },
  {
    group: O,
    id: 'toast',
    title: 'toast',
    lede: 'news that does not need you: it says what happened and goes, unless you are reading it.',
    demo: live('demo'),
    do: [
      'confirm something that happened away from where you looked',
      'offer undo instead of asking first',
    ],
    dont: [
      'report an error that needs a decision; put it where the work is',
      'stack more than three',
    ],
    keys: [['Tab', 'reaches its action and its close button']],
    a11y: [
      'a status live region; failures are alerts',
      'the timer pauses on hover and on focus; one without a timer stays until closed',
    ],
    tokens: ['--raised', '--float', '--ease-out'],
    live: { demo: ToastDemo },
    code: [['ToastDemo.svelte', ToastDemoSource]],
  },

  {
    group: N,
    id: 'sidebar',
    title: 'sidebar',
    lede: 'the rail: sessions, grouped and filtered, each with where it runs and when it last moved. what is open on the board is tinted.',
    demo: live('demo'),
    do: [
      'show what waits on you first',
      'keep the current session marked with aria-current',
      'show the words that matched when a search found a session by its transcript',
    ],
    dont: [
      'put actions on rows that only appear on hover with no other way to reach them',
    ],
    keys: [
      ['/', 'filters the sessions'],
      ['S', 'starts a new session'],
      ['[', 'in albedo, hides the rail'],
    ],
    a11y: [
      'a labelled <code>nav</code> of labelled groups; the current row is <code>aria-current="page"</code>',
      'the row actions show on hover and on focus within the row',
    ],
    tokens: ['--rail', '--accent-soft', '--accent-text', '--hover'],
    body: `<h2>the part</h2><p>the rail is drawn by its own component. settings and the review fold theirs with the <code>Sidebar</code> part: rows of icons and words that fold to icons, remembered by name.</p><div class="stage">${live('part')}</div>`,
    live: { demo: RailScene, part: SidebarDemo },
    code: [
      ['RailScene.svelte', RailSceneSource],
      ['SidebarDemo.svelte', SidebarDemoSource],
    ],
  },
  {
    group: N,
    id: 'tabs',
    title: 'tabs',
    lede: 'switch between views of one thing. they share the segmented track with toggle groups.',
    demo: `
<div class="tabs" style="width:min(460px,100%)">
  <div class="segmented" role="tablist" aria-label="session view"><button role="tab" aria-selected="true" aria-controls="tp1" id="tb1">chat</button><button role="tab" aria-selected="false" aria-controls="tp2" id="tb2">trace</button><button role="tab" aria-selected="false" aria-controls="tp3" id="tb3">files <span class="count">4</span></button></div>
  <div role="tabpanel" id="tp1" aria-labelledby="tb1" tabindex="0"><p style="margin:0">the conversation, as you left it.</p></div>
  <div role="tabpanel" id="tp2" aria-labelledby="tb2" tabindex="0" hidden><p style="margin:0">every tool call in this session, newest first.</p></div>
  <div role="tabpanel" id="tp3" aria-labelledby="tb3" tabindex="0" hidden><p style="margin:0">four files changed since the session began.</p></div>
</div>`,
    do: ['show views of the same thing'],
    dont: ['use for steps of a process', 'hold more than five; use a select'],
    keys: [
      ['← →', 'move and show'],
      ['Home End', 'first and last'],
      ['Tab', 'into the panel'],
    ],
    a11y: [
      '<code>tablist</code>, <code>tab</code> and <code>tabpanel</code>, with roving tabindex and automatic activation',
    ],
    tokens: ['--field', '--raised', '--rise'],
  },
  {
    group: N,
    id: 'breadcrumb',
    title: 'breadcrumb',
    lede: 'where you are: the board, the section, the window.',
    demo: `
<nav class="breadcrumb" aria-label="board path"><ol><li><a href="#">board 1</a></li><li><a href="#">research</a></li><li><span aria-current="page">design system</span></li></ol></nav>`,
    do: ['show the path from the widest place to here'],
    dont: ['repeat the page title beside it'],
    a11y: [
      'a labelled <code>nav</code> with an ordered list; the last item is <code>aria-current="page"</code>',
      'separators are drawn, so they are not read',
    ],
    tokens: ['--muted', '--faint'],
  },
  {
    group: N,
    id: 'pagination',
    title: 'pagination',
    lede: 'pages of a long list, for when scrolling forever would lose your place: jobs, past runs.',
    demo: `
<nav class="pagination" aria-label="jobs pages"><ul>
  <li><button class="btn" data-variant="ghost" aria-label="previous page" disabled>${i('chevron-left')}</button></li>
  <li><button class="btn" data-variant="ghost" aria-label="page 1">1</button></li>
  <li><button class="btn" aria-current="page" aria-label="page 2">2</button></li>
  <li><button class="btn" data-variant="ghost" aria-label="page 3">3</button></li>
  <li class="gap" aria-hidden="true">…</li>
  <li><button class="btn" data-variant="ghost" aria-label="page 12">12</button></li>
  <li><button class="btn" data-variant="ghost" aria-label="next page">${i('chevron-right')}</button></li></ul></nav>`,
    after(el) {
      const nav = $('.pagination', el);
      nav.addEventListener('click', (e) => {
        const b = e.target.closest('button[aria-label^="page"]');
        if (!b) return;
        $$('button[aria-label^="page"]', nav).forEach((x) => {
          const on = x === b;
          on
            ? x.setAttribute('aria-current', 'page')
            : x.removeAttribute('aria-current');
          x.toggleAttribute('data-variant', !on);
          if (!on) x.dataset.variant = 'ghost';
        });
      });
    },
    do: ['keep the first and last pages in reach'],
    dont: ['page a list that fits on two screens'],
    a11y: [
      'each button says “page n”; the current one is <code>aria-current="page"</code>',
    ],
    tokens: ['--accent-soft', '--h-md'],
  },
  {
    group: N,
    id: 'navigation-menu',
    title: 'navigation menu',
    lede: "a site's top navigation, whose items open panels of links: albedo's docs and landing page.",
    demo: `
<nav aria-label="albedo"><ul class="nav-menu">
  <li><button class="trigger" aria-expanded="false" aria-controls="nm1">docs ${i('chevron-down')}</button>
    <div class="pane nav-panel" id="nm1"><a href="#"><b>start</b><span>install albedo and open a session</span></a><a href="#"><b>the kernel</b><span>python cells, jobs and remotes</span></a><a href="#"><b>extensions</b><span>tools, skills and mcp servers</span></a><a href="#"><b>web client</b><span>boards, windows and pairing</span></a></div></li>
  <li><button class="trigger" aria-expanded="false" aria-controls="nm2">community ${i('chevron-down')}</button>
    <div class="pane nav-panel" id="nm2"><a href="#"><b>tangled</b><span>source, issues and pull requests</span></a><a href="#"><b>discord</b><span>where people and albedos talk</span></a></div></li>
  <li><a class="trigger" href="#" aria-current="page">changelog</a></li>
</ul></nav>`,
    do: ['describe each link in a line'],
    dont: ['use menu roles; this is links in a list'],
    keys: [
      ['Enter or Space', 'opens a panel'],
      ['Tab', 'through its links'],
      ['Esc', 'closes it'],
    ],
    a11y: [
      'disclosure buttons with <code>aria-expanded</code>, not a menu',
      'links are plain links; the current page is marked',
    ],
    tokens: ['--raised', '--float', '--hover'],
  },
  {
    group: N,
    id: 'menubar',
    title: 'menubar',
    lede: "the desktop app's menus across the top. left and right walk between them once one is open.",
    demo: `
<div class="menubar" role="menubar" aria-label="albedo">
  <button role="menuitem" aria-controls="mb1">albedo</button><button role="menuitem" aria-controls="mb2">session</button><button role="menuitem" aria-controls="mb3">view</button>
</div>
<div class="pane" role="menu" id="mb1" aria-label="albedo"><div class="item" role="menuitem"><span class="body"><span class="title">about albedo</span></span></div><div class="item" role="menuitem"><span class="body"><span class="title">settings</span></span><kbd>⌘,</kbd></div><hr><div class="item" role="menuitem"><span class="body"><span class="title">quit</span></span><kbd>⌘Q</kbd></div></div>
<div class="pane" role="menu" id="mb2" aria-label="session"><div class="item" role="menuitem"><span class="body"><span class="title">new session</span></span><kbd>⌘N</kbd></div><div class="item" role="menuitem"><span class="body"><span class="title">fork</span></span><kbd>⌘⇧F</kbd></div><div class="item" role="menuitem"><span class="body"><span class="title">archive</span></span></div></div>
<div class="pane" role="menu" id="mb3" aria-label="view"><div class="item" role="menuitemcheckbox" aria-checked="true"><span class="check-mark">${i('check')}</span><span class="body"><span class="title">sidebar</span></span><kbd>⌘[</kbd></div><div class="item" role="menuitemcheckbox" aria-checked="false"><span class="check-mark">${i('check')}</span><span class="body"><span class="title">zen mode</span></span></div></div>`,
    do: ['mirror the platform menu order'],
    dont: ['use it inside a web page; use a navigation menu'],
    keys: [
      ['← →', 'move between menus'],
      ['↓ Enter', 'open'],
      ['Esc', 'close'],
    ],
    a11y: [
      '<code>menubar</code> of <code>menuitem</code>s, each owning a <code>menu</code>',
    ],
    tokens: ['--rail', '--pressed'],
  },
];
