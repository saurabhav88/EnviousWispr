// Share a single scroll clock across the whole tour. Small wheel steps blend
// into one continuous movement instead of restarting an ease for every stop.
export function scrollTour(root, stage, scope, steps, paint, prepare = () => {}) {
  let start, travel, position;
  let stop, adjustment = 0;
  let finished = false;
  let resting = true;
  let timer;
  const hasScrollEnd = 'onscrollend' in document;
  const { signal } = scope;
  const completed = () => root.hasAttribute('data-toured');

  function layout() {
    if (completed()) return;
    const nav = document.querySelector('.chrome-header')?.offsetHeight || 0;
    const height = stage.offsetHeight;
    const top = Math.min((innerHeight + nav - height) / 2, innerHeight - height);
    const style = getComputedStyle(root);
    start = top - parseFloat(style.paddingTop);
    travel = root.offsetHeight - height - parseFloat(style.paddingBlockStart) - parseFloat(style.paddingBlockEnd);
    // Reduced motion removes the scroll spacer. The stage is then in normal
    // flow, where a sticky offset would push it over the next section.
    if (travel < 1) {
      travel = 0;
      stage.style.removeProperty('top');
      return;
    }
    stage.style.top = top + 'px';
    prepare();
  }

  // Remove the extra scroll distance once, preserving the current viewport.
  // Some browsers already anchor the content, so measure any remaining shift.
  function release(manual = false) {
    if (completed() || travel <= 0) return;
    const offset = start - root.getBoundingClientRect().top;
    if (!manual && offset < travel - 1 && !finished) return;
    finished = true;
    if (!manual) paint(1);
    const before = stage.getBoundingClientRect().top;
    stage.style.removeProperty('top');
    root.setAttribute('data-toured', '');
    root.dispatchEvent(new Event('tourend'));
    const shift = stage.getBoundingClientRect().top - before;
    if (Math.abs(shift) > .5) window.scrollBy({ top: shift, behavior: 'instant' });
  }

  function tick(delta) {
    if (completed() || travel <= 0) return false;
    const raw = (start - root.getBoundingClientRect().top) / travel;
    if (raw >= .999) {
      finished = true;
      adjustment = 0;
    }
    // Settle on a whole example. Carry that small adjustment into the next
    // gesture so resuming after a pause never jumps back to a partial flip.
    const progress = finished ? 1 : Math.max(0, raw);
    let target = progress;
    if (resting) {
      target = Math.round(progress * steps) / steps;
      stop = progress;
      adjustment = target - progress;
    } else if (adjustment) {
      const weight = Math.max(0, 1 - Math.abs(progress - stop) * steps);
      target = Math.max(0, Math.min(1, progress + adjustment * weight));
      if (!weight) adjustment = 0;
    }
    if (position == null || Math.abs(position - target) < .0006) position = target;
    else position += (target - position) * (1 - Math.exp(-Math.min(delta, 40) / 63));
    paint(position);
    if (resting && position === 1) {
      finished = true;
      release();
    }
    return position !== target;
  }

  const clock = scope.timeline(stage, tick);
  function wake() {
    if (!completed()) clock.wake({allowFocused: true});
  }
  function scroll() {
    if (completed()) return;
    resting = false;
    wake();
    clearTimeout(timer);
    if (!hasScrollEnd) settle();
  }
  // A long frame during smooth anchor navigation is not the end of a
  // gesture. Removing a spacer before the browser stops changes its target.
  function settle() {
    if (completed()) return;
    clearTimeout(timer);
    timer = setTimeout(() => {
      resting = true;
      wake();
      // A deep link can leave a sliver of the stage under the header,
      // below the timeline's visibility threshold. No tick will follow.
      if (stage.dataset.animate !== 'running') release();
    }, 120);
  }
  function refresh() {
    layout();
    wake();
  }
  const observer = new ResizeObserver(refresh);
  observer.observe(root);
  observer.observe(stage);
  scope.defer(() => { observer.disconnect(); clearTimeout(timer); });
  window.addEventListener('resize', refresh, {passive: true, signal});
  window.addEventListener('scroll', scroll, {passive: true, signal});
  document.addEventListener('home:motion', refresh, {signal});
  if (hasScrollEnd) document.addEventListener('scrollend', settle, {signal});
  refresh();
  settle();
  return { wake, finish: () => release(true) };
}
