const stage = document.getElementById('stage');
const demo = stage.closest('.demo');
const pause = document.getElementById('pause');

if (!matchMedia('(prefers-reduced-motion: reduce)').matches) {
  pause.hidden = false;
  pause.addEventListener('click', () => {
    const paused = demo.classList.toggle('paused');
    pause.textContent = paused ? 'Play animation' : 'Pause animation';
  });

  // Nothing to gain from animating what nobody can see.
  new IntersectionObserver(([entry]) => {
    demo.classList.toggle('offscreen', !entry.isIntersecting);
  }).observe(stage);
}

if (navigator.clipboard) {
  for (const button of document.querySelectorAll('[data-copy]')) {
    button.hidden = false;
    button.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText(button.parentElement.querySelector('code').textContent);
        button.textContent = 'Copied';
      } catch {
        button.textContent = 'Copy failed';
      }
      setTimeout(() => (button.textContent = 'Copy'), 2000);
    });
  }
}
