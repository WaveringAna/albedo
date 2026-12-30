import { icon as i, live } from './kit.js';
import { $, $$, calendar, toast } from './components.js';
import ButtonDemo from './live/ButtonDemo.svelte';
import ButtonDemoSource from './live/ButtonDemo.svelte?raw';
import ButtonStates from './live/ButtonStates.svelte';
import ButtonStatesSource from './live/ButtonStates.svelte?raw';
import ToggleDemo from './live/ToggleDemo.svelte';
import ToggleDemoSource from './live/ToggleDemo.svelte?raw';
import SegmentedDemo from './live/SegmentedDemo.svelte';
import SegmentedDemoSource from './live/SegmentedDemo.svelte?raw';
import ChoiceCardsDemo from './live/ChoiceCardsDemo.svelte';
import ChoiceCardsDemoSource from './live/ChoiceCardsDemo.svelte?raw';
import FieldDemo from './live/FieldDemo.svelte';
import FieldDemoSource from './live/FieldDemo.svelte?raw';
import LabelDemo from './live/LabelDemo.svelte';
import LabelDemoSource from './live/LabelDemo.svelte?raw';
import InputDemo from './live/InputDemo.svelte';
import InputDemoSource from './live/InputDemo.svelte?raw';
import InputGroupDemo from './live/InputGroupDemo.svelte';
import InputGroupDemoSource from './live/InputGroupDemo.svelte?raw';
import TextareaDemo from './live/TextareaDemo.svelte';
import TextareaDemoSource from './live/TextareaDemo.svelte?raw';
import SelectDemo from './live/SelectDemo.svelte';
import SelectDemoSource from './live/SelectDemo.svelte?raw';
import ComboboxDemo from './live/ComboboxDemo.svelte';
import ComboboxDemoSource from './live/ComboboxDemo.svelte?raw';
import CheckboxDemo from './live/CheckboxDemo.svelte';
import CheckboxDemoSource from './live/CheckboxDemo.svelte?raw';
import CheckboxStates from './live/CheckboxStates.svelte';
import CheckboxStatesSource from './live/CheckboxStates.svelte?raw';
import SwitchDemo from './live/SwitchDemo.svelte';
import SwitchDemoSource from './live/SwitchDemo.svelte?raw';
import KbdDemo from './live/KbdDemo.svelte';
import KbdDemoSource from './live/KbdDemo.svelte?raw';

const A = 'actions',
  I = 'inputs';
export default [
  {
    group: A,
    id: 'button',
    title: 'button',
    lede: 'one shape in four intents. primary is the one thing to do here; default is lit and raised; ghost is quiet; danger is for what removes.',
    demo: live('demo'),
    states: live('states'),
    do: [
      'name the action with a verb and its object: <b>archive session</b>, not <b>ok</b>',
      'keep one primary per view, on the thing most people came to do',
      'give an icon-only button an aria-label and a tooltip that says the same',
    ],
    dont: [
      'navigate with a button; give the <code>Button</code> an <code>href</code>, so it is a link that looks like one',
      'disable a button without saying why nearby',
      'use danger for anything that can be undone',
    ],
    keys: [
      ['Enter or Space', 'presses it'],
      ['Tab', 'moves on'],
    ],
    a11y: [
      'a real <code>&lt;button&gt;</code>; it is focusable and pressable without help',
      'busy sets <code>aria-busy</code> and keeps the label in the accessible name while the spinner shows',
      'the press scale is turned off under reduced motion',
    ],
    tokens: [
      '--raised',
      '--rise',
      '--accent',
      '--on-accent',
      '--h-md',
      '--r-md',
      '--press',
      '--dur-quick',
    ],
    live: { demo: ButtonDemo, states: ButtonStates },
    code: [
      ['ButtonDemo.svelte', ButtonDemoSource],
      ['ButtonStates.svelte', ButtonStatesSource],
    ],
  },

  {
    group: A,
    id: 'button-group',
    title: 'button group',
    lede: 'buttons that belong together share one lit shell: a split send, or a set of formatting actions.',
    demo: `
<div class="btn-group" data-variant="primary" role="group" aria-label="send">
  <button class="btn">send</button>
  <button class="btn" data-icon aria-label="more ways to send" data-menu aria-controls="send-menu">${i('chevron-down')}</button>
</div>
<div class="pane" role="menu" id="send-menu" aria-label="send">
  <div class="item" role="menuitem">${i('clock')}<span class="body"><span class="title">send later</span></span></div>
  <div class="item" role="menuitem">${i('list-end')}<span class="body"><span class="title">queue after this turn</span></span><kbd>⌥↵</kbd></div>
  <div class="item" role="menuitem">${i('git-fork')}<span class="body"><span class="title">send to a new fork</span></span></div>
</div>
<div class="btn-group" role="group" aria-label="format">
  <button class="btn" data-icon aria-label="bold" data-tip="bold" data-tip-key="⌘ B">${i('bold')}</button>
  <button class="btn" data-icon aria-label="italic" data-tip="italic" data-tip-key="⌘ I">${i('italic')}</button>
  <button class="btn" data-icon aria-label="code" data-tip="code" data-tip-key="⌘ E">${i('code')}</button>
</div>`,
    do: [
      'offer a main action with a few close alternatives (split button)',
      'group three to five related actions of equal weight',
    ],
    dont: [
      'mix primary and default buttons inside one group',
      'group actions that do unrelated things',
    ],
    keys: [
      ['Tab', 'visits each button in turn'],
      ['↓', 'on the split half, opens its menu'],
    ],
    a11y: [
      'the group is <code>role="group"</code> with an aria-label',
      'the split half is a menu button with <code>aria-haspopup="menu"</code> and <code>aria-expanded</code>',
    ],
    tokens: ['--raised', '--rise', '--line', '--accent'],
  },
  {
    group: A,
    id: 'toggle',
    title: 'toggle',
    lede: 'a button that stays pressed: pin a session, follow the end of a turn, show line numbers.',
    demo: live('demo'),
    do: [
      'turn one setting on and off right where it acts',
      'keep the label the same in both states; the state is the pressed look',
    ],
    dont: [
      'change the label from <b>pin</b> to <b>unpin</b> as well as pressing it; say one or the other',
      'use a toggle for a setting saved elsewhere; that is a switch',
    ],
    keys: [['Enter or Space', 'flips it']],
    a11y: [
      'state is <code>aria-pressed</code>; the accent-soft look is drawn from it',
      'the pressed look differs in colour and in a ring, not colour alone',
    ],
    tokens: ['--accent-soft', '--accent-text', '--pressed'],
    live: { demo: ToggleDemo },
    code: [['ToggleDemo.svelte', ToggleDemoSource]],
  },

  {
    group: A,
    id: 'toggle-group',
    title: 'toggle group',
    lede: 'a few choices on one track. pick one (a radio group) or several (pressed buttons).',
    demo: live('demo'),
    do: [
      'set one value from two to five short options',
      'filter by several flags that can each be on',
    ],
    dont: [
      'switch between views of content; that is tabs, which share this track',
      'hold more than five options; use a select',
    ],
    keys: [
      ['← →', 'move and choose, in a single-choice group'],
      ['Tab', 'enters the group at the chosen option'],
    ],
    a11y: [
      'single choice is <code>role="radiogroup"</code> with <code>role="radio"</code> and roving tabindex',
      'several is a <code>group</code> of buttons with <code>aria-pressed</code>',
      "in a field, <code>describedby</code> takes the field's help ids, so the group reads with its help",
    ],
    tokens: ['--field', '--sunk', '--raised', '--rise'],
    live: { demo: SegmentedDemo },
    code: [['SegmentedDemo.svelte', SegmentedDemoSource]],
  },

  {
    group: A,
    id: 'choice-cards',
    isNew: true,
    title: 'choice cards',
    lede: 'a choice between two or three things that each need a sentence. when a word is enough, use a segmented control.',
    demo: live('demo'),
    do: [
      'write the line as what will happen',
      'say in a disabled card why it can’t be picked',
    ],
    dont: ['use it for more than three choices'],
    keys: [
      ['Tab', 'enters at the chosen card'],
      ['← → ↑ ↓', 'moves and chooses, past disabled cards'],
    ],
    a11y: [
      'a <code>radiogroup</code> with a name; each card is a <code>radio</code> read with its line',
      'the icons are decoration, so the line says what they show',
    ],
    tokens: ['--field', '--accent-soft', '--accent', '--rise'],
    live: { demo: ChoiceCardsDemo },
    code: [['ChoiceCardsDemo.svelte', ChoiceCardsDemoSource]],
  },

  {
    group: A,
    id: 'kbd',
    title: 'kbd',
    lede: 'a key you can press. albedo shows shortcuts beside the control they belong to, and hides them on touch screens.',
    demo: live('demo'),
    do: [
      'show the key once, next to its action',
      'write keys as the platform draws them: ⌘ ⌥ ⇧ ↵ on a mac',
    ],
    dont: [
      'list keys a touch screen cannot press',
      'invent a shortcut you could not also find in the menu',
    ],
    a11y: [
      'a <code>&lt;kbd&gt;</code> element; a control with a shortcut also sets <code>aria-keyshortcuts</code>',
    ],
    tokens: ['--field', '--muted', '--line', '--h-xs', '--r-xs'],
    live: { demo: KbdDemo },
    code: [['KbdDemo.svelte', KbdDemoSource]],
  },

  {
    group: I,
    id: 'field',
    title: 'field',
    lede: 'a label, the control, a line of help, and room for an error. every input in albedo sits in one.',
    demo: live('demo'),
    do: [
      'show the error under its own field, in words that say how to fix it',
      'mark the required, or the optional, whichever is rarer',
    ],
    dont: [
      'use placeholder text as the label',
      'validate while someone is still typing; wait for them to leave the field',
    ],
    a11y: [
      'help and error are joined with <code>aria-describedby</code>; invalid fields set <code>aria-invalid</code>',
      'errors use an icon and words, never red alone',
    ],
    tokens: ['--muted', '--danger', '--space-3'],
    live: { demo: FieldDemo },
    code: [['FieldDemo.svelte', FieldDemoSource]],
  },

  {
    group: I,
    id: 'label',
    title: 'label',
    lede: 'names a control. it is always visible and always a real label.',
    demo: live('demo'),
    do: ['write the noun the control holds, lowercase'],
    dont: ['end it with a colon', 'hide it and trust the placeholder'],
    a11y: [
      'a <code>&lt;label for&gt;</code>, or wraps its control, so pressing it focuses the control',
    ],
    tokens: ['--type-sm', '--weight-medium'],
    live: { demo: LabelDemo },
    code: [['LabelDemo.svelte', LabelDemoSource]],
  },

  {
    group: I,
    id: 'input',
    title: 'input',
    lede: 'one line of text. a raised field with an edge you can find, which turns to the focus colour while you type.',
    demo: live('demo'),
    do: [
      'size it to the text it expects',
      'use <code>mono</code> for paths, ids and commands',
    ],
    dont: [
      'turn the edge off; it is how people find the field',
      'go under 16px text on a phone, or iOS zooms in',
    ],
    keys: [['Esc', 'in a search or filter field, clears it']],
    a11y: [
      'the edge is solved to 3:1 against what it sits on',
      'placeholders use <code>--muted</code>, held to 4.5:1 like any text',
    ],
    tokens: ['--raised', '--edge', '--focus', '--muted', '--h-md'],
    live: { demo: InputDemo },
    code: [['InputDemo.svelte', InputDemoSource]],
  },

  {
    group: I,
    id: 'input-group',
    title: 'input group',
    lede: 'a field with things inside it: an icon, a fixed prefix, a key, a button.',
    demo: live('demo'),
    do: ['attach what changes the field: a clear, a reveal, a copy'],
    dont: [
      'put two buttons inside one field',
      'attach a label; labels sit above',
    ],
    a11y: [
      'the whole group shows the ring when its input has focus',
      'icons inside are decorative; the input carries the name',
    ],
    tokens: ['--raised', '--edge', '--focus', '--ring'],
    live: { demo: InputGroupDemo },
    code: [['InputGroupDemo.svelte', InputGroupDemoSource]],
  },

  {
    group: I,
    id: 'textarea',
    title: 'textarea',
    lede: 'several lines. it grows with what you write, up to 40% of the window.',
    demo: live('demo'),
    do: ['let it grow; scrolling a tiny box is work'],
    dont: ['use it for one line'],
    keys: [['⌘ ↵', 'submits the form it belongs to, where one exists']],
    a11y: ['<code>field-sizing: content</code> grows it without script'],
    tokens: ['--raised', '--edge'],
    live: { demo: TextareaDemo },
    code: [['TextareaDemo.svelte', TextareaDemoSource]],
  },

  {
    group: I,
    id: 'native-select',
    title: 'native select',
    lede: "the platform's own select, dressed like a field. its list draws as a menu where the browser allows.",
    demo: live('demo'),
    do: ['prefer it for plain lists on forms; phones give it a wheel'],
    dont: ['put icons or two-line options in it; use select'],
    keys: [
      ['↑ ↓', 'change the value'],
      ['Space or Enter', 'open the list'],
    ],
    a11y: ['it is a real <code>&lt;select&gt;</code>; nothing to add'],
    tokens: ['--raised', '--edge'],
    live: { demo: SelectDemo },
    code: [['SelectDemo.svelte', SelectDemoSource]],
  },

  {
    group: I,
    id: 'select',
    title: 'select',
    lede: 'a button that opens a list of options, for choices that need a line of description.',
    demo: `
<button class="btn" style="width:240px; justify-content:space-between" data-select aria-controls="model-list" aria-label="model"><span class="value">opus 5</span>${i('chevrons-up-down')}</button>
<div class="pane" id="model-list" aria-label="models" style="width:300px">
  <div class="item" role="option" aria-selected="true"><span class="body"><span class="title">opus 5</span><span class="desc">deepest; slower and dearer</span></span><span class="meta">200k</span></div>
  <div class="item" role="option" aria-selected="false"><span class="body"><span class="title">sonnet 5</span><span class="desc">the everyday one</span></span><span class="meta">1m</span></div>
  <div class="item" role="option" aria-selected="false"><span class="body"><span class="title">gpt-5.6-luna</span><span class="desc">for subagents</span></span><span class="meta">400k</span></div>
  <div class="item" role="option" aria-selected="false" aria-disabled="true"><span class="body"><span class="title">haiku 5</span><span class="desc">signed out of this account</span></span></div>
</div>`,
    after(el) {
      const p = $('#model-list', el);
      $$('[role="option"]', p).forEach((o) => {
        if (!$('.check-mark', o)) {
          o.querySelector('svg')?.remove();
          o.insertAdjacentHTML(
            'afterbegin',
            `<span class="check-mark">${i('check')}</span>`,
          );
        }
      });
      window.lucide?.createIcons({ nodes: [p] });
    },
    do: ['show a line under each option when the names alone do not decide it'],
    dont: ['use it for more than about fifteen options; use combobox'],
    keys: [
      ['↓ ↑ Enter Space', 'open it on the chosen option'],
      ['↑ ↓ Home End', 'move'],
      ['letters', 'jump to an option'],
      ['Enter', 'choose'],
      ['Esc', 'close, keep the old value'],
    ],
    a11y: [
      'button with <code>aria-haspopup="listbox"</code>; options carry <code>aria-selected</code>',
      'a disabled option says why in its own words',
    ],
    tokens: ['--raised', '--float', '--accent-soft'],
  },
  {
    group: I,
    id: 'combobox',
    title: 'combobox',
    lede: 'type to narrow a long list. focus stays in the field; arrows move through what matches.',
    demo: live('demo'),
    do: ['pick from many: workspaces, models across providers, skills'],
    dont: ['make people type to see the first options; open on click too'],
    keys: [
      ['↓ ↑', 'open and move through matches'],
      ['Enter', 'choose the highlighted match'],
      ['Esc', 'close; again to clear'],
    ],
    a11y: [
      '<code>role="combobox"</code> with <code>aria-activedescendant</code>; focus never leaves the field',
      'groups are labelled; an empty result says so',
    ],
    tokens: ['--raised', '--float', '--hover'],
    live: { demo: ComboboxDemo },
    code: [['ComboboxDemo.svelte', ComboboxDemoSource]],
  },

  {
    group: I,
    id: 'checkbox',
    title: 'checkbox',
    lede: 'one setting, on or off, saved when the form is. or one of several picked from a list.',
    demo: live('demo'),
    states: live('states'),
    do: ['let the whole label be the target'],
    dont: ['act the moment it is ticked; that is a switch'],
    keys: [['Space', 'ticks it']],
    a11y: [
      'a real checkbox; its edge meets 3:1 unticked',
      'mixed state uses <code>indeterminate</code>, which reads as “mixed”',
    ],
    tokens: ['--edge', '--accent', '--on-accent', '--r-xs'],
    live: { demo: CheckboxDemo, states: CheckboxStates },
    code: [
      ['CheckboxDemo.svelte', CheckboxDemoSource],
      ['CheckboxStates.svelte', CheckboxStatesSource],
    ],
  },

  {
    group: I,
    id: 'radio-group',
    title: 'radio group',
    lede: 'one of a few, all visible. as plain rows, or as cards when each needs a description.',
    demo: `
<fieldset class="fieldset"><legend>sidebar</legend><div class="radio-group">
  <label class="choice"><input type="radio" class="radio" name="side" checked>on the left</label>
  <label class="choice"><input type="radio" class="radio" name="side">on the right</label></div></fieldset>
<fieldset class="fieldset" style="width:min(320px,100%)"><legend>when a turn ends</legend><div class="radio-group" data-cards>
  <label class="choice"><input type="radio" class="radio" name="end" checked><span>stay here<span class="desc">the chat keeps your place</span></span></label>
  <label class="choice"><input type="radio" class="radio" name="end"><span>follow the end<span class="desc">scroll to the newest words</span></span></label></div></fieldset>`,
    do: ['show every option when there are seven or fewer'],
    dont: ['start with nothing chosen unless choosing is the point'],
    keys: [
      ['↑ ↓ or ← →', 'move and choose'],
      ['Tab', 'enters at the chosen one'],
    ],
    a11y: [
      'native radios in a <code>fieldset</code> with a <code>legend</code>',
    ],
    tokens: ['--edge', '--accent', '--raised'],
  },
  {
    group: I,
    id: 'switch',
    title: 'switch',
    lede: 'a setting that takes effect the moment it flips.',
    demo: live('demo'),
    do: ['apply at once, with no save button'],
    dont: [
      'ask for confirmation after it flips; use a checkbox in a form instead',
    ],
    keys: [['Space', 'flips it']],
    a11y: [
      'a checkbox with <code>role="switch"</code>, so it reads “on” and “off”',
      'the off track has a 3:1 edge and a knob, so off is never invisible',
    ],
    tokens: ['--field', '--edge', '--accent', '--muted'],
    live: { demo: SwitchDemo },
    code: [['SwitchDemo.svelte', SwitchDemoSource]],
  },

  {
    group: I,
    id: 'slider',
    title: 'slider',
    lede: 'a value along a range, where the exact number matters less than the feel.',
    demo: `
<div class="field" style="width:min(340px,100%)"><label class="label" for="sl1">contrast</label><div class="slider-row"><input id="sl1" type="range" class="slider" min="0" max="100" value="45"><output></output></div></div>
<div class="field" style="width:min(340px,100%)"><label class="label" for="sl2">text size</label><div class="slider-row"><input id="sl2" type="range" class="slider" min="10" max="20" value="13" data-format="{}px"><output></output></div></div>`,
    do: ['show the value beside it'],
    dont: ['use it when someone needs one exact number; use an input'],
    keys: [
      ['← → or ↑ ↓', 'step'],
      ['Page Up Page Down', 'big steps'],
      ['Home End', 'the ends'],
    ],
    a11y: [
      'a native range input, named by its label; the output repeats the value for eyes',
    ],
    tokens: ['--accent', '--edge'],
  },
  {
    group: I,
    id: 'input-otp',
    title: 'input otp',
    lede: 'a short code, one box per character: the code that pairs a phone with this computer.',
    demo: `
<div class="field"><label class="label" for="otp1">pairing code</label>
<div class="otp" data-pattern="alnum"><input id="otp1" autocomplete="one-time-code" inputmode="text" aria-describedby="otp-h"><span class="cell"></span><span class="cell"></span><span class="cell"></span><span class="gap" aria-hidden="true">–</span><span class="cell"></span><span class="cell"></span><span class="cell"></span></div>
<p class="help" id="otp-h">shown on the computer you are pairing with</p></div>`,
    after(el) {
      $('.otp', el).addEventListener('complete', (e) =>
        toast({
          title: 'paired',
          desc: `code ${e.detail} accepted`,
          tone: 'success',
        }),
      );
    },
    do: ['take a pasted code whole'],
    dont: ['move focus box by box; it is one field drawn as boxes'],
    keys: [
      ['type or paste', 'fills the boxes'],
      ['Backspace', 'clears the last'],
    ],
    a11y: [
      'one real input with <code>autocomplete="one-time-code"</code>; the boxes are drawn from its value',
    ],
    tokens: ['--raised', '--edge', '--focus', '--mono'],
  },
  {
    group: I,
    id: 'calendar',
    title: 'calendar',
    lede: 'a month of days to pick from. today has a dot; the chosen day is filled.',
    demo: `<div class="card"><div class="calendar" id="cal1" data-future></div></div>`,
    after(el) {
      calendar($('#cal1', el));
    },
    do: ['pick a day that is near and seen best in its week'],
    dont: ['use it for a birthday decades away; type the date'],
    keys: [
      ['← →', 'a day'],
      ['↑ ↓', 'a week'],
      ['Page Up Page Down', 'a month'],
      ['Home End', 'start and end of the week'],
      ['Enter', 'choose'],
    ],
    a11y: [
      'a <code>grid</code> table with roving focus; each day has its full date as its name',
      'the month heading is a live region, so moving months is announced',
    ],
    tokens: ['--accent', '--on-accent', '--hover'],
    source: false,
  },
  {
    group: I,
    id: 'date-picker',
    title: 'date picker',
    lede: 'a field that opens a calendar and a time: when a scheduled prompt runs.',
    demo: `
<div class="field" style="width:280px"><span class="label" id="dp-l">runs at</span>
<button class="btn" style="justify-content:flex-start" data-popover aria-controls="dp-pane" aria-labelledby="dp-l dp-v">${i('calendar')}<span id="dp-v" class="value">pick a day</span></button></div>
<div class="pane" id="dp-pane" aria-label="pick a day and time" data-pad style="max-width:none">
  <div class="calendar" id="dp-cal" data-future></div>
  <div style="display:flex; gap:8px; align-items:center; margin-top:12px"><label class="label" for="dp-t">at</label><input class="input" type="time" id="dp-t" value="09:00" style="width:120px"><span style="flex:1"></span><button class="btn" data-variant="primary" data-size="sm" id="dp-ok">set</button></div>
</div>`,
    after(el) {
      const c = calendar($('#dp-cal', el));
      const pane = $('#dp-pane', el);
      $('#dp-ok', el).addEventListener('click', () => {
        const d = c.value;
        $('#dp-v', el).textContent =
          d
            .toLocaleDateString('en', {
              weekday: 'short',
              month: 'short',
              day: 'numeric',
            })
            .toLowerCase() +
          ' at ' +
          $('#dp-t', el).value;
        pane._close();
      });
    },
    do: ['show the chosen day and time in words on the button'],
    dont: ['hide the time behind a second popover'],
    keys: [
      ['Enter', 'opens it'],
      ['Esc', 'closes without changing'],
    ],
    a11y: [
      'a non-modal dialog; focus goes to the chosen day and comes back to the button',
    ],
    tokens: ['--raised', '--float'],
  },
];
