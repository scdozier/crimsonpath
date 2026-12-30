import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { posix } from 'node:path';

// Validate local relative Markdown links across all tracked (and non-ignored working-tree) .md files.
const raw = execFileSync(
  'git',
  ['ls-files', '-z', '--cached', '--others', '--exclude-standard'],
  { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
);

const files = raw
  .split('\0')
  .filter((name) => name.length > 0 && !name.startsWith('.aorta_ref/') && !name.startsWith('qa/artifacts/'));

const known = new Set(files);
for (const name of files) {
  for (let dir = posix.dirname(name); dir !== '.'; dir = posix.dirname(dir)) {
    known.add(dir);
  }
}

const mdFiles = files.filter((f) => f.endsWith('.md')).sort();
let checkedFiles = 0;
let checkedLinks = 0;
let failures = 0;

for (const file of mdFiles) {
  if (!existsSync(file)) continue;
  checkedFiles += 1;
  // Strip fenced code blocks and inline code spans before scanning links.
  const source = readFileSync(file, 'utf8')
    .replace(/^```[\s\S]*?^```/gm, '')
    .replace(/`[^`\n]+`/g, '');

  for (const [, href] of source.matchAll(/(?:\]\(|(?:href|src)=")([^"\s)]+)/g)) {
    if (/^(?:[a-z][a-z0-9+.-]*:|#|mailto:)/i.test(href)) continue;
    const rawTarget = href.split(/[?#]/)[0];
    if (!rawTarget) continue;
    const target = decodeURIComponent(rawTarget);
    const resolved = posix.normalize(posix.join(posix.dirname(file), target)).replace(/\/$/, '');
    checkedLinks += 1;
    if (!known.has(resolved)) {
      console.error(`${file} references a missing or untracked path: ${href} (resolved: ${resolved})`);
      failures += 1;
    }
  }
}

if (failures > 0) {
  process.exitCode = 1;
} else {
  console.log(`check-links: OK (${checkedFiles} markdown files, ${checkedLinks} local links verified)`);
}
