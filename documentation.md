# System Watcher

A user service that scans the system journal with a local LLM, tracks each problem in a Markdown
file, keeps open problems visible in the bar, and opens a Claude session on any of them with one click.

Three parts:

1. **Log scan and system checks:** a systemd user timer runs `system-watcher scan`. It sends new
   warning/error journal entries and new results of the system checks (disk space, SMART, failed
   units, sizes, temperatures, kernel, orphans, Arch news, security advisories) to `qwen3.5:9b` on
   the local Ollama (the same model update-assistant uses). The LLM judges their relevance and
   links them to problems that are already tracked.
2. **Problems:** one issue plus one Markdown problem file per problem. Problems you know about
   move to a separate *known* folder and stay silent until related new errors show up.
3. **Notification layer:** popups, a wayle bar module, and a rofi menu with *Open in Claude*.

## Install

```sh
./install.sh
```

The script copies `system-watcher` to `~/.local/bin`, creates `~/.config/system-watcher/config.json`
from `config.json` if it doesn't exist yet, installs the systemd units, and enables
`system-watcher.timer`. Run it again after changing the script. New config keys added later have to
be copied into the existing config by hand. Missing keys fall back to the defaults.

## Files

| Path                                             | Purpose                                         |
|--------------------------------------------------|-------------------------------------------------|
| `system-watcher` (this directory)                | The CLI (Python 3, standard library only)       |
| `config.json` (this directory)                   | Default config with every option listed         |
| `systemd/system-watcher.{service,timer}`         | Scheduled scan                                  |
| `~/.local/bin/system-watcher`                    | Installed copy of the CLI                       |
| `~/.config/system-watcher/config.json`           | Active config                                   |
| `~/.local/state/system-watcher/issues.json`      | Issue store (state, Claude session id, ...)     |
| `~/.local/state/system-watcher/problems/*.md`    | Problem files of open, snoozed and acknowledged issues |
| `~/.local/state/system-watcher/known/*.md`       | Problem files of known problems                 |
| `~/.local/state/system-watcher/reports/*.md`     | One report per scan with findings               |
| `~/.local/state/system-watcher/scan-state.json`  | Journal cursor and verdicts per message group and check result |
| `~/.local/state/system-watcher/home-sizes.json`  | Daily `du` snapshots of `~` (two levels deep)   |
| `~/.local/state/system-watcher/feeds/`           | Cached Arch news feed and security tracker data |
| `~/.config/wayle/config.toml`                    | Bar module definition and layout entry          |

## Log scan

### When it runs

`system-watcher.timer` runs the scan 5 min after boot, then hourly. The first run after a boot
covers the boot phase. Scheduled runs (`--scheduled`) are postponed while the GPU is busy
(over `gpu_busy_max_percent`) or has less than `gpu_min_free_vram_gb` free VRAM. A postponed run
loses nothing, because the journal cursor only advances after a successful scan. Manual runs
(`system-watcher scan`) skip the GPU check.

### What a scan does

1. **Collect:** journal entries at `min_priority` or worse (default `warning`) after the saved
   cursor. The first scan ever covers the current boot. The cursor also covers the end of the
   previous boot, so problems right before a shutdown or crash are included.
2. **Group:** numbers, hex values and UUIDs are stripped from each message, and identical
   messages from the same program become one group with a count, first/last time, and a
   "during boot" flag (within `boot_phase_seconds` of boot). Messages matching
   `ignore_patterns` (regexes on `"<program>: <message>"`) are dropped.
   **System checks** run on every scan (see [System checks](#system-checks)). Each result that
   crossed a threshold becomes an item with its own fingerprint, built from the condition and a
   coarse value (e.g. disk `warning`/`critical`, a size bucket that changes at every doubling), so it
   only reaches the LLM again when it changes notably.
3. **Skip known groups:** a message group or check result is not sent to the LLM again when
   - its problem is open, snoozed or **known**,
   - its problem was acknowledged within `reraise_after_days`, or
   - it was judged harmless within `recheck_noise_days`.
4. **Analyse:** the remaining groups (at most `max_groups_per_scan`, worst first) go to the LLM in
   one request, together with the list of **tracked problems**: everything open, snoozed or known,
   plus problems acknowledged within `related_window_days`. For each finding the LLM returns title,
   severity, explanation, suggested fix, and `related`: the tracked problem it belongs to, if any.
   Log text is treated as untrusted data, wrapped in random marker lines.
5. **Act on each finding.** Findings at `report_min_severity` (default `error`) or worse are
   *reported*, everything below is only *noted*:
   - **Related to a tracked problem:** a *New related messages* section (analysis + log lines) is
     appended to that problem's file. If the finding is reported and the problem wasn't open (known,
     snoozed, acknowledged), it is reopened and pops up as **"Recurring: ..."**. Its severity is
     raised if the new finding is worse. A noted finding only adds the section, nothing reopens.
   - **New and reported:** a new issue and problem file, plus a popup and the bar indicator.
   - **New and noted** (`warning`, `info`): no issue, no popup. It is listed under *Noted only* in
     the scan report and logged to the journal (`noted warning: ...`); its messages are analysed
     again after `reraise_after_days`.
6. **Resolve automatically:** an open or snoozed issue raised from check results is acknowledged
   (low popup "✓ Resolved: ...", note appended to the problem file) once none of its checks report
   it any more. Its check fingerprints are forgotten, so if the condition comes back, the LLM sees it
   again right away and links it back as "Recurring". Issues whose check failed to run this time
   are left alone. News items never resolve themselves.
7. **Report:** `reports/<timestamp>.md` lists all findings of the scan.

A typical scan of one boot (~140 entries, ~100 groups) takes 20 to 40 s on the RX 9070. The model
is unloaded afterwards, and `ollama serve` is stopped again if the scan started it.

### Manual runs

```sh
system-watcher checks              # print what the system checks report now, no LLM
system-watcher scan --dry-run      # print the report, change nothing (no issues, cursor unchanged)
system-watcher scan                # real scan, without the GPU check
systemctl --user start system-watcher.service   # same as a timer run
journalctl --user -u system-watcher.service      # scan log
```

### Config (`~/.config/system-watcher/config.json`)

| Key                     | Default                    | Meaning                                                    |
|-------------------------|----------------------------|------------------------------------------------------------|
| `model`                 | `qwen3.5:9b`               | Ollama model                                               |
| `ollama_url`            | `http://127.0.0.1:11434`   | Ollama API                                                 |
| `start_ollama`          | `true`                     | Start `ollama serve` if it isn't running                   |
| `num_ctx`               | `16384`                    | Context window                                             |
| `llm_timeout`           | `600`                      | Seconds per LLM request                                    |
| `min_priority`          | `warning`                  | Journal priority threshold (`err` is stricter)             |
| `boot_phase_seconds`    | `300`                      | Entries this soon after boot are flagged "during boot"     |
| `max_groups_per_scan`   | `120`                      | Cap on groups sent to the LLM                              |
| `max_example_chars`     | `300`                      | Example message length sent and shown                      |
| `ignore_patterns`       | `[]`                       | Regexes on `"<program>: <message>"` to drop before the LLM |
| `report_min_severity`   | `error`                    | Lowest severity that becomes an issue with popup; below it findings are only noted |
| `recheck_noise_days`    | `30`                       | Re-ask the LLM about harmless groups after this            |
| `reraise_after_days`    | `7`                        | Re-check messages of an acknowledged problem after this    |
| `related_window_days`   | `30`                       | Acknowledged problems stay linkable this long              |
| `gpu_busy_max_percent`  | `15`                       | Postpone scheduled scans above this GPU load               |
| `gpu_min_free_vram_gb`  | `9`                        | Postpone scheduled scans below this free VRAM              |
| `terminal`              | ghostty, see below         | Command prefix that runs `claude` in a new terminal window |
| `prompt`                | `null`                     | Replace the default rules (string or `"@file"`)            |
| `prompt_extra`          | `null`                     | Append to the default rules (string or `"@file"`)          |
| `checks`                | see [System checks](#system-checks) | Thresholds of the system checks                  |

`terminal` defaults to
`["ghostty", "--gtk-single-instance=false", "--working-directory={cwd}", "--title={title}", "-e"]`.
`{cwd}` and `{title}` are filled in, and the `claude ...` command is appended.

`"@file"` paths are relative to the config directory. The untrusted-input guard and the output
format are always kept, whatever the prompt settings. Example of teaching the model about your system:

```json
"prompt_extra": "Firewalld warnings about missing DOCKER chains at boot are harmless on this machine."
```

## System checks

All checks run as the user, without root. A check that fails (tool missing, network down, Docker
stopped) is logged as a warning and skipped, the others still run.

| Check          | What it reports                                                        | Default severity |
|----------------|------------------------------------------------------------------------|------------------|
| `disk`         | Filesystems at `disk_warn_percent` (90) / `disk_critical_percent` (97), inodes at `inode_warn_percent` (90) | warning / critical |
| `tmp`          | `/tmp` holding more than `tmp_max_gb` (5; tmpfs uses RAM)              | warning          |
| `units`        | Failed system and user units                                           | error            |
| `smart`        | Via udisks2: NVMe critical warnings, media errors, wear ≥ 80 %, low spare; ATA failing attributes, bad sectors | warning / error / critical |
| `pacman-cache` | `/var/cache/pacman/pkg` over `pacman_cache_max_gb` (15)                | warning          |
| `docker`       | `docker system df` total over `docker_max_gb` (60)                     | warning          |
| `home`         | `~/.cache` over `home_cache_max_gb` (30); any directory up to two levels below `~` that grew by more than `home_growth_gb` (20) within `home_growth_days` (7). `du` runs every `home_scan_hours` (24) | warning |
| `kernel`       | Running kernel no longer installed (reboot needed)                     | warning          |
| `orphans`      | More than `orphans_max` (30) orphaned packages (`pacman -Qdtq`)        | warning          |
| `temps`        | `sensors` readings at the sensor's `crit` limit, or `temp_default_limit` (90 °C) when it has none; critical at `emergency` or limit + 10. Override per sensor with `temp_limits`, e.g. `{"k10temp-pci-00c3/Tctl": 85}` | warning / critical |
| `news`         | Arch Linux news of the last `news_days` (30), with the installed packages they name | LLM decides |
| `security`     | Arch security tracker advisories (AVGs) affecting installed package versions | LLM decides |

The LLM gets the check results with their default severity, keeps it for the measurable checks
unless the details say otherwise, and judges news and advisories itself: news only becomes a finding
for installed packages that need manual action or are a security issue; an advisory with a fixed
version not installed yet, or one reachable from the network or from files opened from the internet,
is a warning (noted only), while old issues without a fix and local-only ones are info.
News and tracker data are fetched every `feeds_hours` (6) and cached in `feeds/`.

All keys live under `checks` in the config. Missing keys use the defaults. `"disabled": ["docker"]`
turns single checks off, `"enabled": false` all of them.

## Problems

### Problem file

Each problem file (`<id>-<title>.md`) contains:

- the 9B model's **analysis**: severity, explanation, suggested fix
- the **log messages**: a table per message group (program, priority, count, first/last time,
  during boot) and up to 10 example lines with timestamps
- a `journalctl` command to inspect them
- one **New related messages** section per later related finding, appended by the scan

You can add your own notes to the file. The scan only ever appends.

### Issue lifecycle

| State          | In bar | Problem file in | How it gets there                                          |
|----------------|--------|-----------------|------------------------------------------------------------|
| `open`         | yes    | `problems/`     | new finding, related finding, *Bring back*, snooze ran out |
| `snoozed`      | no     | `problems/`     | menu → Snooze, or `snooze <id> <seconds>`                  |
| `acknowledged` | no     | `problems/`     | menu → Acknowledge (solved), `ack`, `ack-all`              |
| `known`        | no     | `known/`        | menu → I know about this, `known <id>`                     |

- **Known** means "I know, leave me alone": the same messages are never reported again, but
  *different* messages the LLM links to the problem bring it back as "Recurring".
- **Acknowledged** means "solved": if the same messages show up again after `reraise_after_days`,
  the LLM sees them again and will usually link them back to this problem.

| Severity   | Popup urgency | Emoji |
|------------|---------------|-------|
| `info`     | low           | ℹ️     |
| `warning`  | normal        | ⚠️     |
| `error`    | normal        | ❌     |
| `critical` | critical      | 🔥    |

The LLM assigns them as: `critical` risk of data loss, failing hardware or the whole system
crashing; `error` something broken now that needs action (crashes, failing services or units,
I/O errors, GPU hangs); `warning` degraded or one-off but working; `info` worth knowing. With the
default `report_min_severity` only `error` and `critical` become issues.

### Open in Claude

*Open in Claude* (menu) or `system-watcher claude <id>` opens a ghostty window running `claude`
in `~/.local/state/system-watcher`:

- **First time:** a new session (`claude --session-id <uuid>`) starts with the whole problem file in
  the prompt. Claude sums it up and gives a one-line severity conclusion. It doesn't run commands or
  investigate until you ask, because the messages may be old. The prompt also tells Claude about
  `system-watcher ack <id>` and `system-watcher known <id>`, so you can say "mark it as known"
  or "it's solved" in the session.
- **Later:** the same session is resumed (`claude --resume <uuid>`). If related messages were added
  to the problem file since then, they are sent as the first message, and Claude says whether they
  change its assessment.

The session id is kept in `issues.json`. Sessions are stored by Claude Code under the
`~/.local/state/system-watcher` project.

## Notification layer

The **issue store is the source of truth**. Popups and the bar module are only views of it.

```
journal ──scan (LLM)──▶ issues.json + problems/*.md ──status──▶ wayle bar module (count, tooltip)
                              ▲     │
       menu: Claude / known / ┘     └──popup──▶ notify-send ──▶ wayle notification popup
             ack / snooze
```

### CLI

```sh
system-watcher scan [--dry-run] [--scheduled]                 # analyse new journal entries and check results
system-watcher checks                                       # print current check results, no LLM
system-watcher raise <info|warning|error|critical> <title> [body]   # add issue + problem file + popup
system-watcher list                                         # open and known issues
system-watcher show [id]                                    # re-popup one or all open issues
system-watcher claude <id>                                  # open or resume the Claude session
system-watcher known <id>                                   # file under known problems
system-watcher unknown <id>                                 # bring a known problem back
system-watcher ack <id>                                     # acknowledge (solved)
system-watcher ack-all                                      # acknowledge all open issues
system-watcher snooze <id> <seconds>                        # hide, then remind
system-watcher status                                       # JSON for the bar; empty if nothing open
system-watcher menu                                         # rofi menu (bound to bar click)
```

`body` supports Pango markup (`<b>`, `<i>`, `<tt>`) and is shown in both the popup and the menu.

### Rofi menu

- **Main:** the open issues, *Show all as popups again*, *Acknowledge all*, and
  *📚 Known problems (N)* when there are any.
- **Issue:** *🤖 Open in Claude* · *📚 I know about this* · *✓ Acknowledge (solved)* ·
  *💤 Snooze 1 minute / 1 hour / until tomorrow* · *Back*.
- **Known problem:** *🤖 Open in Claude* · *🔔 Bring back* · *Back*.

### Bar module (wayle)

Added to `~/.config/wayle/config.toml`:

```toml
right = ["custom-system-watcher", "network", ...]

[[modules.custom]]
id = "system-watcher"
command = "/home/tom/.local/bin/system-watcher status"
interval-ms = 5000
hide-if-empty = true
format = "{{ text }}"
icon-name = "ld-alert-triangle-symbolic"
icon-bg-color = "#f38ba8"
label-color = "#f38ba8"
border-color = "#f38ba8"
left-click = "/home/tom/.local/bin/system-watcher menu"
on-action = "/home/tom/.local/bin/system-watcher status"
```

It is hidden when no issues are open. The label shows the number of open issues and the tooltip
their titles. A left click opens the rofi menu. Wayle reloads `config.toml` on its own.

## Wayle quirks to know about

- **Popups can't be sticky.** `modules.notifications.popup-duration` (default 5000 ms) is a maximum.
  `notify-send -t 0` and `-u critical` do not keep a popup on screen longer.
- **Wayle doesn't report popup button clicks.** `notify-send --wait --action=...` never got a
  click or close back from wayle. Popups therefore have no buttons, and all actions go
  through the bar menu.
- Wayle keeps all notifications in a history (`wayle notify list`), mixed with other apps.

## Known limitations

- **qwen3.5:9b is noisy and not deterministic.** It finds real problems (e.g. a Syncthing folder in
  an error state) and links related messages well, but it also reports harmless boot chatter,
  sometimes merges unrelated messages into one finding, and two runs over the same logs can give
  different findings (4 to 16 on the same boot). Use *I know about this*, `ignore_patterns` or
  `prompt_extra` to tune it, or try a bigger model (`model` in the config).
- **Snooze reminders depend on the bar.** The check for expired snoozes runs inside `status`,
  which the bar calls every 5 s.
- **Ollama is shared with update-assistant.** If the other tool stops the `ollama serve` it started
  during a scan, that scan fails and is retried at the next timer run.
- Acknowledged issues, old reports, and verdicts for groups that never recur are never cleaned up.

## Uninstall

```sh
systemctl --user disable --now system-watcher.timer
rm ~/.config/systemd/user/system-watcher.{service,timer} ~/.local/bin/system-watcher
rm -r ~/.config/system-watcher ~/.local/state/system-watcher
# remove "custom-system-watcher" from the wayle bar layout and the [[modules.custom]] block,
# or restore the pre-install backup:
cp ~/.config/wayle/config.toml.bak-system-watcher ~/.config/wayle/config.toml
```
