import { createHash } from 'node:crypto';

const DASHBOARD_SCRIPT = `
    const authForm = document.getElementById('authForm');
    const keyInput = document.getElementById('adminKey');
    const loadBtn = document.getElementById('loadBtn');
    const refreshBtn = document.getElementById('refreshBtn');
    const logoutBtn = document.getElementById('logoutBtn');
    const authError = document.getElementById('authError');
    const dashboard = document.getElementById('dashboard');

    let currentKey = sessionStorage.getItem('analytics_admin_key') || '';
    if (currentKey) {
      keyInput.value = currentKey;
      fetchAnalytics(currentKey);
    }

    authForm.addEventListener('submit', (e) => {
      e.preventDefault();
      currentKey = keyInput.value.trim();
      fetchAnalytics(currentKey);
    });
    refreshBtn.addEventListener('click', () => fetchAnalytics(currentKey));
    logoutBtn.addEventListener('click', () => clearSession(''));

    function clearSession(message) {
      sessionStorage.removeItem('analytics_admin_key');
      currentKey = '';
      keyInput.value = '';
      dashboard.classList.add('hidden');
      refreshBtn.classList.add('hidden');
      logoutBtn.classList.add('hidden');
      if (message) {
        authError.textContent = message;
        authError.classList.remove('hidden');
      } else {
        authError.classList.add('hidden');
      }
    }

    function setLoading(loading) {
      loadBtn.disabled = loading;
      refreshBtn.disabled = loading;
      loadBtn.textContent = loading ? 'Loading...' : 'Load Analytics';
      refreshBtn.textContent = loading ? 'Refreshing...' : 'Refresh';
    }

    function esc(s) {
      return String(s ?? '').replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    }

    async function fetchAnalytics(key) {
      authError.classList.add('hidden');
      if (!key) {
        authError.textContent = 'Please enter your admin dashboard key.';
        authError.classList.remove('hidden');
        return;
      }
      setLoading(true);
      try {
        const headers = { Authorization: 'Bearer ' + key };
        const [summaryRes, devicesRes] = await Promise.all([
          fetch('/v1/analytics/summary', { headers }),
          fetch('/v1/analytics/devices?limit=25', { headers }),
        ]);

        if (summaryRes.status === 401 || devicesRes.status === 401) {
          clearSession('Unauthorized: check ADMIN_DASHBOARD_KEY.');
          return;
        }
        if (summaryRes.status === 429 || devicesRes.status === 429) {
          const retry = summaryRes.headers.get('retry-after') || devicesRes.headers.get('retry-after') || '60';
          throw new Error('Rate limited. Please wait ' + retry + 's before retrying.');
        }
        if (!summaryRes.ok) {
          throw new Error('HTTP ' + summaryRes.status);
        }

        const data = await summaryRes.json();
        const devicesPayload = devicesRes.ok ? await devicesRes.json() : { devices: [] };
        sessionStorage.setItem('analytics_admin_key', key);
        render(data, devicesPayload.devices || []);
        dashboard.classList.remove('hidden');
        refreshBtn.classList.remove('hidden');
        logoutBtn.classList.remove('hidden');
      } catch (err) {
        authError.textContent = err.message;
        authError.classList.remove('hidden');
      } finally {
        setLoading(false);
      }
    }

    function render(data, devices) {
      const t = data.totals;
      const kpis = [
        ['Total Unique Devices', t.total_unique_devices, 'By device_record_id'],
        ['New Today / 7d / 30d', t.new_unique_devices_today + ' / ' + t.new_unique_devices_7d + ' / ' + t.new_unique_devices_30d, 'First-seen unique devices'],
        ['DAD (Daily Active)', t.daily_active_devices, 'Active today UTC'],
        ['WAD (Weekly Active)', t.weekly_active_devices, 'Last 7 days UTC'],
        ['MAD (Monthly Active)', t.monthly_active_devices, 'Last 30 days UTC'],
        ['Total Installations', t.total_installations, 'Individual app installs'],
        ['Reinstallations', t.reinstallations, 'New install on known device'],
        ['Returning Devices', t.returning_devices, 'Active on 2+ distinct days'],
        ['Identifier Resets', t.identifier_resets, 'Reported App Set ID resets'],
        ['Data Clear Recoveries', t.data_clear_recoveries || 0, 'Recovered after data clear'],
      ];
      document.getElementById('kpiGrid').innerHTML = kpis.map(([l, v, s]) =>
        '<div class="card" style="margin:0;"><div class="kpi-label">' + esc(l) +
        '</div><div class="kpi-value">' + esc(v) +
        '</div><div class="kpi-sub">' + esc(s) + '</div></div>'
      ).join('');

      const series = data.daily_series || [];
      const maxVal = Math.max(1, ...series.map((d) => Math.max(d.active_devices, d.new_devices)));
      const svg = document.getElementById('chart');
      const bw = 700 / Math.max(1, series.length);
      svg.innerHTML = series.map((d, i) => {
        const ah = (d.active_devices / maxVal) * 140;
        const nh = (d.new_devices / maxVal) * 140;
        const x = i * bw;
        const label = esc(d.date.slice(5));
        const tip = esc(d.date + ': ' + d.active_devices + ' active, ' + d.new_devices + ' new');
        return '<g><title>' + tip + '</title>' +
               '<rect x="' + (x + 6) + '" y="' + (158 - ah) + '" width="' + Math.max(4, bw * 0.42) + '" height="' + ah + '" rx="4" fill="#6e56cf" />' +
               '<rect x="' + (x + 6 + bw * 0.45) + '" y="' + (158 - nh) + '" width="' + Math.max(4, bw * 0.32) + '" height="' + nh + '" rx="4" fill="#fecb53" stroke="#1f1a2e" stroke-width="1" />' +
               '<text x="' + (x + bw / 2) + '" y="176" font-size="10" text-anchor="middle" fill="#5c5470">' + label + '</text></g>';
      }).join('');

      const sections = [
        ['App Versions', data.distributions.app_versions],
        ['Device Models', data.distributions.device_models],
        ['Android Versions', data.distributions.android_versions],
        ['Distribution Channels', data.distributions.distribution_channels],
        ['Identity Sources', data.distributions.identity_sources],
        ['Integrity Status', data.distributions.integrity_statuses],
      ];
      document.getElementById('distGrid').innerHTML = sections.map(([title, rows]) => {
        const maxR = Math.max(1, ...(rows || []).map((r) => r.devices));
        const body = (rows || []).length
          ? rows.map((r) =>
              '<tr><td>' + esc(r.label) +
              '<div class="bar-track"><div class="bar-fill" style="width:' + Math.round((r.devices / maxR) * 100) + '%"></div></div>' +
              '</td><td style="text-align:right;font-weight:800;">' + esc(r.devices) + '</td></tr>'
            ).join('')
          : '<tr><td colspan="2" style="color:#5c5470;">No data yet</td></tr>';
        return '<div class="card"><div class="kpi-label" style="margin-bottom:8px;">' + esc(title) +
          '</div><table><thead><tr><th>Value</th><th style="text-align:right;">Devices</th></tr></thead><tbody>' +
          body + '</tbody></table></div>';
      }).join('');

      const devicesBody = devices.length
        ? devices.map((d) =>
            '<tr>' +
            '<td>' + esc(d.device_model) + '</td>' +
            '<td>' + esc(d.app_version) + '</td>' +
            '<td>' + esc(d.android_version) + '</td>' +
            '<td>' + esc(d.distribution_channel) + '</td>' +
            '<td>' + esc(d.identity_source) + '</td>' +
            '<td>' + esc(d.integrity_status) + '</td>' +
            '<td style="text-align:right;">' + esc(d.installation_count) + '</td>' +
            '<td style="text-align:right;">' + esc(d.reset_count) + '</td>' +
            '<td>' + esc(String(d.last_seen || '').slice(0, 16).replace('T', ' ')) + '</td>' +
            '</tr>'
          ).join('')
        : '<tr><td colspan="9" style="color:#5c5470;">No devices yet</td></tr>';
      document.getElementById('devicesBody').innerHTML = devicesBody;

      document.getElementById('privacyNote').textContent = data.privacy_note + ' (Updated ' + data.generated_at + ')';
    }
`;

const SCRIPT_HASH = createHash('sha256').update(DASHBOARD_SCRIPT, 'utf8').digest('base64');

export const DASHBOARD_CSP = [
  "default-src 'none'",
  `script-src 'sha256-${SCRIPT_HASH}'`,
  "style-src 'unsafe-inline'",
  "connect-src 'self'",
  "img-src 'self' data:",
  "base-uri 'none'",
  "form-action 'none'",
  "frame-ancestors 'none'",
].join('; ');

export function renderDashboardHtml() {
  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>Imposter Party · Privacy-Safe Device Analytics</title>
  <style>
    :root {
      --bg: #fff8e7;
      --card: #ffffff;
      --ink: #1f1a2e;
      --muted: #5c5470;
      --purple: #6e56cf;
      --mint: #16a34a;
      --yellow: #fecb53;
      --sky: #bae6fd;
      --border: #1f1a2e;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif;
      background: var(--bg);
      color: var(--ink);
    }
    header {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      padding: 18px 24px;
      background: var(--yellow);
      border-bottom: 3px solid var(--border);
    }
    header h1 { margin: 0; font-size: 20px; font-weight: 900; }
    header .sub { font-size: 12px; font-weight: 700; color: var(--ink); opacity: 0.85; }
    .header-actions { display: flex; gap: 8px; flex-wrap: wrap; }
    .container { max-width: 1120px; margin: 0 auto; padding: 20px; }
    .card {
      background: var(--card);
      border: 2.5px solid var(--border);
      border-radius: 18px;
      box-shadow: 0 4px 0 var(--border);
      padding: 16px;
      margin-bottom: 16px;
    }
    .auth-row { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
    input[type="password"] {
      flex: 1;
      min-width: 220px;
      padding: 10px 12px;
      border: 2px solid var(--border);
      border-radius: 12px;
      font-size: 14px;
    }
    button {
      background: var(--purple);
      color: #fff;
      border: 2px solid var(--border);
      border-radius: 12px;
      padding: 10px 16px;
      font-weight: 800;
      cursor: pointer;
    }
    button.secondary { background: #fff; color: var(--ink); }
    button:hover:not(:disabled) { opacity: 0.92; }
    button:disabled { opacity: 0.6; cursor: wait; }
    .grid {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(175px, 1fr));
      gap: 14px;
      margin-bottom: 16px;
    }
    .kpi-label { font-size: 11px; font-weight: 800; letter-spacing: 0.06em; color: var(--muted); text-transform: uppercase; display: block; }
    .kpi-value { font-size: 30px; font-weight: 900; margin-top: 6px; }
    .kpi-sub { font-size: 12px; color: var(--muted); margin-top: 2px; }
    .tables {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(280px, 1fr));
      gap: 14px;
    }
    .table-wrap { overflow-x: auto; }
    table { width: 100%; border-collapse: collapse; font-size: 13px; }
    th, td { text-align: left; padding: 7px 6px; border-bottom: 1px solid #e5e0f0; }
    th { font-size: 11px; text-transform: uppercase; color: var(--muted); white-space: nowrap; }
    .bar-track { background: #ede9fe; border-radius: 6px; height: 8px; overflow: hidden; margin-top: 4px; }
    .bar-fill { background: var(--purple); height: 100%; }
    .note { font-size: 12px; color: var(--muted); line-height: 1.5; }
    .error { color: #b91c1c; font-weight: 700; font-size: 13px; margin-top: 8px; }
    .hidden { display: none; }
    .chart-wrap { width: 100%; overflow-x: auto; }
    .chart { width: 100%; height: auto; max-height: 220px; display: block; }
    .legend { display: flex; gap: 16px; font-size: 12px; font-weight: 700; color: var(--muted); margin-bottom: 8px; }
    .swatch { display: inline-block; width: 12px; height: 12px; border-radius: 3px; vertical-align: -2px; margin-right: 5px; border: 1px solid var(--border); }
  </style>
</head>
<body>
  <header>
    <div>
      <h1>Imposter Party · Device Analytics</h1>
      <div class="sub">Accountless · Unique recognized devices (App Set ID HMAC) · Zero raw IDs exposed</div>
    </div>
    <div class="header-actions">
      <button id="refreshBtn" class="hidden" type="button">Refresh</button>
      <button id="logoutBtn" class="secondary hidden" type="button">Sign Out</button>
    </div>
  </header>

  <main class="container">
    <section id="authCard" class="card">
      <form id="authForm">
        <label for="adminKey" class="kpi-label" style="margin-bottom:8px;">Admin Access</label>
        <div class="auth-row">
          <input id="adminKey" type="password" placeholder="Enter ADMIN_DASHBOARD_KEY" autocomplete="off" />
          <button id="loadBtn" type="submit">Load Analytics</button>
        </div>
      </form>
      <div id="authError" class="error hidden" aria-live="polite"></div>
    </section>

    <section id="dashboard" class="hidden">
      <div class="grid" id="kpiGrid"></div>

      <div class="card">
        <div class="kpi-label" style="margin-bottom:6px;">14-Day Active Devices (DAD) &amp; New Devices (UTC)</div>
        <div class="legend">
          <span><span class="swatch" style="background:#6e56cf;"></span>Active Devices</span>
          <span><span class="swatch" style="background:#fecb53;"></span>New Devices</span>
        </div>
        <div class="chart-wrap">
          <svg id="chart" class="chart" viewBox="0 0 700 185" role="img" aria-label="14-day active and new devices chart"></svg>
        </div>
      </div>

      <div class="tables" id="distGrid"></div>

      <div class="card">
        <div class="kpi-label" style="margin-bottom:8px;">Recent Anonymized Devices (Max 25)</div>
        <div class="table-wrap">
          <table>
            <thead>
              <tr>
                <th>Model</th>
                <th>App</th>
                <th>Android</th>
                <th>Channel</th>
                <th>Source</th>
                <th>Integrity</th>
                <th style="text-align:right;">Installs</th>
                <th style="text-align:right;">Resets</th>
                <th>Last Seen (UTC)</th>
              </tr>
            </thead>
            <tbody id="devicesBody"></tbody>
          </table>
        </div>
      </div>

      <div class="card note" id="privacyNote"></div>
    </section>
  </main>

  <script>${DASHBOARD_SCRIPT}</script>
</body>
</html>`;
}
