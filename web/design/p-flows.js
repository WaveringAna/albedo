import { icon as i, live } from './kit.js';
import { $, $$, toast, calendar } from './components.js';
import SettingsScene from './live/SettingsScene.svelte';
import PaletteScene from './live/PaletteScene.svelte';
import TurnScene from './live/TurnScene.svelte';
import StatsScene from './live/StatsScene.svelte';
import WrappedScene from './live/WrappedScene.svelte';

const F = 'flows';
function turnPage() {
  return `<header class="doc-head"><h1>a turn</h1><p class="lede">a whole turn, made of the parts: the rail, a window, bubbles, a trace, a question, the composer.</p></header>
  ${live('turn')}`;
}
function settingsPage() {
  return `<header class="doc-head"><h1>settings</h1><p class="lede">a settings window: places on the left, one page of sections on the right, and changes that apply as you make them.</p></header>
  ${live('demo')}`;
}

function schedulePage() {
  return `<header class="doc-head"><h1>schedule a prompt</h1><p class="lede">a form that sends a message for you later: the words, once or on repeat, and when. what you made shows up as a list you can change.</p></header>
  <div style="display:grid; grid-template-columns:minmax(0,1fr) minmax(0,1fr); gap:20px; align-items:start">
    <form class="card" id="sch-form" style="gap:16px">
      <div class="field"><label class="label" for="sch-t">what to say</label><textarea class="textarea" id="sch-t" required placeholder="summarise what changed in albedo overnight" aria-describedby="sch-e"></textarea><p class="error" id="sch-e" hidden>${i('circle-alert')}write what albedo should be told</p></div>
      <div class="field"><span class="label" id="sch-k">how often</span><div class="segmented" role="radiogroup" aria-labelledby="sch-k" data-toggle-group id="sch-kind" style="width:max-content"><button role="radio" aria-checked="true" value="once">once</button><button role="radio" aria-checked="false" value="every">every…</button></div></div>
      <div class="field" id="sch-when"><span class="label" id="sch-wl">on</span><button type="button" class="btn" style="justify-content:flex-start" data-popover aria-controls="sch-pane" aria-labelledby="sch-wl sch-v">${i('calendar')}<span id="sch-v">tomorrow at 9:00</span></button></div>
      <div class="field" id="sch-every" hidden><label class="label" for="sch-i">every</label><select class="select-native" id="sch-i" style="max-width:200px"><option>hour</option><option selected>day</option><option>week</option></select></div>
      <footer style="justify-content:flex-start"><button class="btn" data-variant="primary" type="submit">${i('clock')}schedule it</button></footer>
    </form>
    <div class="pane" id="sch-pane" aria-label="pick a day" data-pad style="max-width:none"><div class="calendar" id="sch-cal" data-future></div></div>
    <section class="card" aria-labelledby="sch-lt"><header><h2 id="sch-lt" style="margin:0; font-size:14px">scheduled</h2></header><div id="sch-list" role="list" style="display:grid; gap:1px"></div><div class="empty" id="sch-empty" style="padding:24px"><span class="face" aria-hidden="true">(－ω－) zz</span><p>nothing scheduled. albedo only speaks when spoken to.</p></div></section>
  </div>`;
}

function pairPage() {
  return `<header class="doc-head"><h1>pair a device</h1><p class="lede">bring a phone or another browser onto this computer's albedo: an invitation as a link and a code, and the list of what is paired.</p></header>
  ${live('demo')}`;
}

function computersPage() {
  return `<header class="doc-head"><h1>link computers</h1><p class="lede">one computer makes a ticket, the other joins with it, and both show the same code before the first one links it.</p></header>
  ${live('demo')}`;
}

export default [
  {
    group: F,
    id: 'a-turn',
    title: 'a turn',
    lede: 'the conversation parts, together',
    render: turnPage,
    live: { turn: TurnScene },
  },
  {
    group: F,
    id: 'settings',
    title: 'settings',
    lede: 'places, sections and switches',
    render: settingsPage,
    live: { demo: SettingsScene },
  },
  {
    group: F,
    id: 'find-anything',
    title: 'find anything',
    lede: 'the command palette over the board',
    render:
      () => `<header class="doc-head"><h1>find anything</h1><p class="lede">the palette is how most things get found: sessions, views, settings, actions. it opens with ⌘K from anywhere, takes no time to appear, and goes back to where you were.</p></header>
    <div class="stage" data-tall><div class="empty"><span class="face" aria-hidden="true">(・ω・)ﾉ</span><h3>an empty board</h3><div class="actions"><button class="btn" id="fa-open">open a session <kbd>⌘K</kbd></button><button class="btn" data-variant="primary">new session <kbd>S</kbd></button></div></div></div>
    <h2>the palette</h2>
    <div class="stage">${live('palette')}</div>`,
    after(el) {
      $('#fa-open', el).addEventListener('click', () =>
        $('[data-example="palette"] button', el).click(),
      );
    },
    live: { palette: PaletteScene },
  },
  {
    group: F,
    id: 'stats',
    title: 'stats',
    lede: 'a year, or all time, at a glance',
    render:
      () => `<header class="doc-head"><h1>stats</h1><p class="lede">what the daemon remembers doing, for a year of this page’s clock or all time: tiles, a calendar, the hours, rankings. the parts from stats &amp; stories, together.</p></header>
    ${live('demo')}
    <p>after the upgrade that added the hourly counts, the daemon reads older history once in the background. until it is done the totals are partial, the page says how far it has got, and it reads again every few seconds. “gather again” plays it.</p>`,
    live: { demo: StatsScene },
  },
  {
    group: F,
    id: 'wrapped',
    title: 'wrapped',
    lede: 'the year as a story',
    render:
      () => `<header class="doc-head"><h1>wrapped</h1><p class="lede">once a year, from 1 december, the year as a story: the daemon’s facts in albedo’s words, a kaomoji on every card, confetti at the end and one last question.</p></header>
    <div class="stage">${live('demo')}</div>
    <p>opened before the year is counted for the first time, a loading card says what the daemon is doing and how far it has got, then rolls into the story. skip, or esc, goes back to the page, and a toast offers the story once it is ready. “count again” plays one.</p>`,
    live: { demo: WrappedScene },
  },
  {
    group: F,
    id: 'pair-a-device',
    title: 'pair a device',
    lede: 'an invitation and the paired list',
    render: pairPage,
    live: { demo: [SettingsScene, { section: 'pairing' }] },
  },
  {
    group: F,
    id: 'link-computers',
    title: 'link computers',
    lede: 'a ticket, a code to compare and the linked list',
    render: computersPage,
    live: { demo: [SettingsScene, { section: 'computers' }] },
  },
  {
    group: F,
    id: 'schedule',
    title: 'schedule a prompt',
    lede: 'a form, a date picker and a list',
    render: schedulePage,
    after(el) {
      const c = calendar($('#sch-cal', el), {
        value: new Date(Date.now() + 864e5),
        onPick: (d) => {
          $('#sch-v', el).textContent =
            d
              .toLocaleDateString('en', {
                weekday: 'long',
                month: 'short',
                day: 'numeric',
              })
              .toLowerCase() + ' at 9:00';
          $('#sch-pane', el)._close();
        },
      });
      $('#sch-kind', el).addEventListener('change', (e) => {
        $('#sch-every', el).hidden = e.detail !== 'every';
        $('#sch-wl', el).textContent = e.detail === 'every' ? 'starting' : 'on';
      });
      const list = $('#sch-list', el);
      const empty = () => {
        $('#sch-empty', el).hidden = list.children.length > 0;
      };
      empty();
      $('#sch-form', el).addEventListener('submit', (e) => {
        e.preventDefault();
        const t = $('#sch-t', el),
          err = $('#sch-e', el);
        if (!t.value.trim()) {
          t.setAttribute('aria-invalid', 'true');
          err.hidden = false;
          t.focus();
          return;
        }
        t.removeAttribute('aria-invalid');
        err.hidden = true;
        const every = !$('#sch-every', el).hidden;
        const when = every
          ? `every ${$('#sch-i', el).value}, from ${$('#sch-v', el).textContent}`
          : $('#sch-v', el).textContent;
        const row = document.createElement('div');
        row.className = 'item';
        row.setAttribute('role', 'listitem');
        row.innerHTML = `${i(every ? 'repeat' : 'clock')}<span class="body"><span class="title"></span><span class="desc"></span></span><button class="btn" data-variant="ghost" data-size="sm" data-icon aria-label="delete">${i('trash-2')}</button>`;
        $('.title', row).textContent = t.value.trim();
        $('.desc', row).textContent = when;
        list.prepend(row);
        window.lucide?.createIcons({ nodes: [row] });
        $('button', row).addEventListener('click', () => {
          row.remove();
          empty();
          toast({
            title: 'unscheduled',
            icon: 'trash-2',
            action: {
              label: 'undo',
              run: () => {
                list.prepend(row);
                empty();
              },
            },
          });
        });
        t.value = '';
        empty();
        toast({ title: 'scheduled', desc: when, tone: 'success' });
      });
    },
  },
];
