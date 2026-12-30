(() => {
  const REPO = 'scdozier/crimsonpath';
  const ALLOWED_URL_PREFIX = `https://github.com/${REPO}/`;
  const timers = new WeakMap();
  let lastMessage = '';

  function safeRepoUrl(url) {
    return typeof url === 'string' && url.startsWith(ALLOWED_URL_PREFIX) ? url : null;
  }

  function applyReleaseMetadata({ tag, unsigned, releaseUrl, dmgUrl, shaUrl }) {
    const hasDownloads = Boolean(dmgUrl && shaUrl);

    for (const el of document.querySelectorAll('[data-cp-ver]')) {
      el.textContent = tag;
    }

    for (const el of document.querySelectorAll('[data-cp-release-eyebrow]')) {
      el.textContent = `Release ${tag}`;
    }

    for (const el of document.querySelectorAll('[data-cp-release-dd]')) {
      el.textContent = unsigned ? `${tag} unsigned preview` : tag;
    }

    for (const el of document.querySelectorAll('[data-cp-signing-chip]')) {
      el.textContent = unsigned === null ? 'See release for signing details' : unsigned ? 'Unsigned preview' : 'Signed & notarized';
    }

    for (const el of document.querySelectorAll('[data-cp-signing-dd]')) {
      el.textContent = unsigned === null ? 'See release notes' : unsigned ? 'Ad-hoc signed, not notarized' : 'Developer ID signed & notarized';
    }

    for (const el of document.querySelectorAll('[data-cp-dmg-label]')) {
      el.textContent = hasDownloads ? `Download ${tag} DMG` : `View release ${tag}`;
    }

    for (const el of document.querySelectorAll('[data-cp-release-link-label]')) {
      el.textContent = `Release ${tag} on GitHub`;
    }

    for (const el of document.querySelectorAll('[data-cp-release-link]')) {
      el.href = releaseUrl;
    }

    for (const el of document.querySelectorAll('[data-cp-dmg-link]')) {
      el.href = hasDownloads ? dmgUrl : releaseUrl;
    }

    for (const el of document.querySelectorAll('[data-cp-sha-link]')) {
      el.href = hasDownloads ? shaUrl : releaseUrl;
      el.textContent = hasDownloads ? 'SHA256SUMS.txt' : 'Release assets';
    }
  }

  async function syncCurrentVersion() {
    try {
      const res = await fetch(`https://api.github.com/repos/${REPO}/releases/latest`, {
        headers: { Accept: 'application/vnd.github+json' },
      });
      if (!res.ok) return;
      const rel = await res.json();
      const tag = rel.tag_name;
      const releaseUrl = safeRepoUrl(rel.html_url);
      if (typeof tag !== 'string' || !tag || !releaseUrl) return;

      const assets = rel.assets ?? [];
      const dmg = assets.find((a) => a.name.endsWith('.dmg'));
      const sha = assets.find((a) => a.name === 'SHA256SUMS.txt');
      const dmgUrl = safeRepoUrl(dmg?.browser_download_url);
      applyReleaseMetadata({
        tag,
        unsigned: dmgUrl ? dmg.name.includes('unsigned') : null,
        releaseUrl,
        dmgUrl,
        shaUrl: safeRepoUrl(sha?.browser_download_url),
      });
    } catch {
      // Keep the staged HTML if GitHub is unreachable.
    }
  }

  function legacyCopy(text) {
    const previousFocus = document.activeElement;
    const field = Object.assign(document.createElement('textarea'), { value: text });
    field.setAttribute('readonly', '');
    field.style.cssText = 'position:fixed;inset-block-start:0;opacity:0';
    document.body.append(field);
    field.select();
    try {
      return document.execCommand('copy');
    } finally {
      field.remove();
      if (previousFocus && typeof previousFocus.focus === 'function') {
        previousFocus.focus({ preventScroll: true });
      }
    }
  }

  function report(button, ok) {
    const tip = button.nextElementSibling;
    clearTimeout(timers.get(button));
    button.removeAttribute('data-copied');
    button.removeAttribute('data-failed');

    let message = ok ? 'Copied' : 'Copy failed';
    if (message === lastMessage) {
      message += '\u00A0';
    }
    lastMessage = message;

    if (tip) {
      tip.textContent = '';
    }
    void button.offsetWidth;
    button.setAttribute(ok ? 'data-copied' : 'data-failed', '');
    requestAnimationFrame(() => {
      if (tip) {
        tip.textContent = message;
      }
    });

    timers.set(button, setTimeout(() => {
      button.removeAttribute('data-copied');
      button.removeAttribute('data-failed');
      if (tip) {
        tip.textContent = '';
      }
    }, 2000));
  }

  async function copy(button, target) {
    const text = target.matches('input, textarea') ? target.value : target.innerText.trim();
    if (!text) return;
    try {
      await navigator.clipboard.writeText(text);
      report(button, true);
    } catch {
      report(button, legacyCopy(text));
    }
  }

  if ('CommandEvent' in window) {
    document.addEventListener('command', (event) => {
      if (event.command === '--copy' && event.source && event.target) {
        copy(event.source, event.target);
      }
    }, true);
  } else {
    document.addEventListener('click', (event) => {
      if (event.defaultPrevented) return;
      const button = event.target.closest('button[command="--copy"]');
      if (!button) return;
      const targetId = button.getAttribute('commandfor');
      const target = targetId ? document.getElementById(targetId) : null;
      if (target) {
        copy(button, target);
      }
    });
  }

  syncCurrentVersion();
})();
