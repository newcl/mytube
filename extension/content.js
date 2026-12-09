(function () {
  'use strict';

  const videoLinks = [
    'a[href^="/watch?"]',
    'a[href^="/shorts/"]',
    'a[href^="/live/"]',
    'a[href^="https://www.youtube.com/"]',
  ].join(', ');
  const thumbnailMedia = 'img, yt-image, canvas, video';
  const queueButtons = new WeakMap();
  const buttonAnchors = new WeakMap();

  function getVideoUrl(anchor) {
    if (!anchor.matches(videoLinks)) return null;

    const url = new URL(anchor.getAttribute('href'), location.origin);
    if (url.origin !== location.origin) return null;

    if (url.pathname === '/watch') {
      const videoId = url.searchParams.get('v');
      return videoId ? url.origin + '/watch?v=' + encodeURIComponent(videoId) : null;
    }

    return /^\/(shorts|live)\/[^/]+\/?$/.test(url.pathname)
      ? url.origin + url.pathname
      : null;
  }

  function createButton(videoUrl) {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'mytube-queue-button';
    button.textContent = '+ Queue';
    button.title = 'Queue in MyTube';

    button.addEventListener('click', (event) => {
      event.preventDefault();
      event.stopPropagation();
      if (button.dataset.state) return;

      button.dataset.state = 'loading';
      button.setAttribute('aria-disabled', 'true');
      button.textContent = 'Queuing…';

      function showResult(ok, error) {
        if (error) console.warn('[MyTube] Queue failed:', error);
        if (!button.isConnected) return;

        button.dataset.state = ok ? 'success' : 'error';
        button.textContent = ok ? 'Queued!' : 'Failed';
        setTimeout(() => {
          delete button.dataset.state;
          button.removeAttribute('aria-disabled');
          button.textContent = '+ Queue';
        }, 2000);
      }

      try {
        chrome.runtime.sendMessage({ type: 'QUEUE_URL', url: videoUrl }, (response) => {
          const error = chrome.runtime.lastError?.message || response?.error;
          showResult(response?.ok, error);
        });
      } catch (error) {
        showResult(false, error);
      }
    });

    return button;
  }

  function syncButton(anchor) {
    const existing = queueButtons.get(anchor);
    const parent = anchor.parentElement;
    const videoUrl = anchor.isConnected && parent ? getVideoUrl(anchor) : null;

    if (existing) {
      if (existing.videoUrl === videoUrl && existing.button.parentElement === parent) return;
      buttonAnchors.delete(existing.button);
      existing.button.remove();
      queueButtons.delete(anchor);
    }
    // A hover preview may temporarily remove the original thumbnail media.
    if (!videoUrl || (existing?.videoUrl !== videoUrl && !anchor.querySelector(thumbnailMedia))) return;

    const button = createButton(videoUrl);
    // Keep the control outside the thumbnail link so it has its own click and tab target.
    if (getComputedStyle(parent).position === 'static') {
      button.classList.add('mytube-queue-position-parent');
    }
    anchor.after(button);
    queueButtons.set(anchor, { button, videoUrl });
    buttonAnchors.set(button, anchor);
  }

  document.querySelectorAll(videoLinks).forEach(syncButton);

  // Inspect only changed subtrees. YouTube can insert media after the link or
  // reuse an existing link for a different video during navigation.
  const observer = new MutationObserver((records) => {
    const anchors = new Set();

    for (const record of records) {
      if (record.type === 'attributes') {
        anchors.add(record.target);
        continue;
      }

      for (const node of [...record.addedNodes, ...record.removedNodes]) {
        if (node.nodeType !== Node.ELEMENT_NODE) continue;
        const owner = buttonAnchors.get(node);
        if (owner) anchors.add(owner);
        if (node.matches(videoLinks) || queueButtons.has(node)) anchors.add(node);
        node.querySelectorAll(videoLinks).forEach((anchor) => anchors.add(anchor));

        if (node.matches(thumbnailMedia) || node.querySelector(thumbnailMedia)) {
          const anchor = record.target.closest(videoLinks);
          if (anchor) anchors.add(anchor);
        }
      }
    }

    anchors.forEach(syncButton);
  });

  observer.observe(document.documentElement, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ['href'],
  });
})();
