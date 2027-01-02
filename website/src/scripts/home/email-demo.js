// The static page is already annotated. Motion adds a transcript before it
// and a finished version after it without ever taking over the page scroll.
const clamp = (v) => Math.min(1, Math.max(0, v));
function step(t, from, to) {
  const v = clamp((t - from) / (to - from));
  return v * v * (3 - 2 * v);
}

function wordsIn(block) {
  const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
  const nodes = [];
  while (walker.nextNode()) {
    if (walker.currentNode.data.trim()) nodes.push(walker.currentNode);
  }
  const words = [];
  for (const node of nodes) {
    const parts = node.data.split(/(\s+)/).map((text) => {
      if (!text.trim()) return text;
      const word = document.createElement('span');
      word.className = 'token';
      word.textContent = text;
      words.push(word);
      return word;
    });
    node.replaceWith(...parts);
  }
  return words;
}

function guide(svg, bounds, paper, { button, target, side }) {
  const element = (tag) => document.createElementNS(svg.namespaceURI, tag);
  const group = element('g');
  const path = element('path');
  const dot = element('circle');
  const box = target.getClientRects()[0];
  const text = button.getBoundingClientRect();
  const id = button.dataset.id;
  const edge = side === 1 ? 'left' : 'right';
  const x = box[edge] - bounds.left - side * (['time', 'mail'].includes(id) ? 10 : 6);
  const y = (['words', 'sound'].includes(id) ? box.bottom + 3 : (box.top + box.bottom) / 2) - bounds.top;
  const bend = paper[edge] - bounds.left + side * (id === 'para' ? 2 : 12);
  const endX = text[side === 1 ? 'right' : 'left'] - bounds.left;
  const endY = text.top + text.height / 2 - bounds.top;
  path.setAttribute('d', `M${x} ${y} H${bend} C${bend - side * 20} ${y} ${endX + side * 20} ${endY} ${endX} ${endY}`);
  path.setAttribute('pathLength', '1');
  dot.setAttribute('cx', x);
  dot.setAttribute('cy', y);
  dot.setAttribute('r', '2.65');
  group.append(path, dot);
  svg.append(group);
  return { group, path, dot };
}

export function init(root, motion, scope) {
  const { signal } = scope;
  const get = (sel) => root.querySelector(sel);
  const all = (sel) => [...root.querySelectorAll(sel)];
  const stage = get('.email-stage');
  const sheet = get('.email-sheet');
  const paper = get('.paper');
  const draft = get('.original');
  const header = get('.paperhead');
  const caption = get('.medium');
  const toolbar = get('.compose-tools');
  const count = get('.count');
  const meter = get('.meter');
  const bars = all('.meter i');
  const hint = get('.email-hint');
  const links = get('.email-links');
  const guides = get('.guides');
  // Let the whole annotated message scroll normally when a short screen
  // cannot fit the editor between the site header and the toolbar.
  const short = matchMedia('(height < 560px)');
  const narrow = matchMedia('(max-width: 960px)');
  const notes = all('.margin-note').map((button) => {
    const marks = all(`[data-edit="${button.dataset.id}"]`);
    const target = button.dataset.id === 'list' ? marks[1] : button.dataset.id === 'punct' ? marks.at(-1) : marks[0];
    return { button, marks, target, side: button.classList.contains('left') ? 1 : -1 };
  });
  const spoken = wordsIn(draft).map((el) => ({ el }));
  const words = all('.block').flatMap((block, line) =>
    wordsIn(block).map((el) => ({ el, line, remove: Boolean(el.closest('del, .break')) })),
  );

  let lift, travel, initialGap, finalGap;
  let scene = '';
  let locked;
  let active;
  let layoutPending = true;
  let lastBuild, lastExit;

  function showNote(note) {
    active = note;
    sheet.classList.toggle('focused', Boolean(note));
    for (const entry of notes) {
      const selected = entry === note;
      entry.button.classList.toggle('on', selected);
      entry.button.setAttribute('aria-pressed', String(locked === entry));
      entry.wire?.group.classList.toggle('on', selected);
      for (const mark of entry.marks) mark.classList.toggle('on', selected);
    }
    if (note) hint.textContent = note.button.dataset.hint;
    else if (short.matches || motion.reduced.matches || motion.paused) hint.textContent = 'Select an edit to learn more.';
    else hint.textContent = scene === 'raw' ? 'Scroll to see the edits ↓' : 'Scroll for the finished email ↓';
  }

  function setScene(next) {
    if (next === scene) return;
    scene = next;
    sheet.dataset.scene = scene;
    for (const { button } of notes) button.disabled = scene !== 'annotated';
    locked = undefined;
    showNote();
  }

  // Measure both layouts only when the available space or font changes.
  // Keep the annotated layout in flow so scrolling never jumps as words move.
  function measure() {
    sheet.classList.add('measuring');
    sheet.style.transform = 'none';
    paper.style.bottom = '0px';
    const box = sheet.getBoundingClientRect();
    const paperBox = paper.getBoundingClientRect();
    initialGap = Math.max(0, Math.min(box.height * .29,
      box.bottom - draft.getBoundingClientRect().bottom - toolbar.offsetHeight - 20));
    for (const token of spoken) token.y = (token.el.getBoundingClientRect().top - box.top) / box.height;
    for (const token of words) {
      const rect = token.el.getBoundingClientRect();
      token.x = rect.left;
      token.y = (rect.top - box.top) / box.height;
    }
    guides.replaceChildren();
    for (const note of notes) {
      note.wire = narrow.matches ? null : guide(guides, box, paperBox, note);
      note.draw = undefined;
    }

    sheet.classList.add('clean');
    const end = sheet.getBoundingClientRect();
    finalGap = box.height - end.height;
    for (const token of words) {
      if (token.remove) continue;
      const rect = token.el.getBoundingClientRect();
      token.dx = rect.left - token.x;
      token.dy = rect.top - end.top - token.y * box.height;
    }
    sheet.classList.remove('clean', 'measuring');
    const navHeight = document.querySelector('.chrome-header')?.offsetHeight || 0;
    lift = Math.max(navHeight - sheet.offsetTop + 4, Math.min(navHeight, innerHeight - stage.offsetHeight));
    stage.style.top = lift + 'px';
    travel = Math.max(1, root.offsetHeight - stage.offsetHeight);
    layoutPending = false;
    lastBuild = lastExit = undefined;
    if (active) showNote(active);
  }

  function paint(t, f) {
    if (t === lastBuild && f === lastExit) return;
    const building = t !== lastBuild;
    const scan = (t - .095) / .385;
    // Once the last line is drawn, only the notes change until cleanup ends.
    const movingWords = f !== lastExit || t < .58 || lastBuild < .58;
    lastBuild = t;
    lastExit = f;
    setScene(f === 1 ? 'final' : f > 0 ? 'settling' : t === 1 ? 'annotated' : t < .1 ? 'raw' : 'editing');
    const gap = initialGap * (1 - step(t, .03, .43)) + finalGap * step(f, .31, 1);
    paper.style.bottom = gap + 'px';
    sheet.style.transform = gap ? `translateY(${gap * (narrow.matches ? .36 : .29)}px)` : 'none';
    hint.style.transform = links.style.transform = `translateY(${-gap * .46}px)`;
    const prompt = t < .1 ? 1 - step(t, .015, .1) : step(t, .91, 1) * (1 - step(f, 0, .2));
    hint.style.opacity = prompt;
    hint.style.visibility = prompt ? 'visible' : 'hidden';
    // Swap at zero opacity. Stopping mid-scroll cannot superimpose two labels.
    const phase = step(f, .75, .98);
    const title = phase < .5 ? 'New Message' : 'Draft saved';
    if (caption.textContent !== title) caption.textContent = title;
    caption.style.opacity = Math.abs(1 - 2 * phase);
    sheet.style.setProperty('--scan', clamp(scan) * 100 + '%');
    sheet.style.setProperty('--gleam', step(scan, .07, .17) * (1 - step(scan, .69, .99)));
    header.style.setProperty('--progress', step(t, .04, .96));
    header.style.setProperty('--beam', step(t, .01, .12) * (1 - step(t, .91, 1)));

    // Each line clears before its replacement appears.
    draft.style.visibility = t >= .53 ? 'hidden' : 'visible';
    if (t < .53 && building) {
      for (const { el, y } of spoken) {
        const fade = step(scan, y - .085, y + .036);
        el.style.opacity = 1 - fade;
        el.style.transform = `translateY(${-5 * fade}px)`;
      }
    }
    if (movingWords) {
      for (const { el, y, dx, dy, line, remove } of words) {
        const reveal = step(scan, y + .05, y + .25);
        if (remove) {
          el.style.opacity = reveal * (1 - step(f, .045, .327));
          continue;
        }
        const shift = step(f, .31 + line * .01, .9 + line * .01);
        // A word returning to the previous line should never cross its neighbors.
        const wraps = dx > 20 && dy < -5;
        const move = wraps ? Number(shift >= .5) : shift;
        el.style.opacity = reveal * (wraps ? 1 - step(shift, .04, .39) + step(shift, .60, .96) : 1);
        el.style.transform = move === 0 && reveal === 1
          ? 'none' : `translate(${dx * move}px,${7 * (1 - reveal) + dy * move}px)`;
      }
    }

    notes.forEach((note, i) => {
      const { button, marks, side, wire } = note;
      const origin = .212 + Math.floor(i / 2) * .119 + (i % 2) * .025;
      const draw = step(t, origin, origin + .16);
      const fade = step(f, .005 + i * .016, .45 + i * .016);
      const ink = step(t, origin - .035, origin + .064) * (1 - step(f, .12, .68));
      const visible = step(draw, .19, .99) * (1 - fade);
      if (note.draw === draw && note.fade === fade && note.ink === ink) return;
      note.draw = draw;
      note.fade = fade;
      note.ink = ink;
      button.style.opacity = visible;
      button.style.transform = visible === 1 ? 'none' : `translate(${narrow.matches ? 0 : side * (1 - visible) * 11}px,${(1 - visible) * 5}px)`;
      for (const mark of marks) mark.style.setProperty('--inked', ink);
      if (!wire) return;
      wire.path.style.strokeDashoffset = 1 - draw * (1 - fade);
      wire.dot.style.opacity = step(draw, 0, .22);
      wire.group.style.opacity = Math.min(1, draw * 4) * (1 - fade);
    });
    meter.style.opacity = 1 - step(t, .88, .96);
    header.style.setProperty('--show-mark', step(t, .96, 1));
    if (building && t < .96) {
      bars.forEach((bar, i) => {
        const height = .13 + (.28 + .72 * Math.sin(t * 39 - i * .64) ** 2) *
          (.69 + .28 * Math.sin(i * 3.1 + t * 27)) * Math.sin((i + 1) * Math.PI / 22) ** .74;
        bar.style.transform = `scaleY(${height})`;
      });
    }
    const status = f > .85 ? 'Ready' : '12 edits';
    if (count.textContent !== status) count.textContent = status;
    count.style.opacity = step(t, .924, 1) * (1 - step(f, .12, .40) + step(f, .85, 1));
  }

  // The sticky section is the timeline. Returning to the same pixel must
  // produce the same frame, even after a pause, a fling or a direction change.
  function tick() {
    if (layoutPending) measure();
    if (short.matches) return false;
    const position = clamp((lift - root.getBoundingClientRect().top) / travel);
    // Leave a stretch of scroll with the full markup visible for reading.
    const build = clamp(position / .52);
    const finish = clamp((position - .68) / .28);
    paint(build, finish);
    return false;
  }

  const clock = scope.timeline(stage, tick);
  const wake = () => clock.wake({ allowFocused: true });
  function layout() {
    layoutPending = true;
    if (short.matches || motion.reduced.matches || motion.paused) {
      measure();
      scene = '';
      paint(1, 0);
    } else wake();
  }
  window.addEventListener('scroll', wake, { passive: true, signal });
  window.addEventListener('resize', layout, { passive: true, signal });
  document.addEventListener('home:motion', layout, { signal });
  const observer = new ResizeObserver(layout);
  observer.observe(sheet);
  scope.defer(() => observer.disconnect());
  document.fonts.ready.then(() => { if (!signal.aborted) layout(); });
  layout();

  for (const note of notes) {
    for (const el of [note.button, ...note.marks]) {
      el.addEventListener('pointermove', (event) => {
        if (event.pointerType === 'mouse' && scene === 'annotated' && active !== note) showNote(note);
      }, { signal });
      el.addEventListener('pointerleave', () => { if (scene === 'annotated') showNote(locked); }, { signal });
      el.addEventListener('click', () => {
        if (scene !== 'annotated') return;
        locked = locked === note ? undefined : note;
        showNote(locked);
      }, { signal });
    }
    note.button.addEventListener('focus', () => {
      if (note.button.matches(':focus-visible')) showNote(note);
    }, { signal });
    note.button.addEventListener('blur', () => showNote(locked), { signal });
  }
  root.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && locked) {
      locked = undefined;
      showNote();
    }
  }, { signal });
}
