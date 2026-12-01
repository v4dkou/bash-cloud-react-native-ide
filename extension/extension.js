const { createHash } = require('node:crypto');
const { readFileSync } = require('node:fs');
const vscode = require('vscode');

const platforms = [
  ['ios', 'iOS simulator', /^ios-(?:prod|dev|mac|scw|misc)-[0-9]+\.run\.cloud$/],
  ['android', 'Android emulator', /^android-(?:prod|dev)-[0-9]+\.run\.cloud$/],
];

const styles = `
  html { height: 100%; }
  body { margin: 0; padding: 12px; min-height: 100%; box-sizing: border-box; }
  main { display: flex; flex-wrap: wrap; gap: 12px; min-height: calc(100vh - 24px); }
  section { display: flex; flex: 1 1 210px; flex-direction: column; min-width: 0; }
  h1 { font-size: 14px; margin: 0 0 8px; }
  iframe { flex: 1; width: 100%; min-height: 420px; border: 0; }
`;
const styleHash = createHash('sha256').update(styles).digest('base64');

function readPreviews() {
  const filename = process.env.RUNCLOUD_SIMULATORS_FILE;
  if (!filename) return [];

  let manifest;
  try {
    manifest = JSON.parse(readFileSync(filename, 'utf8'));
  } catch {
    return [];
  }
  if (!manifest || typeof manifest !== 'object' || Array.isArray(manifest)) return [];

  return platforms
    .filter(([platform]) => Object.hasOwn(manifest, platform))
    .map(([platform, label, host]) => ({
      label,
      url: embedUrl(manifest[platform], host),
    }));
}

function embedUrl(value, host) {
  if (typeof value !== 'string') return undefined;

  let url;
  try {
    url = new URL(value);
  } catch {
    return undefined;
  }
  if (url.protocol !== 'https:' || url.username || url.password || url.port || !host.test(url.hostname)) {
    return undefined;
  }

  url.searchParams.set('embed', '1');
  return url;
}

function escapeAttribute(value) {
  return value.replaceAll('&', '&amp;').replaceAll('"', '&quot;')
    .replaceAll('<', '&lt;').replaceAll('>', '&gt;');
}

function render(previews) {
  const origins = [...new Set(previews.flatMap(({ url }) => url ? [url.origin] : []))];
  const frames = origins.length ? origins.join(' ') : "'none'";
  const devices = previews.map(({ label, url }) => `
    <section>
      <h1>${label}</h1>
      ${url ? `<iframe title="${label}" src="${escapeAttribute(url.href)}"
        sandbox="allow-scripts allow-same-origin" allow="autoplay" referrerpolicy="no-referrer"></iframe>`
      : '<p>Preview unavailable. Check the setup output and restart the cloud workspace if needed.</p>'}
    </section>`).join('');

  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta http-equiv="Content-Security-Policy" content="default-src 'none'; frame-src ${frames}; style-src 'sha256-${styleHash}'; base-uri 'none'; form-action 'none'">
  <title>run.cloud Simulators</title>
  <style>${styles}</style>
</head>
<body>
  <main>${devices || '<p>No simulator previews are available. Run cloud-ide up both --editor to start the workspace.</p>'}</main>
</body>
</html>`;
}

function activate(context) {
  let panel;
  context.subscriptions.push(vscode.commands.registerCommand('runcloud.showSimulators', () => {
    if (panel) {
      panel.reveal();
    } else {
      panel = vscode.window.createWebviewPanel(
        'runcloud.simulators',
        'Run Cloud Simulators',
        vscode.ViewColumn.Beside,
        {
          // The iframe viewer needs scripts. The parent document's CSP disallows them.
          enableScripts: true,
          localResourceRoots: [],
        },
      );
      panel.onDidDispose(() => { panel = undefined; });
    }
    panel.webview.html = render(readPreviews());
  }));
}

module.exports = { activate };
