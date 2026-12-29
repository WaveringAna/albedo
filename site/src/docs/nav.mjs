// The docs sidebar, in order. A page in docs/ or extensions/*/guide.md missing here fails the
// build, and test/checks/docs_drift.py reads the guide entries from this list.
import { posix } from 'node:path';

export const pages = [
  {
    file: 'docs/readme.md',
    out: 'index.html',
    group: 'guide',
    label: 'overview',
  },
  { file: 'docs/install.md', group: 'guide', label: 'install' },
  { file: 'docs/web.md', group: 'guide', label: 'web client' },
  { file: 'docs/mesh.md', group: 'guide', label: 'link computers' },
  {
    file: 'extensions/discord/guide.md',
    out: 'discord.html',
    group: 'guide',
    label: 'discord',
  },
  {
    file: 'extensions/macos_messages/guide.md',
    out: 'macos-messages.html',
    group: 'guide',
    label: 'macOS Messages',
  },
  {
    file: 'extensions/photon/guide.md',
    out: 'photon.html',
    group: 'guide',
    label: 'photon',
  },
  {
    file: 'extensions/webhooks/guide.md',
    out: 'webhooks.html',
    group: 'guide',
    label: 'webhooks',
  },
  { file: 'docs/skills.md', group: 'guide', label: 'skills & instructions' },
  {
    file: 'extensions/mcp/guide.md',
    out: 'mcp.html',
    group: 'guide',
    label: 'mcp servers',
  },
  {
    file: 'docs/agents-and-worktrees.md',
    group: 'guide',
    label: 'agents & worktrees',
  },
  {
    file: 'extensions/acp/guide.md',
    out: 'acp.html',
    group: 'guide',
    label: 'albedo as an acp client',
  },
  { file: 'docs/model-tools.md', group: 'guide', label: 'model tools' },
  {
    file: 'extensions/artifacts/guide.md',
    out: 'artifacts.html',
    group: 'guide',
    label: 'artifacts',
  },
  { file: 'docs/remote-kernels.md', group: 'guide', label: 'remote kernels' },
  {
    file: 'docs/tools-and-environments.md',
    group: 'guide',
    label: 'remote, colab & ui',
  },
  {
    file: 'docs/daemon-lifecycle.md',
    group: 'operate',
    label: 'daemon lifecycle',
  },
  { file: 'docs/metrics.md', group: 'operate', label: 'metrics' },
  { file: 'docs/home-manager.md', group: 'operate', label: 'home-manager' },
  {
    file: 'docs/extensions.md',
    group: 'contribute',
    label: 'write an extension',
  },
  {
    file: 'docs/extension-api.md',
    group: 'contribute',
    label: 'extension api',
  },
  { file: 'docs/client-api.md', group: 'api', label: 'client api' },
  {
    file: 'docs/http-api-workflows.md',
    group: 'api',
    label: 'http workflows',
  },
  { file: 'docs/http-api-design.md', group: 'api', label: 'http api design' },
  { file: 'docs/http-sessions.md', group: 'api', label: 'http sessions' },
  { file: 'docs/http-streams.md', group: 'api', label: 'http streams' },
  { file: 'docs/http-extensions.md', group: 'api', label: 'http extensions' },
  {
    file: 'docs/http-api-architecture.md',
    group: 'api',
    label: 'api architecture',
  },
  { file: 'docs/contributing-api.md', group: 'api', label: 'change the api' },
  { file: 'docs/api-client.gen.md', group: 'api', label: 'client reference' },
  {
    file: 'docs/api-extension.gen.md',
    group: 'api',
    label: 'extension reference',
  },
  {
    file: 'docs/api-internal-transfer.gen.md',
    group: 'api',
    label: 'transfer reference',
  },
  {
    file: 'docs/api-internal-companion.gen.md',
    group: 'api',
    label: 'companion reference',
  },
].map((page, position) => ({
  ...page,
  position,
  out: page.out ?? posix.basename(page.file).replace(/\.md$/, '.html'),
}));

export const reference = { label: 'api reference', out: 'api-reference.html' };

// Where the docs are served. The host answers /docs as well as /docs/, and a relative address
// resolves differently under each, so every address the pages carry starts here.
export const base = '/docs/';
export const address = (name) => (name === 'index.html' ? base : base + name);
