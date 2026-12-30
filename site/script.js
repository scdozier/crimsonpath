(() => {
  const REPO = 'scdozier/crimsonpath';
  const ALLOWED_URL_PREFIX = `https://github.com/${REPO}/`;
  const timers = new WeakMap();
  let lastMessage = '';

  function safeRepoUrl(url) {
    return typeof url === 'string' && url.startsWith(ALLOWED_URL_PREFIX) ? url : null;
  }

  function applyReleaseMetadata(meta) {
    if (!meta || !meta.version) return;
    const tag = meta.tag || `v${meta.version.replace(/^v/, '')}`;
    const unsigned = meta.unsigned !== false;

    const metaEl = document.querySelector('meta[name="cp-version"]');
    if (metaEl) metaEl.setAttribute('content', tag);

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
      el.textContent = unsigned ? 'Unsigned preview' : 'Signed & notarized';
    }

    for (const el of document.querySelectorAll('[data-cp-signing-dd]')) {
      el.textContent = unsigned ? 'Ad-hoc signed, not notarized' : 'Developer ID signed & notarized';
    }

    for (const el of document.querySelectorAll('[data-cp-dmg-label]')) {
      el.textContent = `Download ${tag} DMG`;
    }

    for (const el of document.querySelectorAll('[data-cp-release-link-label]')) {
      el.textContent = `Release ${tag} on GitHub`;
    }

    const releaseUrl = safeRepoUrl(meta.releaseUrl);
    if (releaseUrl) {
      for (const el of document.querySelectorAll('[data-cp-release-link]')) {
        el.href = releaseUrl;
      }
    }

    const dmgUrl = safeRepoUrl(meta.dmgUrl);
    if (dmgUrl) {
      for (const el of document.querySelectorAll('[data-cp-dmg-link]')) {
        el.href = dmgUrl;
      }
    }

    const shaUrl = safeRepoUrl(meta.shaUrl);
    if (shaUrl) {
      for (const el of document.querySelectorAll('[data-cp-sha-link]')) {
        el.href = shaUrl;
      }
    }
  }

  async function syncCurrentVersion() {
    // Try live latest GitHub release first so local preview and deployed Pages stay current
    // without hardcoding versions in HTML; fall back to deploy-time ./version.json if offline.
    try {
      const res = await fetch(`https://api.github.com/repos/${REPO}/releases/latest`, {
        headers: { Accept: 'application/vnd.github+json' },
      });
      if (res.ok) {
        const rel = await res.json();
        const tag = typeof rel.tag_name === 'string' ? rel.tag_name : '';
        if (tag) {
          const assets = Array.isArray(rel.assets) ? rel.assets : [];
          const dmg = assets.find((a) => typeof a.name === 'string' && a.name.endsWith('.dmg'));
          const sha = assets.find((a) => a.name === 'SHA256SUMS.txt');
          applyReleaseMetadata({
            version: tag.replace(/^v/, ''),
            tag,
            unsigned: dmg ? dmg.name.includes('unsigned') : true,
            releaseUrl: rel.html_url,
            dmgUrl: dmg ? dmg.browser_download_url : rel.html_url,
            shaUrl: sha ? sha.browser_download_url : undefined,
          });
          return;
        }
      }
    } catch {
      // Offline or rate-limited: fall back to deploy-time version.json below.
    }

    const stamped = document.querySelector('meta[name="cp-version"]')?.getAttribute('content');
    if (stamped) return;

    try {
      const res = await fetch('./version.json');
      if (res.ok) {
        applyReleaseMetadata(await res.json());
      }
    } catch {
      // Keep clean /releases/latest HTML defaults when neither endpoint is reachable.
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
