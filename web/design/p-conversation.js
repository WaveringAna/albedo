import { icon as i, live } from './kit.js';
import { $, $$, toast } from './components.js';
import ChatScene from './live/ChatScene.svelte';
import ChatSceneSource from './live/ChatScene.svelte?raw';
import ComposerScene from './live/ComposerScene.svelte';
import ComposerSceneSource from './live/ComposerScene.svelte?raw';
import MoveScene from './live/MoveScene.svelte';
import MoveSceneSource from './live/MoveScene.svelte?raw';
import QuestionScene from './live/QuestionScene.svelte';
import QuestionSceneSource from './live/QuestionScene.svelte?raw';
import OverviewScene from './live/OverviewScene.svelte';
import OverviewSceneSource from './live/OverviewScene.svelte?raw';
import FaceScene from './live/FaceScene.svelte';
import FaceSceneSource from './live/FaceScene.svelte?raw';
import TierScene from './live/TierScene.svelte';
import TierSceneSource from './live/TierScene.svelte?raw';
import CodeScene from './live/CodeScene.svelte';
import CodeSceneSource from './live/CodeScene.svelte?raw';

const V = 'conversation';
export const att = (
  name,
  meta,
  kind = 'file',
  state = '',
  ic = 'file-text',
  removable = true,
) => `<div class="attachment" ${kind === 'image' ? 'data-kind="image"' : ''} ${state ? `data-state="${state}"` : ''} role="listitem">
  <span class="thumb" ${kind === 'image' ? `style="background-image:url(img/${name}.jpg)"` : ''}>${kind === 'image' ? '' : i(ic)}</span>
  <span class="body"><span class="name">${kind === 'image' ? name.replace(/-/g, ' ') : name}</span><span class="meta">${meta}</span></span>
  ${removable ? `<button class="btn" data-variant="ghost" data-icon data-remove aria-label="remove ${name}">${i('x')}</button>` : ''}</div>`;
export default [
  {
    group: V,
    id: 'message',
    isNew: true,
    title: 'message',
    lede: "albedo's turn. no box around it: the words are the surface, and the turn ends on albedo's face, the changes it made and the time.",
    demo: live('demo'),
    do: [
      'name the sender once for a run of messages',
      'end every turn on its foot: the face, what changed, when',
    ],
    dont: [
      "box albedo's words in a bubble; bubbles are for people",
      'hide the actions from keyboard or touch',
    ],
    keys: [
      ['Tab', "reaches the foot's actions, which show while it has focus"],
    ],
    a11y: [
      'an <code>article</code> named by sender and time',
      'the face is decorative here; the trace and changes are buttons with words',
    ],
    tokens: ['--agent', '--type-xl', '--canvas-scale', '--field'],
    live: { demo: [ChatScene, { session: 'design', height: 520 }] },
    code: [['ChatScene.svelte', ChatSceneSource]],
  },
  {
    group: V,
    id: 'bubble',
    isNew: true,
    title: 'bubble',
    lede: 'what a person said, on their side. it tells you when it is queued, sending, or did not go.',
    demo: live('demo'),
    do: ['keep the state beside the bubble in words'],
    dont: ['colour a failure without saying what failed and what to do'],
    a11y: [
      'state lines are text, not icons alone',
      'mail from a peer says who it is from; mail from a subagent folds to one line that says so',
    ],
    tokens: ['--field', '--accent', '--subagent', '--edge', '--danger'],
    live: { demo: [ChatScene, { session: 'bubbles', height: 600 }] },
    code: [['ChatScene.svelte', ChatSceneSource]],
  },
  {
    group: V,
    id: 'message-scroller',
    isNew: true,
    title: 'message scroller',
    lede: 'follows the end while albedo writes. scroll up to read, and new words wait behind a button instead of pulling you away.',
    demo: live('demo'),
    do: [
      'keep your place when you scroll up',
      'say how much is new on the way back',
    ],
    dont: ['announce every streamed word to a screen reader'],
    keys: [
      ['↑ ↓ Page Up Page Down', 'scroll the focused log'],
      ['Enter', 'on the button, jump to the end'],
    ],
    a11y: [
      'a <code>role="log"</code> region; a turn is announced when it ends, not word by word',
      'the jump button is a real button with its own name',
    ],
    tokens: ['--raised', '--float', '--r-full'],
    live: { demo: [ChatScene, { session: 'bubbles', height: 340 }] },
    code: [['ChatScene.svelte', ChatSceneSource]],
  },
  {
    group: V,
    id: 'trace',
    isNew: true,
    title: 'trace',
    lede: 'the work behind a turn, folded to one line: how long, and what was done. open it for each thought and tool. a cell is named by its title comment; open it for what it did, its code and its output.',
    demo: live('demo'),
    do: [
      'summarise in counts and time on the folded line',
      'name a cell by what it is for; without a title comment, by what it did',
      'mark failures in words and colour; keep going lines spinning',
    ],
    dont: ['open every step by default', 'animate a step that is done'],
    keys: [
      ['Enter or Space', 'opens or folds the trace or a step'],
      ['Tab', 'through the steps'],
    ],
    a11y: [
      'each line is a disclosure button with <code>aria-expanded</code>',
      'status is an icon and a word in the name: done, failed, running',
    ],
    tokens: ['--line', '--muted', '--success', '--danger', '--mono'],
    live: { demo: [ChatScene, { session: 'working', height: 560 }] },
    code: [['ChatScene.svelte', ChatSceneSource]],
  },
  {
    group: V,
    id: 'started-sessions',
    isNew: true,
    title: 'started sessions',
    lede: 'the sessions this one started, listed where it started them. each row says which model runs it and how it is getting on, and opens it.',
    demo: live('demo'),
    do: [
      'list every session started here, by an agent or by a click',
      'keep a row where it was started while its state changes',
      'cross off a closed or archived session, in its row and in the list item that links to it',
    ],
    dont: [
      'announce each change of state',
      'repeat a message for each one',
      'cross off a session that only finished its turn',
    ],
    keys: [
      ['Tab', 'through the rows'],
      ['Enter or Space', 'opens the session'],
    ],
    a11y: [
      'a list named sessions started here, with a button in each row',
      'the state is a word in the name, not only a face or a colour',
    ],
    tokens: ['--subagent', '--muted', '--warning', '--hover'],
    live: { demo: [ChatScene, { session: 'lead', height: 420 }] },
    code: [['ChatScene.svelte', ChatSceneSource]],
  },
  {
    group: V,
    id: 'session-overview',
    isNew: true,
    title: 'session overview',
    lede: 'everything one session started, in a window of its own: who is working, who is idle and who is closed out, with the artifacts each one made.',
    demo: live('demo'),
    do: [
      'open it as a window on the board, and open what is picked beside it',
      'hold the order still while the pointer is in the list',
      'fold closed sessions until they are asked for or searched',
    ],
    dont: ['draw the agents a second way elsewhere'],
    keys: [
      ['Tab', 'through the artifacts, the search, the groups and the rows'],
      ['Enter or Space', 'opens a session or an artifact, or folds a group'],
    ],
    a11y: [
      'each group is a region with a disclosure button and its count',
      'archive names the session it archives',
    ],
    tokens: ['--subagent', '--muted', '--warning', '--edge', '--hover'],
    live: { demo: [OverviewScene, {}] },
    code: [['OverviewScene.svelte', OverviewSceneSource]],
  },
  {
    group: V,
    id: 'code-block',
    isNew: true,
    title: 'code block',
    lede: 'a file, a change, or what a command printed. sunk into the surface, with copy and wrap where you look.',
    demo: live('demo'),
    do: [
      'show additions and removals with a sign as well as a colour',
      'let long output fold with a count',
    ],
    dont: ['make people select text to copy it'],
    keys: [
      ['Tab', 'to copy and wrap'],
      ['Enter', 'copies; the button says copied'],
    ],
    a11y: [
      'line numbers and +/− marks are not copied or read',
      'copied is announced politely',
    ],
    tokens: ['--well', '--sunk', '--success', '--danger', '--mono'],
    live: { demo: CodeScene },
    code: [['CodeScene.svelte', CodeSceneSource]],
  },
  {
    group: V,
    id: 'questionnaire',
    isNew: true,
    title: 'questionnaire',
    lede: 'albedo asking you to choose. one tap or one key answers it; skip is always there; your answer stays in the chat.',
    demo: live('demo'),
    do: [
      'mark a recommendation and say why in its line',
      'offer “something else” with a text box',
    ],
    dont: ['ask more than four things at once'],
    keys: [
      ['1–4', 'pick an option'],
      ['↑ ↓', 'move between options'],
      ['Enter', 'answer'],
    ],
    a11y: [
      'a form with a <code>fieldset</code> and <code>legend</code>; options are real radios',
      'once sent, the dock closes; a settled answer cannot be changed',
    ],
    tokens: ['--field', '--accent', '--raised', '--r-xl'],
    live: { demo: QuestionScene },
    code: [['QuestionScene.svelte', QuestionSceneSource]],
  },
  {
    group: V,
    id: 'suggestions',
    isNew: true,
    title: 'suggested sessions',
    lede: 'work an agent found, each ready to start. one press starts that session as the agent wrote it, and the row says how it went. a note can go with the start, with a dismissal, or on its own.',
    demo: live('demo'),
    do: [
      'start the name with a verb and give one fact that helps choose',
      'show the model and whether it gets its own worktree',
    ],
    dont: ['add a send button; the press is the choice'],
    keys: [
      ['1–6', 'start that session'],
      ['Esc', 'fold'],
    ],
    a11y: [
      'a list of real buttons; starting and started are said as well as drawn',
      'a failed start says why and can be pressed again',
    ],
    tokens: ['--tint', '--raised', '--success', '--danger'],
    live: { demo: [QuestionScene, { session: 'suggestions' }] },
    code: [['QuestionScene.svelte', QuestionSceneSource]],
  },
  {
    group: V,
    id: 'attachment',
    isNew: true,
    title: 'attachment',
    lede: 'a file or picture going along with a message, and how its upload is going.',
    demo: `
<div class="attachments" role="list" aria-label="attachments" style="width:min(600px,100%)">
  ${att('real-tiles', '1440 × 900', 'image')}${att('sketch-lit-dark', '1280 × 760', 'image')}
  ${att('tokens.css', '7.6 kb · css', 'file', '', 'file-code')}
  <div class="attachment" data-state="uploading" role="listitem" style="--v:62%"><span class="thumb">${i('file-archive')}</span><span class="body"><span class="name">captures.zip</span><span class="meta">uploading · 62%</span></span><button class="btn" data-variant="ghost" data-icon aria-label="cancel the upload">${i('x')}</button></div>
  <div class="attachment" data-state="failed" role="listitem"><span class="thumb">${i('file-video')}</span><span class="body"><span class="name">recording.mov</span><span class="meta">too big: 64 mb at most</span></span><button class="btn" data-variant="ghost" data-icon aria-label="remove recording.mov">${i('x')}</button></div>
</div>`,
    after(el) {
      el.querySelector('.stage').addEventListener('click', (e) => {
        const x = e.target.closest('[data-remove]');
        if (x) {
          x.closest('.attachment').remove();
          toast({ title: 'removed', icon: 'paperclip', duration: 2000 });
        }
      });
    },
    do: ['say why one failed and what the limit is'],
    dont: ['drop a failed file silently'],
    a11y: [
      'a list; each remove button names its file',
      'progress is in words as well as the ring',
    ],
    tokens: ['--raised', '--rise', '--danger'],
  },
  {
    group: V,
    id: 'marker',
    isNew: true,
    title: 'marker',
    lede: 'ties a passage to a note or a source. point at the pin and both light up; the note follows the words wherever the window goes.',
    demo: `
<div style="display:grid; grid-template-columns:minmax(0,1fr) 220px; gap:20px; width:100%">
  <div class="prose" style="font-size:15px">the tiled board <mark class="marker">keeps every window mounted</mark><button class="pin" data-note="note1" aria-label="note 1">1</button>, and a move only changes where it shows. notes <mark class="marker">tie to a passage and follow it</mark><button class="pin" data-note="note2" aria-label="note 2">2</button>, and a source<button class="pin" data-kind="source" data-note="note3" aria-label="source 3">3</button> can be cited the same way.</div>
  <div class="notes" aria-label="notes">
    <div class="note-card" id="note1" tabindex="-1"><span class="pin" aria-hidden="true">1</span><b>check memory</b><span class="quote">keeps every window mounted</span></div>
    <div class="note-card" id="note2" tabindex="-1"><span class="pin" aria-hidden="true">2</span><b>dawn asked about this</b><span class="quote">tie to a passage</span></div>
    <div class="note-card" id="note3" tabindex="-1"><span class="pin" data-kind="source" aria-hidden="true">3</span><b>robot-docs/web.md</b><span class="quote">scrolling tiles</span></div>
  </div>
</div>`,
    do: ['keep the highlight faint until someone looks at it'],
    dont: ['highlight in a colour that means something else'],
    keys: [
      ['Tab', 'to a pin; its passage lights'],
      ['Enter', 'goes to its note'],
    ],
    a11y: [
      'each pin is a button described by its note',
      'the passage is a <code>mark</code>, so it is read as highlighted',
    ],
    tokens: ['--accent', '--on-accent', '--raised'],
  },
  {
    group: V,
    id: 'composer',
    isNew: true,
    title: 'composer',
    lede: 'where you write to albedo: words, attachments, the model and how hard it thinks, and how full the context is. stop joins send while albedo works.',
    demo: live('demo'),
    do: ['keep the model and context in sight while writing'],
    dont: ['send on Enter while an IME is composing'],
    keys: [
      ['Enter', 'sends'],
      ['⇧ Enter', 'a new line'],
      ['Esc', 'while albedo works, stops it (in the app)'],
    ],
    a11y: [
      'the field is named; stop and send are two buttons, each named in words',
      'the context ring has a name and a tooltip with the numbers',
      'its live output control opens a menu of <code>menuitemradio</code> rows, each with the line that explains it',
    ],
    tokens: ['--raised', '--edge', '--focus', '--r-xl'],
    live: { demo: ComposerScene },
    code: [['ComposerScene.svelte', ComposerSceneSource]],
  },
  {
    group: V,
    id: 'move',
    isNew: true,
    title: 'place line and move',
    lede: 'the computer, folder and branch a session works in, on the edge of its composer. picking another computer asks what goes along, with the whole plan already filled in.',
    demo: live('demo'),
    do: [
      'say where the session will open before it moves',
      'name the push on the button that pushes',
      'leave new files here until they are picked',
    ],
    dont: ['ask for a field albedo can work out'],
    keys: [
      ['↑ ↓', 'moves through the computers'],
      ['← →', 'switches what goes along'],
      ['Esc', 'closes the menu or the dialog; nothing has moved'],
    ],
    a11y: [
      'the computer is a button that says where the session runs',
      'each computer is a <code>menuitemradio</code>; one that is offline is disabled and says so',
    ],
    tokens: ['--field', '--accent-soft', '--raised'],
    live: { demo: MoveScene },
    code: [['MoveScene.svelte', MoveSceneSource]],
  },
  {
    group: V,
    id: 'tier',
    isNew: true,
    title: 'tier bar',
    lede: "the provider's tier for this model, a word beside the reasoning level. the extension names the tiers; picking one saves it on the session.",
    demo: live('demo'),
    do: [
      'mark a tier the extension no longer offers',
      'name the provider default in the menu',
    ],
    dont: ['offer a tier the extension did not list'],
    keys: [
      ['↑ ↓', 'moves through the menu'],
      ['Enter', 'picks the tier'],
      ['Esc', 'closes the menu'],
    ],
    a11y: [
      'the word is a button that names the tier and whether it follows the provider default',
      'each menu row is a <code>menuitemradio</code> with its checked state',
    ],
    tokens: ['--muted', '--danger', '--hover'],
    live: { demo: TierScene },
    code: [['TierScene.svelte', TierSceneSource]],
  },
  {
    group: V,
    id: 'face',
    isNew: true,
    title: 'face',
    lede: "albedo's presence: a kaomoji that idles, steps through frames while it works, sleeps, frets when something broke, and waves when it waits on you.",
    demo: live('demo'),
    do: [
      "keep it albedo's alone, in the agent colour",
      'step all faces on one clock',
    ],
    dont: ['use it as an icon or emoji for anything else'],
    a11y: [
      'a moving face has <code>role="img"</code> and a name: “working”',
      'reduced motion holds the first frame',
    ],
    tokens: ['--face', '--agent'],
    live: { demo: FaceScene },
    code: [['FaceScene.svelte', FaceSceneSource]],
  },
];
