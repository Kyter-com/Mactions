import Foundation

// MARK: - Linux container CLI abstraction

/// The pull/run/stop/rm/inspect verbs a container-per-job provider drives,
/// expressed as **pure command builders** so the Apple `container` command
/// shape is unit-testable without a live daemon (mirrors `WindowsVMCLI`).
///
/// CONTAINER-PER-JOB / FOREGROUND model (see AGENTS.md → Linux support): per job
/// we run ONE ephemeral container whose command is the agent's `run.sh`,
/// self-configured from the JIT blob delivered via the env var
/// `ACTIONS_RUNNER_INPUT_JITCONFIG` (the runner's `CommandSettings` strips the
/// `ACTIONS_RUNNER_INPUT_` prefix and treats it as `--jitconfig`) so the secret
/// never lands in the host process arg list / `ps`. `--rm` destroys the
/// throwaway writable layer the instant `run.sh` returns. The host learns
/// completion from the foreground process's **exit code** — no power-state
/// polling (that was only needed for Fusion's decoupled VM shutdown).
///
/// NOTE: the Apple `container` verb spellings below were validated live against
/// `container` 0.12.3 on macOS 26.5.1 (run/stop/delete/inspect, image
/// pull+inspect, system status/start, and the fact that `container list` has no
/// `--filter`). The pure-builder + unit-test split keeps any future flag change
/// a one-line edit.
public protocol LinuxContainerCLI: Sendable {
  /// Absolute path to the CLI binary (e.g. `/usr/local/bin/container`).
  var executable: String { get }
  /// Human label for the substrate (shown in the UI / logs).
  var displayName: String { get }
  /// The env-var name the JIT config is delivered through. The same value that
  /// launches `run.sh` on macOS/Windows; via env so it never hits the arg list.
  var jitEnvName: String { get }

  /// Run ONE ephemeral container in the FOREGROUND; the container command is the
  /// agent's `run.sh`. The JIT blob is delivered via `jitEnvName` (env), NOT the
  /// arg list. `--rm` + no volumes/binds == clean slate per job. `options` are the
  /// repository's opt-in extras (`LinuxRunnerOptions`); none gives the stock runner.
  func runArgs(
    name: String, image: String, label: String, cpus: Int, memoryGB: Int,
    options: LinuxRunnerOptions
  ) -> [String]
  /// Run ONE small, short-lived container in the foreground that runs `script`
  /// with bash and exits: the `LaunchGate`'s Linux network check
  /// (`LinuxNetworkProbe`). No JIT, no env, `--rm`.
  func probeArgs(name: String, image: String, script: String) -> [String]
  /// Run the network anchor in the foreground: one idle container that keeps
  /// the container network's bridge up while Linux runners are armed
  /// (`LinuxNetworkAnchor`). No JIT, no env, `--rm`.
  func anchorArgs(name: String, image: String) -> [String]
  /// Stop a running container (graceful, bounded).
  func stopArgs(name: String) -> [String]
  /// Force-remove a container by name/id (belt-and-suspenders teardown + sweep).
  func rmArgs(name: String) -> [String]
  /// Inspect a container's status (parsed via `parseIsRunning`).
  func inspectArgs(name: String) -> [String]
  /// Bring the runner image to what its tag names now: the first download, and
  /// every later check for a newer one (about a second when nothing changed).
  func pullArgs(image: String) -> [String]
  /// Delete the layers and unpacked copies no image refers to any more, which is
  /// what a pull leaves of the image it replaced (`LinuxImageUpdate.cleanUp`).
  func imageCleanUpArgs() -> [String]
  /// Check the image is present locally (part of the "ready" gate).
  func imageInspectArgs(image: String) -> [String]
  /// Probe daemon liveness (the "ready" gate; analog of Fusion's base-status).
  /// Non-zero exit == daemon down.
  func daemonStatusArgs() -> [String]
  /// Idempotently bring the daemon/VM up (`container system start`). Safe to run
  /// when already up.
  func daemonStartArgs() -> [String]
  /// One-time daemon preparation needed before the FIRST container can run.
  /// Apple `container` must install a default Linux kernel — `system start`
  /// only PROMPTS for it, which fails non-interactively. Run only when
  /// `daemonPrepareNeeded()` is true; it is not idempotent.
  func daemonPrepareArgs() -> [String]
  /// Whether `daemonPrepareArgs()` still needs to run (e.g. no default kernel is
  /// installed yet).
  func daemonPrepareNeeded() -> Bool
  /// List candidate container refs for the orphan sweep. Apple `container` has
  /// no label filter, so `sweepRefs(from:)` scopes by the `mactions-` name
  /// prefix (the `--name` we set IS the container ID).
  func sweepListArgs() -> [String]
  /// Parse the refs to force-remove from `sweepListArgs()` output.
  func sweepRefs(from output: String) -> [String]
  /// `true` when the inspect output shows the container alive/running.
  func parseIsRunning(from output: String) -> Bool
}

/// Result of the Linux substrate readiness probe. `ready` used to return only a
/// boolean, which made the app say "set up Linux" without explaining whether the
/// daemon was down or the local image had been pruned.
public enum LinuxContainerReadiness: Equatable, Sendable {
  case ready
  case daemonUnavailable
  case imageMissing

  public var isReady: Bool {
    if case .ready = self { return true }
    return false
  }
}

extension LinuxContainerCLI {
  /// The env-var the actions/runner consumes as `--jitconfig`. Shared by every
  /// backend (it's a property of the agent, not the container engine).
  public var jitEnvName: String { "ACTIONS_RUNNER_INPUT_JITCONFIG" }

  /// The stock runner: no opt-in extras.
  public func runArgs(name: String, image: String, label: String, cpus: Int, memoryGB: Int)
    -> [String]
  {
    runArgs(
      name: name, image: image, label: label, cpus: cpus, memoryGB: memoryGB,
      options: LinuxRunnerOptions())
  }

  /// Default: a running container reports "running" in its inspected state.
  public func parseIsRunning(from output: String) -> Bool {
    output.lowercased().contains("running")
  }
}

// MARK: - Apple `container` backend (macOS 26+, per-container lightweight VM)

/// Apple's `container` (Containerization framework) backend — Apache-2.0, free
/// at any org size, native arm64, one lightweight VM per container. Requires
/// macOS 26+.
public struct ContainerCLI: LinuxContainerCLI {
  public let executable: String
  public init(executable: String) { self.executable = executable }
  public var displayName: String { "Apple container" }

  /// The agent's entry point in the official runner image.
  public static let runScript = "/home/runner/run.sh"

  public func runArgs(
    name: String, image: String, label: String, cpus: Int, memoryGB: Int,
    options: LinuxRunnerOptions
  ) -> [String] {
    var args = [
      "run", "--rm",
      "--name", name, "--label", label,
      "--cpus", String(cpus), "--memory", "\(memoryGB)g",
    ]
    // Docker needs every capability to set up mounts and container networking in
    // the job's VM (see `LinuxRunnerOptions.docker`); Rosetta is the VM's x86-64
    // translator (`LinuxRunnerOptions.rosetta`).
    if options.docker { args += ["--cap-add", "ALL"] }
    if options.rosetta { args.append("--rosetta") }
    // RUNNER_TOOL_CACHE/AGENT_TOOLSDIRECTORY: hosted-identity parity using the
    // runner-writable, --rm-ephemeral `/home/runner/_work/_tool` (the agent's
    // own default), never the root-owned `/opt/hostedtoolcache`.
    args += [
      "-e", jitEnvName,
      "-e", "RUNNER_TOOL_CACHE=/home/runner/_work/_tool",
      "-e", "AGENT_TOOLSDIRECTORY=/home/runner/_work/_tool",
      image,
    ]
    // With Docker the command is a short script that starts the daemon beside the
    // agent and then execs `run.sh`, so the agent's exit code stays the container's.
    if options.docker {
      args += ["/bin/bash", "-c", LinuxRunnerOptions.dockerEntrypoint(runScript: Self.runScript)]
    } else {
      args.append(Self.runScript)
    }
    return args
  }
  /// 1 CPU and 512 MB: the check runs `getent` and two bash TCP connects.
  public func probeArgs(name: String, image: String, script: String) -> [String] {
    [
      "run", "--rm", "--name", name, "--cpus", "1", "--memory", "512m",
      image, "/bin/bash", "-c", script,
    ]
  }
  /// 1 CPU and 200 MB, the least `container` 1.0.0 accepts ("minimum memory
  /// amount allowed is 200 MiB"): the anchor only sleeps.
  public func anchorArgs(name: String, image: String) -> [String] {
    [
      "run", "--rm", "--name", name, "--cpus", "1", "--memory", "200m",
      image, "/bin/sleep", "infinity",
    ]
  }
  public func stopArgs(name: String) -> [String] { ["stop", "--time", "30", name] }
  public func rmArgs(name: String) -> [String] { ["delete", "--force", name] }
  public func inspectArgs(name: String) -> [String] { ["inspect", name] }
  /// arm64 only. Without the flag `container` 1.0.0 also downloads and unpacks the
  /// amd64 image, which no runner here uses: 834 MB instead of 382, and another
  /// 1.4 GB on disk.
  public func pullArgs(image: String) -> [String] {
    ["image", "pull", "--platform", "linux/arm64", image]
  }
  /// `image delete` collects everything unreferenced once it is done, so deleting a
  /// name that never exists does only that. `image prune` collects it too, but first
  /// deletes every image without a tag, including ones the user pulled by digest.
  public func imageCleanUpArgs() -> [String] {
    ["image", "delete", "--force", "mactions.invalid/replaced-runner-image:none"]
  }
  public func imageInspectArgs(image: String) -> [String] { ["image", "inspect", image] }
  public func daemonStatusArgs() -> [String] { ["system", "status"] }
  public func daemonStartArgs() -> [String] { ["system", "start"] }

  /// Apple `container` runs each container in a VM and needs a default Linux
  /// kernel installed once. `system start` only PROMPTS for it (and so fails
  /// non-interactively), so we install it explicitly.
  public func daemonPrepareArgs() -> [String] { ["system", "kernel", "set", "--recommended"] }
  /// Only when no kernel is installed yet — `set --recommended` is NOT idempotent
  /// (it re-downloads the kata tarball and then errors with "File exists"), so we
  /// gate on the presence of a `vmlinux*` in container's kernels dir.
  public func daemonPrepareNeeded() -> Bool {
    let kernels = NSString(string: "~/Library/Application Support/com.apple.container/kernels")
      .expandingTildeInPath
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: kernels)) ?? []
    return !entries.contains { $0.hasPrefix("vmlinux") }
  }

  /// `container list` has NO `--filter`, so list all (the `--quiet` ID is the
  /// `--name` we set) and scope to ours by the `mactions-` name prefix.
  public func sweepListArgs() -> [String] { ["list", "--all", "--quiet"] }
  public func sweepRefs(from output: String) -> [String] {
    output.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { $0.hasPrefix("mactions-") }
  }
}

// MARK: - Linux container provider

/// Runs each ephemeral runner inside a **throwaway Linux container**, then
/// destroys it (`--rm`). The container's whole writable layer is discarded on
/// exit, which is cleaner than the macOS APFS-clone HOME-redirect dance and far
/// lighter than the Windows Fusion VM.
///
/// FOREGROUND model: `start()` launches `<cli> run --rm … run.sh` as a Foundation
/// `Process`; the process blocks until the agent exits, and the container's exit
/// code IS the completion signal — so we reuse `LocalProcessProvider`'s exact
/// `terminationHandler` reaping pattern (no boot/job/stop polling threads, no
/// power-state classifier; those were only needed for Fusion's decoupled VM
/// shutdown). Clean for TRUSTED/private repos; untrusted code needs full VM
/// isolation — same caveat as `LocalProcessProvider`.
public final class LinuxContainerProvider: RunnerProvider, @unchecked Sendable {
  /// How long a quick `container` verb (status, list, image inspect, delete)
  /// may run before Mactions gives up on it. Measured live on 2026-10-24
  /// (container 1.0.0): status 0.01–0.9 s, image inspect 0.6 s, list 0.07 s,
  /// force-delete of a running container 0.16 s. The limit only matters when
  /// the daemon hangs, and then it keeps go-online, teardown and the host
  /// budget (released once a reaped runner's stop returns) from waiting
  /// forever.
  public static let commandTimeout: TimeInterval = 30

  public let id: String
  private let image: String
  private let cli: LinuxContainerCLI
  private let label: String
  private let cpus: Int
  private let memoryGB: Int
  private let options: LinuxRunnerOptions
  private let commandTimeout: TimeInterval
  private var process: Process?
  private var cleaned = false
  private let lock = NSLock()

  /// Container name carries the same `mactions-` prefix the orchestrator and the
  /// label sweep use to identify (and reap) our own containers. The orchestrator
  /// already hands us a `mactions-<host>-<id>` name, so guard against
  /// double-prefixing a bare id.
  var containerName: String { id.hasPrefix("mactions-") ? id : "mactions-\(id)" }

  public init(
    id: String, image: String, cli: LinuxContainerCLI,
    label: String = "mactions", cpus: Int = LinuxContainerBudget.defaultCPUsPerContainer,
    memoryGB: Int = LinuxContainerBudget.defaultMemoryGBPerContainer,
    options: LinuxRunnerOptions = LinuxRunnerOptions(),
    commandTimeout: TimeInterval = LinuxContainerProvider.commandTimeout
  ) {
    self.id = id
    self.image = image
    self.cli = cli
    self.label = label
    self.cpus = cpus
    self.memoryGB = memoryGB
    self.options = options
    self.commandTimeout = commandTimeout
  }

  public var isRunning: Bool {
    lock.lock(); defer { lock.unlock() }
    return process?.isRunning ?? false
  }

  public func start(jitConfig: String, onExit: @escaping @Sendable (Int32) -> Void) throws {
    // JIT rides in via the environment (not the arg list) so it never appears in
    // `ps`; runArgs references it by name only (`-e <jitEnvName>`).
    var env = ProcessInfo.processInfo.environment
    env[cli.jitEnvName] = jitConfig

    let process = Process()
    process.executableURL = URL(fileURLWithPath: cli.executable)
    process.arguments = cli.runArgs(
      name: containerName, image: image, label: label, cpus: cpus, memoryGB: memoryGB,
      options: options)
    process.environment = env
    // Foreground `run --rm` blocks until the agent exits; the container's exit
    // code IS the completion signal (no power-state polling). Identical to
    // LocalProcessProvider — reap + report from the termination handler.
    process.terminationHandler = { [weak self] proc in
      self?.cleanup()
      onExit(proc.terminationStatus)
    }
    try process.run()
    lock.lock(); self.process = process; lock.unlock()
  }

  public func stop() {
    lock.lock(); let process = self.process; self.process = nil; lock.unlock()
    // Terminate the foreground `container run` client so its Process settles and
    // the `onExit` callback fires — but that client is only an ATTACHMENT to a
    // daemon-managed container. SIGTERM does NOT reliably make `container run`
    // exit, so we must not depend on its terminationHandler to invoke cleanup().
    // Force-delete by NAME ourselves, unconditionally: `container delete --force`
    // removes a still-running container, and `cleanup()` is idempotent (the
    // `cleaned` guard), so a later terminationHandler is a harmless no-op.
    //
    // Without this, a reaped runner's container kept running in the daemon while
    // the orchestrator dropped it from `slots` and launched a replacement — so a
    // never-connecting runner (failed egress) piled up one zombie per reap cycle.
    process?.terminate()
    cleanup()
  }

  /// Idempotent: `--rm` reaps the container on a normal exit, but a SIGKILL
  /// mid-job (or the `container` CLI client being terminated before it
  /// reaps) can leave the container alive — so force-remove by name to guarantee
  /// nothing survives. Best-effort (a missing/dead daemon is harmless here).
  private func cleanup() {
    lock.lock()
    if cleaned { lock.unlock(); return }
    cleaned = true
    lock.unlock()
    _ = try? Shell.run(cli.executable, cli.rmArgs(name: containerName), timeout: commandTimeout)
  }
}

// MARK: - Factory

/// Builds `LinuxContainerProvider`s for the orchestrator. Holds the per-fleet
/// config (runner image + CLI backend + the repository's opt-in extras) and stamps
/// a provider per runner name.
public struct LinuxContainerProviderFactory: RunnerProviderFactory {
  public var kind: String { "Linux container — \(cli.displayName) (throwaway, destroyed each run)" }
  private let image: String
  private let cli: LinuxContainerCLI
  /// The extras every runner this factory makes starts with.
  public let options: LinuxRunnerOptions

  public init(
    image: String, cli: LinuxContainerCLI, options: LinuxRunnerOptions = LinuxRunnerOptions()
  ) {
    self.image = image
    self.cli = cli
    self.options = options
  }

  /// The same factory, making runners with `options` (one repository's extras).
  public func with(options: LinuxRunnerOptions) -> LinuxContainerProviderFactory {
    LinuxContainerProviderFactory(image: image, cli: cli, options: options)
  }

  public func makeProvider(name: String) -> RunnerProvider {
    LinuxContainerProvider(id: name, image: image, cli: cli, options: options)
  }

  /// Presence-only detection, exactly like Fusion's `vmrun` probe — we never
  /// install a daemon. Linux is offered only when Apple `container` is installed
  /// on arm64 macOS 26+.
  public static func detectInstalledCLI(
    operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
  ) -> LinuxContainerCLI? {
    #if arch(arm64)
    let fm = FileManager.default
    if operatingSystemVersion.majorVersion >= 26 {
      for bin in ["/usr/local/bin/container", "/opt/homebrew/bin/container"]
      where fm.isExecutableFile(atPath: bin) {
        return ContainerCLI(executable: bin)
      }
    }
    #endif
    return nil
  }

  /// The "ready" gate — the analog of `windowsImageReady` / `baseImagePoweredOff`:
  /// the container daemon is up AND the runner image is present locally. A probe
  /// error returns `false`, never throws.
  public static func ready(image: String, cli: LinuxContainerCLI) -> Bool {
    readiness(image: image, cli: cli).isReady
  }

  /// Same probe as `ready`, but keeps the user-facing reason so the UI can tell
  /// "start Apple container" apart from "re-pull the runner image".
  /// A daemon that doesn't answer within `timeout` counts as unavailable.
  public static func readiness(
    image: String, cli: LinuxContainerCLI,
    timeout: TimeInterval = LinuxContainerProvider.commandTimeout
  ) -> LinuxContainerReadiness {
    guard let info = try? Shell.run(cli.executable, cli.daemonStatusArgs(), timeout: timeout),
      info.ok
    else {
      return .daemonUnavailable
    }
    guard
      let img = try? Shell.run(cli.executable, cli.imageInspectArgs(image: image), timeout: timeout),
      img.ok
    else {
      return .imageMissing
    }
    return .ready
  }
}
