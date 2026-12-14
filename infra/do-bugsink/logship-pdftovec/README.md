# logship-pdftovec: pdf2vec prod logs → VictoriaLogs (tenant 3:3)

Lucas 2026-12-08: "yes add log shipping". It came out of the investigation into the live Gemini
402s. Agents could only read the app's journald over SSH, and the rule is to read live logs
through the `logs-prod` MCP instead.

pdf2vec prod (craftready.store) runs on the bugsink droplet, the same box as VictoriaLogs. This
shipper is therefore droplet infra (host-owned), not part of the pdftovec deploy, and pdftovec
deploys don't touch it.

## What ships

| `source` | from | fields |
|---|---|---|
| `app` | journald `pdf2vec.service` | structlog JSON → every key is a field (`event`, `level`, `job_id`, `status`, …); `_msg` = `event` |
| `uvicorn_access` | the same unit's access lines | `method`, `path`, `status` |
| `job` | `pdf2vec-{expire,watchdog,backup}.service` | as `app` |
| `systemd` | systemd's own lines about those units | start/stop/kill/OOM/timeout; `level` from journald priority |
| `caddy_access` | Caddy JSON log `/data/access-quietbookcut.log` (docker volume `bugsink_caddy_data`) | `method`, `uri`, `status`, `duration` (s), `size`, `vhost`, `bot` |

- Stream fields: `project=pdftovec`, `env=prod`, `source`.
- **Not shipped:** client IP or port, user agent, referer, request and response headers, TLS details.
- Emails, card numbers, `*token*` / `*key*` / `*secret*` / `*password*` values and auth headers
  are redacted in every field.
- Only new lines ship (`since_now`, `read_from: end`); nothing from before 2026-12-08 01:01 UTC.

## Install / update / remove (root on the droplet)

```sh
# from the host: copy this dir (without tests/) to the droplet
tar -C infra/do-bugsink/logship-pdftovec --exclude=tests -czf - . | ssh root@bugsink.proxiblue.com.au \
  'rm -rf /opt/pb-logship/src && mkdir -p /opt/pb-logship/src && tar -xzf - -C /opt/pb-logship/src'
# first install: the write token on stdin, never on a command line
grep -E '^LOGS_W_PDFTOVEC_PROD=' ~/.config/pb-logs/tokens.env | cut -d= -f2- | ssh root@bugsink.proxiblue.com.au \
  'read -r T; VL_INGEST_TOKEN="$T" bash /opt/pb-logship/src/install.sh'
# later updates (token kept): bash /opt/pb-logship/src/install.sh
# kill switch:                bash /opt/pb-logship/src/install.sh --remove
```

`install.sh`:
- installs the pinned Vector (`vector.pin`, SHA256-checked) and validates the config with the real
  binary before it switches anything;
- keeps the token in a 0600 env file;
- restarts only when something changed.

The unit `pb-logship` runs as root with only `CAP_DAC_READ_SEARCH`, `NoNewPrivileges`,
`MemoryMax=256M`.

## Read

- From a project container: the `logs-prod` MCP (fleet `profiles/python/mcp.json`) with
  `LOGS_READ_TOKEN_PROD=$LOGS_R_PDFTOVEC_PROD` in the project's `.ddev/config.yaml`
  `web_environment`.
- From the host: `curl` with `LOGS_R_PDFTOVEC_PROD` from `~/.config/pb-logs/tokens.env`.

These queries were checked against the live tenant on 2026-12-08:

```
job_id:"<uuid>" | sort by (_time) | fields _time, source, event, level, status, _msg
source:app (level:error or level:warning) | stats by (event) count() n
source:app event:~"pattern_decode|gemini" | sort by (_time desc) | limit 20
source:caddy_access status:>=500 | stats by (uri) count() n
source:caddy_access bot:false duration:>5 | fields _time, method, uri, status, duration | limit 20
source:systemd | fields _time, unit, level, _msg
```

## Tests

`bash tests/vector_test.sh` runs real-binary validation plus 9 embedded VRL tests.
`bash tests/install_test.sh` runs 25 checks with a stubbed `systemctl` and the real tarball.

## Gotchas found on the way

- systemd 250–257 (the droplet has 255) refuses journald `current_boot_only: false`.
  `vector validate --no-environment` does not catch it; only startup does.
- Vector 0.58 interpolates env vars into the sink URI only with
  `VECTOR_DANGEROUSLY_ALLOW_ENV_VAR_INTERPOLATION=true` (set in the env file).
- In VRL, `duration` is a reserved word.
- Adding a tenant recreates the caddy container: craftready.store, Bugsink, repman and logs are
  cut for a few seconds. Pick a quiet minute.
