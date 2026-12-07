# Sandbox: code exec for LibreChat agents

A small MCP server, `sandbox-mcp`, that gives LibreChat agents a shell in a
Docker container, plus a small web page inside the chat where the user, never
the model, picks the container's Docker volumes and resource limits.

- The model calls `bash(command, image)`. Each chat has its own container; the
  directory `/work` inside it is a per-chat volume and the working directory.
- Mounts and limits are set per chat and live only in Docker: the chat's
  container is the single source of truth.
- sandbox-mcp learns user and chat from HTTP headers that LibreChat sets. The
  model and the page never pass them as tool arguments, so they cannot fake
  them.

## Background

### MCP Apps

An MCP extension that lets a tool return a small HTML page. A tool declares
`_meta.ui.resourceUri = "ui://…"`; when the model calls it, LibreChat fetches
that HTML from the MCP server and shows it in an iframe below the tool call.
LibreChat has no other place for these pages: it offers only the `inline`
display mode (`client/src/hooks/MCP/useAppBridge.ts:282`).

The page talks to LibreChat through `postMessage` (JSON-RPC messages defined by
the spec, implemented by `@modelcontextprotocol/ext-apps`). LibreChat handles
these page requests (`useAppBridge.ts:371-440`):

- call a tool of the same MCP server (`app.callServerTool`). LibreChat asks the
  user to confirm every such call, showing tool name and arguments
  (`useAppBridge.ts:391`);
- read and list resources of the same server;
- open a link;
- send a chat message as the user.

The page receives the result of the tool call that rendered it without any
request, so showing data needs no confirmation.

LibreChat does **not** handle `ui/update-model-context`. In the spec, a page
sends this to set text that the host adds to the model's context on the next
user message, replacing the page's previous update. The ext-apps library
provides the handler slot (`AppBridge.onupdatemodelcontext`); LibreChat leaves
it unset.

A tool with `_meta.ui.visibility = ["app"]` can be called only by the page;
LibreChat removes it from the model's tool list (`isToolHiddenFromModel`,
`packages/api/src/mcp/apps.ts:87`).

LibreChat serves these pages from a separate origin (`mcpAppSandbox.url` in
`librechat.yaml`), so page code cannot read the chat's cookies.
`MCP_SANDBOX_FRAME_ANCESTORS` lists the chat origins allowed to embed that
origin (CSP `frame-ancestors`, `packages/api/src/mcp/sandbox.ts:71`); without
it the pages do not load.

### Placeholders in MCP server headers

For MCP servers defined in `librechat.yaml`, LibreChat replaces placeholders in
`url` and `headers` on every connection:

- `{{LIBRECHAT_USER_ID}}`: the signed-in user.
- `{{LIBRECHAT_BODY_CONVERSATIONID}}`: the chat, taken from the chat request
  that triggered the tool call.
- `{{LIBRECHAT_AGENT_ID}}`: the agent that owns the tool, set per tool by the
  server (`withMCPAgentContext`, `packages/api/src/mcp/request.ts:10`).
- `${ENV}`: an environment variable of the LibreChat container.

A server whose headers use `{{LIBRECHAT_BODY_*}}` gets a new connection per
chat request, closed after the request (`getMCPRequestScope`,
`packages/api/src/mcp/utils.ts:406`), because its headers differ per request.

### The gap: page calls have no chat

LibreChat builds every request's headers from the same per-server config.
Requests from the page (loading its HTML via `/api/mcp/resources/read`, tool
calls via `POST /api/mcp/app-tool-call`) come from the browser, not from a chat
message, so LibreChat has no conversation ID to fill in. Upstream refuses all
page requests to a server whose config contains any `{{LIBRECHAT_BODY_*}}`
placeholder, judged from the config alone (`getAppServerConfig` in
`packages/api/src/mcp/MCPManager.ts`, added with MCP Apps support in
`7b27e7941`, no stated reason).

sandbox-mcp needs `X-Chat-Id: {{LIBRECHAT_BODY_CONVERSATIONID}}` because the
model's `tools/call` carries only the tool name and arguments
(`MCPManager.ts:2041`). With the placeholder the settings page cannot load;
without it no request ever carries the chat ID. The page's resource URI is
fixed per tool in `tools/list` (`getResourceMeta`, `MCPManager.ts:1490`), so
it cannot carry the chat ID either.

### serverBinding

When a model tool call returns a page, LibreChat computes
`v1.<HMAC-SHA256>` over user ID, tenant, MCP server name, server URL and a
config version, keyed from `JWT_SECRET`
(`packages/api/src/mcp/apps/binding.ts`, created at
`packages/api/src/mcp/MCPManager.ts:2272`). It stores this string with the page
in the chat message and gives it to the browser. Every page tool call sends it
back; LibreChat recomputes it and rejects the call on mismatch
(`MCPManager.ts:2632`). This stops a page from reaching another server,
another user's connection, or a server whose config changed since. The string
holds only the signature, and the browser cannot forge it.

It is the only value that travels from the model's tool call to the page's tool
calls unchanged.

### Docker labels

Key-value metadata on containers and volumes, set at creation and immutable
afterwards. Changing a container's mounts or limits means recreating it anyway,
so the container's own config (mounts, image, `HostConfig` limits) can hold all
per-chat state.

## Part 1: LibreChat fork, page calls keep their chat

Chosen over sending the header blank on page calls (the page would pass the
chat ID as an argument) and over one sandbox per user (no fork change).

The binding also carries the model call's request context, covered by the
signature:

```ts
// packages/api/src/mcp/apps/binding.ts
interface MCPAppBindingContext {
  conversationId?: string;
  parentMessageId?: string;
  messageId?: string;
  agentId?: string;
}

interface MCPAppBindingCodec {
  create(subject: MCPAppBindingSubject, context?: MCPAppBindingContext): string;
  // signed context if the binding matches user, server and config; else null
  open(binding: string, subject: MCPAppBindingSubject): MCPAppBindingContext | null;
}

// v1.<hmac>                                  old format, still accepted, no context
// v2.<base64url(JSON context)>.<hmac(subject + context)>
```

- When creating the binding, `callTool` passes the conversation, message and
  agent IDs of the current call. sandbox-mcp only needs the conversation; the
  others keep every `{{LIBRECHAT_BODY_*}}` and `{{LIBRECHAT_AGENT_ID}}`
  placeholder working for other servers.
- `app-tool-call`, `resources/read` and `resources/list` call `open` instead of
  `verify` and use the returned IDs to fill the placeholders, with a
  connection closed after the call.
- The browser sends nothing new. The context is readable in the browser but
  any change breaks the signature.
- The upstream refusal moves after `open` and only rejects when a placeholder's
  field is missing from the signed context.

Acceptance:

- An echo MCP server, which only logs headers, receives the same `X-Chat-Id`
  and `X-Agent-Id` from a page call as from the model call that rendered the
  page.
- A modified context or another user's binding is rejected before the MCP
  server is contacted.
- Pages in old messages (v1) keep working for servers without
  `{{LIBRECHAT_BODY_*}}` headers.

## Part 1b: LibreChat fork, `ui/update-model-context`

- Client: `bridge.onupdatemodelcontext` stores the update's text content per
  conversation and MCP server, latest wins; interactive views only.
- On the next user message the client sends the stored texts in the request
  body and clears them.
- Server: accepts text only, capped at `mcpAppSandbox.maxActionPreviewChars`,
  and adds it to that turn as context labeled with the MCP server name.

- The text is saved with the user message, so reloads, regenerated replies and
  later turns keep it, and is shown as a collapsed note under that message.

## Part 2: sandbox-mcp

### LibreChat config

```yaml
mcpSettings:
  apps: true            # enables MCP Apps
mcpServers:
  sandbox:
    type: streamable-http
    url: http://sandbox-mcp:8000/mcp
    headers:
      Authorization: "Bearer ${SANDBOX_MCP_TOKEN}"
      X-User-Id: "{{LIBRECHAT_USER_ID}}"
      X-Chat-Id: "{{LIBRECHAT_BODY_CONVERSATIONID}}"
```

### Who can call it

The `X-*-Id` headers are only as trustworthy as whoever sends them, so only
LibreChat may reach sandbox-mcp:

- Requests without the bearer token get 401 before any header is read. Only
  LibreChat has the token.
- sandbox-mcp shares a Docker network with LibreChat only, and Caddy has no
  route to it.
- Sandbox containers run on a separate Docker daemon (dind: Docker running
  inside a container, as in the Obot stack). That daemon is not on
  sandbox-mcp's network; sandbox-mcp controls it through its Unix socket on a
  shared volume. Code in a sandbox therefore has no network path to
  sandbox-mcp.

### Tools

```python
# model; all return plain text, no structuredContent
def bash(command: str, image: str | None = None, timeout_s: int = 120) -> str

# model; Claude Code's Read/Write/Edit semantics, relative paths inside /work
def read_file(path: str, offset: int = 1, limit: int = 2000) -> str
def write_file(path: str, content: str) -> str
def edit_file(path: str, old_string: str, new_string: str, replace_all: bool = False) -> str

# model; renders the settings page (_meta.ui.resourceUri = "ui://sandbox/settings")
def display_sandbox() -> CallToolResult

# page only (_meta.ui.visibility = ["app"])
def configure_sandbox(mounts: list[Mount], limits: Limits) -> CallToolResult
def create_volume(name: str) -> CallToolResult
def delete_volume(name: str) -> CallToolResult

class Mount:
    volume: str           # Docker volume name
    path: str             # absolute path in the container, outside /work
    readonly: bool = True

class Limits:
    cpus: float
    memory_mib: int
```

`display_sandbox` was `display_mounts`; renamed because the page now covers
limits too.

`display_sandbox`, `configure_sandbox`, `create_volume` and `delete_volume`
return the chat's
current mounts, limits and the volumes the user may mount as
`structuredContent` for the page, read from the container. The model's text
content is one line ("Sandbox settings shown to the user"). After a successful
save, the page sends the new mounts and memory limit (not CPUs) to the model
with `ui/update-model-context` (Part 1b).

`bash`:

- Runs `sh -c <command>` in `/work`.
- Returns stdout and stderr interleaved (last 32 KiB) as plain text, ending in
  a status line: `[exit 0]`, `[exit 1, output truncated to last 32 KiB]` or
  `[timed out after 120s]`. Plain text, because a JSON result escapes every
  newline and quote (~16% more tokens on a 400-line `cat -n`).
- `image` defaults to the container's current image, else
  `SANDBOX_DEFAULT_IMAGE`. Changing it recreates the container with the same
  mounts and limits; `/work` stays.
- `timeout_s` is capped at `SANDBOX_MAX_TIMEOUT`; pulling the image does not
  count.
- The command runs under `setsid`, which puts it and its children in one
  process group. On timeout, a second exec runs `kill -KILL -<group id>`; if
  that fails, the container is restarted.

File tools use Docker's file-copy API (`get_archive`/`put_archive`), not a
shell, so content needs no quoting. `read_file` returns numbered lines and
rejects directories, non-UTF-8 files and files over 10 MiB. `write_file`
creates parent directories; edits keep the file mode. `edit_file` requires
`old_string` to occur exactly once unless `replace_all`. Search/replace was
chosen over line ranges, diffs and line-hash anchors: best evidence for large
models (Diff-XYZ, arXiv 2510.12487) and what current models are trained on.

`configure_sandbox` applies limit-only changes to the running container
(`docker update`). Mount changes create a new container, unstarted; the next
`bash` starts it. Commands still running in the old container finish there,
then it is removed. Running commands are never killed by a save; `/work` stays. Limits have no server maximum:
the user sets them. If Docker rejects the settings (e.g. more CPUs than the
host has), the previous container settings are restored and the error is shown.

Tool errors (MCP `isError: true`, text the model or page sees):

| Case | Tool |
|---|---|
| no `X-Chat-Id` | all |
| volume not labeled for this user | configure_sandbox |
| relative or duplicate path, or inside `/work` | configure_sandbox |
| limit not above 0, or rejected by Docker | configure_sandbox |
| volume name invalid or already taken | create_volume |
| volume not labeled for this user, or mounted by a sandbox | delete_volume |
| image pull fails or exceeds `SANDBOX_PULL_TIMEOUT` | bash |
| image without `sh` | bash |

### Containers

- Name key `k = sha256(user_id + "/" + chat_id)[:16]`. LibreChat conversation
  IDs are unique only per user (`packages/data-schemas/src/schema/convo.ts:440`),
  so the user is part of the key.
- Container `sbx-<k>` running `sleep infinity` with `--init` (a tiny init that
  reaps zombie processes); commands run via `docker exec`. Volume
  `sbx-work-<k>` at `/work`.
- Labels on both: `sandbox.managed-by=sandbox-mcp`, `sandbox.user`,
  `sandbox.chat`. Mounts, image and limits are read back from the container
  itself.
- One container change at a time per chat (in-process lock). Commands run
  outside the lock, so several can run in parallel.
- Replacing a container (mount or image change) renames the old one
  `sbx-<k>-old-<id>`; it is removed when its last command ends, or by the idle
  loop if sandbox-mcp restarted meanwhile.
- Idle stop: sandbox-mcp records each chat's last `bash` in memory; every
  minute it stops containers unused for `SANDBOX_IDLE_MINUTES`. After a
  sandbox-mcp restart the idle clock starts over.
- Security options apply to all containers and are set by env: default
  seccomp, `no-new-privileges`, not privileged.

### Mountable volumes

Docker volumes on the sandbox daemon with the label
`sandbox.user=<LibreChat user ID>`. The user creates them on the page
(`create_volume`, which adds the label) or by hand, and delete them there
(`delete_volume`), which refuses volumes any of their sandboxes still mounts. The page shows the user ID for the manual case.

### Settings page

`settings.html`, served at `ui://sandbox/settings` with
`apps.add_html_resource` (the Python SDK's helper that serves HTML as an MCP
App page). Mounts list, add row (path prefilled as `/mnt/<volume>`), CPU and
memory fields (memory as text like `512M` or `2G`), and Save. Adding a mount
or changing a mount's volume opens one volume picker: a field that filters the
user's volumes (at most 5 shown), offers to create the typed name, and has a
Delete button per volume that needs a second click.
Invalid fields get a red underline and helper text; Save stays disabled while
any field is invalid. Follows LibreChat's
theme from the host context (light/dark). The JS class that implements the
page side of MCP Apps (`App` from `@modelcontextprotocol/ext-apps`) is copied
into the HTML at build time, so the page loads nothing from the network.

The page's design is shown for approval before it is implemented.

### Server

- Python 3.12 with the official `mcp` SDK 2.3: `MCPServer` and its `Apps`
  extension, which provides `@apps.tool(resource_uri=…, visibility=…)`.
  Tool functions read request headers from `ctx.headers`.
- Transport: Streamable HTTP (MCP over plain HTTP POST) with
  `stateless_http=True`, because LibreChat opens a new connection per chat
  request and keeps no session. `TransportSecuritySettings(allowed_hosts=["sandbox-mcp:8000"])`
  is required: by default the SDK accepts only `localhost` in the `Host`
  header and answers others with 421.
- Docker through the `docker` Python SDK. No database.

| Env | Default |
|---|---|
| `SANDBOX_MCP_TOKEN` | required |
| `DOCKER_HOST` | `unix:///var/run/docker.sock` |
| `SANDBOX_DEFAULT_IMAGE` | `debian:stable` |
| `SANDBOX_DEFAULT_CPUS` | `2` |
| `SANDBOX_DEFAULT_MEMORY_MIB` | `2048` |
| `SANDBOX_PIDS` (fixed process limit, not on the page) | `4096` |
| `SANDBOX_SECCOMP` | `default` |
| `SANDBOX_NO_NEW_PRIVILEGES` | `true` |
| `SANDBOX_IDLE_MINUTES` | `30` |
| `SANDBOX_MAX_TIMEOUT` | `600` |
| `SANDBOX_PULL_TIMEOUT` | `300` |
| `SANDBOX_LISTEN` | `0.0.0.0:8000` |

```
~/projects/sandbox-mcp (jj)
src/sandbox_mcp/__main__.py    config, token check, HTTP server
src/sandbox_mcp/server.py      tools, header parsing, errors
src/sandbox_mcp/containers.py  create/recreate, exec, timeout, idle stop, per-chat locks
src/sandbox_mcp/settings.html  settings page
Dockerfile
justfile
.github/workflows/image.yaml   builds and pushes the image on main
```

Acceptance:

- Two chats get separate containers and `/work`; the same chat ID under two
  users gets two containers.
- A second `bash` in a chat sees files from the first.
- Changing `image` keeps `/work`, mounts and limits.
- The model's tool list contains `bash` and `display_sandbox`, not
  `configure_sandbox`, `create_volume` or `delete_volume`.
- After saving a labeled volume on the page, the next `bash` sees it at its
  path, read-only when chosen. Unlabeled volumes and other users' volumes are
  rejected.
- Limits set on the page show in `docker inspect`; values Docker rejects leave
  the previous sandbox running.
- After a timeout no process from the command is left.
- A sandbox container cannot connect to sandbox-mcp.

## Part 3: doco-cd

Shown hunk by hunk in lockstep: new stack `sandbox` (sandbox-mcp, dind,
networks, token secret) and the LibreChat changes (config, page origin,
`MCP_SANDBOX_FRAME_ANCESTORS`, fork image).

## Modes

Planslop for Parts 1, 1b and 2; lockstep for Part 3.

## Order

1. Part 1, checked with the echo server.
2. Part 1b, after its design is agreed.
3. Part 2 commits, atomic rather than replayed steps: the server with page and
   Dockerfile; just recipes; CI.
4. Part 3, then a test as the `clanker` user.

## Not included

Snapshots of container images, deleting `/work` of deleted chats, removing
unused images, more than one sandbox daemon.

## Open

- Network: LAN egress is limited in OpenWrt, not in the sandbox daemon.
  Sandbox traffic leaves as the VM (`10.30.0.11`, zone `untrusted`), so it
  shares the VM's exceptions: the Mac's TEI (`10.20.0.9:3000`) and the VM's
  own published ports (Caddy's sites stay behind `vpn-only`).
- Limits: the rootless sandbox daemon has no systemd, so Docker ignores the
  per-chat CPU and memory limits (the deployed sandbox shows `memory.max max`).
  Deferred; the host is a VM. Options: one cap on the `docker` container and
  no per-chat limit fields, or rootful privileged dind.
