const lighting = document.querySelector('.lighting');
lighting.hidden = false;
lighting.addEventListener('click', () => {
  const evening = document.body.classList.toggle('evening');
  const label = evening ? 'Switch to daytime' : 'Switch to dusk';
  lighting.setAttribute('aria-label', label);
  lighting.title = label;
  document.querySelector('meta[name="theme-color"]').content = evening ? '#021344' : '#d4ebf6';
});

// The regular links still work without dialog support or when opening a new tab.
const gallery = document.querySelector('#gallery');
if (gallery.showModal) {
  const slides = [
    ['.viewer picture', 'A note shared from the Mac', 'v0.1.1 · M4 Max · December 6, 2026 · 3D off'],
    ['.viewer .desktop', 'Windows 11 Arm in BridgeVM', 'v0.1.1 · M4 Max · December 6, 2026 · 3D off'],
    ['#setup img', 'Install Windows or import a disk', 'macOS development build · November 26, 2026'],
  ];
  const stage = gallery.querySelector('.slide');
  const controls = gallery.querySelector('.gallery-controls');
  let index = 0;

  function displaySlide(position) {
    index = (position + slides.length) % slides.length;
    const [selector, title, context] = slides[index];
    const capture = document.querySelector(selector).cloneNode(true);
    const image = capture.querySelector('img') || capture;
    image.loading = 'eager';
    stage.replaceChildren(capture);
    const original = gallery.querySelector('.original');
    original.href = image.src;
    original.setAttribute('aria-label', `Open full resolution: ${title}`);
    controls.querySelector('strong').textContent = `${index + 1} / ${slides.length} — ${title}`;
    controls.querySelector('span').textContent = context;
  }

  for (const link of document.querySelectorAll('.preview, .enlarge')) {
    link.setAttribute('aria-haspopup', 'dialog');
    link.addEventListener('click', event => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      displaySlide(link.matches('.enlarge') ? 1 : 0);
      gallery.showModal();
    });
  }
  controls.firstElementChild.addEventListener('click', () => displaySlide(index - 1));
  controls.lastElementChild.addEventListener('click', () => displaySlide(index + 1));
  gallery.addEventListener('keydown', event => {
    if (event.key === 'ArrowLeft') displaySlide(index - 1);
    if (event.key === 'ArrowRight') displaySlide(index + 1);
  });
  gallery.addEventListener('click', event => {
    if (event.target === gallery) gallery.close();
  });
}
