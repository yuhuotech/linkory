'use strict';
// Progressive enhancement: every download works via Releases without JavaScript/API.
const themes = document.querySelectorAll('[data-theme]');
const preview = document.getElementById('desktop-preview');
themes.forEach(button => button.addEventListener('click', () => {
  const dark = button.dataset.theme === 'dark';
  preview.src = dark ? 'assets/chat-dark.png' : 'assets/chat-light.png';
  preview.alt = `连信桌面客户端${dark ? '深色' : '浅色'}主题：设备会话、消息和文件传输`;
  themes.forEach(item => item.setAttribute('aria-pressed', String(item === button)));
}));

const suffixes = {
  windows: 'windows-x64-setup.exe',
  macos: 'macos.dmg',
  linux: 'linux-amd64.deb',
  android: 'android.apk',
};
async function loadRelease() {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 6000);
  try {
    const response = await fetch('https://api.github.com/repos/yuhuotech/linkory/releases/latest', {
      signal: controller.signal, headers: { Accept: 'application/vnd.github+json' },
    });
    if (!response.ok) throw new Error('Release unavailable');
    const release = await response.json();
    if (release.draft || release.prerelease || !Array.isArray(release.assets) ||
        !/^v?\d+\.\d+\.\d+$/.test(release.tag_name)) throw new Error('Invalid release');
    const ver = release.tag_name.replace(/^v/, '');
    document.getElementById('release-label').textContent = `最新正式版 ${release.tag_name}`;
    document.querySelectorAll('[data-platform]').forEach(card => {
      const platform = card.dataset.platform;
      if (!Object.hasOwn(suffixes, platform)) return;
      const expectedName = `Linkory-${ver}-${suffixes[platform]}`;
      const asset = release.assets.find(item => item && item.name === expectedName);
      if (!asset || typeof asset.browser_download_url !== 'string') return;
      let url;
      try {
        url = new URL(asset.browser_download_url);
      } catch {
        return;
      }
      const expectedPath = `/yuhuotech/linkory/releases/download/${release.tag_name}/${expectedName}`;
      if (url.origin !== 'https://github.com' || url.username || url.password ||
          url.search || url.hash || url.pathname !== expectedPath) return;
      card.querySelector('.download-link').href = url.href;
    });
  } catch {
    document.getElementById('release-label').textContent = '选择平台，前往 GitHub Releases 下载';
  } finally { clearTimeout(timeout); }
}
loadRelease();
