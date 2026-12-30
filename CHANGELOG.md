# Changelog

All notable changes to Mactions are documented here. This project adheres to
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.3.3] - 2026-12-30

### Fixed

- **Jobs that had to wait for their concurrency group start now.** When a
  workflow run waits behind another in its `concurrency` group, GitHub can go on
  calling the run pending after its turn has come and its jobs are queued.
  Mactions skipped pending runs, so those jobs kept waiting with no sign of them
  in the app. It now looks inside pending runs too.

## [0.3.2] - 2026-12-24

### Fixed

- **Queued jobs that GitHub leaves out of its filtered lists are found now.**
  Mactions asked GitHub only for runs marked queued or in progress, and GitHub
  sometimes leaves a queued run out of that answer, so its jobs waited with no
  sign of them in the app. Mactions now reads the latest runs without that filter
  too. A check where nothing changed still doesn't count against GitHub's rate
  limit.

## [0.3.1] - 2026-12-24

### Fixed

- **The Linux runner image keeps itself up to date.** Mactions downloaded it
  once, at setup, and never again, so the runner inside grew old until GitHub
  refused it and Linux jobs stopped starting. GitHub does that on 2026-12-25 to
  runner 2.337.0, from August. Mactions now looks for a newer image when it goes
  online and about once a day, and downloads it in the background while runners
  keep working.

### Improved

- **Updating the Linux image no longer means going offline.** "Check for a newer
  image" in Settings, Linux works any time, and the page shows when the image was
  published and when Mactions last checked.
- **Linux image downloads are less than half the size.** Only the arm64 image is
  fetched, 380 MB instead of 830. An image that an update replaced is deleted too;
  each one used to stay on the disk and take 1.4 GB or more.

## [0.3.0] - 2026-12-11

### Added

- **Docker in Linux jobs, per repository.** A repository's Linux settings have
  a Docker switch: each job's VM starts a Docker daemon, so `docker`,
  `services:` and `container:` work as on GitHub-hosted Linux runners. Jobs that
  need it ask for the new `docker` label. Off by default; with it on, the job's
  container holds every Linux capability inside its own VM.
- **x86-64 programs through Rosetta, per repository.** A second switch hands
  each job's VM Rosetta, so x86-64 Linux programs, and with Docker `linux/amd64`
  images and builds, run on the arm64 runner. Jobs ask for the `rosetta` label.
  Needs Rosetta installed on the Mac.

## [0.2.3] - 2026-11-12

### Fixed

- **Rebuilding the Windows base works again.** PowerShell 7.7, released on
  2026-11-10, ships no MSI installer, so every rebuild failed about five
  minutes in with "guest powered off WITHOUT the provisioning sentinel". The
  base now installs the newest LTS PowerShell (7.6, the same line GitHub's
  hosted Windows images use) from its MSI after checking the release's
  published SHA-256, and falls back to the zip if a future LTS has no MSI.
- **A failed Windows rebuild says why.** The guest reports its reason before
  powering off, and the error shows it ("guest bootstrap failed: …") instead of
  only "powered off WITHOUT the provisioning sentinel". An error the guest
  didn't anticipate now fails the build within a minute instead of waiting out
  the 90-minute timeout.
- **"Keep a failed build's disk for diagnosis" no longer replaces the working
  base.** The failed disk was left in place of the base, so Windows jobs
  couldn't start while the app still showed the old base as ready. The failed
  disk now goes to a separate folder, removed after the next successful
  rebuild, and the previous base is restored.

## [0.2.2] - 2026-11-02

### Improved

- **The status line says what is holding macOS jobs back, and stays
  current.** Instead of "CPU/RAM/storage budget can't safely run a macOS job",
  it reads, for example, "macOS waiting for disk space — 22 GB free, a macOS
  job needs 40 GB", and the numbers follow free space as it changes. Free disk
  is counted in decimal GB, as Finder shows it.

### Fixed

- **macOS jobs start once you free disk space, without restarting the
  fleet.** The macOS limit was worked out once when going online, so freeing
  space changed nothing until you went Offline and Online again. Free disk is
  now checked every 30 seconds and the limit follows it; until there is room,
  queued macOS jobs show "waiting for capacity". A lower limit never stops a
  running job, and each running job keeps 20 GB in hand, so a burst of queued
  jobs can't fill the disk.
- **The dashboard no longer checks free disk on every redraw.** The check took
  10–30 ms on the main thread, and the All repositories panel ran it six times
  per redraw. It now runs in the background.

## [0.2.1] - 2026-10-25

### Improved

- **Linux checks its VM network instead of guessing.** While Linux is paused,
  a short-lived container from the runner image tests whether a VM can reach
  github.com, and the dashboard says what it found, including when a VPN on the
  Mac is the likely cause. A passing check resumes launches.
- **Network changes are acted on at once.** Joining Wi-Fi, or a VPN
  connecting or dropping, brings a paused platform's next check forward and,
  once the network works, polls repositories again right away instead of up to
  a minute later.
- **Jobs cut off by sleep, Offline, a restart or Quit show in History as
  Interrupted**, with the reason, so you know which jobs to re-run.

### Fixed

- **Linux jobs no longer lose their network when a Windows VM shuts down.**
  When a Windows VM started while no Linux job was running, the next Linux job
  shared the VM's network bridge, and the VM's shutdown removed it in the
  middle of the job. While Linux runners are on, Mactions now keeps one small
  idle container running (`mactions-network-anchor`, about 340 MB) so the Linux
  network always has its own bridge.
- **Runners that can't reach GitHub are no longer relaunched in a loop.**
  After two launches of a platform fail in a row (a runner exits during launch,
  can't start, or never connects), Mactions pauses that platform for every
  repository and tries again on a growing backoff. A bar shows the reason and
  the next check, with a Try now button, and the repository badge reads
  "N queued · Linux launches paused".
- **All-repositories scans finish on slow connections.** Repositories are
  polled four at a time with a 90-second limit; over plane Wi-Fi a 50-repository
  scan went from 168 seconds to under a minute.
- **A hung container daemon can't stall Mactions.** Apple container status,
  list, inspect and delete commands now give up after 30 seconds, so going
  online, teardown and Linux capacity no longer wait on them forever.
- **Setting up Linux no longer blocks the window** while it checks the
  runtime, and a daemon that doesn't respond fails setup with a message instead
  of spinning forever.

## [0.2.0] - 2026-09-30

### Improved

- **Xcode 27 / macOS 27 support, retaining the macOS 13 deployment target.**
  Confirmation dialogs use the SDK's item-binding overload, which Apple
  back-deploys to macOS 12. `@ContentBuilder` adopts the unified builder spelling;
  it is an alias of `ViewBuilder`, not a measured compile-time optimization.
  The status strip follows the inactive-window appearance on macOS 27.
- **Sparkle updated to 2.10.0.**
- **Release builds select Xcode 27**, matching the SDK required by the app.
- **Clearer destructive actions.** Repository removal names the captured full
  repository ID. Fleet restart lists affected repositories and explains that
  newly started jobs are also stopped. Windows rebuild explains that ISO reuse
  depends on the latest build and the available cache.
- **More accessible dashboard controls.** Settings and Online/Offline buttons
  have explicit accessibility labels; truncated status text is available on hover.
- **Log searches run off the UI thread** and cancel superseded work.

### Fixed

- **Wake waits for fleet teardown before bringing runners online again.**
  Overlapping shutdown requests share one teardown, so late cleanup cannot
  remove a newly started fleet. Sleep defers a pending restart; Offline,
  sign-out, and quit cancel it. Sleep/wake and shutdown boundaries are logged.
- **Dashboard polling stops when its retained window is closed or hidden.**
  Runner status, job steps, history retries, and memory sampling resume when
  the window becomes visible again; the fleet continues running in the background.
- **Clear History preserves runs that finish while its confirmation is open.**
  The dialog captures record IDs as well as the count, and removes only those
  records and their cached logs. New runs and their pending lookups are retained.
- **History rows reserve room for both text lines**, avoiding clipped timestamps
  and platform icons when macOS reuses table cells after history changes.
- **Refreshed logs no longer show stale text when the line count is unchanged.**
  Switching runs also resets the detail view's search and retry state.
- **Log-indexing retries no longer leave an indefinite spinner.** After the
  bounded retry window, the detail view explains how to retry manually.
- **Swift 6.4 capture warnings fixed** in both app startup and runner provisioning,
  retaining weak callbacks from orchestrators/providers to their owners.
- **Universal release builds avoid an unreachable-code warning** in the
  Apple Silicon-only Linux runtime probe when compiling the Intel slice.

## [0.1.11] - 2026-08-02

### Fixed

- **Quitting the app no longer strands a runaway runner process.** 0.1.10 stopped
  the leak when a runner was reaped, but not when the app itself shut down:
  teardown left the cleanup to an async callback that a quitting process could
  exit before running, while going offline deleted the run folder anyway. That is
  the same runaway-process condition, on a path most people hit far more often.
  Shutdown now stops each runner's processes before removing its folder, and does
  it for all runners at once and off the UI thread so quitting stays responsive.
- **Tearing down one runner can no longer touch another.** The match was a plain
  substring, so a runner folder whose name is a prefix of another one's would
  have taken the second runner down with it. Names in practice never collide, so
  this was latent rather than observed, but the match is now exact.
- **A runner process that ignores the polite stop signal is now forced to exit.**
  Two paths could report success while skipping the escalation: a hung process
  probe was read as "nothing left to stop", and nothing exercised the forced
  path, so it could have regressed unnoticed.
- **A runner with a missing name can no longer stop every other runner.** The
  empty name resolved to the shared runners folder, which would have applied a
  single teardown to the whole fleet. It is now refused outright.

### Improved

- **Runner teardown is now recorded.** Each teardown logs whether it had to force
  a process to exit and whether anything survived, so the underlying stall this
  guards against stays visible instead of being silently cleaned up.

### Note on the 0.1.10 entry

The 0.1.10 note said each leaked process slowed the next job enough to trigger
the next teardown. The leak and the teardowns were both real, but that causal
link was not established: runner startup time was unchanged with zero leaked
processes and with five, and the first teardown happened before any leak existed.
The underlying stall that starts the sequence is still unexplained and is tracked
separately.

## [0.1.10] - 2026-08-02

### Fixed

- **Stopping a runner no longer leaves a runaway process behind.** Teardown
  signaled only the agent's top-level `run.sh`, so its Runner.Listener and
  Runner.Worker children survived, were adopted by launchd, and then spun at
  ~100% CPU once their working copy was deleted. Five had piled up on one Mac,
  burning about five of fourteen cores, and each leak slowed the next job enough
  to trigger the next reap: the interval between reaps collapsed from two hours
  to twenty-six minutes and real CI jobs were cancelled. Teardown now stops that
  run's whole process tree before deleting it, scoped so a job running
  alongside it is untouched.

## [0.1.9] - 2026-07-31

### Improved

- **Live runner job tracking is faster and more reliable.** Initial correlation
  uses the provider's real launch time so long-running jobs remain discoverable,
  then refreshes the known job directly every four seconds with ETags instead of
  repeatedly scanning recent workflow runs. Busy-runner polling now touches only
  repos with visible runners, so scale-zero repos consume no dashboard quota.
- **History keeps durable links to GitHub job logs.** Runner exit now resolves and
  persists the stable GitHub job id promptly, while bounded recovery pagination,
  conclusion settlement retries, log-indexing retries, cache limits, and request
  generation guards keep logs available across newer runs, app restarts,
  sign-out, Clear, and transient GitHub failures.
- **Runner-environment documentation now has one clear contract.** BASE.md
  defines the cross-platform inclusion policy, PARITY.md records the recipe-v14
  contract, and detailed Windows architecture and incident history have moved
  from AGENTS.md into WINDOWS.md.

## [0.1.8] - 2026-07-15

### Fixed

- **Windows runners no longer lose most of their assignment window to VM boot.**
  The idle-JIT refresh now starts when GitHub first reports a runner online, not
  when its VM launched, and the Windows never-confirmed/offline grace rises from
  6 to 10 minutes to cover the observed 6–7 minute cold-boot tail.
- **A missing JIT disc can no longer masquerade as a completed Windows run.**
  Recipe v14 redundantly delivers the byte-exact JIT through VMware Tools, then
  requires the guest to publish `success`, `no-jit`, or `runner-exit:N` before
  shutdown. Failure transcripts persist under `~/.mactions/logs/`; runner
  online/reap/exit timing is also recorded in the control-plane JSONL log.
  Existing recipe-v13 bases remain compatible until the rebuild nudge is acted
  on, at which point strict outcome verification activates.

## [0.1.7] - 2026-07-07

### Fixed

- **Runner listings are now paginated before making reap decisions.** Repos with
  more than 100 registered self-hosted runners could hide a live Mactions runner
  on a later GitHub API page. The control plane could then treat that runner as
  never-confirmed/offline and tear down its container while GitHub still had an
  in-flight job assigned. `listRunners()` now reads every page before the
  orchestrator trims, refreshes, or reaps runners.

- **Failed JIT/start attempts clean up their runner registrations.** If GitHub
  creates a registration but the JIT call or local provider start fails, Mactions
  now deregisters the exact offline runner or minted runner id so stale
  registrations do not accumulate.

## [0.1.6] - 2026-06-30

### Fixed

- **Windows runners relaunched in an endless loop, never picking up jobs.** The
  never-confirmed-zombie reaper (added in 0.1.3 to clear runners that register
  but never reach GitHub) used a single 120 s grace for every platform. A Windows
  VM legitimately needs minutes — clone boot, autologon, the in-guest JIT-disc
  wait, then `run.cmd` registration; the VM provider alone allows 300 s just to
  reach powered-on — so a healthy-but-slow Windows runner was reaped *before* it
  could register, then re-provisioned, on a ~134 s cadence forever (queued jobs
  never ran, and a VMware VM stayed pinned at ~90 % CPU). The reap windows
  (`neverConfirmedReapInterval` and the sustained-offline `remoteRegistrationGrace`)
  are now per-OS: 360 s on Windows (the provider's full boot budget plus a
  registration margin), unchanged on Linux/macOS, which register in seconds.

- **The dashboard could go blank ("UI disappeared") while a fleet ran.** Every
  orchestrator state transition published to SwiftUI individually, and a single
  reconcile pass fires ~15 of them; under an all-repositories fleet — or a runner
  stuck relaunching — that storm of `@Published` writes relayouts the whole
  window repeatedly until the virtualized runner/sidebar `List`s wedge into a
  blank-frame state while the main thread sits idle (recoverable only by resizing
  the window). Orchestrator notifications are now coalesced into one publish per
  run-loop turn, and a render-recovery guard forces the hosting view to relayout
  when the fleet's structure changes or the window returns on screen — the
  programmatic equivalent of the manual resize that un-blanks it.

## [0.1.5] - 2026-06-29

### Fixed

- **Runner activity spinner froze into a static "spoke wheel" while a job was
  running.** The dashboard's per-runner busy indicator used a native circular
  `ProgressView`, whose underlying `NSProgressIndicator` stops animating once its
  row is recycled in the virtualized fleet list — so a running job showed a
  frozen macOS spoke wheel instead of the GitHub-style spinning ring. Replaced it
  with a Core-Animation-driven arc: the rotation runs on the render server
  (independent of the main thread, so it adds no per-frame work however large the
  fleet), survives list-row recycling without freezing, tracks light/dark
  appearance, and honors Reduce Motion.

## [0.1.4] - 2026-06-27

### Added

- **Control-plane logging.** Structured logging — an OSLog subsystem
  (`com.kyter.mactions`) plus an append-only, size-rotated
  `~/.mactions/logs/control-plane.jsonl` — now traces the all-repositories
  discovery scan (begin/provision/reap/end and watchdog timeouts) and the
  orchestrator's provisioning path (budget-denied, launch outcome, `listRunners`
  outage hold). A provisioning stall is now explainable from the log alone, and a
  missing scan-end line pinpoints a freeze. Motivated by a ~9.5 h all-OS
  provisioning stall that previously left no runtime trace.
- **Discovery-loop watchdog.** Each discovery scan now runs in a structured task
  group raced against a 180 s timer; a hung scan is cancelled so the loop always
  ticks again, while go-offline cancellation still propagates promptly.

### Fixed

- **Unbounded control-plane API timeouts.** Both GitHub API clients defaulted to
  `URLSession.shared`, whose `timeoutIntervalForResource` is 7 days — so a single
  wedged connection could hang a request (and the discovery loop awaiting it)
  almost indefinitely. The control-plane session now caps the request timeout at
  30 s and the resource timeout at 60 s.

## [0.1.3] - 2026-06-16

### Fixed

- **Linux runner containers could pile up when a runner never reached GitHub.**
  If an ephemeral Linux container registered but never connected — e.g. its
  network egress failed — it never exited, so the orchestrator dropped it from
  tracking and launched a replacement every reap cycle, accumulating zombie
  containers (15 observed in one incident) that exhausted Apple `container`'s
  shared vmnet NAT bridge and wedged the network for the rest.

  Root cause: `LinuxContainerProvider.stop()` only SIGTERM'd the foreground
  `container run` client (an attachment to the daemon-managed container) and
  relied on its termination handler to force-delete the container — which did
  not fire reliably, so the container kept running. `stop()` now force-deletes
  the container by name directly (`container delete --force`, verified to reap a
  running container), so every reap actually removes its container.

### Added

- **Liveness reaper for "registered but never online" runners.** A runner alive
  past `neverConfirmedReapInterval` (default 2 min) that GitHub never once
  confirmed `online` is force-deleted, deregistered, and counted toward the
  launch-failure backoff — rather than waiting out the 5-minute sustained-offline
  grace (which exists to protect a mid-job runner from a transient blip). A
  repeated failure now flips `launchFailing` ("substrate broken") instead of
  respawning forever.
- **Bridge-safe Linux concurrency ceiling** (`maxConcurrentContainersCeiling`,
  default 4). The effective per-host container cap is the lower of the RAM/CPU
  divide and this ceiling, because Apple `container`'s single shared vmnet NAT
  bridge — not RAM/CPU — is the binding constraint past a handful of containers.
- **Sustained runner-API outage backstop.** When `listRunners` has been failing
  for a sustained window, the orchestrator holds the fleet instead of scaling up
  against unknown busy-ness (which, during an egress outage, would spawn
  replacements that can never connect).
